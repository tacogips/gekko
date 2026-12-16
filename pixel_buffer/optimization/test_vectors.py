"""Negative unit tests for Lean axiom audit, vector parser, comparator, and Python oracle."""
from pathlib import Path
import sys
import unittest

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

from check_vectors import (
    LEAN_NS,
    THEOREMS,
    TWENTY_GIB,
    audit_lean_source_and_axioms,
    compare_outputs,
    parse_vector_output,
    plan_oracle,
)


class LeanAuditTest(unittest.TestCase):
    def _clean_fixtures(self):
        source = "\n".join(f"theorem {t} : True := trivial" for t in THEOREMS)
        raven = (
            "axiom audit ok: pixel_buffer/optimization/Staging.lean "
            "(1016 declarations, 660 theorems, only propext/Classical.choice/Quot.sound)\n"
        )
        axioms = "\n".join(
            f"'{LEAN_NS}.{t}' depends on axioms: [propext, Classical.choice, Quot.sound]"
            for t in THEOREMS
        )
        return source, raven, axioms

    def test_clean_audit_passes(self):
        s, r, a = self._clean_fixtures()
        audit_lean_source_and_axioms("/- zero sorry, admit, axiom, native_decide -/\n-- sorry\n" + s, r, a)

    def test_rejects_sorry_and_native_decide_and_extra_axioms(self):
        s, r, a = self._clean_fixtures()
        for bad_src in (s + "\nsorry", s + "\nadmit", s + "\naxiom bad : False", s + "\nnative_decide"):
            with self.assertRaises(ValueError):
                audit_lean_source_and_axioms(bad_src, r, a)
        with self.assertRaises(ValueError):
            audit_lean_source_and_axioms(s.replace("plan_linear_bounds", "other_thm"), r, a)
        with self.assertRaises(ValueError):
            audit_lean_source_and_axioms(s, "missing audit ok", a)
        with self.assertRaises(ValueError):
            audit_lean_source_and_axioms(s, r, a.replace("Quot.sound", "sorryAx"))
        with self.assertRaises(ValueError):
            audit_lean_source_and_axioms(s, r, a.replace("Quot.sound", "Lean.ofReduceBool"))
        with self.assertRaises(ValueError):
            audit_lean_source_and_axioms(s, r, a.splitlines()[0])


class VectorParserAndOracleTest(unittest.TestCase):
    def test_plan_oracle_exact_boundaries(self):
        self.assertEqual(plan_oracle([0, 1, 4, 1, 16, TWENTY_GIB, 0]), (0, 0, 0, 0, 0, 0, 0))
        self.assertEqual(plan_oracle([16385, 1, 65540, 1, 16, TWENTY_GIB, 0]), (0, 0, 0, 0, 0, 0, 0))
        self.assertEqual(plan_oracle([7, 5, 27, 1, 16, TWENTY_GIB, 0]), (0, 0, 0, 0, 0, 0, 0))
        self.assertEqual(plan_oracle([7, 5, 30, 1, 16, TWENTY_GIB, 0]), (0, 0, 0, 0, 0, 0, 0))
        # Padded linear: src_pitch==dst_pitch==32 > row 28 -> contiguous MUST be 0
        self.assertEqual(plan_oracle([7, 5, 32, 1, 16, TWENTY_GIB, 0]), (1, 7, 5, 28, 32, 160, 0))
        # Tight 1080p linear -> contiguous == 1
        self.assertEqual(plan_oracle([1920, 1080, 7680, 1, 16, TWENTY_GIB, 0]), (1, 1920, 1080, 7680, 7680, 8294400, 1))
        # Fallback to Tiled on non-unified, bad align, force_tiled, or maxBufferLen exceeded
        self.assertEqual(plan_oracle([7, 5, 32, 0, 16, TWENTY_GIB, 0]), (2, 7, 5, 28, 28, 140, 0))
        self.assertEqual(plan_oracle([7, 5, 32, 1, 12, TWENTY_GIB, 0]), (2, 7, 5, 28, 28, 140, 0))
        self.assertEqual(plan_oracle([7, 5, 32, 1, 16, 159, 0]), (2, 7, 5, 28, 28, 140, 0))
        self.assertEqual(plan_oracle([7, 5, 32, 1, 16, TWENTY_GIB, 1]), (2, 7, 5, 28, 28, 140, 0))

    def test_parse_and_compare_reject_malformed_and_diverging_rows(self):
        rows = [("P", [7, 5, 32, 1, 16, TWENTY_GIB, 0])]
        good = "P\t7\t5\t32\t1\t16\t21474836480\t0\t1\t7\t5\t28\t32\t160\t0\n"
        parsed = parse_vector_output(good, rows)
        compare_outputs(rows, parsed, parsed)

        for bad in (
            good.rstrip("\n"),                             # truncated LF
            good.replace("\t0\n", "\t00\n"),               # noncanonical leading zero
            good.replace("\t0\n", "\t-1\n"),               # negative
            good.replace("\t160\t0\n", "\t160\n"),         # wrong column width
            good.replace("P\t7\t", "P\t8\t"),              # mutated key column
            good + good,                                   # extra row
        ):
            with self.assertRaises(ValueError):
                parse_vector_output(bad, rows)

        mutated = parse_vector_output(good[:-2] + "1\n", rows)
        with self.assertRaises(ValueError) as ctx:
            compare_outputs(rows, parsed, mutated, "oracle", "mutant")
        self.assertIn("out_col=6: oracle=0 != mutant=1", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
