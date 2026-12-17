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
        with self.assertRaises(ValueError):
            cv.parse_output(good, {k, k + "\t0"})  # missing key
        with self.assertRaises(ValueError):
            cv.parse_output(good, set())  # unknown key
        with self.assertRaises(ValueError):
            cv.parse_output(good[:-1] + "\t0\n", {k})  # wrong output width for req_count

        parsed = cv.parse_output(good, {k})
        tampered = {k: list(parsed[k])}
        tampered[k][3] = "9"
        with self.assertRaises(ValueError):
            cv.compare_outputs(parsed, tampered)
        # Field 0 mismatch must be reported ahead of column-width mismatch (mutation diagnostic contract).
        shorter = {k: ["17"] + list(parsed[k][1:55])}
        with self.assertRaises(ValueError) as ctx:
            cv.compare_outputs(parsed, shorter, "short-mutant")
        self.assertIn("field=0 expected=0 actual=17", str(ctx.exception))

    def test_lean_source_and_axiom_audit_negative_controls(self):
        real_lean = (ct.BATCH / "Batch.lean").read_text()
        cv.audit_lean_source(real_lean, "Batch.lean")
        for bad_src in (
            "theorem t : True := by sorry\n",
            "theorem t : True := by admit\n",
            "axiom bogus : False\n",
            "theorem t : true = true := by native_decide\n",
            "unsafe def bad : Nat := 0\n",
            "partial def loop : Nat := loop\n",
            "@[implemented_by foo] def bar : Nat := 0\n",
            "@[extern \"c_fn\"] opaque baz : Nat\n",
            "@[csimp] theorem fake : a = b := rfl\n",
            "set_option linter.unusedVariables false\n",
            "set_option  linter.unusedVariables false\n",
            "set_option warningAsError false\n",
        ):
            with self.subTest(bad_src=bad_src.strip()):
                with self.assertRaises(ValueError):
                    cv.audit_lean_source(bad_src, "Bad.lean")

        lines = []
        for idx, name in enumerate(cv.THEOREMS):
            full = f"Gekko.PixelBuffer.Batch.{name}"
            if idx == 0:
                lines.append(f"'{full}' does not depend on any axioms")
            elif idx == 1:
                lines.append(f"'{full}' depends on axioms: [propext,\n Classical.choice,\n Quot.sound]")
            else:
                lines.append(f"'{full}' depends on axioms: [propext, Quot.sound]")
        good_out = "\n".join(lines) + "\n"
        cv.audit_lean_axioms(good_out)
        with self.assertRaises(ValueError):
            cv.audit_lean_axioms("\n".join(lines[:-1]) + "\n")
        with self.assertRaises(ValueError):
            cv.audit_lean_axioms(good_out.replace("Quot.sound]", "sorryAx]", 1))
        with self.assertRaises(ValueError):
            cv.audit_lean_axioms(good_out.replace("Quot.sound]", "Lean.ofReduceBool]", 1))
        # Duplicate axiom report (e.g. one clean + one with sorryAx) must also fail closed.
        with self.assertRaises(ValueError):
            cv.audit_lean_axioms(good_out + f"'Gekko.PixelBuffer.Batch.{cv.THEOREMS[0]}' depends on axioms: [sorryAx]\n")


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
        # Unknown phase must fail closed.
        with self.assertRaises(ValueError):
            cm.verify_vector_mutation_verdict("batch-dup-hidden", "bogus", good, parsed, "field=0 expected=17 actual=0")
        # Survivor (identical output during failing phase) must raise!
        with self.assertRaises(ValueError):
            cm.verify_vector_mutation_verdict("batch-dup-hidden", "failing", good, parsed, "field=0 expected=17 actual=0")
        # Wrong diagnostic field must raise!
        wrong = good.replace("\t|\t17\t", "\t|\t4\t", 1)
        with self.assertRaises(ValueError):
            cm.verify_vector_mutation_verdict("batch-dup-hidden", "failing", wrong, parsed, "field=0 expected=17 actual=0")

        # GPU mutation survivor, wrong readback, missing/leaky pristine summary, and bind-only (mutant_readback=None) verdicts
        spec = cm.GPU_MUTATIONS["batch-reverse-order"]
        pristine_out = (
            "DEVICE Apple M4\n"
            f"{cn.VALIDATION_LINE}\n"
            "READBACK overlap_order completed x=2 y=2 channel=2 actual=125\n"
            "BATCH_CONSUMER cases=2 draws=12 encoders=8 binds=10 leaks=0 bad_frees=0\n"
        )
        cm.verify_gpu_mutation_verdict("batch-reverse-order", "pristine", 0, pristine_out, spec)
        cm.verify_gpu_mutation_verdict("batch-reverse-order", "restored", 0, pristine_out, spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "pristine", 0,
                                           pristine_out.replace("BATCH_CONSUMER cases=2 draws=12 encoders=8 binds=10 leaks=0 bad_frees=0\n", ""), spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "pristine", 0,
                                           pristine_out.replace("leaks=0", "leaks=1"), spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "restored", 0,
                                           pristine_out.replace("cases=2", "cases=0"), spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "pristine", 0,
                                           pristine_out + "1 allocation leaked\n", spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "restored", 0,
                                           pristine_out + "bad free detected\n", spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 0, pristine_out, spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 1, pristine_out, spec)
        wrong_rb = (
            "DEVICE Apple M4\n"
            f"{cn.VALIDATION_LINE}\n"
            "READBACK overlap_order completed x=2 y=2 channel=2 actual=125\n"
            f"{spec[6]}\n"
        )
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 1, wrong_rb, spec)
        good_fail = wrong_rb.replace("actual=125", "actual=220")
        cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 1, good_fail, spec)
        # Unknown phase or failing output that still emits pristine_marker must fail closed.
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "bogus", 1, good_fail, spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-reverse-order", "failing", 1, good_fail + f"{spec[4]}\n", spec)

        bind_spec = cm.GPU_MUTATIONS["batch-redundant-bind"]
        bind_ok = (
            "DEVICE Apple M4\n"
            f"{cn.VALIDATION_LINE}\n"
            f"{bind_spec[4]}\n"
            "BATCH_CONSUMER cases=5 draws=36 encoders=23 binds=27 leaks=0 bad_frees=0\n"
        )
        bind_fail = (
            "DEVICE Apple M4\n"
            f"{cn.VALIDATION_LINE}\n"
            f"{bind_spec[6]}\n"
        )
        cm.verify_gpu_mutation_verdict("batch-redundant-bind", "pristine", 0, bind_ok, bind_spec)
        cm.verify_gpu_mutation_verdict("batch-redundant-bind", "failing", 1, bind_fail, bind_spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-redundant-bind", "failing", 0, bind_ok, bind_spec)
        with self.assertRaises(ValueError):
            cm.verify_gpu_mutation_verdict("batch-redundant-bind", "failing", 1, bind_ok, bind_spec)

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

    def test_inspect_trace_rejects_malformed_and_illegal_traces(self):
        slot0 = {"ph": {"#bigint": "0"}, "gen": {"#bigint": "0"}, "path": {"#bigint": "0"}}
        reg0 = {"o": {"#bigint": "0"}, "g": {"#bigint": "0"}, "s": {"#bigint": "0"}}

        def make_state(op, legal=True, status="0"):
            return {
                "act": {"op": op, "reg": {"#bigint": "0"}, "cmd_slot": {"#bigint": "0"}, "layers": []},
                "legal": legal,
                "status": {"#bigint": status},
                "batch_encoded": {"#bigint": "0"},
                "batch_binds": {"#bigint": "0"},
                "disp": [{"#bigint": "0"}, {"#bigint": "0"}],
                "binding": [{"#bigint": "0"}] * 4,
                "regs": [dict(reg0) for _ in range(5)],
                "st": {"sl": [dict(slot0) for _ in range(4)]},
            }

        valid = {
            "#meta": {"status": "ok"},
            "states": [make_state("init"), make_state("open")],
        }
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "trace.itf.json"
            p.write_text(json.dumps(valid))
            counts = ct.Counter()
            ct.inspect_trace(p, 1, counts)
            self.assertEqual(counts["open/0"], 1)
            with self.assertRaises(ValueError):
                ct.inspect_trace(p, 0, ct.Counter())
            with self.assertRaises(ValueError):
                ct.inspect_trace(p, True, ct.Counter())

            bad_cases = [
                {**valid, "#meta": {"status": "violation"}},
                {**valid, "states": [make_state("init")]},
                {**valid, "states": [make_state("open"), make_state("open")]},
                {**valid, "states": [make_state("init", legal=False), make_state("open")]},
                {**valid, "states": [make_state("init"), make_state("open", legal=False)]},
                {**valid, "states": [make_state("init"), make_state("init")]},
            ]
            for idx, payload in enumerate(bad_cases):
                with self.subTest(bad_case=idx):
                    p.write_text(json.dumps(payload))
                    with self.assertRaises(ValueError):
                        ct.inspect_trace(p, 1, ct.Counter())

            # Reject duplicate JSON keys, invalid JSON constants (NaN), and malformed/noncanonical #bigint.
            valid_json = json.dumps(valid)
            bad_lz = {**valid, "states": [make_state("init"), {**make_state("open"), "status": {"#bigint": "01"}}]}
            bad_ex = {**valid, "states": [make_state("init"), {**make_state("open"), "status": {"#bigint": "0", "extra": "1"}}]}
            for label, raw_bad in (
                ("non_object_json", "[]"),
                ("missing_meta", json.dumps({"states": valid["states"]})),
                ("non_list_states", json.dumps({"#meta": {"status": "ok"}, "states": {}})),
                ("non_dict_init_state", json.dumps({"#meta": {"status": "ok"}, "states": [123, make_state("open")]})),
                ("non_dict_next_state", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), "bad"]})),
                ("non_string_op", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("open"), "act": {"op": 1}}]})),
                ("missing_status", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {k: v for k, v in make_state("open").items() if k != "status"}]})),
                ("malformed_disp", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("open"), "disp": "bad"}]})),
                ("wrong_disp_len", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("open"), "disp": [{"#bigint": "0"}]}]})),
                ("malformed_slots", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("open"), "st": {}}]})),
                ("wrong_slots_len", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("open"), "st": {"sl": [dict(slot0)] * 3}}]})),
                ("malformed_batch_layers", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("draw_batch"), "act": {"op": "draw_batch", "layers": "bad"}}]})),
                ("oob_cancel_reg", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("cancel"), "act": {"op": "cancel", "reg": {"#bigint": "99"}}}]})),
                ("oob_phase_cmd_slot", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("draw_batch", status="18"), "act": {"op": "draw_batch", "cmd_slot": {"#bigint": "5"}}}]})),
                ("malformed_acquire_slot", json.dumps({"#meta": {"status": "ok"}, "states": [make_state("init"), {**make_state("acquire"), "st": {"sl": ["bad"] * 4}}]})),
                ("duplicate_key", valid_json.replace('"#meta":', '"#meta": {"status": "ok"}, "#meta":', 1)),
                ("nan_constant", valid_json.replace('"ok"', 'NaN', 1)),
                ("leading_zero_bigint", json.dumps(bad_lz)),
                ("extra_bigint_key", json.dumps(bad_ex)),
            ):
                with self.subTest(raw_case=label):
                    p.write_text(raw_bad)
                    with self.assertRaises(ValueError):
                        ct.inspect_trace(p, 1, ct.Counter())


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
        # Dropped or payloadless case line fails
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("CASE hetero_4 PASS", "CASE wrong_name PASS"), "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(
                text.replace(
                    "CASE hetero_4 PASS size=[8, 8] layers=1 visible=1 encoders=1 binds=1 draws=1",
                    "CASE hetero_4 PASS ",
                    1,
                ),
                "debug",
            )
        # Missing/malformed DEVICE or duplicate VALIDATION fails
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("DEVICE Apple M4\n", "", 1), "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("DEVICE Apple M4\n", "DEVICE \n", 1), "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + f"{cn.VALIDATION_LINE}\n", "debug")
        # Leaks, bad frees, bare record tags, and MISMATCH lines fail
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("leaks=0", "leaks=1"), "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text.replace("bad_frees=0", "bad_frees=1"), "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "CASE\n", "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "BATCH_CONSUMER\n", "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "MISMATCH case=hetero_4 oracle=seq\n", "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "1 allocation leaked\n", "debug")
        with self.assertRaises(ValueError):
            cn.consumer_verdict(text + "bad free detected\n", "debug")

        # Production link probe verdict negative controls (normal and nocounters modes)
        good_probe = f"{batch_check.PROBE_VALIDATION_LINE}\nBATCH_PROBE ok=true max_layers=16 cache_made=1 pipeline_binds=0\n"
        good_probe_nc = f"{batch_check.PROBE_VALIDATION_LINE}\nBATCH_PROBE ok=true max_layers=16 cache_made=0 pipeline_binds=0\n"
        batch_check.probe_verdict(good_probe, nocounters=False)
        batch_check.probe_verdict(good_probe_nc, nocounters=True)
        for bad_probe, nc in (
            (good_probe.replace("MTLDebugDevice", "MTLDevice"), False),
            (good_probe + "VALIDATION\n", False),
            (good_probe + "MTLDebugRenderCommandEncoder validation error\n", False),
            (good_probe + "1 allocation leaked\n", False),
            (good_probe + "bad free detected\n", False),
            (good_probe.replace("ok=true", "ok=false"), False),
            (good_probe.replace("max_layers=16", "max_layers=8"), False),
            (good_probe.replace("cache_made=1", "cache_made=0"), False),
            (good_probe.replace("pipeline_binds=0", "pipeline_binds=1"), False),
            (good_probe + "BATCH_PROBE\n", False),
            (good_probe, True),
            (good_probe_nc.replace("pipeline_binds=0", "pipeline_binds=1"), True),
        ):
            with self.assertRaises(ValueError):
                batch_check.probe_verdict(bad_probe, nocounters=nc)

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

            # publish_manifest rejects missing stage, empty log, duplicate inode, absolute path, escaping relative path, and symlink log,
            # and succeeds when evidence is reached through a symlinked parent directory (e.g. macOS /var -> /private/var).
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, ["lean"])
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, {k: v for k, v in stages.items() if k != "benchmark"})
            (p / "benchmark.log").write_text("")
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, stages)
            (p / "benchmark.log").unlink()
            os.link(p / "lean.log", p / "benchmark.log")
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, stages)
            (p / "benchmark.log").unlink()
            (p / "benchmark.log").write_text("bench ok\n")
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, {**stages, "benchmark": str(p / "benchmark.log")})
            outside_pub = p.parent / f"{p.name}-pub-escape.log"
            outside_pub.write_text("outside\n")
            try:
                with self.assertRaises(ValueError):
                    batch_check.publish_manifest(p, {**stages, "benchmark": f"../{outside_pub.name}"})
            finally:
                if outside_pub.exists():
                    outside_pub.unlink()
            (p / "benchmark.log").unlink()
            os.symlink(p / "lean.log", p / "benchmark.log")
            with self.assertRaises(ValueError):
                batch_check.publish_manifest(p, stages)
            (p / "benchmark.log").unlink()
            (p / "benchmark.log").write_text("bench ok\n")
            alias_parent = p.parent / f"{p.name}-parent-alias"
            os.symlink(p, alias_parent)
            try:
                batch_check.publish_manifest(alias_parent, stages)
            finally:
                if alias_parent.is_symlink():
                    alias_parent.unlink()

            # validate_nested_region_manifest rejects complete=false, failures, skipped,
            # absolute/escaping stage paths, symlink stage logs, and symlink manifest.
            outside = p.parent / f"{p.name}-escape.log"
            outside.write_text("outside\n")
            try:
                for bad_patch in (
                    {"complete": False},
                    {"failures": ["benchmark"]},
                    {"skipped": ["mutations"]},
                    {"stages": {**stages, "benchmark": str(p / "benchmark.log")}},
                    {"stages": {**stages, "benchmark": f"../{outside.name}"}},
                ):
                    bad_manifest = dict(data, **bad_patch)
                    (p / "manifest.json").write_text(json.dumps(bad_manifest))
                    with self.assertRaises(ValueError):
                        cn.validate_nested_region_manifest(p)
            finally:
                if outside.exists():
                    outside.unlink()
            (p / "manifest.json").write_text("[]")
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            # Duplicate JSON keys and invalid JSON constants (NaN) in manifest.json must fail closed.
            raw_manifest = json.dumps(data)
            (p / "manifest.json").write_text(
                raw_manifest.replace('"complete": true', '"complete": false, "complete": true', 1)
            )
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            (p / "manifest.json").write_text(raw_manifest.replace('"failures": []', '"failures": [NaN]', 1))
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            (p / "manifest.json").write_text(raw_manifest)
            (p / "benchmark.log").unlink()
            os.symlink(p / "lean.log", p / "benchmark.log")
            with self.assertRaises(ValueError):
                cn.validate_nested_region_manifest(p)
            (p / "benchmark.log").unlink()
            (p / "benchmark.log").write_text("bench ok\n")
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
        self.assertTrue(rep["round_issues"])
        self.assertFalse(rep["regressions"])

        # Round inconsistency combined with an actual regression under stable noise must report REGRESSION.
        mem_reg, samp_reg = make_synthetic_benchmark(n2_bat_enc=36_500, bad_rounds_n2=True)
        verdict_reg, rep_reg = cb.evaluate_adoption(mem_reg, samp_reg)
        self.assertEqual(verdict_reg, "REGRESSION", rep_reg)
        self.assertTrue(rep_reg["round_issues"])
        self.assertTrue(rep_reg["regressions"])
        self.assertFalse(rep_reg["noise_issues"])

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
        # Exact upper boundaries (+4 MiB round growth, +8 MiB post-destroy delta) must still ADOPT,
        # while +1 byte over either boundary must report REGRESSION.
        mem_ok, samp_ok = make_synthetic_benchmark(mem_round_growth=4 * cb.MIB, mem_destroy_delta=8 * cb.MIB)
        verdict_ok, rep_ok = cb.evaluate_adoption(mem_ok, samp_ok)
        self.assertEqual(verdict_ok, "ADOPT", rep_ok)

        mem, samp = make_synthetic_benchmark(mem_round_growth=4 * cb.MIB + 1)
        verdict, _ = cb.evaluate_adoption(mem, samp)
        self.assertEqual(verdict, "REGRESSION")

        mem2, samp2 = make_synthetic_benchmark(mem_destroy_delta=8 * cb.MIB + 1)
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
                    st = rep["configs"][f"Direct_{layers}"][metric]
                    # Diagnostic reverse paired p95 matches forward on symmetric spikes and never excuses the failure.
                    self.assertGreater(st["rev_paired_p95"], 0)
                    if layers == 1 or metric == "commit_wait_ns":
                        self.assertAlmostEqual(st["rev_paired_p95"], st["paired_p95"], delta=1_000.0)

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

        # Also verify multi-layer N=4 encode_ns paired-median-only shortfall when pooled median passes (>= 15%):
        #   seq: 20 at 60_000, 40 at 70_000 -> seq_med = 70_000 (IQR/med = 0.143)
        #   bat: 20 at 54_000 (-6_000), 15 at 64_000 (-6_000), 25 at 58_000 (-12_000) -> bat_med = 58_000 (-17.1% >= 15%)
        #   paired deltas: 35 at -6_000, 25 at -12_000 -> paired_med = -6_000 (-8.6% < 15%!), 6/6 rounds improved, clean p95/IQR.
        mem_ml, samp_ml = make_synthetic_benchmark()
        seq_ml = [60_000] * 20 + [70_000] * 40
        bat_ml = [54_000] * 20 + [64_000] * 15 + [58_000] * 25
        for r in range(cb.ROUNDS):
            samp_ml[("Direct", 4, r, "seq")]["encode_ns"] = list(seq_ml)
            samp_ml[("Direct", 4, r, "batch")]["encode_ns"] = list(bat_ml)
        verdict_ml, rep_ml = cb.evaluate_adoption(mem_ml, samp_ml)
        self.assertEqual(verdict_ml, "REGRESSION", rep_ml)
        self.assertTrue(any("Direct_4 encode_ns paired improvement" in x for x in rep_ml["regressions"]))
        self.assertFalse(any("Direct_4 encode_ns pooled improvement" in x for x in rep_ml["regressions"]))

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
        hw_line = (
            "BATCH_HARDWARE device=Apple M4 Pro unified=true os=Darwin arch=arm64 "
            "odin=dev-2026-12 os_version=macOS_15.0 sdk=SDK_15.0 flags=speed_counters_false "
            "validation=metal_validation_off counters=false pitch=5120 warmup=12 rounds=6 pairs_per_round=60"
        )
        hw = cb._parse_hardware(hw_line)
        self.assertEqual(hw["device"], "Apple M4 Pro")
        self.assertEqual(hw["pitch"], "5120")
        # Unconfigured "unknown" hardware context fields must fail closed.
        for old, new in (
            ("device=Apple M4 Pro", "device=unknown"),
            ("os_version=macOS_15.0", "os_version=unknown"),
            ("sdk=SDK_15.0", "sdk=unknown"),
            ("flags=speed_counters_false", "flags=unknown"),
            ("validation=metal_validation_off", "validation=unknown"),
        ):
            with self.subTest(bad_hw=new):
                with self.assertRaises(ValueError):
                    cb._parse_hardware(hw_line.replace(old, new, 1))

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

        # Multi-layer encode_ns paired p95 enforces the stricter 0.10 * seq_p95 limit (between 10% and 15%)
        # even while pooled bat_p95 <= seq_p95 * 1.10.
        # Direct_4 seq_p95 = 70_400 -> 0.10 * seq_p95 = 7_040 ns (vs 0.15 = 10_560 ns).
        # Set 5 frames/round to bat = 79_000 vs seq = 70_000 -> paired delta = +9_000 (12.8% of seq_p95),
        # while setting 5 other seq frames to 75_000 -> seq_p95 = 75_000, 1.10 * seq_p95 = 82_500 >= bat_p95 = 79_000,
        # and 0.10 * seq_p95 = 7_500 < paired_p95 = 9_000 < 0.15 * seq_p95 = 11_250.
        mem3, samp3 = make_synthetic_benchmark()
        for r in range(cb.ROUNDS):
            samp3[("Direct", 4, r, "seq")]["encode_ns"][:5] = [75_000] * 5
            samp3[("Direct", 4, r, "batch")]["encode_ns"][-5:] = [79_000] * 5
        verdict3, rep3 = cb.evaluate_adoption(mem3, samp3)
        self.assertEqual(verdict3, "REGRESSION", rep3)
        self.assertTrue(any("Direct_4 encode_ns paired p95" in x for x in rep3["regressions"]))
        self.assertFalse(any("Direct_4 encode_ns pooled p95" in x for x in rep3["regressions"]))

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
            ("upload_calls=120 upload_bytes=442368000 heap=0 temp=0 resizes=0",
             "upload_calls=120 upload_bytes=442368000 heap=0 temp=1 resizes=0"),
            ("upload_calls=120 upload_bytes=442368000 heap=0 temp=0 resizes=0",
             "upload_calls=120 upload_bytes=442368000 heap=0 temp=0 resizes=1"),
            ("submits_observed=120 gpu_commits=60 upload_calls=120",
             "submits_observed=120 gpu_commits=61 upload_calls=120"),
            ("ALLOC allocations=0 frees=0", "ALLOC allocations=1 frees=1"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true", "BATCH_BALANCE path=Copy layers=8 balanced=false"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=0",
             "BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=1 bad_frees=0"),
            ("BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=0",
             "BATCH_BALANCE path=Copy layers=8 balanced=true outstanding=0 bad_frees=1"),
            ("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
             "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=1"),
            ("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
             "BATCH_PARITY path=Direct layers=1 bytes=100 mismatches=0"),
            ("validation=metal_validation_on", "validation=metal_validation_off"),
            ("flags=speed_counters_true", "flags=speed_counters_false"),
            ("counters=true", "counters=false"),
            ("pitch=5120", "pitch=5116"),
            ("pitch=5120", "pitch=5122"),
            ("warmup=12", "warmup=11"),
            ("rounds=6", "rounds=5"),
            ("pairs_per_round=60", "pairs_per_round=59"),
        ):
            with self.subTest(bad=new):
                with self.assertRaises(ValueError):
                    cb.parse_counts_output(good_counts.replace(old, new, 1))
        # Metal diagnostic, leaked/FAILED text, duplicate BATCH_HARDWARE, missing/duplicate rows must be rejected.
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + "VALIDATION\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + "MTLDebugRenderCommandEncoder validation error\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + "1 allocation leaked\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + lines[2] + "\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output(
                good_counts.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0\n", "", 1)
            )
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0\n")
        with self.assertRaises(ValueError):
            cb.parse_counts_output(
                good_counts.replace("ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0\n", "", 1)
            )
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts.replace(lines[4] + "\n", "", 1))
        extra_audit = (
            "BATCH_AUDIT path=Direct layers=1 round=6 arm=batch frames=60 encoders=60 pipeline_binds=60 "
            "draw_requests=60 draws=60 commands=60 submits_observed=60 gpu_commits=60 upload_calls=0 "
            "upload_bytes=0 heap=0 temp=0 resizes=0\n"
        )
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + extra_audit)
        dup_balance = "BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0 bad_frees=0\n"
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts.replace(dup_balance, "", 1))
        with self.assertRaises(ValueError):
            cb.parse_counts_output(good_counts + dup_balance)
        # Missing/extra/malformed kv keys and bare record tags on counts transcript rows must fail with ValueError.
        for bad_kv_counts in (
            good_counts.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
                                "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0 extra=1", 1),
            good_counts.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
                                "BATCH_PARITY path=Direct layers=1 bytes=8294400", 1),
            good_counts.replace("heap=0 temp=0 resizes=0", "heap=0 temp=0 resizes=0 extra=1", 1),
            good_counts.replace("BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0 bad_frees=0",
                                "BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0", 1),
            good_counts.replace("BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0 bad_frees=0",
                                "BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0 bad_frees=0 bogus", 1),
            good_counts + "BATCH_HARDWARE\n",
            good_counts + "BATCH_PARITY\n",
            good_counts + "BATCH_AUDIT\n",
            good_counts + "ALLOC\n",
            good_counts + "BATCH_BALANCE\n",
        ):
            with self.assertRaises(ValueError):
                cb.parse_counts_output(bad_kv_counts)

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
        tots = ",".join(["3000"] * cb.PAIRS_PER_ROUND)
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
                            f"encode_ns={vals} commit_wait_ns={vals} total_ns={tots} gpu_ns={vals} gpu_valid={ones}"
                        )
        good_speed = "\n".join(speed_lines) + "\n"
        self.assertEqual(cb.parse_speed_output(good_speed)[0]["device"], "Apple M4")
        # gpu_valid=0 with gpu_ns=0 is permitted when Metal timestamps are unavailable on a frame.
        no_gpu_speed = good_speed.replace(f"gpu_ns={vals} gpu_valid={ones}", f"gpu_ns={zeros} gpu_valid={zeros}", 1)
        self.assertEqual(cb.parse_speed_output(no_gpu_speed)[0]["device"], "Apple M4")
        for bad_speed in (
            good_speed.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
                               "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=1", 1),
            good_speed.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
                               "BATCH_PARITY path=Direct layers=1 bytes=100 mismatches=0", 1),
            good_speed.replace(f"encode_ns={vals}", "encode_ns=0," + ",".join(["1000"] * 59), 1),
            good_speed.replace(f"commit_wait_ns={vals}", "commit_wait_ns=0," + ",".join(["1000"] * 59), 1),
            good_speed.replace(f"total_ns={tots}", "total_ns=0," + ",".join(["3000"] * 59), 1),
            good_speed.replace(f"encode_ns={vals}", "encode_ns=" + ",".join(["1000"] * 59), 1),
            good_speed.replace(f"total_ns={tots}", "total_ns=1999," + ",".join(["3000"] * 59), 1),
            good_speed + speed_lines[1] + "\n",
            good_speed.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0\n", "", 1),
            good_speed.replace(
                "MEMORY path=Direct layers=1 stage=post_destroy device_valid=true device_allocated=1000 "
                "resident_valid=true resident=2000 resident_max_valid=true resident_max=3000\n",
                "", 1,
            ),
            good_speed.replace(
                f"BATCH_SAMPLES path=Direct layers=1 round=0 arm=batch encode_ns={vals} commit_wait_ns={vals} "
                f"total_ns={tots} gpu_ns={vals} gpu_valid={ones}\n",
                "", 1,
            ),
            good_speed.replace(f"gpu_valid={ones}", "gpu_valid=2," + ",".join(["1"] * 59), 1),
            good_speed.replace(f"gpu_valid={ones}", "gpu_valid=0," + ",".join(["1"] * 59), 1),
            good_speed.replace(f"gpu_ns={vals}", "gpu_ns=-1," + ",".join(["1000"] * 59), 1),
            good_speed.replace("device_valid=true", "device_valid=false", 1),
            good_speed.replace("device_allocated=1000", "device_allocated=-1", 1),
            good_speed.replace("resident_valid=true", "resident_valid=false", 1),
            good_speed.replace("resident_max_valid=true", "resident_max_valid=false", 1),
            good_speed.replace("resident=2000 resident_max_valid=true resident_max=3000",
                               "resident=2000 resident_max_valid=true resident_max=1999", 1),
            good_speed.replace("validation=metal_validation_off", "validation=metal_validation_on", 1),
            good_speed.replace("counters=false", "counters=true", 1),
            good_speed.replace("pitch=5120", "pitch=5116", 1),
            good_speed.replace("pitch=5120", "pitch=5122", 1),
            good_speed.replace("warmup=12", "warmup=11"),
            good_speed.replace("rounds=6", "rounds=5", 1),
            good_speed.replace("pairs_per_round=60", "pairs_per_round=59", 1),
            good_speed + "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0\n",
            good_speed + f"BATCH_SAMPLES path=Direct layers=1 round=0 arm=batch encode_ns={vals} commit_wait_ns={vals} total_ns={tots} gpu_ns={vals} gpu_valid={ones}\n",
            good_speed + f"{cn.VALIDATION_LINE}\n",
            good_speed + "VALIDATION\n",
            good_speed + "MTLDebugRenderCommandEncoder validation error\n",
            good_speed + "BATCH_AUDIT path=Direct layers=1 round=0 arm=batch frames=60 encoders=60 pipeline_binds=60 draw_requests=60 draws=60 commands=60 submits_observed=60 gpu_commits=60 upload_calls=0 upload_bytes=0 heap=0 temp=0 resizes=0\n",
            good_speed + "ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0\n",
            good_speed + "BATCH_BALANCE path=Direct layers=1 balanced=true outstanding=0 bad_frees=0\n",
            good_speed + f"BATCH_SAMPLES path=Direct layers=1 round=6 arm=batch encode_ns={vals} commit_wait_ns={vals} total_ns={tots} gpu_ns={vals} gpu_valid={ones}\n",
            good_speed + "MEMORY path=Extra layers=1 stage=init device_valid=true device_allocated=1000 resident_valid=true resident=2000 resident_max_valid=true resident_max=3000\n",
            good_speed + "MEMORY path=Direct layers=1 stage=round_6 device_valid=true device_allocated=1000 resident_valid=true resident=2000 resident_max_valid=true resident_max=3000\n",
            good_speed + "MEMORY path=Direct layers=1 stage=init device_valid=true device_allocated=1000 resident_valid=true resident=2000 resident_max_valid=true resident_max=3000\n",
            good_speed.replace("BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0",
                               "BATCH_PARITY path=Direct layers=1 bytes=8294400 mismatches=0 extra=1", 1),
            good_speed.replace("resident_max=3000", "resident_max=3000 extra=1", 1),
            good_speed.replace("resident_max=3000", "", 1),
            good_speed.replace(f"gpu_valid={ones}", f"gpu_valid={ones} extra=1", 1),
            good_speed.replace(f"gpu_valid={ones}", "", 1),
            good_speed.replace("stage=init", "stage=init stage=init", 1),
            good_speed.replace("stage=init", "stage=", 1),
            good_speed.replace("stage=init", "=init", 1),
            good_speed + "BATCH_HARDWARE\n",
            good_speed + "BATCH_PARITY\n",
            good_speed + "MEMORY\n",
            good_speed + "BATCH_SAMPLES\n",
        ):
            with self.assertRaises(ValueError):
                cb.parse_speed_output(bad_speed)

        with self.assertRaises(ValueError):
            cb.summarize_interval([[100, 200]], [[100]])
        with self.assertRaises(ValueError):
            cb.summarize_interval([[100, 200], [300]], [[100], [200, 300]])
        with self.assertRaises(ValueError):
            cb.summarize_interval([[0, 0]], [[100, 200]])
        with self.assertRaises(ValueError):
            cb.summarize_interval([[100, 200]], [[0, 0]])
        with self.assertRaises(ValueError):
            cb.evaluate_adoption([], {})
        with self.assertRaises(ValueError):
            cb.evaluate_adoption({}, [])
        mem_eval, samp_eval = make_synthetic_benchmark()
        samp_eval.pop(("Direct", 1, 0, "seq"))
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_eval, samp_eval)
        # Same cardinality (96) with a swapped bogus key must also fail closed with ValueError.
        mem_eval_swap, samp_eval_swap = make_synthetic_benchmark()
        samp_eval_swap[("Extra", 1, 0, "seq")] = samp_eval_swap.pop(("Direct", 1, 0, "seq"))
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_eval_swap, samp_eval_swap)
        mem_eval2, samp_eval2 = make_synthetic_benchmark()
        mem_eval2.pop(("Copy", 8))
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_eval2, samp_eval2)
        mem_eval3, samp_eval3 = make_synthetic_benchmark()
        mem_eval3[("Copy", 8)].pop("post_destroy")
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_eval3, samp_eval3)
        for bad_mem_patch in (
            {"resident": 2000, "resident_max": 3000},  # missing device_allocated
            {"device_allocated": -1, "resident": 2000, "resident_max": 3000},
            {"device_allocated": 1000, "resident": 2000, "resident_max": 1999},
        ):
            mem_bm, samp_bm = make_synthetic_benchmark()
            mem_bm[("Copy", 8)]["post_destroy"] = bad_mem_patch
            with self.assertRaises(ValueError):
                cb.evaluate_adoption(mem_bm, samp_bm)
        mem_mi, samp_mi = make_synthetic_benchmark()
        samp_mi[("Direct", 1, 0, "batch")].pop("encode_ns")
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_mi, samp_mi)
        for bad_enc in (
            [True] * cb.PAIRS_PER_ROUND,
            [0] + [20_000] * (cb.PAIRS_PER_ROUND - 1),
            ["20000"] * cb.PAIRS_PER_ROUND,
        ):
            mem_be, samp_be = make_synthetic_benchmark()
            samp_be[("Direct", 1, 0, "batch")]["encode_ns"] = bad_enc
            with self.assertRaises(ValueError):
                cb.evaluate_adoption(mem_be, samp_be)
        # Truncated round arrays (even when both seq and batch have the same shorter length) must fail closed.
        mem_tr, samp_tr = make_synthetic_benchmark()
        samp_tr[("Direct", 1, 0, "seq")]["encode_ns"] = [20_000] * (cb.PAIRS_PER_ROUND - 1)
        samp_tr[("Direct", 1, 0, "batch")]["encode_ns"] = [20_000] * (cb.PAIRS_PER_ROUND - 1)
        with self.assertRaises(ValueError):
            cb.evaluate_adoption(mem_tr, samp_tr)
        for bad_gpu in (
            ([100_000] * (cb.PAIRS_PER_ROUND - 1), [1] * cb.PAIRS_PER_ROUND),
            ([100_000] * (cb.PAIRS_PER_ROUND - 1), [1] * (cb.PAIRS_PER_ROUND - 1)),
            ([100_000] * cb.PAIRS_PER_ROUND, [2] + [1] * (cb.PAIRS_PER_ROUND - 1)),
            ([100_000] * cb.PAIRS_PER_ROUND, [0] + [1] * (cb.PAIRS_PER_ROUND - 1)),
            ([100_000] * cb.PAIRS_PER_ROUND, [True] + [1] * (cb.PAIRS_PER_ROUND - 1)),
            ([True] + [100_000] * (cb.PAIRS_PER_ROUND - 1), [1] * cb.PAIRS_PER_ROUND),
            (["100000"] * cb.PAIRS_PER_ROUND, [1] * cb.PAIRS_PER_ROUND),
        ):
            mem_g, samp_g = make_synthetic_benchmark()
            samp_g[("Direct", 1, 0, "batch")]["gpu_ns"] = bad_gpu[0]
            samp_g[("Direct", 1, 0, "batch")]["gpu_valid"] = bad_gpu[1]
            with self.assertRaises(ValueError):
                cb.evaluate_adoption(mem_g, samp_g)

        # validate_hardware_pair enforces flags on both speed/counts and exact 8-field hardware consistency.
        hw_sp = cb.parse_speed_output(good_speed)[0]
        hw_ct = cb.parse_counts_output(good_counts)
        cb.validate_hardware_pair(hw_sp, hw_ct)
        with self.assertRaises(ValueError):
            cb.validate_hardware_pair({**hw_sp, "flags": "seq_vs_seq_diagnostic"}, hw_ct)
        with self.assertRaises(ValueError):
            cb.validate_hardware_pair(hw_sp, {**hw_ct, "flags": "speed_counters_false"})
        for field in ("device", "unified", "os", "arch", "odin", "os_version", "sdk", "pitch"):
            with self.subTest(hw_field=field):
                with self.assertRaises(ValueError):
                    cb.validate_hardware_pair({**hw_sp, field: "mismatch"}, hw_ct)

        # diagnose_pairing.summarize accepts seq_vs_seq_diagnostic transcripts and rejects speed_counters_false.
        with self.assertRaises(ValueError):
            dp.summarize(good_speed)
        diag_speed = good_speed.replace("flags=speed_counters_false", "flags=seq_vs_seq_diagnostic", 1)
        diag_rep = dp.summarize(diag_speed)
        self.assertEqual(len(diag_rep["sequential_vs_sequential"]), 8)
        self.assertFalse(diag_rep["sequential_vs_sequential"]["Direct_1"]["commit_wait_ns"]["exceeds_15_percent"])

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

    def test_mutation_anchors_unique_in_production_sources(self):
        for name, (rel_file, anchor, _, _) in cm.VECTOR_MUTATIONS.items():
            text = (ct.ROOT / "pixel_buffer" / rel_file).read_text()
            self.assertEqual(text.count(anchor), 1, f"anchor for {name} in {rel_file}")
        rep_name, rep_file, rep_anchor, _ = cm.REPLAY_MUTATION
        self.assertEqual((ct.ROOT / "pixel_buffer" / rep_file).read_text().count(rep_anchor), 1,
                         f"anchor for {rep_name} in {rep_file}")
        for name, spec in cm.GPU_MUTATIONS.items():
            rel_file, anchor = spec[0], spec[1]
            text = (ct.ROOT / "pixel_buffer" / rel_file).read_text()
            self.assertEqual(text.count(anchor), 1, f"anchor for {name} in {rel_file}")


if __name__ == "__main__":
    unittest.main()
