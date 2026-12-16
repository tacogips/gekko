"""Exercise the benchmark verdict with a complete clean measurement as control."""
from pathlib import Path
import re
import sys

from check_benchmark import verdict


def controls(directory):
    timing, accounting = [(directory / name).read_text() for name in ("false.txt", "true.txt")]
    assert_same = verdict(timing, False) == verdict(accounting, True)
    if not assert_same:
        raise ValueError("device mismatch")
    first = next(row for row in timing.splitlines() if row.startswith("SAMPLES "))
    cases = [
        (timing.replace(first, "", 1), False),
        (timing.replace(first, first + "\n" + first, 1), False),
        (timing.replace(first, first.rsplit(",", 1)[0], 1), False),
        (re.sub(r"total_ns_p95=\d+", "total_ns_p95=1", timing, count=1), False),
        (timing.replace("path=Direct", "path=Copy", 1), False),
        (timing.replace("index=1", "index=0", 1), False),
        (timing.replace("The test was successful", "failed"), False),
        (timing + "\nMetal API Validation Enabled", False),
        (accounting.replace("bytes=995328000", "bytes=0", 1), True),
        (accounting.replace("draws=120", "draws=119", 1), True),
        (accounting.replace("resizes=0", "resizes=1", 1), True),
        (accounting.replace("temp=0", "temp=1", 1), True),
        (accounting.replace("outstanding=0", "outstanding=1", 1), True),
        (accounting.replace("reads=0", "reads=1", 1), True),
        (timing, True),
        (timing + "\nPARITY", False),
        (timing + "\nROUNDinvalid", False),
        (timing + "\nBENCH", False),
        (timing + "\nSAMPLESinvalid", False),
        (timing.replace(" gpu_ns_median=", " total_ns_median=999 gpu_ns_median=", 1), False),
        (timing.replace(" gpu_ns_median=", " encode_ns_p95=999 gpu_ns_median=", 1), False),
    ]
    for index, (text, measured) in enumerate(cases):
        try:
            verdict(text, measured)
        except ValueError:
            continue
        raise AssertionError(f"benchmark control {index} accepted")
    print(f"PASS benchmark and {len(cases)} negative controls")


if __name__ == "__main__":
    controls(Path(sys.argv[1]))
