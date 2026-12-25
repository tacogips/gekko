"""Exercise proof admission without accepting or modifying production evidence."""
import os
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

import verify
from raven_workflow import scratch_run
import check_modes


class Admission(unittest.TestCase):
    def setUp(self):
        work = scratch_run()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.pkg = self.root / verify.PKG
        (self.pkg / 'proofs').mkdir(parents=True)
        for name in (*verify.DESIGN, 'implementation.md', 'tests.md', 'design-review.md'):
            (self.pkg / name).write_text(name)
        self.log = (self.root / 'checks.log').open('w')
        self.addCleanup(self.log.close)
        context = patch.multiple(verify, ROOT=self.root, INPUTS=(verify.PKG,))
        context.start()
        self.addCleanup(context.stop)

    def test_proof_must_be_current(self):
        with patch.object(verify, 'run') as run:
            with self.assertRaises(FileNotFoundError):
                verify.verify(self.root, self.log, False)
            verify.verify(self.root, self.log, True)
            self.assertEqual(run.call_count, 2)
            verify.verify(self.root, self.log, False)
            commands = [call.args[1] for call in run.call_args_list[2:]]
            self.assertIn(['.raven/raven', 'quint', 'test', verify.PKG+'/boundary.qnt', 'safe', '100', '60', '12345'], commands)
            self.assertEqual(commands[-1][:3], ['python', '-B', verify.PKG+'/check.py'])
            controls = Path(commands[-1][-1])
            self.assertEqual(controls.name, 'controls')
            self.assertFalse(controls.exists())
            self.assertTrue(any('-out:'+str(controls.parent/'unit-none') in cmd for cmd in commands))
            for name in verify.DESIGN:
                path = self.pkg / name
                path.write_text('changed')
                with self.assertRaisesRegex(ValueError, 'contract changed'):
                    verify.verify(self.root, self.log, False)
                path.write_text(name)
            run.side_effect = ValueError('proof failed')
            with self.assertRaisesRegex(ValueError, 'proof failed'):
                verify.verify(self.root, self.log, True)
            self.assertFalse((self.root / 'caret-boundaries-contract.json').exists())

    def test_proof_marker_names_exact_source(self):
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
        _, command, pattern = run.call_args_list[0].args
        expected = verify.PKG + '/' + verify.DESIGN[1]
        self.assertEqual(command[-1], expected)
        line = 'axiom audit ok: ' + expected + ' (21 declarations, 4 theorems, only standard axioms)'
        self.assertRegex(line, pattern)
        self.assertNotRegex(line.replace(expected, 'odin/space/proofs/Space.lean'), pattern)
        self.assertNotRegex(line.replace('4 theorems', '0 theorems'), pattern)

    def test_modes_follow_the_setting(self):
        for value, expected in (('', {'unit-none'}), ('1', {'unit-none', 'unit-speed'})):
            with patch.dict(os.environ, {check_modes.VARIABLE: value}), patch.object(verify, 'run') as run:
                verify.verify(self.root, self.log, True)
                run.reset_mock()
                verify.verify(self.root, self.log, False)
                built = {Path(arg[len('-out:'):]).name for call in run.call_args_list for arg in call.args[1]
                         if str(arg).startswith('-out:') and Path(str(arg)).name.startswith('unit-')}
                self.assertEqual(built, expected, value)

    def test_mid_run_change(self):
        with patch.object(verify, 'run', side_effect=lambda *_args: (self.pkg / 'file').touch()):
            with self.assertRaisesRegex(ValueError, 'inputs changed'):
                verify.verify(self.root, self.log, True)

    def test_marker_and_status(self):
        for code, text in ((1, 'ok'), (0, ''), (0, 'not ok'), (0, 'ok\nok')):
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], code, text)):
                with self.assertRaises(ValueError):
                    verify.run(self.log, ['test'], '^ok$')


if __name__ == '__main__':
    unittest.main()
