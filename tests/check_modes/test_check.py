"""The helper's values, the shell form, and controls that the static check must reject.

Compiles nothing. Expected values come from the rule: unoptimized by default, both modes
with ODIN_CHECK_RELEASE=1, an error for anything else.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(Path(__file__).resolve().parent))
import check  # noqa: E402
import check_modes  # noqa: E402

HELPER = ROOT / "scripts/check_modes.py"
INVALID = ("0", "2", "true", "yes", " 1", "1 ")
# (command line arguments, default line, release line)
LINES = ((("modes",), "none", "none speed"),
         (("select", "debug", "speed"), "debug", "debug speed"),
         (("extra",), "", "speed"),
         (("binary",), "none", "speed"),
         (("describe",), "1 mode (none)", "2 modes (none, speed)"))
LOOP = 'modes=$(python3 -B "$HELPER" modes) || exit 2\nfor mode in $modes; do echo "ran $mode"; done\n'


def environment(value):
    env = {k: v for k, v in os.environ.items() if k != "ODIN_CHECK_RELEASE"}
    return env if value is None else {**env, "ODIN_CHECK_RELEASE": value}


def assert_table(helper):
    """The in-process values of the helper module in every setting."""
    for value, chosen, binary in ((None, ("none",), "none"), ("", ("none",), "none"),
                                  ("1", ("none", "speed"), "speed")):
        env = environment(value)
        assert helper.release(env) is (value == "1"), value
        assert helper.modes(env) == chosen, value
        assert helper.select("a", "b", env) == (("a", "b") if value == "1" else ("a",)), value
        assert helper.binary_mode(env) == binary, value
        assert helper.describe(env) == ("2 modes (none, speed)" if value == "1" else "1 mode (none)"), value
    for value in INVALID:
        for call in (helper.release, helper.modes, helper.binary_mode, helper.describe):
            try:
                call(environment(value))
            except ValueError:
                continue
            raise AssertionError(f"{value!r} was accepted")


class Helper(unittest.TestCase):
    def test_values(self):
        assert_table(check_modes)

    def test_command_line(self):
        def run(args, value):
            return subprocess.run([sys.executable, "-I", "-B", str(HELPER), *args], env=environment(value),
                                  capture_output=True, text=True)

        for args, default, release in LINES:
            for value, line in ((None, default), ("", default), ("1", release)):
                done = run(args, value)
                self.assertEqual((done.returncode, done.stdout), (0, line + "\n"), (args, value))
            for value in INVALID:
                done = run(args, value)
                self.assertEqual((done.returncode, done.stdout), (2, ""), (args, value))
                self.assertIn("ODIN_CHECK_RELEASE", done.stderr)
        for args in ((), ("nothing",), ("select", "a")):
            done = run(args, None)
            self.assertEqual((done.returncode, done.stdout), (2, ""), args)

    def test_control_settings(self):
        release, controls = check_modes.VARIABLE, check_modes.CONTROLS_VARIABLE
        values = (None, "", "1")
        for rel in values:
            for ctl in values:
                env = {name: value for name, value in ((release, rel), (controls, ctl)) if value is not None}
                expected = rel == "1" or ctl == "1"
                self.assertIs(check_modes.controls(env), expected, env)
                done = subprocess.run([sys.executable, "-I", "-B", HELPER, "controls"],
                                      env=env, capture_output=True, text=True, timeout=1800)
                self.assertEqual((done.returncode, done.stdout), (0, "1\n" if expected else "\n"))
        for var, other in ((release, controls), (controls, release)):
            for value in ("0", "yes", " 1"):
                env = {var: value, other: "1"}
                with self.assertRaisesRegex(ValueError, var):
                    check_modes.controls(env)
                done = subprocess.run([sys.executable, "-I", "-B", HELPER, "controls"],
                                      env=env, capture_output=True, text=True, timeout=1800)
                self.assertEqual((done.returncode, done.stdout), (2, ""))
                self.assertIn(var, done.stderr)

    def test_shell_loop(self):
        for value, status, out in ((None, 0, "ran none\n"), ("1", 0, "ran none\nran speed\n"), ("yes", 2, "")):
            done = subprocess.run(["sh", "-e", "-c", LOOP], env={**environment(value), "HELPER": str(HELPER)},
                                  capture_output=True, text=True)
            self.assertEqual((done.returncode, done.stdout), (status, out), value)

    def test_default_of_both_modes_is_rejected(self):
        """C6: a helper whose default returns both modes fails the table."""
        source = HELPER.read_text()
        needle = 'return (first, speed) if release(env) else (first,)'
        self.assertEqual(source.count(needle), 1)
        mutant = types.ModuleType("mutant")
        exec(compile(source.replace(needle, "release(env)\n    return (first, speed)"), "mutant", "exec"),
             mutant.__dict__)
        with self.assertRaises(AssertionError):
            assert_table(mutant)


class Controls(unittest.TestCase):
    """Each control edits one place in a passing copy and names the rule that must reject it."""

    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix="check-modes-")
        cls.addClassCleanup(temporary.cleanup)
        cls.tree = Path(temporary.name)
        for name in check.files(ROOT):
            if name == "mise.toml" or name.endswith((".py", ".sh")):
                (cls.tree / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / name, cls.tree / name)

        cls.sources = check.Sources(cls.tree)

    def test_unchanged_copy_passes(self):
        self.assertEqual(check.check(self.tree, self.sources)[0], [])

    def rejects(self, rule, name, old, new, after=""):
        """Replace the first `old` that follows `after` and require a failure of `rule`."""
        path = self.tree / name
        original = path.read_text()
        start = original.index(after)
        self.assertIn(old, original[start:], (name, old))
        path.write_text(original[:start] + original[start:].replace(old, new, 1))
        try:
            self.sources.refresh(name)
            failures, _ = check.check(self.tree, self.sources)
        finally:
            path.write_text(original)
            self.sources.refresh(name)
        self.assertTrue(any(f.startswith(rule + " ") for f in failures), (rule, failures))

    def test_c1_literal_mode(self):
        self.rejects("R1", "mise.toml", "-o:$mode", "-o:speed", '[tasks."test:shapes"]')

    def test_c2_literal_tuple(self):
        self.rejects("R6", "popup/check.py", "check_modes.modes()", '("none", "speed")')

    def test_c3_unchecked_assignment(self):
        self.rejects("R4", "mise.toml", " || exit 2", "", '[tasks."test:metal"]')

    def test_c4_check_uses_a_benchmark(self):
        self.rejects("R3", "mise.toml", '"build:raven"]', '"build:raven", "bench:composite"]',
                     '[tasks."verify:popup"]')

    def test_c5_release_task_without_variable(self):
        self.rejects("R9", "mise.toml", 'env = { ODIN_CHECK_RELEASE = "1", RAVEN_VERIFY_FRESH = "1" }\n',
                     'env = { RAVEN_VERIFY_FRESH = "1" }\n', '[tasks."test:release"]')

    def test_c6_one_more_literal_in_a_listed_file(self):
        self.rejects("R6", "layout/check.py", "def gate_bench(h):\n", 'def gate_bench(h):\n    extra = "-o:speed"\n')

    def test_c7_release_only_guard_removed(self):
        self.rejects("R11", "pixel_buffer/pass/check.py", "if not check_modes.release():", "if False:")

    def test_c8_optimized_shell_file(self):
        self.rejects("R7", "pixel_buffer/pass/benchmark/run.sh", '-o:"$mode"', "-o:speed")

    def test_second_reader_of_the_variable(self):
        self.rejects("R8", "popup/check.py", "import check_modes",
                     'import check_modes\nimport os\nos.environ.get("ODIN_CHECK_RELEASE")')

    def test_benchmark_loses_its_mode(self):
        self.rejects("R2", "mise.toml", "-o:speed", "-o:none", '[tasks."bench:interleave"]')

    def test_extra_with_no_unconditional_command(self):
        self.rejects("R5", "mise.toml", '[tasks."verify:check-modes"]',
                     '[tasks."verify:only-extra"]\nrun = "extra=$(python3 -B scripts/check_modes.py extra) || exit 2; '
                     'for mode in $extra; do odin test metal -o:$mode; done"\n\n[tasks."verify:check-modes"]')

    def test_each_test_command_needs_fatal_bad_memory(self):
        path = self.tree / "mise.toml"
        original = path.read_text()
        starts = [m.start() for m in re.finditer(re.escape(check.BAD_MEMORY), original)]
        self.assertGreaterEqual(len(starts), 19)  # nine repaired and ten that already had it
        for start in starts:
            data = check.tomllib.loads(original[:start] + original[start + len(check.BAD_MEMORY):])
            report = check.Report()
            for name, task in data["tasks"].items():
                check.bad_memory(report, name, check.run_lines(task))
            line = original.count("\n", 0, start) + 1
            self.assertTrue(any(f.startswith("R12 ") for f in report.failures), (line, report.failures))

    def test_another_reader_of_controls(self):
        self.rejects("R8", "popup/check.py", "import check_modes",
                     'import check_modes\nimport os\nos.environ.get("ODIN_CHECK_CONTROLS")')

    def test_controls_task_without_variable(self):
        self.rejects("R9", "mise.toml", 'env = { ODIN_CHECK_CONTROLS = "1" }', 'env = {}',
                     '[tasks."test:controls"]')

    def test_mutation_gate_missing(self):
        self.rejects("R13", "popup/check.py", "fault_controls.gate(", "call(")

    def test_repeated_proof(self):
        self.rejects("R14", "popup/check.py", "def gate_proof(h):",
                     'def gate_proof(h):\n    h.run("proof", ["bin/raven", "lean", "prove", "popup/Place.lean"])')

    def test_private_worker_count(self):
        self.rejects("R15", "popup/check.py", "import check_modes",
                     "import check_modes\nfrom concurrent.futures import ThreadPoolExecutor")

    def test_unexplained_wait_for(self):
        self.rejects("R16", "mise.toml", 'depends = ["build:raven", "test:text"]',
                     'depends = ["build:raven", "test:text"]\nwait_for = ["verify:atlas"]',
                     '[tasks."verify:window-text"]')

    def test_size_optimization_is_reserved_for_raven(self):
        self.rejects("R1", "mise.toml", "-o:none", "-o:size", '[tasks."test:shapes"]')
        self.rejects("R1", "mise.toml", "-o:size", "-o:none", '[tasks."build:raven"]')

    def test_suite_build_requires_raven(self):
        self.rejects("R17", "mise.toml", "bin/raven builds odin test ui", "odin test ui")
        self.rejects("R17", "mise.toml", 'depends = ["build:raven"]', 'depends = []', '[tasks."test:ui"]')

    def test_formal_uses_raven_job_selection(self):
        self.rejects("R18", "mise.toml", 'run = "bin/raven verify"', 'run = "bin/raven verify --jobs 2"',
                     '[tasks."verify:formal"]')

    def test_empty_scan(self):
        with tempfile.TemporaryDirectory() as temporary:
            (Path(temporary) / "mise.toml").write_text("[tasks.test]\n")
            failures, _ = check.check(Path(temporary))
        self.assertTrue(any(f.startswith("R10 ") for f in failures), failures)


if __name__ == "__main__":
    unittest.main()
