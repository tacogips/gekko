"""Fault injection for the random trace gate. Run with python -B pixel_buffer/test_check.py."""

import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import check


class RandomTraces(unittest.TestCase):
    def test_requires_success_and_exact_count(self):
        for status, count in ((1, 100), (0, 99), (0, 101), (0, 100)):
            with self.subTest(status=status, count=count), tempfile.TemporaryDirectory(
                dir=check.ROOT / ".raven", prefix="trace gate."
            ) as directory:
                art = Path(directory)
                run = SimpleNamespace(art=art, env={}, log=lambda line: None, commands=[])
                for index in range(count):
                    (art / f"random{index}.itf.json").touch()
                with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], status, stdout="", stderr=""
                )) as invoke:
                    if status or count != 100:
                        with self.assertRaises(check.Fail):
                            check.random_traces(run, "unused.qnt", art)
                    else:
                        self.assertEqual(len(check.random_traces(run, "unused.qnt", art)), 100)
                    invoke.assert_called_once()
                    self.assertEqual(invoke.call_args.kwargs["cwd"], check.ROOT)
                    self.assertIn(str(art), invoke.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
