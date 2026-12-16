"""Compare clipped imports and full-frame draws on the same Metal fixture."""
from collections import Counter
import re

from check_traces import REGION, require, run
import sys

ARMS = ("clipped_direct", "clipped_copy", "full_region", "legacy")
# Odin dev-2026-12 core:testing leaves sync unused with memory tracking disabled.
# Vet every local package in that build, and the full closure in the accounting build.
LOCAL = "gekko_pixel_buffer,gekko_pixel_buffer_decisions,gekko_gpu,gekko_metal,gputest,gputest_lifecycle"


def verdict(output, accounting):
    require(len(re.findall(r"Finished 1 test\b.*The test was successful", output)) == 1, "test selection")
    require(not re.search(r"leaked|bad free|incorrect free|FAILED|Metal API Validation Enabled", output, re.I),
            "unexpected runtime diagnostic")
    mode = str(accounting).lower()
    hardware = re.findall(
        rf"^REGION device=(.+?) os=macOS_[\d.]+ sdk=SDK_[\d.]+ compiler=dev-2026-12 flags=speed_counters_{mode} "
        rf"pitch=(\d+) validation=metal_validation_off counters={mode} depth=1 warmup=12$", output, re.M)
    require(len(hardware) == 1 and int(hardware[0][1]) >= 7680, "missing hardware context")
    pitch = hardware[0][1]
    rows = output.splitlines()
    expected = []
    for arm in ARMS:
        path = "Copy" if arm == "clipped_copy" else "Direct"
        expected.append(f"PARITY arm={arm} pixels=2073600 path={path}")
        for index in (0, 1):
            n = 120 if accounting and path == "Copy" else 0
            expected.append(f"ROUND index={index} arm={arm} frames=120 locks={n} unlocks={n} uploads={n} bytes={n*8294400}")
            if accounting:
                expected.append(f"AUDIT index={index} arm={arm} inputs=120 wrappers={120-n} textures={n} reads={n} "
                                "draws=120 encoders=120 commands=120 submits=120 heap=0 temp=0 resizes=0")
    if accounting:
        expected += ["ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0"] * 2
    require(Counter(row for row in rows if row.startswith(("PARITY", "ROUND", "AUDIT", "ALLOC"))) == Counter(expected),
            "parity, ownership, allocation or upload mismatch")
    series = [row for row in rows if row.startswith(("BENCH", "SAMPLES"))]
    require(len(series) == 16, "incomplete benchmark")
    for i, arm in enumerate(ARMS * 2):
        bench, samples = series[2*i:2*i+2]
        require(bench.startswith(f"BENCH path={arm} size=1920x1080 pitch={pitch} frames=120 "), "benchmark context")
        gpu = re.findall(r" gpu_ns_median=(\d+) gpu_samples=(\d+)(?=\s|$)", bench)
        require(len(gpu) == 1 and bench.count("gpu_ns_median=") == 1 and
                bench.count("gpu_samples=") == 1, "missing or malformed GPU timing")
        median_gpu, gpu_samples = map(int, gpu[0])
        require(0 <= gpu_samples <= 120 and
                ((gpu_samples == 0 and median_gpu == 0) or
                 (gpu_samples > 0 and median_gpu > 0)), "invalid GPU timing")
        prefix = f"SAMPLES path={arm} size=1920x1080 total_ns="
        require(samples.startswith(prefix), "sample identity")
        times = sorted(map(int, samples[len(prefix):].split(",")))
        require(len(times) == 120 and times[0] > 0, "sample count or duration")
        for field in ("import", "encode", "total"):
            pairs = re.findall(rf" {field}_ns_median=(\d+) {field}_ns_p95=(\d+) ", bench)
            require(len(pairs) == 1 and bench.count(f"{field}_ns_median=") == 1 and
                    bench.count(f"{field}_ns_p95=") == 1, "missing or ambiguous timing")
            median, p95 = map(int, pairs[0])
            require(0 < median <= p95, "invalid timing")
            if field == "total":
                require((median, p95) == (times[60], times[114]), "reported percentile mismatch")
    return hardware[0]


def check_benchmark(evidence):
    work = evidence / "benchmark"
    work.mkdir()
    with (work / "benchmark.log").open("x") as log:
        os_version = run(log, ["sw_vers", "-productVersion"]).strip()
        sdk = run(log, ["xcrun", "--sdk", "macosx", "--show-sdk-version"]).strip()
        hardware = []
        for accounting in (False, True):
            mode = str(accounting).lower()
            cmd = ["env", "MTL_DEBUG_LAYER=0", "mise", "exec", "--", "odin", "test", "pixel_buffer",
                   "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors", "-o:speed",
                   "-define:PIXEL_BUFFER_REGION_BENCH=true", "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_region",
                   f"-define:PIXEL_BUFFER_COUNTERS={mode}", f"-define:ODIN_TEST_TRACK_MEMORY={mode}",
                   f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{os_version}", f"-define:PIXEL_BUFFER_SDK=SDK_{sdk}",
                   f"-define:PIXEL_BUFFER_FLAGS=speed_counters_{mode}", "-define:PIXEL_BUFFER_VALIDATION=metal_validation_off",
                   f"-out:{work}/region-{mode}"]
            if not accounting:
                cmd.append("-vet-packages:" + LOCAL)
            text = run(log, cmd)
            (work / f"{mode}.txt").write_text(text)
            hardware.append(verdict(text, accounting))
        require(hardware[0] == hardware[1], "device or pitch changed")
        result = run(log, [sys.executable, "-B", REGION / "test_benchmark.py", work])
        require("PASS benchmark and 21 negative controls" in result, "missing benchmark controls")
    return {"benchmark": "benchmark/benchmark.log"}
