"""Negative controls for the evidence gate; run with unittest."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("region_check", Path(__file__).with_name("check.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class EvidenceGateTest(unittest.TestCase):
    def test_invalid_destinations_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "occupied").mkdir()
            (root / "occupied" / "old.log").write_text("old")
            for value in (None, "", "relative", str(root / "missing"), str(root / "occupied")):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check.validate_evidence(value)

    def test_empty_destination_cannot_pass_or_publish(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"RIELA_VIDEO_EVIDENCE": tmp}):
            self.assertEqual(check.main(), 1)
            self.assertEqual(list(Path(tmp).iterdir()), [])


    def test_empty_absolute_destination_is_accepted(self):
        with tempfile.TemporaryDirectory(dir=check.ROOT / ".raven") as tmp:
            self.assertEqual(check.validate_evidence(tmp), Path(tmp).resolve())

    def test_complete_evidence_publishes_manifest(self):
        import json

        with tempfile.TemporaryDirectory(dir=check.ROOT / ".raven") as tmp:
            root = Path(tmp)
            stages = {key: key + ".log" for key in check.STAGES}
            for name in stages.values():
                (root / name).write_text("command output\nexit 0\n")
            check.publish(root, stages)
            manifest = json.loads((root / "manifest.json").read_text())
            self.assertEqual(manifest, {"complete": True, "failures": [],
                                        "skipped": [], "stages": stages})
            self.assertFalse((root / "manifest.partial").exists())

    def test_failed_stage_does_not_publish(self):
        with tempfile.TemporaryDirectory(dir=check.ROOT / ".raven") as tmp:
            root = Path(tmp)
            def fail(_):
                raise ValueError("stage failed")
            with mock.patch.object(check, "check_vectors", fail), \
                 mock.patch.object(check, "run"):
                with self.assertRaisesRegex(ValueError, "stage failed"):
                    check.verify(root)
            self.assertFalse((root / "manifest.json").exists())

    def test_partial_empty_and_duplicate_logs_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs = {key: key + ".log" for key in check.STAGES}
            for name in logs.values():
                (root / name).write_text("evidence")
            for invalid in ({}, dict(logs, speed=logs["debug"]), dict(logs, deps="../outside")):
                with self.assertRaises(ValueError):
                    check.publish(root, invalid)
            (root / logs["lean"]).write_text("")
            with self.assertRaises(ValueError):
                check.publish(root, logs)
            self.assertFalse((root / "manifest.json").exists())


class EvidenceGateProcessTest(unittest.TestCase):
    """Exercise the real entry point, including environment and exit status."""

    def test_process_fails_closed_for_empty_directory(self):
        import subprocess
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            env = os.environ.copy()
            env["RIELA_VIDEO_EVIDENCE"] = tmp
            result = subprocess.run(
                [sys.executable, "-B", str(Path(__file__).with_name("check.py"))],
                env=env, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("use a fresh directory under .raven", result.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_process_rejects_missing_and_invalid_environment(self):
        import subprocess
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            regular_file = Path(tmp) / "file"
            regular_file.write_text("preserve")
            for value in (None, "", "relative", str(regular_file), str(Path(tmp) / "missing")):
                with self.subTest(value=value):
                    env = os.environ.copy()
                    env.pop("RIELA_VIDEO_EVIDENCE", None)
                    if value is not None:
                        env["RIELA_VIDEO_EVIDENCE"] = value
                    result = subprocess.run(
                        [sys.executable, "-B", str(Path(__file__).with_name("check.py"))],
                        env=env, capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("existing empty absolute directory", result.stderr)
                    self.assertEqual(regular_file.read_text(), "preserve")
                    self.assertFalse((Path(tmp) / "manifest.json").exists())

    def test_existing_manifest_is_never_reused(self):
        import subprocess
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "manifest.json"
            original = '{"complete": true}'
            manifest.write_text(original)
            env = os.environ.copy()
            env["RIELA_VIDEO_EVIDENCE"] = tmp
            result = subprocess.run(
                [sys.executable, "-B", str(Path(__file__).with_name("check.py"))],
                env=env, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("existing empty absolute directory", result.stderr)
            self.assertEqual(manifest.read_text(), original)


if __name__ == "__main__":
    unittest.main()
