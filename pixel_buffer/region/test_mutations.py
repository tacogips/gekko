import unittest

from check_mutations import expect_effect


class EffectTest(unittest.TestCase):
    def test_reject_unrelated_mismatches(self):
        step = "submit.itf.json step 4 action draw kind STATE_MISMATCH\n"
        field = "  field fx.ca: expected 1 actual 0\n"
        effects = "  field tot.ca: expected 1 actual 0\n  field balanced: expected true actual false\n"
        expect_effect(step + field + effects, 1, 0)
        expect_effect(step + field.replace("expected 1 actual 0", "expected 0 actual 1"), 0, 1)
        for text in ("", step, field, step.replace("4", "3") + field,
                     step.replace("draw", "cancel") + field,
                     step.replace("STATE_MISMATCH", "DECODE") + field,
                     step + "  field status: expected 0 actual 1\n" + field,
                     step + field.replace("fx.ca", "tot.ca"),
                     step + field.replace("actual 0", "actual 1"),
                     step + field, step + field + effects + "  field extra: expected 0 actual 1\n"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                expect_effect(text, 1, 0)


if __name__ == "__main__":
    unittest.main()
