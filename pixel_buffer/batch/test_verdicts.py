"""Unit self-tests for all batch verification parsers, mutation verdicts, and adoption gates."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import check as batch_check
import check_benchmark as cb
import check_mutations as cm
import check_native as cn
import check_traces as ct
import check_vectors as cv
import diagnose_pairing as dp


def make_synthetic_benchmark(
    n1_bat_enc=20_000,
    n2_bat_enc=24_000,
    n4_bat_enc=32_000,
    n8_bat_enc=45_000,
    noisy_n4=False,
    bad_tail_n4=False,
    bad_rounds_n2=False,
    commit_reg=False,
    total_reg=False,
    mem_round_growth=0,
    mem_destroy_delta=0,
):
    """Build synthetic raw benchmark data matching the exact parse_speed_output schema."""
    memory = {}
    samples = {}
    seq_enc_map = {1: 20_000, 2: 38_000, 4: 70_000, 8: 130_000}
    bat_enc_map = {1: n1_bat_enc, 2: n2_bat_enc, 4: n4_bat_enc, 8: n8_bat_enc}
    for path in cb.PATHS:
        for n in cb.LAYER_COUNTS:
            base_mem = 64 * cb.MIB
            memory[(path, n)] = {
                "init": {"device_allocated": base_mem, "resident": base_mem, "resident_max": base_mem},
                "round_0": {"device_allocated": base_mem + 10 * cb.MIB, "resident": base_mem, "resident_max": base_mem},
                "round_1": {"device_allocated": base_mem + 10 * cb.MIB, "resident": base_mem, "resident_max": base_mem},
                "round_2": {"device_allocated": base_mem + 10 * cb.MIB, "resident": base_mem, "resident_max": base_mem},
                "round_3": {"device_allocated": base_mem + 10 * cb.MIB, "resident": base_mem, "resident_max": base_mem},
                "round_4": {"device_allocated": base_mem + 10 * cb.MIB, "resident": base_mem, "resident_max": base_mem},
                "round_5": {"device_allocated": base_mem + 10 * cb.MIB + mem_round_growth, "resident": base_mem, "resident_max": base_mem},
                "post_destroy": {"device_allocated": base_mem + mem_destroy_delta, "resident": base_mem, "resident_max": base_mem},
            }
            for r in range(cb.ROUNDS):
                se = [seq_enc_map[n] + (j % 5) * 100 for j in range(cb.PAIRS_PER_ROUND)]
                be = [bat_enc_map[n] + (j % 5) * 100 for j in range(cb.PAIRS_PER_ROUND)]
                if noisy_n4 and path == "Direct" and n == 4:
                    # High IQR/median > 0.50
                    be = [10_000 if j % 2 == 0 else 50_000 for j in range(cb.PAIRS_PER_ROUND)]
                if bad_tail_n4 and path == "Direct" and n == 4:
                    # High p95/median > 3.0 while keeping median low
                    for j in range(55, 60):
                        be[j] = 200_000
                if bad_rounds_n2 and path == "Direct" and n == 2 and r in (0, 1):
                    # 2 of 6 rounds fail bat < seq -> only 4/6 rounds improved
                    be = [seq_enc_map[n] + 500 for _ in range(cb.PAIRS_PER_ROUND)]
                scw = [500_000 + (j % 7) * 500 for j in range(cb.PAIRS_PER_ROUND)]
                bcw = [500_000 + (j % 7) * 500 for j in range(cb.PAIRS_PER_ROUND)]
                if commit_reg and path == "Copy" and n == 4:
                    bcw = [560_000 + (j % 7) * 500 for j in range(cb.PAIRS_PER_ROUND)]
                stot = [s + c + 100_000 for s, c in zip(se, scw)]
                btot = [b + c + 100_000 for b, c in zip(be, bcw)]
                if total_reg and path == "Copy" and n == 8:
                    btot = [int(v * 1.12) for v in stot]
                samples[(path, n, r, "seq")] = {
                    "encode_ns": se, "commit_wait_ns": scw, "total_ns": stot,
                    "gpu_ns": [100_000] * cb.PAIRS_PER_ROUND, "gpu_valid": [1] * cb.PAIRS_PER_ROUND,
                }
                samples[(path, n, r, "batch")] = {
                    "encode_ns": be, "commit_wait_ns": bcw, "total_ns": btot,
                    "gpu_ns": [95_000] * cb.PAIRS_PER_ROUND, "gpu_valid": [1] * cb.PAIRS_PER_ROUND,
                }
    return memory, samples


class TestVectors(unittest.TestCase):
    def test_python_oracle_precedence_and_hidden_duplicate(self):
        s4 = cv.make_slots(4)
        # Priority 8 > Priority 9: bad tw=0 beats foreign owner & bad alpha on layer 0
        k_p8 = cv.fmt_key(1, 4, 0, 0, 8, 0, s4, [cv.v_layer(99, 0, alpha=2, ori=8)])
        out = cv.parse_output(cv.py_eval_line(k_p8) + "\n", {k_p8})[k_p8]
        self.assertEqual(out[0], "19")  # Target
        self.assertEqual(out[4], "19")

        # Hidden duplicate rejected with 17 (Duplicate)
        k_dup = cv.fmt_key(1, 4, 0, 8, 8, 0, s4, [cv.h_layer(1, 0), cv.v_layer(1, 0)])
        out = cv.parse_output(cv.py_eval_line(k_dup) + "\n", {k_dup})[k_dup]
        self.assertEqual(out[0], "17")

        # S(vis), P(hid), S(vis) -> visible_count=2, pipeline_binds=1, encoded=2, cmd_acq=2
        k_elide = cv.fmt_key(1, 4, 0, 8, 8, 0, s4, [cv.v_layer(1, 0, alpha=0), cv.h_layer(1, 1, alpha=1), cv.v_layer(1, 2, alpha=0)])
        out = cv.parse_output(cv.py_eval_line(k_elide) + "\n", {k_elide})[k_elide]
        self.assertEqual(out[:7], ["0", "3", "2", "1", "0", "2", "2"])

        # All-hidden with enc_fail=4 (Encoding) -> Ok, 0 encoded, 0 binds, state unchanged
        k_hid = cv.fmt_key(1, 4, 0, 8, 8, 4, s4, [cv.h_layer(1, 0), cv.h_layer(1, 1)])
        out = cv.parse_output(cv.py_eval_line(k_hid) + "\n", {k_hid})[k_hid]
        self.assertEqual(out[:7], ["0", "2", "0", "0", "0", "0", "0"])

    def test_vector_parser_rejects_malformed(self):
        s4 = cv.make_slots(4)
        k = cv.fmt_key(1, 4, 0, 8, 8, 0, s4, [cv.v_layer(1, 0)])
        good = cv.py_eval_line(k) + "\n"
        with self.assertRaises(ValueError):
            cv.parse_output(good[:-1], {k})  # truncated newline
        with self.assertRaises(ValueError):
            cv.parse_output(good.replace("\t|\t0\t", "\t|\t00\t", 1), {k})  # noncanonical integer
        with self.assertRaises(ValueError):
            cv.parse_output(good + good, {k})  # duplicate key

        parsed = cv.parse_output(good, {k})
        tampered = {k: list(parsed[k])}
        tampered[k][3] = "9"
        with self.assertRaises(ValueError):
            cv.compare_outputs(parsed, tampered)


class TestTracesAndMutations(unittest.TestCase):
    def test_quint_output_auditor(self):
        ct.audit_quint_output("  ok batchHappyAndReverseRetireTest passed 1 test(s)\n  1 passing (25ms)\n",
                              "batchHappyAndReverseRetireTest")
        with self.assertRaises(ValueError):
            ct.audit_quint_output("  fail batchHappyAndReverseRetireTest\n  0 passing (25ms)\n",
                                  "batchHappyAndReverseRetireTest")
        ct.audit_quint_output("Checked invariants: safe\n[ok] No violation found (120ms at 833 traces/second).\n")
        with self.assertRaises(ValueError):
            ct.audit_quint_output("Checked invariants: safe\n[error] Violation found\n")

    def test_replay_auditor(self):
        ct.audit_replay_output(
            "Replayed 205 traces (pixel-buffer-batch) leaks=0 bad_frees=0\nCOVERAGE traces=205 steps=10083\n",
            205, 10083, "debug",
        )
        with self.assertRaises(ValueError):
            ct.audit_replay_output(
                "Replayed 205 traces (pixel-buffer-batch) leaks=1 bad_frees=0\nCOVERAGE traces=205 steps=10083\n",
                205, 10083, "debug",
            )
        with self.assertRaises(ValueError):
            ct.audit_replay_output(
                "Replayed 204 traces (pixel-buffer-batch) leaks=0 bad_frees=0\nCOVERAGE traces=204 steps=10083\n",
                205, 10083, "debug",
            )

    def test_mutation_verdict_rejects_survivor_and_wrong_diag(self):
        s4 = cv.make_slots(4)
        k = cv.fmt_key(1, 4, 0, 8, 8, 0, s4, [cv.h_layer(1, 0), cv.v_layer(1, 0)])
        good = cv.py_eval_line(k) + "\n"
        parsed = cv.parse_output(good, {k})
        # Survivor (identical output during failing phase) must raise!
        with self.assertRaises(ValueError):
            cm.verify_vector_mutation_verdict("batch-dup-hidden", "failing", good, parsed, "field=0 expected=17 actual=0")
        # Wrong diagnostic field must raise!
        wrong = good.replace("\t|\t17\t", "\t|\t4\t", 1)
        with self.assertRaises(ValueError):
            cm.verify_vector_mutation_verdict("batch-dup-hidden", "failing", wrong, parsed, "field=0 expected=17 actual=0")

        # GPU mutation survivor rejected
        spec = cm.GPU_MUTATIONS["batch-reverse-order"]
        pristine_out = (
            "DEVICE Apple M4\n"
            f"{cn.VALIDATION_LINE}\n"
            "READBACK overlap_order completed x=2 y=2 channel=2 actual=125\n"
        )
        cm.verify_gpu_mutation_verdict("batch-reverse-order", "pristine", 0, pristine_out, spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 0, pristine_out, spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 1, pristine_out, spec)

    def test_audit_control_mismatch(self):
        good = "\n".join([
            "trace.json step 6 action draw_batch kind STATE_MISMATCH",
            "  trace: source=trace.json state_index=6",
            '  action: Action{op = "draw_batch", cmd_slot = 0}',
            "  detail: implementation state differs from the model",
            "  field batch_binds: expected 9 actual 2",
            "  replay: trace.json",
        ]) + "\n"
        ct.audit_control_mismatch(good, 6, "draw_batch", ["field batch_binds: expected 9 actual 2"])
        with self.assertRaises(ValueError):
            ct.audit_control_mismatch(good, 7, "draw_batch", ["field batch_binds: expected 9 actual 2"])
        with self.assertRaises(ValueError):
            ct.audit_control_mismatch(good, 6, "draw_batch", ["field batch_binds: expected 8 actual 2"])
        with self.assertRaises(ValueError):
            ct.audit_control_mismatch("\n".join(good.splitlines()[:-1]), 6, "draw_batch", ["field batch_binds: expected 9 actual 2"])


class TestNativeAndManifest(unittest.TestCase):
    def test_consumer_verdict_and_region_manifest(self):
        good = ["DEVICE Apple M4", cn.VALIDATION_LINE]
        for c in cn.EXPECTED_CONSUMER_CASES:
            good.append(f"CASE {c} PASS size=[8, 8] layers=1 visible=1 encoders=1 binds=1 draws=1")
        good.append(f"BATCH_CONSUMER cases={len(cn.EXPECTED_CONSUMER_CASES)} draws=100 encoders=50 binds=60 leaks=0 bad_frees=0")
        text = "\n".join(good) + "\n"
        cn.consumer_verdict(text, "debug")

        # Missing validation fails
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace(cn.VALIDATION_LINE, "VALIDATION device_class=MTLDevice command_class=MTLCmd"), "debug")
        # Metal diagnostic fails
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "MTLDebugRenderCommandEncoder validation error\n", "debug")
        # Dropped case fails
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("CASE hetero_4 PASS", "CASE wrong_name PASS"), "debug")

    def test_manifest_validation_rejects_bad_evidence_and_duplicate_inode(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            # Non-empty / outside .raven rejected
            with self.assertRaises(ValueError):
                batch_check.validate_evidence(str(p))

            # Publish manifest requires unique nonempty regular files
            stages = {}
            for s in batch_check.STAGES:
                f = p / f"{s}.log"
                f.write_text(f"log for {s}\n")
                stages[s] = f"{s}.log"
            batch_check.publish_manifest(p, stages)
            data = json.loads((p / "manifest.json").read_text())
            self.assertTrue(data["complete"])
            self.assertEqual(data["failures"], [])
            self.assertEqual(data["skipped"], [])
            self.assertEqual(set(data["stages"].keys()), set(batch_check.STAGES))
            # Validate nested region manifest helper accepts valid manifest
            cn.validate_nested_region_manifest(p)

            # Empty stage log rejected
            (p / "lean.log").write_text("")
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            (p / "lean.log").write_text("ok\n")

            # Hardlinked duplicate inode rejected
            (p / "vectors.log").unlink()
            os.link(p / "lean.log", p / "vectors.log")
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            (p / "vectors.log").unlink()
            (p / "vectors.log").write_text("vectors ok\n")

            # publish_manifest rejects missing stage, absolute path, and symlink log
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, {k: v for k, v in stages.items() if k != "benchmark"})
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, {**stages, "benchmark": str(p / "benchmark.log")})
            (p / "benchmark.log").unlink()
            os.symlink(p / "lean.log", p / "benchmark.log")
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, stages)
            (p / "benchmark.log").unlink()
            (p / "benchmark.log").write_text("bench ok\n")

            # validate_nested_region_manifest rejects complete=false, failures, skipped, and symlink manifest
            for bad_patch in (
                {"complete": False},
                {"failures": ["benchmark"]},
                {"skipped": ["mutations"]},
            ):
                bad_manifest = dict(data, **bad_patch)
                (p / "manifest.json").write_text(json.dumps(bad_manifest))
                with self.assertRaises(ValueError):
                    cn.validate_nested_region_manifest(p)
            (p / "manifest.real.json").write_text(json.dumps(data))
            (p / "manifest.json").unlink()
            os.symlink(p / "manifest.real.json", p / "manifest.json")
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)


class TestBenchmarkVerdicts(unittest.TestCase):
    def test_adopt_clean_and_signed_memory_decrease(self):
        mem, samp = make_synthetic_benchmark(mem_round_growth=-2 * cb.MIB, mem_destroy_delta=-1 * cb.MIB)
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "ADOPT", rep)

    def test_inconclusive_on_high_iqr(self):
        mem, samp = make_synthetic_benchmark(noisy_n4=True)
        verdict, _ = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "INCONCLUSIVE")

    def test_inconclusive_on_high_tail_ratio(self):
        mem, samp = make_synthetic_benchmark(bad_tail_n4=True)
        verdict, _ = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "INCONCLUSIVE")

    def test_inconclusive_on_round_consistency(self):
        mem, samp = make_synthetic_benchmark(n2_bat_enc=30_000, bad_rounds_n2=True)
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "INCONCLUSIVE", rep)

    def test_regression_on_single_layer_encode(self):
        # N=1 seq=20_000 -> +5% is +1_000, floor is +2_000 -> +1_500 passes while +2_500 fails!
        mem_ok, samp_ok = make_synthetic_benchmark(n1_bat_enc=21_500)
        verdict_ok, rep_ok = cb.evaluate_adoption(mem_ok, samp_ok)
        self.assertEqual(verdict_ok, "ADOPT", rep_ok)

        mem, samp = make_synthetic_benchmark(n1_bat_enc=22_500)
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION", rep)
        self.assertTrue(any("N=1" in r for r in rep["regressions"]))

    def test_single_layer_encode_p95_floor_boundary(self):
        # N=1 seq_p95=20_400 -> 15% is 3_060 < 10_000 ns floor, so +9_000 ns passes while +11_000 ns fails.
        mem_ok, samp_ok = make_synthetic_benchmark()
        for r in range(cb.ROUNDS):
            samp_ok[("Direct", 1, r, "batch")]["encode_ns"][-5:] = [29_000] * 5
        verdict_ok, rep_ok = cb.evaluate_adoption(mem_ok, samp_ok)
        self.assertEqual(verdict_ok, "ADOPT", rep_ok)

        mem_bad, samp_bad = make_synthetic_benchmark()
        for r in range(cb.ROUNDS):
            samp_bad[("Direct", 1, r, "batch")]["encode_ns"][-5:] = [31_500] * 5
        verdict_bad, rep_bad = cb.evaluate_adoption(mem_bad, samp_bad)
        self.assertEqual(verdict_bad, "REGRESSION", rep_bad)
        self.assertTrue(any("Direct_1 encode_ns N=1 pooled p95" in x for x in rep_bad["regressions"]))
        self.assertTrue(any("Direct_1 encode_ns N=1 paired p95" in x for x in rep_bad["regressions"]))

    def test_regression_on_insufficient_multilayer_gain(self):
        # N=2 requires >= 5% (seq=38_000, bat=36_500 -> 3.9%); N=4 >= 15% (70_000 -> 61_000 -> 12.9%); N=8 >= 25% (130_000 -> 110_000 -> 15.4%)
        for kwargs, needle in (
            ({"n2_bat_enc": 36_500}, "Direct_2 encode_ns pooled improvement"),
            ({"n4_bat_enc": 61_000}, "Direct_4 encode_ns pooled improvement"),
            ({"n8_bat_enc": 110_000}, "Direct_8 encode_ns pooled improvement"),
        ):
            with self.subTest(kwargs=kwargs):
                mem, samp = make_synthetic_benchmark(**kwargs)
                verdict, rep = cb.evaluate_adoption(mem, samp)
                self.assertEqual(verdict, "REGRESSION", rep)
                self.assertTrue(any(needle in r for r in rep["regressions"]))

    def test_regression_on_commit_wait_or_total(self):
        mem, samp = make_synthetic_benchmark(commit_reg=True)
        verdict, _ = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION")

        mem2, samp2 = make_synthetic_benchmark(total_reg=True)
        verdict2, _ = cb.evaluate_adoption(mem2, samp2)
        self.assertEqual(verdict2, "REGRESSION")

    def test_regression_on_memory_growth(self):
        mem, samp = make_synthetic_benchmark(mem_round_growth=5 * cb.MIB)
        verdict, _ = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION")

        mem2, samp2 = make_synthetic_benchmark(mem_destroy_delta=9 * cb.MIB)
        verdict2, _ = cb.evaluate_adoption(mem2, samp2)
        self.assertEqual(verdict2, "REGRESSION")

    def test_per_frame_tail_cannot_be_replaced_by_round_statistics(self):
        # Same distribution in each arm, but spikes occur on different frames.
        # Per-round percentiles are identical while 10% of pairs regress.
        for metric in ("commit_wait_ns", "total_ns", "encode_ns"):
            for layers in (1, 2):
                with self.subTest(metric=metric, layers=layers):
                    mem, samp = make_synthetic_benchmark()
                    for r in range(cb.ROUNDS):
                        seq = samp[("Direct", layers, r, "seq")][metric]
                        bat = samp[("Direct", layers, r, "batch")][metric]
                        spike = 45_000 if metric == "encode_ns" else 900_000
                        seq[:6] = [spike] * 6
                        bat[-6:] = [spike] * 6
                    verdict, rep = cb.evaluate_adoption(mem, samp)
                    self.assertEqual(verdict, "REGRESSION")
                    self.assertTrue(any(metric in issue and "paired p95" in issue
                                        for issue in rep["regressions"]))

    def test_pooled_tail_failure_needs_no_majority_of_rounds(self):
        mem, samp = make_synthetic_benchmark()
        samp[("Copy", 2, 0, "batch")]["total_ns"][:25] = [1_000_000] * 25
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION")
        self.assertTrue(any("Copy_2 total_ns pooled p95" in issue for issue in rep["regressions"]))

    def test_noise_never_suppresses_tail_diagnostics(self):
        for metric in ("encode_ns", "commit_wait_ns", "total_ns"):
            for layers in (1, 4):
                for count, label in ((6, "p95/med"), (20, "IQR/med")):
                    with self.subTest(metric=metric, layers=layers, label=label):
                        mem, samp = make_synthetic_benchmark()
                        for r in range(cb.ROUNDS):
                            values = samp[("Copy", layers, r, "batch")][metric]
                            values[:count] = [4_000_000] * count
                        verdict, rep = cb.evaluate_adoption(mem, samp)
                        self.assertEqual(verdict, "INCONCLUSIVE")
                        self.assertTrue(any(metric in x and label in x for x in rep["noise_issues"]))
                        self.assertTrue(any(metric in x and "pooled p95" in x for x in rep["regressions"]))
                        self.assertTrue(any(metric in x and "paired p95" in x for x in rep["regressions"]))

        # Noise in the sequential control arm must also be flagged as INCONCLUSIVE on every interval.
        for metric in ("encode_ns", "commit_wait_ns", "total_ns"):
            for count, label in ((6, "p95/med"), (20, "IQR/med")):
                with self.subTest(arm="seq", metric=metric, label=label):
                    mem, samp = make_synthetic_benchmark()
                    for r in range(cb.ROUNDS):
                        samp[("Direct", 1, r, "seq")][metric][:count] = [4_000_000] * count
                    verdict, rep = cb.evaluate_adoption(mem, samp)
                    self.assertEqual(verdict, "INCONCLUSIVE")
                    self.assertTrue(any(f"Direct_1 {metric} {label}" in x for x in rep["noise_issues"]))

    def test_paired_median_regression_caught_even_when_pooled_median_passes(self):
        # Construct an exact distribution where pooled medians are equal (0.0% <= +5%)
        # while >50% of per-frame pairs regress by +7.0% (> +5%):
        #   seq: 20 at 400_000, 40 at 500_000 -> seq_med = 500_000
        #   bat: 20 at 435_000 (+35k), 15 at 535_000 (+35k), 25 at 500_000 (0) -> bat_med = 500_000
        #   paired deltas: 35 at +35_000, 25 at 0 -> paired_med = +35_000 (+7.0% > +5%).
        #   pooled p95: 500k -> 535k (+7% <= +15%); paired p95 = +35k (7% <= 15%).
        for metric in ("commit_wait_ns", "total_ns"):
            with self.subTest(metric=metric):
                mem, samp = make_synthetic_benchmark()
                seq_vals = [400_000] * 20 + [500_000] * 40
                bat_vals = [435_000] * 20 + [535_000] * 15 + [500_000] * 25
                for r in range(cb.ROUNDS):
                    samp[("Direct", 1, r, "seq")][metric] = list(seq_vals)
                    samp[("Direct", 1, r, "batch")][metric] = list(bat_vals)
                verdict, rep = cb.evaluate_adoption(mem, samp)
                self.assertEqual(verdict, "REGRESSION", rep)
                self.assertTrue(any(f"Direct_1 {metric} paired median regressed" in x for x in rep["regressions"]))
                self.assertFalse(any(f"Direct_1 {metric} pooled median regressed" in x for x in rep["regressions"]))

        # Also verify N=1 encode_ns paired-median-only regression when pooled median passes (0 ns <= +2_000 ns):
        #   seq: 20 at 15_000, 40 at 20_000 -> seq_med = 20_000
        #   bat: 20 at 17_500 (+2_500), 15 at 22_500 (+2_500), 25 at 20_000 (0) -> bat_med = 20_000
        #   paired_med = +2_500 > max(1_000, 2_000) = 2_000 while p95/med and IQR/med stay clean.
        mem_enc, samp_enc = make_synthetic_benchmark()
        seq_enc = [15_000] * 20 + [20_000] * 40
        bat_enc = [17_500] * 20 + [22_500] * 15 + [20_000] * 25
        for r in range(cb.ROUNDS):
            samp_enc[("Direct", 1, r, "seq")]["encode_ns"] = list(seq_enc)
            samp_enc[("Direct", 1, r, "batch")]["encode_ns"] = list(bat_enc)
        verdict_enc, rep_enc = cb.evaluate_adoption(mem_enc, samp_enc)
        self.assertEqual(verdict_enc, "REGRESSION", rep_enc)
        self.assertTrue(any("Direct_1 encode_ns N=1 paired median regressed" in x for x in rep_enc["regressions"]))
        self.assertFalse(any("Direct_1 encode_ns N=1 pooled median regressed" in x for x in rep_enc["regressions"]))

    def test_regression_on_paired_round_p95_tail(self):
        mem, samp = make_synthetic_benchmark()
        # Keep medians unchanged, inflate top 5 samples in every round for Direct_4 commit_wait_ns
        for r in range(cb.ROUNDS):
            bcw = samp[("Direct", 4, r, "batch")]["commit_wait_ns"]
            for j in range(55, 60):
                bcw[j] = 700_000  # > 1.15 * 503_000 while p95/med = 1.4 <= 3.0
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION", rep)
        self.assertTrue(any("p95 regressed" in r for r in rep["regressions"]))

    def test_hardware_parser_handles_spaced_device_name(self):
        hw = cb._parse_hardware(
            "BATCH_HARDWARE device=Apple M4 Pro unified=true os=Darwin arch=arm64 "
            "odin=dev-2026-12 os_version=macOS_15.0 sdk=SDK_15.0 flags=speed_counters_false "
            "validation=metal_validation_off counters=false pitch=5120 warmup=12 rounds=6 pairs_per_round=60"
        )
        self.assertEqual(hw["device"], "Apple M4 Pro")
        self.assertEqual(hw["pitch"], "5120")

    def test_regression_on_gpu_median_and_multilayer_encode_p95(self):
        # gpu_ns median > +5% with >= 300 valid samples triggers REGRESSION
        mem, samp = make_synthetic_benchmark()
        for r in range(cb.ROUNDS):
            samp[("Direct", 4, r, "batch")]["gpu_ns"] = [108_000] * cb.PAIRS_PER_ROUND
        verdict, rep = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION", rep)
        self.assertTrue(any("Direct_4 gpu_ns median regressed" in x for x in rep["regressions"]))

        # Multi-layer encode_ns pooled p95 uses the stricter 1.10x limit (even when median improves > 15%)
        mem2, samp2 = make_synthetic_benchmark()
        for r in range(cb.ROUNDS):
            # seq_p95 is 70_400 -> 1.10x is 77_440; bat_med stays 32_000 so p95/med = 79_000/32_000 = 2.47 <= 3.0
            samp2[("Direct", 4, r, "batch")]["encode_ns"][-5:] = [79_000] * 5
        verdict2, rep2 = cb.evaluate_adoption(mem2, samp2)
        self.assertEqual(verdict2, "REGRESSION", rep2)
        self.assertTrue(any("Direct_4 encode_ns pooled p95" in x for x in rep2["regressions"]))

    def test_parsers_reject_validation_leak_and_bad_accounting(self):
        with self.assertRaises(ValueError):
            cb.parse_speed_output("Finished 1 test. The test was successful\nMetal API Validation Enabled\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output("Finished 1 test. The test was successful\nVALIDATION device_class=MTLDevice command_class=MTLCmd\n")

        # Build a valid synthetic bench-counts transcript and verify exact delta/alloc/balance/parity gates.
        lines = [
            "Finished 1 test in 1.0s. The test was successful",
            cn.VALIDATION_LINE,
            "BATCH_HARDWARE device=Apple M4 unified=true os=Darwin arch=arm64 odin=dev-2026-12 "
            "os_version=macOS_26.5 sdk=SDK_26.5 flags=speed_counters_true validation=metal_validation_on "
            "counters=true pitch=5120 warmup=12 rounds=6 pairs_per_round=60",
        ]
        for path in cb.PATHS:
            for n in cb.LAYER_COUNTS:
                lines.append(f"BATCH_PARITY path={path} layers={n} bytes={1920 * 1080 * 4} mismatches=0")
                f = cb.PAIRS_PER_ROUND
                fn = f * n
                copies = fn if path == "Copy" else 0
                cbytes = copies * 1280 * 720 * 4
                for r in range(cb.ROUNDS):
                    lines.append(
                        f"BATCH_AUDIT path={path} layers={n} round={r} arm=seq frames={f} encoders={fn} "
                        f"pipeline_binds={fn} draw_requests={fn} draws={fn} commands={fn} submits_observed={fn} "
                        f"gpu_commits={f} upload_calls={copies} upload_bytes={cbytes} heap=0 temp=0 resizes=0"
                    )
                    lines.append(
                        f"BATCH_AUDIT path={path} layers={n} round={r} arm=batch frames={f} encoders={f} "
                        f"pipeline_binds={f} draw_requests={fn} draws={fn} commands={fn} submits_observed={fn} "
                        f"gpu_commits={f} upload_calls={copies} upload_bytes={cbytes} heap=0 temp=0 resizes=0"
                    )
                lines.append("ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0")
                lines.append(f"BATCH_BALANCE path={path} layers={n} balanced=true outstanding=0 bad_frees=0")
        good_counts = "\n".join(lines) + "\n"
        self.assertEqual(cb.parse_counts_output(good_counts)["device"], "Apple M4")
        for old, new in (
            ("path=Direct layers=2 round=0 arm=batch frames=60 encoders=60",
             "path=Direct layers=2 round=0 arm=batch frames=60 encoders=120"),
            ("path=Direct layers=2 round=0 arm=batch frames=60 encoders=60 pipeline_binds=60",
             "path=Direct layers=2 round=0 arm=batch frames=60 encoders=60 pipeline_binds=120"),
            ("path=Copy layers=2 round=0 arm=batch frames=60 encoders=60 pipeline_binds=60 draw_requests=120 draws=120",
             "path=Copy layers=2 round=0 arm=batch frames=60 encoders=60 pipeline_binds=60 draw_requests=120 draws=119"),
            ("upload_calls=120 upload_bytes=442368000 heap=0 temp=0 resizes=0",
             "upload_calls=121 upload_bytes=442368000 heap=0 temp=0 resizes=0"),
            ("upload_calls=120 upload_bytes=442368000 heap=0 temp=0 resizes=0",
             "upload_calls=120 upload_bytes=442368000 heap=1 temp=0 resizes=0"),
            ("ALLOC allocations=0 frees=0", "ALLOC allocations=1 frees=1"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true", "BATCH_BALANCE path=Copy layers=8 balanced=false"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=0",
             "BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=1 bad_frees=0"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=0",
             "BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=1"),
            ("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
             "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=1"),
            ("validation=metal_validation_on", "validation=metal_validation_off"),
        ):
            with self.subTest(bad=new):
                with self.assertRaises(ValueError):
                    cb.parse_counts_output(good_counts.replace(old, new, 1))
        # Spurious extra BATCH_AUDIT row must be rejected.
        extra_audit = (
            "BATCH_AUDIT path=Direct layers=1 round=6 arm=batch frames=60 encoders=60 pipeline_binds=60 "
            "draw_requests=60 draws=60 commands=60 submits_observed=60 gpu_commits=60 upload_calls=0 "
            "upload_bytes=0 heap=0 temp=0 resizes=0\n"
        )
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + extra_audit)

        # Verify parse_speed_output rejects invalid gpu_valid, negative gpu_ns, invalid memory flags, and non-positive timings,
        # while permitting gpu_valid=0 with gpu_ns=0.
        speed_lines = [
            "Finished 1 test in 1.0s. The test was successful",
            "BATCH_HARDWARE device=Apple M4 unified=true os=Darwin arch=arm64 odin=dev-2026-12 "
            "os_version=macOS_26.5 sdk=SDK_26.5 flags=speed_counters_false validation=metal_validation_off "
            "counters=false pitch=5120 warmup=12 rounds=6 pairs_per_round=60",
        ]
        ones = ",".join(["1"] * cb.PAIRS_PER_ROUND)
        zeros = ",".join(["0"] * cb.PAIRS_PER_ROUND)
        vals = ",".join(["1000"] * cb.PAIRS_PER_ROUND)
        for path in cb.PATHS:
            for n in cb.LAYER_COUNTS:
                speed_lines.append(f"BATCH_PARITY path={path} layers={n} bytes={1920 * 1080 * 4} mismatches=0")
                for stage in cb.MEMORY_STAGES:
                    speed_lines.append(
                        f"MEMORY path={path} layers={n} stage={stage} device_valid=true device_allocated=1000 "
                        "resident_valid=true resident=2000 resident_max_valid=true resident_max=3000"
                    )
                for r in range(cb.ROUNDS):
                    for arm in ("seq", "batch"):
                        speed_lines.append(
                            f"BATCH_SAMPLES path={path} layers={n} round={r} arm={arm} "
                            f"encode_ns={vals} commit_wait_ns={vals} total_ns={vals} gpu_ns={vals} gpu_valid={ones}"
                        )
        good_speed = "\n".join(speed_lines) + "\n"
        self.assertEqual(cb.parse_speed_output(good_speed)[0]["device"], "Apple M4")
        # gpu_valid=0 with gpu_ns=0 is permitted when Metal timestamps are unavailable on a frame.
        no_gpu_speed = good_speed.replace(f"gpu_ns={vals} gpu_valid={ones}", f"gpu_ns={zeros} gpu_valid={zeros}", 1)
        self.assertEqual(cb.parse_speed_output(no_gpu_speed)[0]["device"], "Apple M4")
        for bad_speed in (
            good_speed.replace(f"encode_ns={vals}", "encode_ns=0," + ",".join(["1000"] * 59), 1),
            good_speed.replace(f"gpu_valid={ones}", "gpu_valid=2," + ",".join(["1"] * 59), 1),
            good_speed.replace(f"gpu_ns={vals}", "gpu_ns=-1," + ",".join(["1000"] * 59), 1),
            good_speed.replace("device_valid=true", "device_valid=false", 1),
            good_speed.replace("resident_valid=true", "resident_valid=false", 1),
            good_speed.replace("resident_max_valid=true", "resident_max_valid=false", 1),
            good_speed.replace("validation=metal_validation_off", "validation=metal_validation_on", 1),
            good_speed + f"BATCH_SAMPLES path=Direct layers=1 round=6 arm=batch encode_ns={vals} commit_wait_ns={vals} total_ns={vals} gpu_ns={vals} gpu_valid={ones}\n",
            good_speed + "MEMORY path=Extra layers=1 stage=init device_valid=true device_allocated=1000 resident_valid=true resident=2000 resident_max_valid=true resident_max=3000\n",
        ):
            with self.assertRaises(ValueError):
                cb.parse_speed_output(bad_speed)

    def test_validate_evidence_rejects_relative_and_symlink_paths(self):
        with self.assertRaises(ValueError):
            batch_check.validate_evidence("")
        with self.assertRaises(ValueError):
            batch_check.validate_evidence(".raven/relative-dir")
        raven_dir = ct.ROOT / ".raven"
        raven_dir.mkdir(exist_ok=True)
        with self.assertRaises(ValueError):
            batch_check.validate_evidence(str(raven_dir.resolve()))
        with tempfile.TemporaryDirectory(dir=raven_dir, prefix="test-ev.") as real_d:
            real_p = Path(real_d)
            # Empty absolute directory under .raven passes
            self.assertEqual(batch_check.validate_evidence(str(real_p)), real_p.resolve())
            # Symlink under .raven rejected
            link_p = raven_dir / f"{real_p.name}.link"
            try:
                os.symlink(real_p, link_p)
                with self.assertRaises(ValueError):
                    batch_check.validate_evidence(str(link_p))
            finally:
                if link_p.is_symlink():
                    link_p.unlink()
            # Non-empty directory under .raven rejected
            (real_p / "stale.txt").write_text("x")
            with self.assertRaises(ValueError):
                batch_check.validate_evidence(str(real_p))

    def test_diagnose_pairing_anchor_unique_in_benchmark_source(self):
        src = (ct.ROOT / "pixel_buffer/benchmark_test.odin").read_text()
        patched = dp.control_source(src)
        self.assertNotEqual(patched, src)
        self.assertIn("ctx.regions, false, ctx.expected, false, probes)", patched)


if __name__ == "__main__":
    unittest.main()
