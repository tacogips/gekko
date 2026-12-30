"""Direct output, discovery, and compatibility with the native replay entry points."""
import ast
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import raven_output as output

TIMEOUT = 1800
ROOT = output.ROOT
EVIDENCE = Path(os.environ["GEKKO_RAVEN_OUTPUT_TEST"])
REPLAY_CASES = ("dialogs", "file_sheet", "unattended_window")
PARSERS = ("atlas/check.py", "layout/check.py", "quad_store/check.py", "surface/check.py",
           "projected/controls.py", "window/backdrop/controls.py")
LEGACY_DIRECTORY = ".raven"
LEGACY_REFERENCE = re.compile(re.escape(LEGACY_DIRECTORY) + r"(?!\w)")
RETIRED_HELPER = re.compile(r"\b(?:build_paths\.py|run_dir\.py|audit_axioms\.py)\b")
ALLOWED_LEGACY_LINES = {
    ".agents/odin-safety/check.py": 1,  # Directory exclusion.
    ".agents/skills/odin-package-design/scripts/deps.py": 1,  # Submodule section name.
    "atlas/check.py": 1,  # Closure exclusion.
    "gputest/check.py": 1,  # Staging exclusion.
    "layout/check.py": 1,  # Closure exclusion.
    "mise.toml": 1,  # Description of the migration command.
    "pasteboard/check.py": 1,  # Closure exclusion.
    "pixel_buffer/check.py": 1,  # Staging exclusion.
    "pixel_buffer/optimization/test_check.py": 2,  # Old alias inputs.
    "pixel_buffer/pass/test_check.py": 5,  # Old alias inputs and sibling-path controls.
    "pixel_buffer/region/test_check.py": 1,  # Old alias input.
    "quad_store/check.py": 1,  # Closure exclusion.
    "scene_paint/check.py": 1,  # Closure exclusion.
    "scripts/raven_workflow.py": 1,  # Snapshot exclusion.
    "scripts/test_gate_verdicts.py": 1,  # Diagnostic fixture path.
    "status_item/check.py": 1,  # Closure exclusion.
    "surface/check.py": 1,  # Closure exclusion.
    "tests/build_once/test_build_once.py": 1,  # Asserts no output link is created.
    "tests/check_modes/check.py": 1,  # Source inventory exclusion.
    "tests/consumer_gaps/check.py": 1,  # Staging exclusion.
    "tests/gekko_ax/check.py": 1,  # Staging exclusion.
    "tests/geometry_startup/check.py": 2,  # Inventory and staging exclusions.
    "tests/raven_output/test_output.py": 1,  # Legacy alias fixtures and absence checks.
    "tests/resident_window/check.py": 2,  # Closure and staging exclusions.
    "tests/rest_gekko/check.py": 1,  # Staging exclusion.
    "window/backdrop/controls.py": 1,  # Staging exclusion.
}


def command(argv, *, cwd=ROOT, expected=0, env=None):
    result = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=TIMEOUT)
    if result.returncode != expected:
        raise AssertionError(f"{argv}: exit {result.returncode}\n{result.stdout}\n{result.stderr}")
    return result.stdout


def files():
    return command(["git", "ls-files", "-co", "--exclude-standard", "-z"]).strip("\0").split("\0")


def references(pattern, path, source):
    return [(path, number) for number, line in enumerate(source.splitlines(), 1) if pattern.search(line)]


def tracked_paths(clone, glob):
    listed = command(["git", "ls-files", "-z", "--", glob, ":!vendor"], cwd=clone)
    return set(listed.strip("\0").split("\0")) if listed else set()


def listed_paths(inventory, kind):
    return set(re.findall(rf"^{kind}\s+(.*?)(?: \(.*\))?$", inventory, re.M))


def output_mutant(before, after):
    source_file = ROOT / "scripts/raven_output.py"
    source = source_file.read_text()
    if source.count(before) != 1:
        raise AssertionError(f"mutation anchor changed: {before}")
    mutant = EVIDENCE / f"output-mutant-{len(list(EVIDENCE.glob('output-mutant-*')))}.py"
    mutant.write_text(source.replace(before, after))
    namespace = {"__file__": str(source_file)}
    exec(compile(mutant.read_text(), str(mutant), "exec"), namespace)
    return namespace


class Output(unittest.TestCase):
    def test_clone_bootstrap_and_discovery(self):
        clone = EVIDENCE / "clean clone"
        command(["git", "clone", "--shared", "--", str(ROOT), str(clone)])
        command(["git", "clone", "--shared", "--", str(ROOT / "vendor/raven"), str(clone / "vendor/raven")])
        changed = command(["git", "diff", "--name-only", "-z", "HEAD"]).strip("\0").split("\0")
        changed += command(["git", "ls-files", "-o", "--exclude-standard", "-z"]).strip("\0").split("\0")
        for name in changed:
            source = ROOT / name
            if name and source.is_file():
                destination = clone / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
        env = dict(os.environ, MISE_TRUSTED_CONFIG_PATHS=str(clone), RAVEN_OUTPUT_DIR=str(EVIDENCE))
        status = ["git", "status", "--porcelain"]
        before = command(status, cwd=clone)
        command(["mise", "run", "build:raven"], cwd=clone, env=env)
        selected = Path(command([clone / "bin/raven", "home", "--create"], cwd=clone, env=env).strip())
        self.assertTrue(selected.is_absolute() and selected.is_dir())
        self.assertNotEqual(selected, EVIDENCE)
        for name in (LEGACY_DIRECTORY, "_apalache-out"):
            self.assertFalse(os.path.lexists(clone / name))
        inventory = command([clone / "bin/raven", "verify", "--list"], cwd=clone, env=env)
        (EVIDENCE / "verify-list.log").write_text(inventory)
        self.assertEqual(command(status, cwd=clone), before)
        self.assertNotRegex(inventory, r"(?m)^unresolved\s")
        self.assertEqual(listed_paths(inventory, "model"), tracked_paths(clone, "*.qnt"))
        lean = tracked_paths(clone, "*.lean")
        declaration = re.compile(r"^\s*(?:(?:private|protected)\s+)?(?:theorem|lemma)\s+", re.M)
        proofs = {name for name in lean if declaration.search((clone / name).read_text())}
        self.assertEqual(listed_paths(inventory, "proof"), proofs)
        self.assertEqual(listed_paths(inventory, "definitions"), lean - proofs)
        config = clone / "raven.json"
        data = json.loads(config.read_text())
        del data["replays"]["ime/multiline_replay"]
        config.write_text(json.dumps(data))
        mutant = command([clone / "bin/raven", "verify", "--list"], cwd=clone, env=env, expected=1)
        self.assertRegex(mutant, r"(?m)^unresolved\s+ime/multiline_replay")

    def test_legacy_path_scan(self):
        legacy = []
        retired = []
        for name in files():
            path = ROOT / name
            if name.startswith("vendor/"):
                continue
            if path.suffix in (".py", ".sh", ".toml") and path.is_file():
                source = path.read_text()
                legacy.extend(references(LEGACY_REFERENCE, name, source))
                retired.extend(references(RETIRED_HELPER, name, source))
        self.assertEqual(retired, [])
        counts = Counter(name for name, _ in legacy)
        mismatches = [(name, line) for name, line in legacy if counts[name] != ALLOWED_LEGACY_LINES.get(name)]
        self.assertEqual(dict(counts), ALLOWED_LEGACY_LINES, f"References in files with unexpected counts: {mismatches}")

        for index, expression in enumerate((
            f'Path("{LEGACY_DIRECTORY}/x")',
            f'Path("{LEGACY_DIRECTORY}")',
            f'REPO / "{LEGACY_DIRECTORY}" / x',
            f'f"{{root}}/{LEGACY_DIRECTORY}/x"',
        )):
            with self.subTest(expression=expression):
                mutant = EVIDENCE / f"legacy-mutant-{index}.py"
                mutant.write_text(f"# Private mutation fixture\n{expression}\n")
                self.assertEqual(references(LEGACY_REFERENCE, mutant.name, mutant.read_text()),
                                 [(mutant.name, 2)])

    def test_consumer_environment_cannot_select_home(self):
        consumer = EVIDENCE / "consumer project"
        consumer.mkdir()
        foreign = consumer / LEGACY_DIRECTORY
        foreign.mkdir()
        marker = foreign / "keep"
        marker.write_text("consumer")
        env = dict(os.environ, RAVEN_OUTPUT_DIR=str(foreign), RAVEN_RUN_DIR=str(foreign))
        obtained = command([sys.executable, "-B", ROOT / "scripts/raven_output.py"], cwd=consumer, env=env)
        self.assertEqual(Path(obtained.strip()), output.home())
        self.assertNotEqual(Path(obtained.strip()), foreign)
        mutant = output_mutant("    return _home(ROOT)", '    return Path(os.environ["RAVEN_OUTPUT_DIR"])')
        with patch.dict(os.environ, env):
            self.assertNotEqual(mutant["home"](), output.home())
            self.assertEqual(mutant["home"](), foreign)
        self.assertEqual(list(foreign.iterdir()), [marker])
        self.assertEqual(marker.read_text(), "consumer")

    def test_lean_path_exposes_only_lean_and_lake(self):
        added = Path(output.lean_path()["PATH"].split(os.pathsep)[0])
        self.assertEqual({p.name for p in added.iterdir()}, {"lean", "lake"})
        for name in ("lean", "lake"):
            self.assertEqual(shutil.which(name, path=str(added)), str(added / name))
        for name in ("clang", "ld64.lld", "llvm-ar"):
            self.assertIsNone(shutil.which(name, path=str(added)))

        mutant = output_mutant("str(_lean_bin())", 'str(Path(shutil.which("lean")).resolve().parent)')
        mutant["lean_path"].__globals__["shutil"] = shutil
        with patch("shutil.which", side_effect=lambda name: str(added / name)):
            exposed = Path(mutant["lean_path"]()["PATH"].split(os.pathsep)[0])
        self.assertTrue((exposed / "clang").is_file())

    def test_itf_directory_parsers_keep_spaces(self):
        for name in PARSERS:
            source = (ROOT / name).read_text()
            tree = ast.parse(source)
            patterns = []
            for node in ast.walk(tree):
                if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.args:
                    pattern = node.args[0]
                    if node.func.attr == "search" and "ITF directory (.+)" in (ast.get_source_segment(source, pattern) or ""):
                        patterns.append(pattern)
            self.assertTrue(patterns, name)
            for node in patterns:
                pattern = eval(compile(ast.Expression(node), name, "eval"), {"RANDOM_SEED": 42})
                match = re.search(pattern, "ITF directory /a b/random (seed 42)")
                self.assertIsNotNone(match, (name, pattern))
                self.assertEqual(match[1], "/a b/random")

    def test_three_replays_accept_both_invocations(self):
        for case in REPLAY_CASES:
            package = ROOT / "tests" / case
            target = EVIDENCE / case
            target.mkdir()
            binary = target / "replay"
            flags = ["-define:WINDOW_UNATTENDED_MODEL=true"] if case == "unattended_window" else []
            text = command([output.RAVEN, "quint", "simulate", package / "lifecycle.qnt",
                            "safe", "100", "60", "12345"])
            trace_dir = Path(re.search(r"ITF directory (.+) \(seed 12345\)", text)[1])
            traces = sorted(trace_dir.glob("*.itf.json"))
            self.assertEqual(len(traces), 100)
            command(["odin", "build", package / "replay", "-vet", "-o:none", *flags, f"-out:{binary}"])
            for prefix in ([], ["itf"]):
                self.assertRegex(command([binary, *prefix, *traces]), r"(?m)^REPLAY traces=100\b")
            if case == "dialogs":
                self.dialogs_control(package, target, traces)

    def dialogs_control(self, package, target, traces):
        staged = target / "control"
        replay = staged / "tests/dialogs/replay"
        replay.mkdir(parents=True)
        for name in ("dialogs", "vendor"):
            (staged / name).symlink_to(ROOT / name, target_is_directory=True)
        source = (package / "replay/main.odin").read_text()
        before = "itf(os.args[2 if named else 1:])"
        self.assertEqual(source.count(before), 1)
        (replay / "main.odin").write_text(source.replace(before, "itf(os.args[2:])"))
        command(["odin", "check", replay, "-vet"])
        binary = target / "mutant"
        command(["odin", "build", replay, "-vet", "-o:none", f"-out:{binary}"])
        mutant = command([binary, *traces])
        self.assertRegex(mutant, r"(?m)^REPLAY traces=99\b")
        self.assertNotRegex(mutant, r"(?m)^REPLAY traces=100\b")


if __name__ == "__main__":
    unittest.main()
