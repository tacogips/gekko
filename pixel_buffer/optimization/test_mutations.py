"""Negative unit tests for all 6 mutation verdict auditors (rejecting wrong line/step/field/pixel)."""
from pathlib import Path
import io
import sys
import tempfile
import unittest
from unittest import mock

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

import check_mutations
from check_mutations import (
    audit_lean_mutant,
    audit_padded_stride_mutant,
    audit_replay_mutant,
    audit_stale_pixel_mutant,
    audit_teardown_leak_mutant,
    audit_vector_mutant,
    extract_theorem_span,
)


class MutationVerdictTest(unittest.TestCase):
    def test_lean_span_extraction_and_error_bounds(self):
        sample = "def a := 1\ntheorem plan_linear_bounds : True := by\n  trivial\n\ntheorem next_thm : True := trivial\n"
        span = extract_theorem_span(sample, "plan_linear_bounds")
        self.assertEqual(span, (2, 4))

        audit_lean_mutant("Staging.lean:3:4: error: omega failed", span)
        # Error outside theorem span must be rejected
        with self.assertRaises(ValueError):
            audit_lean_mutant("Staging.lean:1:4: error: syntax error", span)
        with self.assertRaises(ValueError):
            audit_lean_mutant("Staging.lean:5:4: error: other theorem", span)
        # Surviving mutant (no error) must be rejected
        with self.assertRaises(ValueError):
            audit_lean_mutant("axiom audit ok", span)

    def test_vector_mutant_auditor(self):
        audit_vector_mutant("row 1 (P key=[7, 5, 32, 1, 16, 21474836480, 0]) out_col=6: oracle=0 != mutant=1")
        for bad in (
            "",
            "row 0 (P key=[1920, 1080, 7680, 1, 16, 21474836480, 0]) out_col=6: oracle=1 != mutant=0",
            "row 1 (P key=[7, 5, 32, 1, 16, 21474836480, 0]) out_col=5: oracle=160 != mutant=140",
        ):
            with self.assertRaises(ValueError):
                audit_vector_mutant(bad)

    def test_replay_mutant_auditor(self):
        good = (
            "multi.itf.json step 3 action acquire kind STATE_MISMATCH\n"
            "  field prep.mode: expected Alloc_Empty actual Hit\n"
            "  field prep.index: expected 1 actual 0\n"
        )
        audit_replay_mutant(good)
        for bad in (
            good.replace("step 3", "step 2"),
            good.replace("action acquire", "action draw"),
            good.replace("STATE_MISMATCH", "DECODE"),
            good.replace("actual Hit", "actual Unavailable"),
            "Replayed 1 traces",
        ):
            with self.assertRaises(ValueError):
                audit_replay_mutant(bad)

    def test_native_mutant_auditors(self):
        val = "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer\n"

        stale_ok = (
            val
            + "MISMATCH case=reused_changed_pixels (0,0) got=[26,48,70,255] want=[49,89,129,255]\n"
            + "CASE reused_changed_pixels FAIL bad1=0 bad2=12288 alloc=1 reuse=1\n"
        )
        audit_stale_pixel_mutant(stale_ok)
        for bad in (
            stale_ok.replace("(0,0)", "(1,0)"),
            stale_ok.replace("got=[26,48,70,255]", "got=[0,0,0,255]"),
            stale_ok.replace("FAIL", "PASS"),
            stale_ok.replace("MTLDebugDevice", "AGXDevice"),
        ):
            with self.assertRaises(ValueError):
                audit_stale_pixel_mutant(bad)

        stride_ok = (
            val
            + "MISMATCH case=padded_exact_span_7x5 (0,1) got=[143,237,111,255] want=[106,224,20,255]\n"
            + "CASE padded_exact_span_7x5 FAIL size=7x5 pitch=32 bad=28\n"
        )
        audit_padded_stride_mutant(stride_ok)
        for bad in (
            stride_ok.replace("(0,1)", "(0,0)"),
            stride_ok.replace("padded_exact_span_7x5", "padded_exact_span_3x2"),
            stride_ok.replace("FAIL", "PASS"),
        ):
            with self.assertRaises(ValueError):
                audit_padded_stride_mutant(bad)

        leak_ok = (
            val
            + "CASE teardown_accounting FAIL destroy=Ok staging_alloc=3 staging_release=1 "
            + "staging_bytes=20480/8192 upload=6/6 input=7/7 cmd=4/4\n"
        )
        audit_teardown_leak_mutant(leak_ok)
        for bad in (
            leak_ok.replace("staging_release=1", "staging_release=3"),
            leak_ok.replace("FAIL", "PASS"),
            val + "CASE other FAIL\n",
        ):
            with self.assertRaises(ValueError):
                audit_teardown_leak_mutant(bad)

    def test_run_lean_mutation_uses_repo_root_and_audits_isolated_copy(self):
        calls = []

        def fake_run(log, argv, cwd=check_mutations.ROOT, expected=0, timeout=1800, env=None):
            calls.append((argv, cwd, expected, env))
            if argv[:2] == ["mise", "where"]:
                return "/fake/lean4\n"
            src = Path(argv[3])
            if expected == 1:
                return f"{src}:226:113: error: omega could not prove the goal\n"
            return f"axiom audit ok: {src} (1016 declarations, 660 theorems, only propext/Classical.choice/Quot.sound)\n"

        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            buf = io.StringIO()
            with mock.patch.object(check_mutations, "run", side_effect=fake_run):
                check_mutations._run_lean_mutation(work, buf)
            prove_calls = [c for c in calls if len(c[0]) >= 3 and c[0][1:3] == ["lean", "prove"]]
            self.assertEqual(len(prove_calls), 3)
            self.assertEqual([c[2] for c in prove_calls], [0, 1, 0])
            expected_src = work / "m1-lean-align" / "Staging.lean"
            for argv, cwd, _, env in prove_calls:
                self.assertEqual(cwd, check_mutations.ROOT)
                self.assertEqual(Path(argv[3]), expected_src)
                self.assertEqual(env, {"RAVEN_TOOL_LEAN": "/fake/lean4/bin/lean"})

        # Reject an axiom audit output naming the wrong file path.
        def wrong_file_run(log, argv, cwd=check_mutations.ROOT, expected=0, timeout=1800, env=None):
            if argv[:2] == ["mise", "where"]:
                return "/fake/lean4\n"
            return "axiom audit ok: pixel_buffer/optimization/Staging.lean (1016 declarations, 660 theorems)\n"

        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check_mutations, "run", side_effect=wrong_file_run):
                with self.assertRaises(ValueError):
                    check_mutations._run_lean_mutation(Path(tmp), io.StringIO())


if __name__ == "__main__":
    unittest.main()
