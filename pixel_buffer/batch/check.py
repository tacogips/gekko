#!/usr/bin/env python3
"""Fail-closed foreground verification runner for ordered multi-layer video batching."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from check_traces import ROOT, BATCH, require, run, check_traces
from check_vectors import check_vectors
from check_native import check_native, DIAGNOSTIC
from check_mutations import check_mutations
from check_benchmark import check_benchmark

spec = importlib.util.spec_from_file_location("pixel_buffer_gate", ROOT / "pixel_buffer/check.py")
parent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parent)

STAGES = (
    "lean", "vectors", "quint", "replay", "debug",
    "speed", "deps", "native", "mutations", "benchmark",
)

REQUIRED_DECISION_BATCH_TESTS = (
    "test_batch_closed_and_count_bounds",
    "test_batch_frame_and_target_precedence",
    "test_batch_per_layer_precedence_and_hidden_duplicate",
    "test_batch_pipeline_binds_and_all_hidden",
    "test_batch_commit_rollback_and_defensive_finish",
    "test_batch_seeded_property_walk",
)

REQUIRED_NATIVE_BATCH_TESTS = (
    "test_batch_pool_owner_thread_closed_and_reentry",
    "test_batch_frame_guards_and_alias_precedence",
    "test_batch_source_faults_aliases_and_non_consumption",
    "test_batch_encoder_faults_and_all_hidden",
    "test_batch_zero_allocations_and_balanced_lifecycle",
)

BATCH_PRIVATE_NAMES = (
    "objc_autoreleasePoolPush",
    "objc_autoreleasePoolPop",
    "Target_Alias",
    "make_target_alias",
    "lease_aliases_target",
    "observe_frame",
    "observe_layer_source_checked",
    "observe_layer_source",
    "source_aliases_target",
    "open_overlay_encoder",
    "encode_layer",
    "encode_batch",
)


PROBE_VALIDATION_LINE = "VALIDATION device_class=MTLDebugDevice command_class=none"


def probe_verdict(out, nocounters=False):
    lines = out.splitlines()
    val_lines = [line for line in lines if line == "VALIDATION" or line.startswith("VALIDATION ")]
    require(val_lines == [PROBE_VALIDATION_LINE] and not DIAGNOSTIC.search(out),
            f"batch probe failed Metal validation: {val_lines}")
    require(not re.search(r"leaked|bad free|incorrect free", out, re.I),
            f"batch probe reported leak or bad free:\n{out}")
    probe_lines = [line for line in lines if line == "BATCH_PROBE" or line.startswith("BATCH_PROBE ")]
    pattern = (
        r"BATCH_PROBE ok=true max_layers=16 cache_made=0 pipeline_binds=0"
        if nocounters else
        r"BATCH_PROBE ok=true max_layers=16 cache_made=1 pipeline_binds=0"
    )
    require(len(probe_lines) == 1 and re.fullmatch(pattern, probe_lines[0]) is not None,
            f"batch probe verdict invalid (nocounters={nocounters}): {probe_lines}")


def validate_evidence(value):
    require(isinstance(value, str) and bool(value), "RIELA_VIDEO_EVIDENCE must be set")
    path = Path(value)
    if not path.is_absolute() or path.is_symlink() or not path.is_dir() or any(path.iterdir()):
        raise ValueError("RIELA_VIDEO_EVIDENCE must name an existing empty absolute non-symlink directory")
    resolved = path.resolve()
    raven_root = (ROOT / ".raven").resolve()
    require(resolved.is_relative_to(raven_root) and resolved != raven_root,
            "RIELA_VIDEO_EVIDENCE must live under .raven")
    return resolved


def publish_manifest(evidence, stages):
    require(isinstance(stages, dict) and set(stages.keys()) == set(STAGES),
            f"manifest stage set mismatch: got {sorted(stages.keys()) if isinstance(stages, dict) else type(stages).__name__} want {sorted(STAGES)}")
    evidence_root = evidence.resolve()
    seen_inodes = set()
    for stage, rel in stages.items():
        require(isinstance(rel, str) and not Path(rel).is_absolute(),
                f"stage {stage} path must be relative: {rel!r}")
        p = evidence / rel
        require(p.resolve().is_relative_to(evidence_root) and p.is_file() and not p.is_symlink(),
                f"stage {stage} invalid log file: {p}")
        st = p.stat()
        require(st.st_size > 0 and st.st_ino not in seen_inodes,
                f"stage {stage} empty or duplicate inode: {p}")
        seen_inodes.add(st.st_ino)
    tmp = evidence / "manifest.partial"
    with tmp.open("x") as out:
        json.dump(dict(complete=True, skipped=[], failures=[], stages=stages), out, indent=2, sort_keys=True)
    tmp.replace(evidence / "manifest.json")


def archive_parent_commands(ctx, evidence, stage, commands):
    name = f"{stage}.log"
    require(bool(commands), f"no commands recorded for stage {stage}")
    with (evidence / name).open("x") as log:
        for command in commands:
            print(json.dumps(command), file=log)
            print(Path(command["log"]).read_text(), file=log)
        print(json.dumps(ctx.manifest_extra, sort_keys=True), file=log)
    return {stage: name}


def check_packages(evidence):
    ctx = parent.Run()
    try:
        parent.static(ctx)
        dec_tests = (ROOT / "pixel_buffer/decisions/batch_test.odin").read_text()
        for name in REQUIRED_DECISION_BATCH_TESTS:
            require(re.search(rf"^@\(test\)\n{name} :: proc\(t: \^testing\.T\)", dec_tests, re.M) is not None,
                    f"missing decision batch test {name}")
        nat_tests = (ROOT / "pixel_buffer/batch_test.odin").read_text()
        for name in REQUIRED_NATIVE_BATCH_TESTS:
            require(re.search(rf"^@\(test\)\n{name} :: proc\(t: \^testing\.T\)", nat_tests, re.M) is not None,
                    f"missing native batch test {name}")
        parent.odin_test(ctx)
        stages = {}
        for mode in ("debug", "speed"):
            commands = [c for c in ctx.commands if c["label"].startswith("test-") and c["label"].endswith("-" + mode)]
            require(len(commands) == 2, f"expected both package test commands for {mode}")
            stages.update(archive_parent_commands(ctx, evidence, mode, commands))
        return stages
    finally:
        ctx.close()


def check_deps(evidence):
    ctx = parent.Run()
    try:
        # 1. All 6 parent closures (unchanged)
        for name, (entry, expected, forbid) in parent.CLOSURES.items():
            parent.closure(ctx, "parent-" + name, entry, expected, forbid)
        # Ensure pixel_buffer itself also forbids pixel_buffer/batch
        parent.closure(ctx, "pixel_buffer-forbids-batch", "pixel_buffer",
                       {"gpu", "metal", "pixel_buffer", "pixel_buffer/decisions"},
                       ["gputest", "window", "ui", "pixel_buffer/replay", "pixel_buffer/vectors",
                        "pixel_buffer/consumer", "pixel_buffer/probe", "pixel_buffer/batch"])

        # 2. All 4 new pixel_buffer/batch closures + otool -L allowlists in debug and speed
        batch_specs = [
            ("vectors", {"pixel_buffer/decisions", "pixel_buffer/batch/vectors"},
             parent.HEADLESS_FORBID, "vectors/vectors-{}"),
            ("replay", {"pixel_buffer/decisions", "pixel_buffer/batch/replay", "vendor/raven/quint-odin"},
             parent.HEADLESS_FORBID, "traces/replay-{}"),
            ("probe", {"gpu", "metal", "pixel_buffer", "pixel_buffer/decisions", "pixel_buffer/batch/probe"},
             ["gputest", "window", "ui", "pixel_buffer/replay", "pixel_buffer/batch/replay"], None),
            ("consumer", {"gpu", "gputest", "gputest/lifecycle", "metal", "pixel_buffer",
                          "pixel_buffer/decisions", "pixel_buffer/batch/consumer"},
             ["window", "ui", "pixel_buffer/replay", "pixel_buffer/batch/replay"], "native/consumer-{}"),
        ]
        probe_dir = evidence / "probe-work"
        probe_dir.mkdir()
        for name, expected, forbid, rel_prog in batch_specs:
            entry = f"pixel_buffer/batch/{name}"
            parent.closure(ctx, f"batch-{name}", entry, expected, forbid)
            for mode in ("debug", "speed"):
                if rel_prog is None:
                    exe = probe_dir / f"probe-{mode}"
                    parent.run_cmd(ctx, f"build-batch-probe-{mode}", [
                        "mise", "exec", "--", "odin", "build", entry, "-collection:gekko=.",
                        "-vet", "-strict-style", "-warnings-as-errors",
                        "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}",
                    ])
                    _, out, _ = parent.run_cmd(ctx, f"run-batch-probe-{mode}",
                                               ["env", "MTL_DEBUG_LAYER=1", exe])
                    probe_verdict(out, nocounters=False)
                else:
                    exe = evidence / rel_prog.format(mode)
                parent.otool_check(ctx, name, mode, exe)

        # 3. Telemetry-off (-define:PIXEL_BUFFER_COUNTERS=false) builds + probe run
        parent.run_cmd(ctx, "check-pixel_buffer-nocounters", [
            "mise", "exec", "--", "odin", "check", "pixel_buffer", "-no-entry-point",
            "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
            "-define:PIXEL_BUFFER_COUNTERS=false",
        ])
        probe_nc = probe_dir / "probe-nocounters"
        parent.run_cmd(ctx, "build-batch-probe-nocounters", [
            "mise", "exec", "--", "odin", "build", "pixel_buffer/batch/probe",
            "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
            "-define:PIXEL_BUFFER_COUNTERS=false", f"-out:{probe_nc}",
        ])
        _, out_nc, _ = parent.run_cmd(ctx, "run-batch-probe-nocounters",
                                      ["env", "MTL_DEBUG_LAYER=1", probe_nc])
        probe_verdict(out_nc, nocounters=True)
        consumer_nc = probe_dir / "consumer-nocounters"
        parent.run_cmd(ctx, "build-batch-consumer-nocounters", [
            "mise", "exec", "--", "odin", "build", "pixel_buffer/batch/consumer",
            "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
            "-define:PIXEL_BUFFER_COUNTERS=false", f"-out:{consumer_nc}",
        ])

        # 4. Static consumer caller boundary check (main.odin & oracle.odin have zero Metal/darwin/ObjC/foreign)
        for fname in ("main.odin", "oracle.odin"):
            text = (BATCH / "consumer" / fname).read_text()
            require(not re.search(r'(?m)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc))', text, re.I),
                    f"forbidden native import or foreign block in batch/consumer/{fname}")

        # 5. Visibility probes: positive public control + all private names rejected
        pos = ctx.art / "batch-visibility-positive"
        pos.mkdir()
        (pos / "main.odin").write_text(
            'package main\n'
            'import pb "gekko:pixel_buffer"\n'
            'main :: proc() {\n'
            '\t_ = pb.MAX_LAYERS\n'
            '\t_ = pb.Layer{}\n'
            '\t_ = pb.Batch_Result{}\n'
            '\t_ = pb.draw_layers\n'
            '\t_ = pb.Status.Ok\n'
            '\t_ = pb.Policy.Direct_Only\n'
            '}\n'
        )
        parent.run_cmd(ctx, "batch-visibility-positive", [
            "mise", "exec", "--", "odin", "check", pos, "-collection:gekko=.", "-no-entry-point",
        ])
        for sym in (*parent.PRIVATE_NAMES, *BATCH_PRIVATE_NAMES):
            neg = ctx.art / f"batch-negative-{sym}"
            neg.mkdir()
            (neg / "main.odin").write_text(
                f'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() {{ _ = pb.{sym} }}\n'
            )
            code, text, _ = parent.run_cmd(
                ctx, f"batch-negative-visibility-{sym}",
                ["mise", "exec", "--", "odin", "check", neg, "-collection:gekko=.", "-no-entry-point"],
                ok=(0, 1),
            )
            require(code == 1 and sym in text,
                    f"private name {sym} leaked or failed for unrelated reason (exit={code}):\n{text[-400:]}")

        return archive_parent_commands(ctx, evidence, "deps", ctx.commands)
    finally:
        ctx.close()


def snapshot_sources():
    return {
        str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in sorted((ROOT / "pixel_buffer").rglob("*"))
        if p.is_file() and p.suffix in {".odin", ".lean", ".qnt", ".metal", ".py"}
    }


def verify(evidence):
    before = snapshot_sources()
    with (evidence / "controls.log").open("x") as log:
        run(log, [sys.executable, "-B", "-m", "unittest", "discover", "-s", BATCH, "-p", "test_*.py", "-v"])
    stages = {}
    for step in (check_vectors, check_traces, check_packages, check_native, check_deps, check_mutations, check_benchmark):
        print("batch", step.__name__, flush=True)
        stages.update(step(evidence))
    require(snapshot_sources() == before, "pixel_buffer sources changed during verification")
    (evidence / "sources.json").write_text(json.dumps(before, indent=2, sort_keys=True))
    publish_manifest(evidence, stages)


def main():
    try:
        evidence = validate_evidence(os.environ.get("RIELA_VIDEO_EVIDENCE"))
        root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"],
                                       cwd=ROOT, text=True, timeout=30).strip()
        Path(root).mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS="1", MISE_OFFLINE="1")
            verify(evidence)
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, parent.Fail) as exc:
        print(f"batch verification: FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
