"""Reject unrelated failures and survivors as evidence of GPU mutation detection."""
import unittest
from check_native import CLASS, MUTATIONS, verdict


class VerdictTest(unittest.TestCase):
    def test_controls_and_mutants(self):
        for case, (_, _, _, expected, wrong) in MUTATIONS.items():
            size = "[3, 1]" if case == "mirror" else "[4, 2]"
            base = f"DEVICE Apple M4\n{CLASS}\nREADBACK {case} completed path=Direct x=0 y=0 channel=2 actual="
            control = (f"{base}{expected}\nCASE {case} PASS path=Direct size={size} draws=2\n"
                       "REGION cases=1 draws=2 direct=2 copy=0 leaks=0 bad_frees=0\n")
            mutant = (f"{base}{wrong}\nMISMATCH case={case} path=Direct size={size} x=0 y=0 channel=2 "
                      f"actual={wrong} expected={expected} tolerance=0 layers=[]\n"
                      f"FAIL case={case} path=Direct size={size} action=pixels status=nil counts={{}}\n")
            verdict(case, 0, control, False)
            verdict(case, 1, mutant, True)
            for code, text, mutated in (
                (0, control, True), (1, mutant, False), (1, control, False),
                (-9, mutant, True), (124, mutant, True), (1, "syntax error", True),
                (1, mutant.replace("channel=2", "channel=1"), True),
                (1, mutant.replace("action=pixels", "action=submit"), True),
                (1, mutant.replace("x=0", "x=1"), True),
                (1, mutant.replace(f"expected={expected}", "expected=0"), True),
                (1, mutant + "Metal validation error\n", True),
                (1, mutant.replace(CLASS, ""), True),
                (1, mutant + "MISMATCH extra\n", True),
                (0, control.replace("completed", "pending"), False),
            ):
                with self.subTest(case=case, code=code, text=text), self.assertRaises(ValueError):
                    verdict(case, code, text, mutated)


if __name__ == "__main__":
    unittest.main()
