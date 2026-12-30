#!/usr/bin/env python3
"""Run the region contract and publish only fresh, complete evidence."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from check_traces import evidence_path, ROOT, REGION, require, run, check_traces
from check_vectors import check_vectors
from check_native import check_native
from check_benchmark import check_benchmark
from check_mutations import check_mutations
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

spec = importlib.util.spec_from_file_location("pixel_buffer_gate", REGION.parent / "check.py")
parent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parent)

STAGES = ("lean", "vectors", "quint", "replay", "debug", "speed", "deps",
          "native", "mutations", "benchmark")


def validate_evidence(value):
    path = Path(value or ".")
    if not path.is_absolute() or path.is_symlink() or not path.is_dir() or any(path.iterdir()):
        raise ValueError("RIELA_VIDEO_EVIDENCE must name an existing empty absolute directory")
    try:
        return evidence_path(ROOT, value)
    except ValueError as exc:
        raise ValueError(f"use a fresh directory under Raven home: {exc}") from exc


def publish(evidence, stages):
    require(set(stages) == set(STAGES), "missing stage")
    seen = set()
    for name in stages.values():
        path = evidence / name
        require(not Path(name).is_absolute() and path.resolve().is_relative_to(evidence)
                and path.is_file() and not path.is_symlink(), "invalid stage path")
        info = path.stat()
        require(info.st_size and info.st_ino not in seen, "empty or duplicate stage log")
        seen.add(info.st_ino)
    tmp = evidence / "manifest.partial"
    with tmp.open("x") as out:
        json.dump(dict(complete=True, skipped=[], failures=[], stages=stages), out)
    tmp.replace(evidence / "manifest.json")


def archive(ctx, evidence, stage, commands):
    name = stage + ".log"
    require(commands, "no commands for " + stage)
    with (evidence / name).open("x") as log:
        for command in commands:
            print(json.dumps(command), file=log)
            print(Path(command["log"]).read_text(), file=log)
        print(json.dumps(ctx.manifest_extra), file=log)
    return {stage: name}


def packages(evidence):
    ctx = parent.Run()
    try:
        parent.static(ctx)
        tests = (REGION.parent / "decisions/region_test.odin").read_text()
        for name in ("clipping_and_orientation", "rejections", "all_orientations_and_clip_invariance",
                     "half_open_and_large_coordinates", "transaction", "small_grid_oracle",
                     "endpoint_overflow_and_precedence", "rejection_payload_and_target_limits", "ticket_precedence_and_retry"):
            require(re.search(rf"^@\(test\)\s+test_region_{name} :: proc", tests, re.M), "missing test " + name)
        parent.odin_test(ctx)
        stages = {}
        for mode in ("debug", "speed"):
            commands = [c for c in ctx.commands if c["label"].startswith("test-") and c["label"].endswith("-"+mode)]
            require(len(commands) == 2, "expected both package tests")
            stages.update(archive(ctx, evidence, mode, commands))
        return stages
    finally:
        ctx.close()


def dependencies(evidence):
    ctx = parent.Run()
    try:
        for name, (entry, expected, forbid) in parent.CLOSURES.items():
            parent.closure(ctx, "parent-"+name, entry, expected, forbid)
        for name, extra, program in [
            ("vectors", set(), "vectors/vectors-{}"),
            ("replay", {"vendor/raven/quint-odin"}, "traces/replay-{}"),
            ("consumer", {"pixel_buffer", "gpu", "metal", "gputest", "gputest/lifecycle"}, "native/{}"),
        ]:
            entry = "pixel_buffer/region/" + name
            parent.closure(ctx, name, entry, {entry, "pixel_buffer/decisions"} | extra, [])
            for mode in ("debug", "speed"):
                parent.otool_check(ctx, name, mode, evidence / program.format(mode))
        for path in (REGION / "consumer").glob("*.odin"):
            if path.name != "fixture.odin":
                text = path.read_text()
                require(not re.search(r'(?m)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc))', text, re.I),
                        "native dependency in caller " + path.name)
        return archive(ctx, evidence, "deps", ctx.commands)
    finally:
        ctx.close()


def sources():
    return {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(REGION.parent.rglob("*")) if p.suffix in {".odin", ".lean", ".qnt", ".metal", ".py"}}


def verify(evidence):
    before = sources()
    with (evidence / "controls.log").open("x") as log:
        run(log, [sys.executable, "-B", "-m", "unittest", "discover", "-s", REGION, "-p", "test_*.py"])
    stages = {}
    for check in (check_vectors, check_traces, packages, check_native, dependencies, check_mutations, check_benchmark):
        print("region", check.__name__, flush=True)
        stages.update(check(evidence))
    require(sources() == before, "sources changed during verification")
    (evidence / "sources.json").write_text(json.dumps(before, indent=2))
    publish(evidence, stages)


def main():
    try:
        evidence = validate_evidence(os.environ.get("RIELA_VIDEO_EVIDENCE"))
        root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"],
                                       cwd=ROOT, text=True, timeout=30).strip()
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS="1", MISE_OFFLINE="1")
            verify(evidence)
        return 0
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, parent.Fail) as exc:
        print(f"region verification: FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    if not check_modes.release():
        sys.exit("pixel_buffer/region/check.py is a release check: set ODIN_CHECK_RELEASE=1")
    sys.exit(main())
