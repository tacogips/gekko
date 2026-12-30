"""Exercise anchor validation and the controls switch using small files."""

import contextlib
import io
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls

A = fault_controls.Anchor
ON = {check_modes.CONTROLS_VARIABLE: "1"}


class Anchors(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.root / "a").write_text("a b a\n")

    def test_counts_and_all_diagnostics(self):
        self.assertEqual(fault_controls.check_anchors([A("twice", "a", "a", 2)], self.root), 1)
        with self.assertRaises(fault_controls.AnchorError) as error:
            fault_controls.check_anchors([A("first", "a", "a"), A("second", "a", "c")], self.root)
        self.assertIn("first: a has the text 2 times, expected 1", str(error.exception))
        self.assertIn("second: a has the text 0 times, expected 1", str(error.exception))

    def test_invalid_anchors(self):
        for anchors in ([], [A("empty", "a", "")], [A("zero", "a", "a", 0)],
                        [A("missing", "missing", "a")], [A("outside", "../x", "a")]):
            with self.subTest(anchors=anchors), self.assertRaises(fault_controls.AnchorError):
                fault_controls.check_anchors(anchors, self.root)

    def test_gate_order(self):
        calls = []
        body = lambda: calls.append("body") or 7
        good = [A("once", "a", "b")]
        for env in ({}, ON):
            with self.assertRaises(ValueError):
                fault_controls.gate("fixture", 0, good, body, root=self.root, env=env)
            with self.assertRaises(fault_controls.AnchorError):
                fault_controls.gate("fixture", 1, [A("absent", "a", "x")], body, root=self.root, env=env)
            self.assertEqual(calls, [])
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertIsNone(fault_controls.gate("fixture", 1, good, body, root=self.root, env={}))
        self.assertIn("left out (1 source anchors checked)", output.getvalue())
        self.assertEqual(calls, [])
        self.assertEqual(fault_controls.gate("fixture", 1, good, body, root=self.root, env=ON), 7)
        self.assertEqual(calls, ["body"])

    def test_release_includes_controls(self):
        self.assertTrue(check_modes.controls({check_modes.VARIABLE: "1"}))


MUTATIONS = (
    (fault_controls, "count = check_anchors(anchors, root)",
     "if check_modes.controls(env):\n        body()\n    count = check_anchors(anchors, root)", "test_gate_order"),
    (fault_controls, "if found != anchor.count:", "if found < anchor.count:", "test_counts_and_all_diagnostics"),
    (check_modes, "return release(env) or asked", "return asked", "test_release_includes_controls"),
)


def reject_mutants():
    for original, old, new, test in MUTATIONS:
        path = Path(original.__file__)
        mutant = types.ModuleType(original.__name__)
        mutant.__file__ = str(path)
        exec(compile(path.read_text().replace(old, new, 1), str(path), "exec"), mutant.__dict__)
        with patch.dict(globals(), {original.__name__: mutant}):
            result = Anchors(test).run()
        if result.testsRun != 1 or len(result.failures) != 1 or result.errors:
            raise AssertionError(f"{test}: expected one assertion failure, got {result}")
        print(f"detected {test}", flush=True)


if __name__ == "__main__":
    result = unittest.TextTestRunner().run(unittest.defaultTestLoader.loadTestsFromTestCase(Anchors))
    if not result.wasSuccessful():
        sys.exit(1)
    fault_controls.gate("verify:check-modes", result.testsRun,
                        [A(test, Path(module.__file__).relative_to(ROOT), old)
                         for module, old, _, test in MUTATIONS], reject_mutants)
