#!/usr/bin/env python3
"""The control verdicts accept the intended failure alone."""

import importlib.util
import shutil
import tempfile
import unittest
from pathlib import Path

import gate_verdicts as gv
import shared_build  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]


def compiler_command(argv):
    if Path(argv[0]).name == "raven" and argv[1:3] == ["builds", "odin"]:
        return ["odin", *argv[3:]]
    return argv


def driver(rel):
    """A check driver as a module, so that the tests run its parser and its own job graph."""
    spec = importlib.util.spec_from_file_location(rel.replace("/", "_")[:-3], ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


DIALOGS = driver("tests/dialogs/check.py")
SHEETS = driver("tests/file_sheet/check.py")

LEAN = """namespace N

theorem first (n : Nat) : n = n := by
  rfl

theorem target (n : Nat) : n + 0 = n := by
  simp

theorem later : True := trivial

end N
"""
PATH = ".raven/x/Contract.lean"


def diagnostic(path=PATH, line=6, message="error: unsolved goals"):
    return f"{path}:{line}:40: {message}\nn : Nat\n⊢ False\n"


class LeanControl(unittest.TestCase):
    def check(self, status, output):
        text = gv.mutate_conclusion(LEAN, "target", "n + 0 = n", "n + 0 = n + 1")
        gv.lean_rejection(status, output, PATH, text, "target")

    def test_intended_failure(self):
        self.check(1, diagnostic())

    def test_mutation_stays_inside_its_theorem(self):
        with self.assertRaises(gv.Reject):
            gv.mutate_conclusion(LEAN, "first", "n + 0 = n", "n + 0 = n + 1")
        with self.assertRaises(gv.Reject):
            gv.mutate_conclusion(LEAN, "absent", "n", "m")

    def test_faults(self):
        faults = [
            ("unrelated error saying decide", 1, "error: unknown module Nowhere, cannot decide\n"),
            ("wrong theorem", 1, diagnostic(line=3)),
            ("later theorem", 1, diagnostic(line=9)),
            ("another file", 1, diagnostic(path="tests/dialogs/Contract.lean")),
            ("another message", 1, diagnostic(message="error: unknown identifier 'x'")),
            ("a second error", 1, diagnostic() + diagnostic(line=3)),
            ("a second unlocated error", 1, diagnostic() + "error: audit failed\n"),
            ("signal", -9, diagnostic()),
            ("timeout exit", 124, diagnostic()),
            ("survivor", 0, ""),
            ("silent failure", 1, ""),
        ]
        for label, status, output in faults:
            with self.subTest(label), self.assertRaises(gv.Reject):
                self.check(status, output)


class VectorControl(unittest.TestCase):
    """Rows of the real widths, read by the strict parser of each driver."""
    # driver, trace, operation, result columns after the code, state columns, mutated decision
    SHAPES = (
        (DIALOGS, "nested_rejection", "admit", ["-1", "-1", "0"], "1 3 -1 0 1 0 1".split(), 4, 2),
        (SHEETS, "admission_order", "begin", ["0", "1"], "2 0 0 1 1 1 1 0 0 0 0 0 0 0 1 1 0 1 0 1 0 0".split(),
         5, 3),
    )

    def streams(self):
        for driver_module, trace, op, results, state, target, before in self.SHAPES:
            def row(step, code, args="1 1 1 0", extra=state[0], trace=trace, op=op, results=results, state=state):
                return f"V {trace} {step} {op} {args} | {code} {' '.join(results)} | {' '.join([extra, *state[1:]])}"
            lean = [row(target - 1, 0), row(target, before), row(target + 1, before)]

            def check(got, driver_module=driver_module, lean=lean, trace=trace, target=target, before=before):
                gv.mutant_vectors(got, lean, driver_module.parse_rows, trace, target, before, 0)
            yield driver_module, row, lean, check, target, before

    def refused(self, driver_module, check, faults):
        for label, got in faults:
            with self.subTest(driver=driver_module.__name__, fault=label), \
                    self.assertRaises((gv.Reject, driver_module.Gate)):
                check(got)

    def test_designated_difference(self):
        for driver_module, row, lean, check, target, before in self.streams():
            with self.subTest(driver=driver_module.__name__):
                check([lean[0], row(target, 0), row(target + 1, before - 1)])

    def test_faults(self):
        for driver_module, row, lean, check, target, before in self.streams():
            changed = row(target, 0)
            self.refused(driver_module, check, [
                ("empty", []),
                ("malformed", [lean[0], f"V nested {target}", lean[2]]),
                ("truncated", [lean[0], changed]),
                ("reordered", [changed, lean[0], lean[2]]),
                ("another operation", [lean[0], changed, row(target + 1, before, "0 0 0 0")]),
                ("earlier difference", [row(target - 1, 0, extra="7"), changed, lean[2]]),
                ("unchanged", list(lean)),
                ("later difference only", [*lean[:2], row(target + 1, 0)]),
                ("other column", [lean[0], row(target, before, extra="7"), lean[2]]),
                ("other result", [lean[0], row(target, before + 1), lean[2]]),
            ])

    def test_deletions_are_not_mutations(self):
        """A dropped field must not move a zero into the decision column."""
        for driver_module, row, lean, check, target, before in self.streams():
            old, new = (("| 2 -1 -1 0 |", "| 0 |") if driver_module is DIALOGS else ("| 3 0 1 |", "| 0 1 |"))
            self.assertEqual(lean[1].count(old), 1)
            mutant = [lean[0], row(target, 0), row(target + 1, before)]
            self.refused(driver_module, check, [
                ("shortened results", [lean[0], lean[1].replace(old, new), lean[2]]),
                ("designated row lacks a state field", [mutant[0], mutant[1].rsplit(" ", 1)[0], mutant[2]]),
                ("last row lacks a state field", [mutant[0], mutant[1], mutant[2].rsplit(" ", 1)[0]]),
            ])


class Replay(unittest.TestCase):
    STEPS = {"a dir/0.itf.json": 4, "a dir/1.itf.json": 2}

    def output(self, lines, traces=2, steps=6):
        return "".join(f"TRACE {p} steps={n}\n" for p, n in lines) + f"REPLAY traces={traces} steps={steps}\n"

    def test_complete(self):
        gv.replay_complete(self.output(self.STEPS.items()), self.STEPS)

    def test_faults(self):
        a, b = self.STEPS.items()
        faults = [
            ("one step per trace", self.output([(a[0], 1), (b[0], 1)], steps=2)),
            ("skipped middle operation", self.output([(a[0], 3), b], steps=5)),
            ("duplicate", self.output([a, b, b])),
            ("extra", self.output([a, b, ("c", 0)])),
            ("missing", self.output([a], steps=6)),
            ("offsetting miscounts", self.output([(a[0], 3), (b[0], 3)])),
            ("wrong total", self.output([a, b], steps=7)),
            ("no summary", f"TRACE {a[0]} steps=4\nTRACE {b[0]} steps=2\n"),
            ("negative surplus", self.output([a, b]) + f"TRACE {a[0]} steps=-1\n"),
            ("trailing text", self.output([a, b]) + "TRACE extra.itf.json steps=1 trailing\n"),
            ("negative summary", self.output([a, b]) + "REPLAY traces=0 steps=-1\n"),
            ("receipt without steps", self.output([a, b]) + "TRACE extra.itf.json\n"),
            ("indented receipt", self.output([a, b]) + " TRACE extra.itf.json steps=1\n"),
        ]
        for label, output in faults:
            with self.subTest(label), self.assertRaises(gv.Reject):
                gv.replay_complete(output, self.STEPS)


class CorruptReplay(unittest.TestCase):
    GOOD = ("  field adm: model 99, production 2\n/tmp/c.itf.json step 7 action take expected {}\n"
            "TRACE /tmp/c.itf.json steps=7\nFAILED trace /tmp/c.itf.json\n")

    def check(self, status, output):
        gv.corrupt_replay(status, output, "/tmp/c.itf.json", 7, "adm", 99, 2)

    def test_intended_failure(self):
        self.check(1, self.GOOD)

    def test_faults(self):
        faults = [
            ("signal", -9, self.GOOD),
            ("survivor", 0, self.GOOD),
            ("compiler error", 1, "Error: unrelated\n"),
            ("unreadable trace", 1, "/tmp/c.itf.json Not_Exist\n"),
            ("wrong row", 1, self.GOOD.replace("step 7", "step 6")),
            ("wrong field", 1, self.GOOD.replace("field adm", "field cmp")),
            ("second field", 1, "  field cmp: model 1, production 0\n" + self.GOOD),
            ("other original", 1, self.GOOD.replace("production 2", "production 3")),
        ]
        for label, status, output in faults:
            with self.subTest(label), self.assertRaises(gv.Reject):
                self.check(status, output)


class Publication(unittest.TestCase):
    ROOT = Path(__file__).resolve().parents[1]
    FRAME = (ROOT / "window" / "frame.odin").read_text()
    TESTS = (ROOT / "window" / "retained_independent_test.odin").read_text()

    def check(self, frame=FRAME, tests=TESTS):
        gv.publication_audit(frame, tests, gv.RETAINED_WORKERS)

    def test_checked_in_sources(self):
        self.check()

    def test_weakened_sources(self):
        increment = "intrinsics.atomic_add_explicit(&s.finished, 1, .Release)"
        load = "intrinsics.atomic_load_explicit(&s.finished, .Acquire)"
        faults = [
            ("relaxed release", {"frame": self.FRAME.replace(increment, increment.replace("Release", "Relaxed"))}),
            ("write after release", {"frame": self.FRAME.replace(increment, increment + "\n\ts.err_len = 0")}),
            ("relaxed snapshot", {"frame": self.FRAME.replace(load, load.replace("Acquire", "Relaxed"), 1)}),
            ("relaxed outstanding", {"frame": "Relaxed".join(self.FRAME.rsplit("Acquire", 1))}),
            ("no late write", {"tests": self.TESTS.replace("p.worker_late = 420", "")}),
            ("join first", {"tests": self.TESTS.replace("done := retirement_progress(rep.owner)\n\tfor",
                                                        "thread.join(th)\n\tdone := retirement_progress(rep.owner)\n\tfor")}),
            ("late worker not joined", {"tests": self.TESTS.replace(
                "\tthread.join(th)\n\tthread.destroy(th)\n\tp.main_synced = true", "\tp.main_synced = true")}),
            ("late worker not waited for", {"tests": self.TESTS.replace("if !ind_await_worker(", "if false && !(")}),
            ("late value unchecked", {"tests": self.TESTS.replace("p.late_seen_at_release, i64(430)", "p.releases, 1")}),
        ]
        for label, sources in faults:
            with self.subTest(label), self.assertRaises(gv.Reject):
                self.check(**sources)


class HooksAbsent(unittest.TestCase):
    CASCADE = "Error: Cannot determine type for implicit selector expression '.None'"
    # source, alias, hooks, optional cascade, the diagnostics the pinned compiler prints
    PACKAGES = (
        ("tests/dialogs/negative/main.odin", "dlg", ["test_arm"], [CASCADE],
         "/c/tests/dialogs/negative/main.odin(11:2) Error: 'test_arm' is not declared by 'dlg' \n"
         "\tdlg.test_arm(.None) \n"
         "/c/tests/dialogs/negative/main.odin(11:16) Error: Cannot determine type for implicit selector "
         "expression '.None' \n"),
        ("tests/file_sheet/negative/main.odin", "fs", ["test_install", "test_production"], [],
         "/c/tests/file_sheet/negative/main.odin(11:2) Error: 'test_install' is not declared by 'fs' \n"
         "\tfs.test_install(fs.test_production()) \n"
         "/c/tests/file_sheet/negative/main.odin(11:18) Error: 'test_production' is not declared by 'fs' \n"),
    )

    def test_intended_failure(self):
        for source, alias, names, cascade, good in self.PACKAGES:
            gv.hooks_absent(1, good, source, 11, alias, names, cascade)
        # the cascade of the dialogs fixture is allowed, not demanded
        source, alias, names, cascade, good = self.PACKAGES[0]
        gv.hooks_absent(1, good.splitlines(keepends=True)[0], source, 11, alias, names, cascade)

    def test_faults(self):
        for source, alias, names, cascade, good in self.PACKAGES:
            first = good.splitlines(keepends=True)[0]
            faults = [
                ("signal", -9, good),
                ("compiles", 0, ""),
                ("crash without diagnostic", 1, ""),
                ("unrelated syntax error", 1, "Error: unrelated syntax error\n"),
                ("other file", 1, good + "/c/dialogs/x.odin(3:1) Error: broken \n"),
                ("other line", 1, good.replace("(11:2)", "(9:2)")),
                ("missing hook", 1, good.replace(f"{names[-1]}' is", "test_other' is")),
                ("unrelated alias", 1, good.replace(f"by '{alias}'", "by 'unrelated'")),
                ("unrelated error at the line", 1, good + f"/c/{source}(11:2) Error: unrelated \n"),
                ("duplicate diagnostic", 1, good + first),
                ("unlocated error", 1, good + "Error: audit failed\n"),
                ("trailing text", 1, good.replace(f"by '{alias}'", f"by '{alias}' and more")),
            ]
            if cascade:
                faults.append(("cascade twice", 1, good + good.splitlines(keepends=True)[2]))
            else:
                faults.append(("another fixture's cascade", 1, good + f"/c/{source}(11:16) {self.CASCADE} \n"))
            for label, status, output in faults:
                with self.subTest(source=source, fault=label), self.assertRaises(gv.Reject):
                    gv.hooks_absent(status, output, source, 11, alias, names, cascade)


class Selection(unittest.TestCase):
    NAMES = ["a", "b"]

    def test_argv(self):
        self.assertEqual(gv.selection_argv("/x/bin", "pkg", self.NAMES), ["/x/bin", "-tests:pkg.a,pkg.b"])
        for label, names in (("empty", []), ("repeated", ["a", "a"]), ("blank", [""]), ("comma", ["a,b"]),
                             ("already qualified", ["pkg.a"])):
            with self.subTest(label), self.assertRaises(gv.Reject):
                gv.selection_argv("/x/bin", "pkg", names)

    def test_ran(self):
        gv.tests_ran("Finished 2 tests in 1ms. All tests were successful.\n", self.NAMES)
        for label, output in (
            ("missing name at exit 0", 'No test found for the name: "pkg.b"\nFinished 2 tests in 1ms.\n'),
            ("wrong count", "Finished 1 test in 1ms. The test was successful.\n"),
            ("extra tests", "Finished 3 tests in 1ms. All tests were successful.\n"),
            ("nothing ran", "No tests to run.\n"),
            ("two summaries", "Finished 2 tests in 1ms.\nFinished 2 tests in 1ms.\n"),
        ):
            with self.subTest(label), self.assertRaises(gv.Reject):
                gv.tests_ran(output, self.NAMES)


class SharedBuilds(unittest.TestCase):
    """The job graphs of the two drivers, run against an argv double that compiles nothing."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="gate-verdicts."))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.calls = []

    @staticmethod
    def output(argv, expect_fail):
        selected = [a for a in argv if a.startswith(("-tests:", "-define:ODIN_TEST_NAMES="))]
        names = selected[0].split("=" if "=" in selected[0] else ":", 1)[1].split(",") if selected else ["only"]
        if expect_fail:
            return "".join(f"{n}()\n" for n in (n.split(".")[-1] for n in names)) + "Finished 1 test in 1ms.\n"
        ok = "The test was successful." if len(names) == 1 else "All tests were successful."
        return f"Finished {len(names)} test{'' if len(names) == 1 else 's'} in 1ms. {ok}\n"

    def test_consumer_gaps_compiles_each_pristine_configuration_once(self):
        gaps = driver("tests/consumer_gaps/check.py")
        test = self

        class Double:
            evidence, coverage, lock = self.root, {}, None
            builds = shared_build.Builds()

            def run(self, name, argv, expect_fail=False, timeout=900):
                argv = compiler_command([str(a) for a in argv])
                test.calls.append((name, argv, expect_fail))
                if name == "control-runner-in-tests-mutant":
                    return gaps.DUPLICATE
                return test.output(argv, expect_fail)

        def small_copy(h, case):
            root = self.root / "mut" / case
            packages = [d.name for d in ROOT.iterdir()
                        if not d.name.startswith(".") and d.name not in (
                            "tests", "vendor", "bin", "_apalache-out", "__pycache__") and d.is_dir()]
            for rel in (*packages, "tests/image_codec", "tests/consumer_gaps/consumer", gaps.RUNNER):
                shutil.copytree(ROOT / rel, root / rel, dirs_exist_ok=True,
                                ignore=shutil.ignore_patterns("__pycache__", "lean-odin", "*.olean"))
            return root

        gaps.mutation_copy = small_copy
        h = Double()
        gaps.gate_tests(h)
        gaps.gate_controls(h)

        package = str(ROOT / "accessibility")
        clean = [argv for _, argv, _ in self.calls if argv[:1] == ["odin"] and package in argv]
        self.assertEqual(len(clean), len(gaps.MODES), clean)
        for argv in clean:
            self.assertEqual(argv[:2], ["odin", "build"])
            for flag in ("-build-mode:test", "-vet", gaps.INLINE, *gaps.MEMORY):
                self.assertIn(flag, argv)
        binaries = {a[len("-out:"):] for argv in clean for a in argv if a.startswith("-out:")}
        runs = [argv for _, argv, _ in self.calls if argv[0] in binaries]
        self.assertEqual(sorted(len(r[1].split(",")) for r in runs), sorted([4, 5] * len(gaps.MODES)))
        self.assertTrue(all(len(r) == 2 and r[1].startswith("-tests:accessibility.") for r in runs))

        names = [name for name, _, _ in self.calls]
        self.assertFalse([n for n in names if n.startswith("control-") and n.endswith("-baseline")
                          and any(k in n for k in ("flat-children", "late-parent", "blind-group", "identity"))])
        for case, selected in (("flat-children", "group_tree"), ("late-parent", "parent_validation"),
                               ("blind-group", "group_hit_and_press"), ("identity-unchecked", "press_decisions")):
            built = [(argv, fail) for n, argv, fail in self.calls if n == f"build-control-{case}-mutant"]
            ran = [(argv, fail) for n, argv, fail in self.calls if n == f"control-{case}-mutant"]
            self.assertEqual((len(built), len(ran)), (1, 1), case)
            self.assertEqual(built[0][0][:2], ["odin", "build"])
            self.assertFalse(built[0][1], "a mutant that does not build is no control")
            self.assertEqual(ran[0][0][1:], [f"-tests:accessibility.{selected}"])
            self.assertTrue(ran[0][1])
        self.assertEqual(len(h.coverage["controls"]), gaps.CONTROLS)

    def test_unattended_window_builds_then_selects_every_test(self):
        window = driver("tests/unattended_window/check.py")
        test = self

        class Double:
            bin = self.root
            builds = shared_build.Builds()

            def run(self, name, argv, **kwargs):
                argv = compiler_command([str(a) for a in argv])
                test.calls.append((name, argv, False))
                if argv[0] == "odin":
                    return "", ""
                return test.output([str(a) for a in argv], False), ""

        window.gate_unit(Double())
        self.assertEqual(len(self.calls), 2 * len(window.MODES))
        for (_, build, _), (_, run, _) in zip(self.calls[::2], self.calls[1::2]):
            self.assertEqual(build[:3], ["odin", "build", "window"])
            self.assertIn("-build-mode:test", build)
            self.assertFalse([a for a in build if "ODIN_TEST_NAMES" in a])
            self.assertEqual(len(run), 2, "a window binary is never run unfiltered")
            self.assertIn(f"-out:{run[0]}", build)
            self.assertEqual(run[1], "-tests:" + ",".join(f"window.{n}" for n in window.UNIT_TESTS))
        self.assertEqual(len(window.UNIT_TESTS), 27)
        self.assertEqual(len(set(window.UNIT_TESTS)), 27)
        self.assertIn("unattended_facts_created_truth_table", window.UNIT_TESTS)
        self.assertIn("unattended_model_matches_fake_session", window.UNIT_TESTS)
        self.assertIn("resident_quit_refused_completer_settles_once", window.UNIT_TESTS)


if __name__ == "__main__":
    unittest.main()
