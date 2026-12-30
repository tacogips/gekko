"""Check native tool lookup and rejection of invalid pinned Lean installations."""

import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_tools


class CheckTools(unittest.TestCase):
    def test_surface_build_uses_native_tools(self):
        lean_root = Path(subprocess.check_output(
            ["mise", "where", "github:leanprover/lean4"], cwd=ROOT, text=True,
        ).strip()).resolve()
        lean_bin = lean_root / "bin"
        harness = runpy.run_path(str(ROOT / "surface/check.py"))["Harness"]
        with patch.dict(os.environ, PATH=os.pathsep.join([str(lean_bin), os.environ["PATH"]])):
            check = harness()
        self.addCleanup(shutil.rmtree, check.run_tmp)
        self.addCleanup(shutil.rmtree, check.evidence)

        for name in ("clang", "cc", "ld", "ld64.lld"):
            with self.subTest(tool=name):
                executable = shutil.which(name, path=check.env["PATH"])
                if name != "ld64.lld":
                    self.assertIsNotNone(executable, f"missing native tool: {name}")
                if executable:
                    self.assertFalse(Path(executable).resolve().is_relative_to(lean_root), executable)

        for name in ("lean", "lake"):
            executable = shutil.which(name, path=check.env["PATH"])
            self.assertIsNotNone(executable, f"missing pinned tool: {name}")
            self.assertEqual(Path(executable).resolve(), lean_bin / name)
        self.assertEqual(Path(check.env["RAVEN_TOOL_LEAN"]).resolve(), lean_bin / "lean")


class PinnedLean(unittest.TestCase):
    def setUp(self):
        self.repo = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.repo / "mise.toml").write_text(
            '[tools."github:leanprover/lean4"]\nversion = "4.36.0"\n'
        )
        self.install = self.repo / "installed"
        self.bin = self.install / "bin"
        self.bin.mkdir(parents=True)
        self.filtered = self.repo / "filtered"
        self.filtered.mkdir()
        for name in ("lean", "lake"):
            executable = self.bin / name
            executable.touch(mode=0o700)
            (self.filtered / name).symlink_to(executable)

    def select(self, *, version="4.36.0", bin_paths=None):
        tool = "github:leanprover/lean4@4.36.0"
        outputs = {
            ("mise", "where", tool): str(self.install),
            ("mise", "bin-paths", tool): str(self.filtered if bin_paths is None else bin_paths),
            (self.bin / "lean", "--version"): f"Lean (version {version}, arm64-apple-darwin)\n",
        }
        def tool_output(argv, **kwargs):
            return outputs[tuple(argv)]

        with patch.object(check_tools.subprocess, "check_output", side_effect=tool_output):
            check_tools.use_pinned_lean(self.repo, {})

    def test_rejects_wrong_version(self):
        for version in ("4.35.0", "4.36.01"):
            with self.subTest(version=version):
                with self.assertRaisesRegex(RuntimeError, r"expected Lean 4\.36\.0"):
                    self.select(version=version)

    def test_rejects_missing_or_non_executable_tools(self):
        for name in ("lean", "lake"):
            executable = self.bin / name
            for mode in (None, 0o600):
                with self.subTest(tool=name, mode=mode):
                    executable.unlink()
                    try:
                        if mode is not None:
                            executable.touch(mode=mode)
                        with self.assertRaisesRegex(RuntimeError, rf"missing executable: .*{name}$"):
                            self.select()
                    finally:
                        executable.touch(mode=0o700)
                        executable.chmod(0o700)

    def test_rejects_unfiltered_bin_paths(self):
        for name in ("clang", "ld64.lld"):
            (self.bin / name).touch(mode=0o700)
        with self.assertRaisesRegex(RuntimeError, "expected only lean and lake"):
            self.select(bin_paths=self.bin)

    def test_rejects_link_outside_pinned_bin(self):
        other_lean = self.repo / "lean"
        other_lean.touch(mode=0o700)
        link = self.filtered / "lean"
        link.unlink()
        link.symlink_to(other_lean)
        with self.assertRaisesRegex(RuntimeError, r"mise does not expose the pinned .*/lean$"):
            self.select()


if __name__ == "__main__":
    unittest.main()
