"""Regression tests for the mise adapter. Do not build or touch live stamps."""
from contextlib import nullcontext
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

import check_media
from raven_workflow import active_home, scratch_run


class MediaGate(unittest.TestCase):
    def test_home_identity(self):
        with scratch_run() as d:
            root = Path(d)
            home = root / "media proof output"
            home.mkdir()
            self.addCleanup(os.chdir, Path.cwd())
            os.chdir(root)
            import raven_output
            self.addCleanup(raven_output._home.cache_clear)
            raven_output._home.cache_clear()
            result = subprocess.CompletedProcess([], 0, str(home) + "\n", "")
            with patch.object(subprocess, "run", return_value=result) as run:
                self.assertEqual(active_home(), home.resolve())
                self.assertEqual(run.call_args.kwargs["cwd"], raven_output.ROOT)

    def test_window_and_text_use_fresh_private_contracts(self):
        self.addCleanup(os.chdir, Path.cwd())
        with scratch_run() as d:
            home = Path(d)
            for name in ("window-fixture", "caret-boundaries"):
                stamp = home / (name + "-contract.json")
                stamp.write_text("reviewed")
                calls = []

                def verify(base, log, prove, *, formal):
                    self.assertFalse(formal)
                    self.assertEqual(base.parent, home)
                    calls.append((base, prove))
                    local = base / stamp.name
                    if prove:
                        self.assertFalse(local.exists())
                        local.write_text("local")
                    else:
                        self.assertEqual(local.read_text(), "local")

                with patch.object(sys, "argv", ["check_media.py", name]), \
                        patch.object(check_media, "active_home", return_value=home), \
                        patch.object(check_media, "exclusive", return_value=nullcontext()), \
                        patch.object(check_media.runpy, "run_path", return_value={"verify": verify}) as load:
                    check_media.main()
                self.assertEqual(Path(load.call_args.args[0]).parent.name, name)
                self.assertEqual(calls, [(calls[0][0], True), (calls[0][0], False)])
                self.assertEqual(stamp.read_text(), "reviewed")

    def test_error_preserves_evidence_and_raises(self):
        with scratch_run() as d:
            home = Path(d)
            stamp = home / "projected-pass-contract.json"
            stamp.write_text("existing")
            self.addCleanup(os.chdir, Path.cwd())
            for failing in ("prove", "verify"):
                def verify(base, log, prove, *, formal):
                    self.assertFalse(formal)
                    self.assertEqual(base.parent, home)
                    if prove == (failing == "prove"):
                        raise ValueError("missing evidence")

                with patch.object(sys, "argv", ["check_media.py", "projected-pass"]), \
                        patch.object(check_media, "active_home", return_value=home), \
                        patch.object(check_media.runpy, "run_path", return_value={"verify": verify}), \
                        self.assertRaisesRegex(ValueError, "missing evidence"):
                    check_media.main()
                self.assertEqual(stamp.read_text(), "existing")
            runs = list(home.glob("projected-pass-suite.*"))
            self.assertEqual(len(runs), 2)
            for stage in ("prove", "verify"):
                logs = (p / (stage + ".log") for p in runs)
                self.assertEqual(sum("FAIL missing evidence" in p.read_text() for p in logs if p.exists()), 1)


if __name__ == "__main__":
    unittest.main()
