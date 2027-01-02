"""Regression tests for scene painter build and replay evidence."""
import json
from pathlib import Path
import runpy
import tempfile
from types import SimpleNamespace
import unittest

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

ROOT = Path(__file__).resolve().parents[1]
gate = runpy.run_path(str(ROOT / "scene_paint/check.py"))
PROD = ["bridge/bridge.odin", "metal/renderer.odin", "scene_paint/decide.odin",
        "text/composite.odin", "text_index/index.odin", "ui/scene.odin", "window/session.odin",
        "window/backdrop/backdrop.odin", "window/retirement/retirement.odin"]
IMPORTED = ["bridge/boundary_test.odin", "text/interleave_test.odin", "paths/geometry.odin", "ime/session.odin"]


class ReplayEvidence(unittest.TestCase):
    def test_exact_paths_on_external_volume(self):
        files = [f"{ROOT}/space here/日本語/{name}.itf.json" for name in ("a", "b")]
        first, second = [f"REPLAY trace={path} steps=7 ok\n" for path in files]
        check = gate["check_replay_paths"]
        check(first + second, files, "directed")
        for bad in (first, first + first, first + second.replace("space here", "other path"),
                    first + second.replace(" ok", " failed"), first + second + first):
            with self.subTest(output=bad), self.assertRaises(gate["Gate"]):
                check(bad, files, "directed")


class CompilerInputs(unittest.TestCase):
    def check(self, kind, files):
        scratch = raven_output.home()
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as work:
            inputs = Path(work) / "inputs.json"
            sources = [str((ROOT / f).resolve(strict=True)) for f in files]
            inputs.write_text(json.dumps({"source_files": sources}))
            harness = SimpleNamespace(odin_root=Path(work), notes={})
            gate["check_closure"](harness, inputs, kind, kind)

    def test_required_window_packages(self):
        for package in ("window/backdrop", "window/retirement"):
            with self.subTest(package=package), self.assertRaisesRegex(gate["Gate"], "lacks .*" + package):
                self.check("package", [f for f in PROD if str(Path(f).parent) != package])

    def test_imported_tests_do_not_replace_local_tests(self):
        self.check("test", PROD + IMPORTED + ["scene_paint/adapter_test.odin"])
        with self.assertRaisesRegex(gate["Gate"], "no scene_paint tests"):
            self.check("test", PROD + IMPORTED)

    def test_no_test_inputs_outside_odin_test(self):
        for kind, extra in [("package", []), ("consumer", ["scene_paint/consumer/main.odin"])]:
            with self.subTest(kind=kind):
                self.check(kind, PROD + extra)
                for leak in ["bridge/boundary_test.odin", "scene_paint/adapter_test.odin"]:
                    with self.assertRaisesRegex(gate["Gate"], "includes a test source"):
                        self.check(kind, PROD + extra + [leak])
                for source in ("paths/geometry.odin", "ime/session.odin"):
                    with self.subTest(source=source), self.assertRaisesRegex(gate["Gate"], "unexpected packages"):
                        self.check(kind, PROD + extra + [source])


if __name__ == "__main__":
    unittest.main()
