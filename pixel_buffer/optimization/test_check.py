"""Negative controls for check.py evidence gating, atomic manifest publication, and nested manifests."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

spec = importlib.util.spec_from_file_location("opt_check", OPT_DIR / "check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
# check.py is a release check: the entry processes these tests start run in that setting.
os.environ[check.check_modes.VARIABLE] = "1"

from check_native import validate_nested_manifest


class EvidenceGateTest(unittest.TestCase):
    def test_real_home_only_and_no_nested_links(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp).resolve() / "checkout"
            project.mkdir()
            home = project.parent / "external storage"
            leaf = home / "run.123" / "empty"
            leaf.mkdir(parents=True)
            alias = project / ".raven"
            alias.symlink_to(home, target_is_directory=True)
            (home / "link").symlink_to(leaf.parent, target_is_directory=True)
            with mock.patch.object(check, "ROOT", project), mock.patch("raven_paths.active_home", return_value=home):
                self.assertEqual(check.validate_evidence(str(leaf)), leaf)
                with self.assertRaisesRegex(ValueError, "under Raven home"):
                    check.validate_evidence(str(alias / "run.123/empty"))
                with self.assertRaisesRegex(ValueError, "symlink component"):
                    check.validate_evidence(str(home / "link/empty"))

    def test_retargeted_checkout_alias_cannot_select_another_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp).resolve()
            home = project / "selected"
            other = project / "other"
            for root in (home, other):
                (root / "run").mkdir(parents=True)
            alias = project / ".raven"
            alias.symlink_to(other, target_is_directory=True)
            with mock.patch.object(check, "ROOT", project), mock.patch("raven_paths.active_home", return_value=home):
                with self.assertRaisesRegex(ValueError, "under Raven home"):
                    check.validate_evidence(str(alias / "run"))

    def test_invalid_evidence_paths_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "occupied").mkdir()
            (root / "occupied/old.log").write_text("old")
            (root / "file").write_text("file")
            link = root / "link"
            link.symlink_to(root)
            for value in (None, "", "relative/dir", str(root / "missing"),
                          str(root / "occupied"), str(root / "file"), str(link), str(root)):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check.validate_evidence(value)

    def test_empty_dir_outside_raven_fails_closed_via_process(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = os.environ.copy()
            env["RIELA_VIDEO_EVIDENCE"] = tmp
            res = subprocess.run(
                [sys.executable, "-B", str(OPT_DIR / "check.py")],
                env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(res.returncode, 1, res.stderr)
            self.assertIn("Raven home", res.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_existing_manifest_never_reused_or_modified(self):
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "manifest.json"
            original = '{"complete": true}'
            manifest.write_text(original)
            env = os.environ.copy()
            env["RIELA_VIDEO_EVIDENCE"] = tmp
            res = subprocess.run(
                [sys.executable, "-B", str(OPT_DIR / "check.py")],
                env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(res.returncode, 1)
            self.assertEqual(manifest.read_text(), original)

    def test_publish_rejects_missing_empty_duplicate_symlink_and_escaping_logs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs = {stage: f"{stage}.log" for stage in check.STAGES}
            for name in logs.values():
                (root / name).write_text("ok\n")

            # Missing stage
            partial = dict(logs)
            partial.pop("benchmark")
            with self.assertRaises(ValueError):
                check.publish(root, partial)

            # Duplicate stage mapping (same inode)
            with self.assertRaises(ValueError):
                check.publish(root, dict(logs, speed=logs["debug"]))

            # Hardlink duplicate inode
            hard = root / "hard.log"
            os.link(root / "lean.log", hard)
            with self.assertRaises(ValueError):
                check.publish(root, dict(logs, vectors="hard.log"))

            # Escaping relative path
            outside = root.parent / "outside.log"
            outside.write_text("escape\n")
            try:
                with self.assertRaises(ValueError):
                    check.publish(root, dict(logs, deps="../outside.log"))
            finally:
                outside.unlink(missing_ok=True)

            # Absolute path
            with self.assertRaises(ValueError):
                check.publish(root, dict(logs, deps=str(root / "deps.log")))

            # Symlink log
            sym = root / "sym.log"
            sym.symlink_to(root / "lean.log")
            with self.assertRaises(ValueError):
                check.publish(root, dict(logs, lean="sym.log"))

            # Empty log
            (root / "lean.log").write_text("")
            with self.assertRaises(ValueError):
                check.publish(root, logs)

            self.assertFalse((root / "manifest.json").exists())
            self.assertFalse((root / "manifest.partial").exists())

            # Restore lean.log -> publish succeeds atomically
            (root / "lean.log").write_text("ok\n")
            check.publish(root, logs)
            self.assertTrue((root / "manifest.json").is_file())
            self.assertFalse((root / "manifest.partial").exists())
            pub = json.loads((root / "manifest.json").read_text())
            self.assertEqual(pub, {"complete": True, "failures": [], "skipped": [], "stages": logs})

    def test_non_atomic_partial_leftover_blocks_publish(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs = {stage: f"{stage}.log" for stage in check.STAGES}
            for name in logs.values():
                (root / name).write_text("ok\n")
            (root / "manifest.partial").write_text("stale")
            with self.assertRaises(FileExistsError):
                check.publish(root, logs)
            self.assertFalse((root / "manifest.json").exists())


class NestedRegionManifestTest(unittest.TestCase):
    def _make_valid(self, root):
        logs = {stage: f"{stage}.log" for stage in check.STAGES}
        for name in logs.values():
            (root / name).write_text("stage-output\n")
        manifest = {"complete": True, "failures": [], "skipped": [], "stages": logs}
        (root / "manifest.json").write_text(json.dumps(manifest))
        return logs, manifest

    def test_valid_nested_manifest_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_valid(root)
            info = validate_nested_manifest(root)
            self.assertEqual(set(info.keys()), set(check.STAGES))

    def test_invalid_nested_manifests_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs, base = self._make_valid(root)
            bad_variants = [
                dict(base, complete=False),
                dict(base, failures=["native"]),
                dict(base, skipped=["benchmark"]),
                dict(base, stages={k: v for k, v in logs.items() if k != "lean"}),
                dict(base, stages=dict(logs, speed=logs["debug"])),
                dict(base, stages=dict(logs, lean=str(root / "lean.log"))),
                dict(base, stages=dict(logs, lean="../escape.log")),
            ]
            for variant in bad_variants:
                (root / "manifest.json").write_text(json.dumps(variant))
                with self.subTest(variant=variant), self.assertRaises(ValueError):
                    validate_nested_manifest(root)

            # Empty log file
            (root / "manifest.json").write_text(json.dumps(base))
            (root / "native.log").write_text("")
            with self.assertRaises(ValueError):
                validate_nested_manifest(root)

            # Symlinked manifest.json
            (root / "native.log").write_text("ok\n")
            real_m = root / "real.json"
            real_m.write_text(json.dumps(base))
            (root / "manifest.json").unlink()
            (root / "manifest.json").symlink_to(real_m)
            with self.assertRaises(ValueError):
                validate_nested_manifest(root)


class TimeoutAndErrorControlTest(unittest.TestCase):
    def test_run_timeout_kills_and_raises(self):
        import io
        from check_common import run

        buf = io.StringIO()
        with self.assertRaises(subprocess.TimeoutExpired):
            run(buf, [sys.executable, "-c", "import time; time.sleep(10)"], timeout=0.2)
        self.assertIn("TIMEOUT", buf.getvalue())

    def test_nonzero_exit_raises(self):
        import io
        from check_common import run

        buf = io.StringIO()
        with self.assertRaises(RuntimeError):
            run(buf, [sys.executable, "-c", "import sys; sys.exit(2)"])


if __name__ == "__main__":
    unittest.main()
