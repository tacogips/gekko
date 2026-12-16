"""Negative unit tests for check_benchmark.py: raw frames, alternating order, accounting, gates, and noisy verdict."""
import io
from pathlib import Path
import sys
import unittest

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

from check_benchmark import (
    ARM_META,
    GROUPS,
    _odin_iqr,
    _odin_percentile,
    parse_and_verify_run,
)


def _synth_benchmark(accounting=False, rounds=5, frames=12, warmup=4, overrides=None):
    """Synthesize a clean, internally consistent benchmark transcript for unit-testing verdict gates."""
    overrides = overrides or {}
    lines = [
        f"OPT_HARDWARE device=Apple M4 unified=true os=Darwin arch=arm64 odin=dev-2026-12 "
        f"counters={str(accounting).lower()} rounds={rounds} frames={frames} warmup={warmup} "
        f"load_threads=4 host_model=model_Mac16_1 os_version=macOS_26.5 sdk=SDK_26.5 "
        f"flags=speed_counters_{str(accounting).lower()} validation=metal_validation_off"
    ]

    for grp, (w, h), pitch, depth, cap, grp_arms in GROUPS:
        p = pitch if pitch is not None else w * 4
        for arm in grp_arms:
            lines.append(f"OPT_PARITY arm={arm} size={w}x{h} pitch={p} pixels={w * h} ok=true")

        for arm in grp_arms:
            meta = ARM_META[arm]
            for fidx in range(depth):
                lines.append(
                    f"OPT_FRAME group={grp} phase=cold round=0 arm={arm} frame={fidx} "
                    f"acquire_ns=1000000 alloc_ns=50000 upload_ns=900000 encode_ns=30000 "
                    f"gpu_ns=350000 gpu_valid=true total_ns=2000000"
                )
            sa = depth if (accounting and meta["is_candidate_copy"]) else 0
            lines.append(
                f"OPT_COLD group={grp} arm={arm} frames={depth} import_ns_median=1000000 "
                f"alloc_ns_median=50000 upload_ns_median=900000 total_ns_median=2000000 "
                f"staging_alloc={sa} staging_reuse=0 mem_before=10000000 mem_cold=18000000"
            )

        pooled = {arm: [] for arm in grp_arms}
        for r in range(rounds):
            order = list(grp_arms) if r % 2 == 0 else list(reversed(grp_arms))
            for arm in order:
                meta = ARM_META[arm]
                if meta["is_direct"]:
                    base_imp, base_tot = 25000, 900000
                elif meta["is_baseline"]:
                    base_imp, base_tot = 2400000, 3800000
                elif meta["is_tiled_reuse"]:
                    base_imp, base_tot = 1400000, 2500000
                else:
                    base_imp, base_tot = 550000, 1550000

                imp_vals, tot_vals = [], []
                for fidx in range(frames):
                    imp = overrides.get(("imp", arm, r, fidx), overrides.get(("imp", arm), base_imp))
                    tot = overrides.get(("tot", arm, r, fidx), overrides.get(("tot", arm), base_tot))
                    imp_vals.append(imp)
                    tot_vals.append(tot)
                    pooled[arm].append((imp, tot))
                    lines.append(
                        f"OPT_FRAME group={grp} phase=steady round={r} arm={arm} frame={fidx} "
                        f"acquire_ns={imp} alloc_ns=200 upload_ns={imp - 200} encode_ns=35000 "
                        f"gpu_ns=340000 gpu_valid=true total_ns={tot}"
                    )

                lines.append(
                    f"OPT_ROUND group={grp} round={r} arm={arm} frames={frames} "
                    f"import_ns_median={_odin_percentile(imp_vals, 0.5)} "
                    f"import_ns_p95={_odin_percentile(imp_vals, 0.95)} "
                    f"import_ns_iqr={_odin_iqr(imp_vals)} "
                    f"alloc_ns_median=200 upload_ns_median={_odin_percentile(imp_vals, 0.5) - 200} "
                    f"encode_ns_median=35000 "
                    f"total_ns_median={_odin_percentile(tot_vals, 0.5)} "
                    f"total_ns_p95={_odin_percentile(tot_vals, 0.95)} "
                    f"total_ns_iqr={_odin_iqr(tot_vals)} "
                    f"gpu_ns_median=340000 gpu_samples={frames}"
                )
                if accounting:
                    if meta["is_direct"]:
                        lines.append(
                            f"OPT_AUDIT group={grp} round={r} arm={arm} staging_alloc=0 staging_release=0 "
                            f"staging_reuse=0 staging_evict=0 staging_linear=0 staging_tiled=0 "
                            f"locks=0 uploads=0 upload_bytes=0 heap=0 temp=0 resizes=0"
                        )
                    elif meta["is_candidate_copy"]:
                        lin = 0 if meta["is_tiled_reuse"] else frames
                        tld = frames if meta["is_tiled_reuse"] else 0
                        lines.append(
                            f"OPT_AUDIT group={grp} round={r} arm={arm} staging_alloc=0 staging_release=0 "
                            f"staging_reuse={frames} staging_evict=0 staging_linear={lin} staging_tiled={tld} "
                            f"locks={frames} uploads={frames} upload_bytes={frames * w * h * 4} heap=0 temp=0 resizes=0"
                        )
                    else:
                        lines.append(
                            f"OPT_AUDIT group={grp} round={r} arm={arm} staging_alloc=0 staging_release=0 "
                            f"staging_reuse=0 staging_evict=0 staging_linear=0 staging_tiled=0 "
                            f"locks={frames} uploads={frames} upload_bytes={frames * w * h * 4} heap=0 temp=0 resizes=0"
                        )

        for arm in grp_arms:
            meta = ARM_META[arm]
            imps = [x[0] for x in pooled[arm]]
            tots = [x[1] for x in pooled[arm]]
            lines.append(
                f"OPT_SUMMARY group={grp} arm={arm} size={w}x{h} pitch={p} depth={depth} frames={rounds * frames} "
                f"import_ns_median={_odin_percentile(imps, 0.5)} "
                f"import_ns_p95={_odin_percentile(imps, 0.95)} "
                f"import_ns_iqr={_odin_iqr(imps)} "
                f"alloc_ns_median=200 upload_ns_median={_odin_percentile(imps, 0.5) - 200} "
                f"encode_ns_median=35000 "
                f"total_ns_median={_odin_percentile(tots, 0.5)} "
                f"total_ns_p95={_odin_percentile(tots, 0.95)} "
                f"total_ns_iqr={_odin_iqr(tots)} "
                f"gpu_ns_median=340000 gpu_samples={rounds * frames}"
            )
            hw_e = depth if meta["is_candidate_copy"] else 0
            hw_b = depth * w * h * 4 if meta["is_candidate_copy"] else 0
            lines.append(
                f"OPT_HIGHWATER group={grp} arm={arm} capacity={cap} staging_hw_entries={hw_e} "
                f"staging_hw_bytes={hw_b} idle_bytes={hw_b} mem_high_water=26000000"
            )
            sa = depth if (accounting and meta["is_candidate_copy"]) else 0
            sb = depth * w * h * 4 if (accounting and meta["is_candidate_copy"]) else 0
            lines.append(
                f"OPT_TEARDOWN group={grp} arm={arm} teardown_ns=40000 mem_after=10000000 "
                f"staging_alloc={sa} staging_release={sa} staging_bytes_alloc={sb} staging_bytes_rel={sb} "
                f"upload_made=10 upload_rel=10 input_ret=10 input_rel=10 cmd_ret=10 cmd_rel=10"
            )

    lines.append("Finished 1 test in 1.2s. The test was successful.")
    return "\n".join(lines) + "\n"


class BenchmarkVerdictTest(unittest.TestCase):
    def test_clean_timing_and_accounting_pass(self):
        log = io.StringIO()
        parse_and_verify_run(_synth_benchmark(accounting=False), accounting=False,
                             expected_rounds=5, expected_frames=12, expected_warmup=4,
                             loadavg_text="{ 1.20 1.10 1.05 }", log=log)
        self.assertIn("VERDICT=PASS", log.getvalue())

        parse_and_verify_run(_synth_benchmark(accounting=True), accounting=True,
                             expected_rounds=5, expected_frames=12, expected_warmup=4)

    def test_rejects_regression_and_emits_fail_regression(self):
        # Candidate import ratio > 0.50 (1500000 / 2400000 = 0.625) with tight dispersion
        bad = _synth_benchmark(accounting=False, overrides={("imp", "forced_copy_candidate_1080p"): 1500000})
        log = io.StringIO()
        with self.assertRaises(ValueError) as ctx:
            parse_and_verify_run(bad, accounting=False, expected_rounds=5, expected_frames=12, expected_warmup=4,
                                 loadavg_text="{ 1.0 1.0 1.0 }", log=log)
        self.assertIn("VERDICT=FAIL_REGRESSION", str(ctx.exception))
        self.assertIn("VERDICT=FAIL_REGRESSION", log.getvalue())

    def test_rejects_noisy_failure_with_inconclusive_noisy_verdict(self):
        # High dispersion (IQR / median > 0.50) causing a gate miss must STILL fail and emit VERDICT=INCONCLUSIVE_NOISY.
        overrides = {}
        for r in range(5):
            for f in range(12):
                # Half 300_000, half 1_800_000 -> median 1_800_000 (> 0.50 * 2.4M) and IQR = 1_500_000 -> IQR/med = 0.83
                overrides[("imp", "forced_copy_candidate_1080p", r, f)] = 300000 if f < 5 else 1800000
        noisy = _synth_benchmark(accounting=False, overrides=overrides)
        log = io.StringIO()
        with self.assertRaises(ValueError) as ctx:
            parse_and_verify_run(noisy, accounting=False, expected_rounds=5, expected_frames=12, expected_warmup=4,
                                 loadavg_text="{ 1.5 1.4 1.2 }", log=log)
        self.assertIn("VERDICT=INCONCLUSIVE_NOISY", str(ctx.exception))
        self.assertIn("forced_copy_candidate_1080p", str(ctx.exception))

    def test_rejects_direct_regression(self):
        # Direct candidate import > max(25000*1.15, 25000+10000) = 35000
        bad = _synth_benchmark(accounting=False, overrides={("imp", "direct_candidate_1080p"): 50000})
        with self.assertRaises(ValueError) as ctx:
            parse_and_verify_run(bad, accounting=False, expected_rounds=5, expected_frames=12, expected_warmup=4)
        self.assertIn("direct_1080p", str(ctx.exception))

    def test_rejects_accounting_and_structural_defects(self):
        acct = _synth_benchmark(accounting=True)
        for bad in (
            acct.replace("heap=0", "heap=1", 1),
            acct.replace("resizes=0", "resizes=1", 1),
            acct.replace("staging_release=1", "staging_release=0", 1),
            acct.replace("staging_reuse=12", "staging_reuse=11", 1),
            acct.replace("locks=0 uploads=0", "locks=1 uploads=0", 1),
            acct + "Metal API Validation Enabled\n",
            acct.replace("host_model=model_Mac16_1", "host_model=unknown"),
            acct.replace("idle_bytes=8294400", "idle_bytes=99999999", 1),
        ):
            with self.assertRaises(ValueError):
                parse_and_verify_run(bad, accounting=True, expected_rounds=5, expected_frames=12, expected_warmup=4)

        # Tampered percentile summary vs raw OPT_FRAME must be rejected
        timing = _synth_benchmark(accounting=False)
        tampered = timing.replace("import_ns_median=550000", "import_ns_median=549999", 1)
        with self.assertRaises(ValueError):
            parse_and_verify_run(tampered, accounting=False, expected_rounds=5, expected_frames=12, expected_warmup=4)


if __name__ == "__main__":
    unittest.main()
