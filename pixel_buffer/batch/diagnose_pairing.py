"""Measure paired timing noise using the sequential renderer in both arms.

This standalone diagnostic never writes a gate manifest or an adoption verdict.
Run from Gekko with mise exec -- python -B pixel_buffer/batch/diagnose_pairing.py.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_benchmark import LOCAL_PACKAGES, LAYER_COUNTS, PATHS, ROUNDS, parse_speed_output, summarize_interval
from check_traces import ROOT, require, run


def control_source(source):
    # Change only the measured invocation. Warmup, image comparison, arm
    # ordering and the destination of each sample remain exactly as before.
    anchor = "ctx.regions, use_batch, ctx.expected, false, probes)"
    require(source.count(anchor) == 1, "expected one timed layer dispatch")
    return source.replace(anchor, "ctx.regions, false, ctx.expected, false, probes)")


def summarize(text):
    hardware, _, samples = parse_speed_output(text)
    require(hardware["flags"] == "seq_vs_seq_diagnostic", "not a sequential control")
    stats = {}
    for path in PATHS:
        for layers in LAYER_COUNTS:
            entry = {}
            for metric in ("commit_wait_ns", "total_ns"):
                arms = [[samples[path, layers, r, arm][metric] for r in range(ROUNDS)]
                        for arm in ("seq", "batch")]
                interval = summarize_interval(*arms)
                ratio = interval["paired_p95"] / interval["seq_p95"]
                entry[metric] = dict(interval, paired_p95_ratio=ratio, exceeds_15_percent=ratio > 0.15)
            stats[f"{path}_{layers}"] = entry
    return {"hardware": hardware, "sequential_vs_sequential": stats}


def main():
    scratch_root = subprocess.check_output(
        [sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip()
    base = ROOT / ".raven"
    base.mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="sequential-control.", dir=base))
    print(work, flush=True)
    with tempfile.TemporaryDirectory(prefix="run.", dir=scratch_root) as scratch, (work / "commands.log").open("x") as log:
        env = dict(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MTL_DEBUG_LAYER="0")
        for name in ("metal", "gpu", "gputest", "pixel_buffer"):
            shutil.copytree(ROOT / name, work / name)
        bench = work / "pixel_buffer/benchmark_test.odin"
        source = bench.read_text()
        print("original benchmark sha256", hashlib.sha256(source.encode()).hexdigest(), file=log)
        bench.write_text(control_source(source))
        exe = work / "sequential"
        system = run(log, ["sw_vers", "-productVersion"], env=env).strip()
        sdk = run(log, ["xcrun", "--sdk", "macosx", "--show-sdk-version"], env=env).strip()
        build = [
            "odin", "test", work / "pixel_buffer", "-keep-executable", "-o:speed",
            "-vet", "-strict-style", "-warnings-as-errors", f"-vet-packages:{LOCAL_PACKAGES}",
            "-define:PIXEL_BUFFER_BATCH_BENCH=true", "-define:PIXEL_BUFFER_COUNTERS=false",
            "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_batch",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_TRACK_MEMORY=false",
            f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{system}", f"-define:PIXEL_BUFFER_SDK=SDK_{sdk}",
            "-define:PIXEL_BUFFER_FLAGS=seq_vs_seq_diagnostic",
            "-define:PIXEL_BUFFER_VALIDATION=metal_validation_off", f"-out:{exe}",
        ]
        for index in range(1, 4):
            print("load", os.getloadavg(), file=log)
            text = run(log, build if index == 1 else [exe], env=env)
            (work / f"control-{index}.log").write_text(text)
            report = summarize(text)
            (work / f"control-{index}.json").write_text(json.dumps(report, indent=2))
            for key, row in report["sequential_vs_sequential"].items():
                print(index, key, *(f"{name} paired p95 / reference p95 = {v['paired_p95_ratio']:.1%}"
                                    for name, v in row.items()), flush=True)


if __name__ == "__main__":
    main()
