"""Check shared command translation without a compiler or Raven."""

from pathlib import Path
import sys
import tempfile
import unittest
import types
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls
import odin_build


class OdinBuild(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.parent = Path(scratch.name).resolve()
        self.root = self.parent / "checkout"
        self.root.mkdir()
        private = self.parent / "private"
        private.mkdir()
        (private / "ui").symlink_to(self.root / "ui")
        root = patch.object(odin_build, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)
        self.prefix = [str(self.root / "bin/raven"), "builds", "odin"]

    def test_shared(self):
        table = [
            (["odin", "test", "ui"], ["test", "ui"]),
            (["odin", "build", "ui", "-out:compiled"], ["build", "ui", "-out:compiled"]),
            (["mise", "exec", "--", "odin", "build", "ui", "-vet"], ["build", "ui", "-vet"]),
            (["odin", "test", "ui", "-out:obsolete", "-define:ODIN_TEST_NAMES=ui.a,ui.b", "-vet",
              "-define:ODIN_TEST_THREADS=2", "-define:ODIN_TEST_RANDOM_SEED=123",
              "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "--", "-custom"],
             ["test", "ui", "-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
              "--", "-tests:ui.a,ui.b", "-threads:2", "-seed:123", "-custom"]),
        ]
        for argv, expected in table:
            with self.subTest(argv=argv):
                self.assertEqual(odin_build.shared(argv, self.root), [*self.prefix, *expected])

    def test_private_flags(self):
        for flag in ("-build-mode:test", "-build-mode:obj", "-overlay:files.json",
                     "-export-dependencies-file:inputs", "-show-system-calls",
                     "-keep-temp-files", "-print-linker-flags", "-warnings-as-errors"):
            with self.subTest(flag=flag):
                argv = ["odin", "build", "ui", flag]
                self.assertEqual(odin_build.shared(argv, self.root), argv)

    def test_private_paths(self):
        private = self.parent / "private"
        argv = ["odin", "build", str(private / "ui")]
        self.assertEqual(odin_build.shared(argv, self.root), argv)
        collection = ["odin", "build", "ui", f"-collection:gekko={private}"]
        self.assertEqual(odin_build.shared(collection, self.root), collection)
        argv = ["odin", "test", str(self.root / "ui")]
        self.assertEqual(odin_build.shared(argv, private), argv)

    def test_realpath_mutant(self):
        original = Path(odin_build.__file__).read_text()
        anchor = "os.path.abspath(directory / command[2])"

        def mutant_rejected():
            mutant = types.ModuleType("mutant")
            mutant.__file__ = odin_build.__file__
            code = original.replace(anchor, "os.path.realpath(directory / command[2])")
            exec(compile(code, mutant.__file__, "exec"), vars(mutant))
            mutant.ROOT = self.root
            (self.root / "ui").mkdir()
            with patch.object(odin_build, "shared", mutant.shared):
                with self.assertRaises(AssertionError):
                    self.test_private_paths()

        fault_controls.gate("verify:check-modes", 1,
                            [fault_controls.Anchor("lexical-package", "scripts/odin_build.py", anchor)],
                            mutant_rejected)

    def test_other_commands(self):
        for verb in ("check", "run", "version", "root"):
            argv = ["odin", verb, "ui"]
            self.assertEqual(odin_build.shared(argv, self.root), argv)


if __name__ == "__main__":
    unittest.main()
