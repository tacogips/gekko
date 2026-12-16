"""Reject unrelated failures and survivors as evidence of GPU mutation detection."""
import unittest
from check_native import EXPECTED_CASES, CLASS, MUTATIONS, SUMMARY, native_verdict, verdict


class VerdictTest(unittest.TestCase):
    def test_full_native_rejects_extra_or_malformed_records(self):
        rows = [f"CASE {case} PASS path={path} size=[{size}] draws={draws}"
                for path in ("Direct", "Copy")
                for (case, size, draws), count in EXPECTED_CASES.items()
                for _ in range(count)]
        clean = "\n".join(["DEVICE Apple M4", CLASS, *rows, SUMMARY]) + "\n"
        native_verdict(clean, "debug")
        for text in (clean + "CASE unexpected garbage\n",
                     clean + "REGION cases=0 leaks=1\n",
                     clean + "DEVICE another\n",
                     clean + "DEVICE\n",
                     clean + "VALIDATION\n",
                     clean + "CASE\n",
                     clean + "REGION\n",
                     clean.replace(rows[0], "CASE malformed", 1),
                     clean.replace("size=[3, 1]", "size=garbage", 1),
                     clean.replace("size=[38, 26]", "size=[19, 13]", 1),
                     clean.replace("draws=3", "draws=2", 1),
                     clean + "VALIDATION device_class=Other command_class=Other\n",
                     clean + "VALIDATION malformed\n",
                     clean.replace(SUMMARY, ""),
                     clean + "Metal validation error\n"):
            with self.subTest(text=text[-100:]), self.assertRaises(ValueError):
                native_verdict(text, "debug")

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
                (1, mutant + "VALIDATION malformed\n", True),
                (1, mutant + "DEVICE\n", True),
                (1, mutant + "READBACK\n", True),
                (1, mutant + "CASE unexpected PASS\n", True),
                (1, mutant + "REGION cases=1\n", True),
                (1, mutant.replace("MISMATCH case=", "prefix MISMATCH case="), True),
                (1, mutant.replace("FAIL case=", "prefix FAIL case="), True),
                (1, mutant + "MISMATCH extra\n", True),
                (1, mutant + f"READBACK {case} completed path=Direct x=1 y=0 channel=2 actual={wrong}\n", True),
                (0, control + f"READBACK {case} completed path=Direct x=1 y=0 channel=2 actual={expected}\n", False),
                (0, control.replace("completed", "pending"), False),
                (0, control.replace("leaks=0", "leaks=1"), False),
                (0, control.replace("bad_frees=0", "bad_frees=1"), False),
                (0, control.replace("copy=0", "copy=1"), False),
                (0, control.replace(f"size={size}", "size=[99, 99]"), False),
                (0, control.replace("draws=2", "draws=1", 1), False),
                (0, control.replace("REGION cases=1 draws=2", "REGION cases=1 draws=1"), False),
                (0, control.replace("direct=2", "direct=1"), False),
                (0, control + "REGION cases=1 draws=2 direct=2 copy=0 leaks=0 bad_frees=0\n", False),
                (0, control + f"CASE {case} PASS path=Direct size={size} draws=2\n", False),
            ):
                with self.subTest(case=case, code=code, text=text), self.assertRaises(ValueError):
                    verdict(case, code, text, mutated)


if __name__ == "__main__":
    unittest.main()
