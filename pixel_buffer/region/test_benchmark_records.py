"""Synthetic parser controls; these do not constitute benchmark evidence."""
import unittest

from check_benchmark import ARMS, verdict


def fixture():
    rows = ["Finished 1 test. The test was successful",
            "REGION device=synthetic os=macOS_1 sdk=SDK_1 compiler=dev-2026-12 flags=speed_counters_false pitch=7680 validation=metal_validation_off counters=false depth=1 warmup=12"]
    for arm in ARMS:
        rows.append(f"PARITY arm={arm} pixels=2073600 path={'Copy' if arm == 'clipped_copy' else 'Direct'}")
        for index in (0, 1):
            rows.append(f"ROUND index={index} arm={arm} frames=120 locks=0 unlocks=0 uploads=0 bytes=0")
    for arm in ARMS * 2:
        rows.append(f"BENCH path={arm} size=1920x1080 pitch=7680 frames=120 import_ns_median=1 import_ns_p95=1 encode_ns_median=1 encode_ns_p95=1 total_ns_median=1 total_ns_p95=1 gpu_ns_median=10 gpu_samples=120")
        rows.append(f"SAMPLES path={arm} size=1920x1080 total_ns=" + ",".join(["1"] * 120))
    return "\n".join(rows)


class BenchmarkRecordsTest(unittest.TestCase):
    def test_clean_and_malformed_extra_records(self):
        baseline = fixture()
        verdict(baseline, False)
        for extra in ("PARITY", "ROUNDinvalid", "AUDIT", "ALLOCinvalid", "BENCH", "SAMPLESinvalid"):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                verdict(baseline + "\n" + extra, False)

    def test_duplicate_cpu_timing_fields_are_rejected(self):
        baseline = fixture()
        for field in ("import", "encode", "total"):
            for statistic in ("median", "p95"):
                with self.subTest(field=field, statistic=statistic), self.assertRaises(ValueError):
                    verdict(baseline.replace(" gpu_ns_median=10", f" {field}_ns_{statistic}=999 gpu_ns_median=10", 1), False)

    def test_gpu_intervals_are_consistent(self):
        baseline = fixture()
        verdict(baseline.replace("gpu_ns_median=10 gpu_samples=120", "gpu_ns_median=0 gpu_samples=0"), False)
        for bad in ("", "gpu_ns_median=0 gpu_samples=120", "gpu_ns_median=10 gpu_samples=0",
                    "gpu_ns_median=10 gpu_samples=121", "gpu_ns_median=nan gpu_samples=1",
                    "gpu_ns_median=10 gpu_samples=1 gpu_ns_median=10 gpu_samples=1",
                    "gpu_ns_median=10 gpu_samples=1 gpu_samples=bad"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                verdict(baseline.replace("gpu_ns_median=10 gpu_samples=120", bad, 1), False)


if __name__ == "__main__":
    unittest.main()
