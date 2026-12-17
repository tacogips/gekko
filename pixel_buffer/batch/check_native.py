"""Native Metal readback consumer and nested region verifier check."""
import json
from pathlib import Path
import re

from check_traces import ROOT, require, run, _unique_object, _invalid_constant

DIAGNOSTIC = re.compile(
    r"failed assertion|validation (?:error|failure|warning)|\[MTLDebug\w+ [A-Za-z:]+\]|"
    r"MTLDebug\w*[ :].*(?:error|invalid|violat)", re.I)
VALIDATION_LINE = "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer"

EXPECTED_CONSUMER_CASES = (
    "single_direct_straight",
    "single_direct_premul",
    "single_copy_straight",
    "single_copy_premul",
    "hetero_4",
    "all_8_orientations",
    "overlap_order",
    "overlap_order_rev",
    "alpha_switch",
    "coalesce_binds",
    "coalesce_pppp",
    "coalesce_spsp",
    "coalesce_sspp",
    "coalesce_shs",
    "mixed_hidden",
    "all_hidden",
    "capacity_8",
    "capacity_16",
    "invalid_later_layers",
    "precommit_discard_and_hidden_retry",
)

REGION_STAGES = (
    "lean", "vectors", "quint", "replay", "debug",
    "speed", "deps", "native", "mutations", "benchmark",
)


def build_consumer(log, cwd, exe, mode):
    run(log, ["mise", "exec", "--", "odin", "build", "pixel_buffer/batch/consumer",
              "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
              "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"], cwd=cwd)


def check_validation(text):
    val_lines = [line for line in text.splitlines() if line.startswith("VALIDATION")]
    require(val_lines == [VALIDATION_LINE] and not DIAGNOSTIC.search(text),
            f"missing or failed Metal validation: {val_lines}")
    dev_lines = [line for line in text.splitlines() if line.startswith("DEVICE")]
    require(len(dev_lines) == 1 and re.fullmatch(r"DEVICE \S.*", dev_lines[0]),
            f"missing or malformed DEVICE line: {dev_lines}")


def consumer_verdict(text, mode):
    check_validation(text)
    lines = text.splitlines()
    case_lines = [line for line in lines if line == "CASE" or line.startswith("CASE ")]
    names = []
    for line in case_lines:
        m = re.match(r"^CASE (\w+) PASS \S", line)
        require(m is not None, f"malformed {mode} consumer case line: {line}")
        names.append(m.group(1))
    require(tuple(names) == EXPECTED_CONSUMER_CASES,
            f"{mode} consumer case mismatch: got {names} want {list(EXPECTED_CONSUMER_CASES)}")
    summary = [line for line in lines if line == "BATCH_CONSUMER" or line.startswith("BATCH_CONSUMER ")]
    require(len(summary) == 1
            and re.fullmatch(
                rf"BATCH_CONSUMER cases={len(EXPECTED_CONSUMER_CASES)} draws=\d+ encoders=\d+ binds=\d+ leaks=0 bad_frees=0",
                summary[0],
            ) is not None,
            f"invalid {mode} consumer summary: {summary}")
    require("MISMATCH" not in text and "FAIL" not in text
            and not re.search(r"leaked|bad free|incorrect free", text, re.I),
            f"{mode} consumer reported MISMATCH/FAIL/leak")


def validate_nested_region_manifest(region_evidence):
    manifest_path = region_evidence / "manifest.json"
    require(manifest_path.is_file() and not manifest_path.is_symlink(),
            f"missing nested region manifest: {manifest_path}")
    data = json.loads(
        manifest_path.read_text(),
        object_pairs_hook=_unique_object,
        parse_constant=_invalid_constant,
    )
    require(isinstance(data, dict), f"nested region manifest must be JSON object: {manifest_path}")
    require(data.get("complete") is True, "nested region manifest complete != true")
    require(data.get("failures") == [], f"nested region manifest failures: {data.get('failures')}")
    require(data.get("skipped") == [], f"nested region manifest skipped: {data.get('skipped')}")
    stages = data.get("stages")
    require(isinstance(stages, dict) and set(stages.keys()) == set(REGION_STAGES),
            f"nested region manifest stage keys mismatch: {sorted(stages.keys()) if isinstance(stages, dict) else stages}")
    seen_inodes = set()
    for stage, rel in stages.items():
        require(isinstance(rel, str) and not Path(rel).is_absolute(),
                f"nested region stage {stage} non-relative path {rel!r}")
        p = region_evidence / rel
        require(p.resolve().is_relative_to(region_evidence.resolve())
                and p.is_file() and not p.is_symlink(),
                f"nested region stage {stage} invalid log file {p}")
        st = p.stat()
        require(st.st_size > 0 and st.st_ino not in seen_inodes,
                f"nested region stage {stage} empty or duplicate inode {p}")
        seen_inodes.add(st.st_ino)
    return data


def check_native(evidence):
    work = evidence / "native"
    work.mkdir()
    region_evidence = evidence / "region-evidence"
    region_evidence.mkdir()
    with (evidence / "native.log").open("x") as log:
        for mode in ("debug", "speed"):
            exe = work / f"consumer-{mode}"
            build_consumer(log, ROOT, exe, mode)
            text = run(log, ["env", "MTL_DEBUG_LAYER=1", exe])
            consumer_verdict(text, mode)
            print(f"CONSUMER_VERDICT mode={mode} status=PASS cases={len(EXPECTED_CONSUMER_CASES)}",
                  file=log, flush=True)

        # Nested region feature verifier with its own fresh empty evidence directory under RIELA_VIDEO_EVIDENCE.
        run(log, ["mise", "exec", "--", "python", "-B", "pixel_buffer/region/check.py"],
            env={"RIELA_VIDEO_EVIDENCE": str(region_evidence)})
        manifest = validate_nested_region_manifest(region_evidence)
        print("NESTED_REGION_MANIFEST_OK", json.dumps(manifest, sort_keys=True), file=log, flush=True)
    return {"native": "native.log"}
