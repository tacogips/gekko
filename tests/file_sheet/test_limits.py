"""Every child process limit the file-sheet driver passes to communicate, on its three paths.

The driver's own gate functions run against stub children that succeed at once; nothing is
compiled or started. Paths: the default limit of Harness.run, the consumer smoke and the fixtures.

python3 -B tests/file_sheet/test_limits.py
"""

import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

DRIVER = Path(__file__).resolve().parent / "check.py"
MINIMUM = 1800
# path: (the driver's text, the same text with the short limit this path once had)
OVERRIDES = {
    "default": ("OTHER_TIMEOUT = 1800", "OTHER_TIMEOUT = 600"),
    "consumer-smoke": ("CONSUMER_TIMEOUT = 1800", "CONSUMER_TIMEOUT = 60"),
    "fixture": ("FIXTURE_TIMEOUT = 1800", "FIXTURE_TIMEOUT = 90"),
}


def load(source):
    module = types.ModuleType("file_sheet_driver")
    module.__file__ = str(DRIVER)
    exec(compile(source, str(DRIVER), "exec"), module.__dict__)
    return module


def captured(module):
    """The limits given to communicate, by path, from the driver's production and fixture gates."""
    folder = Path(tempfile.mkdtemp(prefix="file-sheet-limits."))
    h = module.Harness.__new__(module.Harness)
    h.evidence, h.logs, h.scratch = folder, folder, folder
    h.env, h.fixture_env, h.summary, h.notes, h.count = {}, {}, [], {}, 0
    limits = {path: [] for path in OVERRIDES}

    def popen(argv, **kwargs):
        argv = [str(a) for a in argv]
        path, code, out = "default", 0, b""
        if argv[-1] == "--smoke":
            path = "consumer-smoke"
        elif argv[-1] in module.SCENARIOS and Path(argv[0]).name.startswith("fixture-"):
            path, out = "fixture", f"FIXTURE {argv[-1]} OK checks=9\n".encode()
        elif "tests/file_sheet/negative" in argv and module.HOOKS not in argv:
            code = 1  # the one expected failure: the hooks are absent without their define
        for arg in argv:
            if arg.startswith("-out:"):
                Path(arg[5:]).write_bytes(b"")

        def communicate(timeout=None):
            limits[path].append(timeout)
            return out, b""

        return types.SimpleNamespace(pid=2**30, returncode=code, communicate=communicate)

    with mock.patch.object(subprocess, "Popen", popen), mock.patch("sys.stdout"), \
            mock.patch.object(module, "linked_libraries", lambda binary: []), \
            mock.patch.object(module, "rel_to_repo", lambda path: Path(path)), \
            mock.patch.object(module.gate_verdicts, "hooks_absent", lambda *a: None):
        module.gate_state_tests(h)
        module.gate_production(h)
        module.gate_fixtures(h)
    return limits


def short_paths(limits):
    """The paths that never ran or passed some child a limit under the minimum."""
    return {path for path, seen in limits.items() if not seen or any(s is None or s < MINIMUM for s in seen)}


class ChildLimits(unittest.TestCase):
    def test_every_path_allows_the_minimum(self):
        limits = captured(load(DRIVER.read_text()))
        self.assertEqual(short_paths(limits), set(), {p: sorted(set(s)) for p, s in limits.items()})

    def test_each_short_override_is_refused_alone(self):
        source = DRIVER.read_text()
        for path, (text, short) in OVERRIDES.items():
            with self.subTest(path):
                self.assertEqual(source.count(text + "\n"), 1, text)
                limits = captured(load(source.replace(text + "\n", short + "\n")))
                self.assertEqual(short_paths(limits), {path})


if __name__ == "__main__":
    unittest.main()
