"""Exercise proof admission without accepting or modifying production evidence."""
import runpy
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import verify
from raven_workflow import scratch_run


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

    def test_portable_package_excludes_parent_but_allows_nested_consumer(self):
        file = self.pkg / 'portable.odin'
        file.write_text('import "core:math"')
        (self.pkg / 'consumer').mkdir()
        (self.pkg / 'consumer/native.odin').write_text('#+build darwin\nimport NS "vendor:darwin/Foundation"')
        with patch.object(verify, 'run', return_value='window/backdrop\n') as run:
            verify.check_isolation(self.log)
            self.assertEqual(run.call_count, 2)
            for dirs in ('', 'window/backdrop\nwindow/backdrop/consumer\n',
                         'window/backdrop\nscene_paint\n', 'window\nwindow/backdrop\n'):
                run.return_value = dirs
                with self.assertRaisesRegex(ValueError, 'unexpected portable package closure'):
                    verify.check_isolation(self.log)
            for line in ('import "core:sys/darwin/Foundation"', 'import NS "vendor:darwin/Foundation"',
                         '@(private) foreign import lib "libfoo.dylib"',
                         'foreign import ns "system:objc"', 'import "framework:AppKit"'):
                file.write_text(line)
                with self.assertRaisesRegex(ValueError, 'native import'):
                    verify.check_isolation(self.log)

    def test_mutations_require_precise_ordered_results(self):
        events = []
        clean = 'Finished 12 tests in 11ms. All tests were successful.'
        def record(label, status=0, text=clean):
            events.append(f'{label}: exit {status}')
            (self.root / (label + '.log')).write_text(text)
        record('staged-baseline-backdrop')
        record('staged-baseline-window')
        for name, (_, target) in verify.MUTATIONS.items():
            record(name + '-mutation-mutated', 1,
                   f'[ERROR] --- [time] [a_test.odin:32:{target}()] wrong value\nFinished 12 tests in 11ms. 1 test failed.')
            record(name + '-mutation-restored')
        log = self.root / 'controls.log'
        log.write_text('\n'.join(events))
        verify.check_mutations(self.root)
        for invalid in [events[1:], events + [events[2]], events[:2]+events[3:5]+[events[2]]+events[5:],
                        *[events[:2]+[events[2][:-1]+code]+events[3:] for code in ('0','-1','2')]]:
            log.write_text('\n'.join(invalid))
            with self.assertRaises(ValueError):
                verify.check_mutations(self.root)
        log.write_text('\n'.join(events))
        for label in ('alpha-mutation-mutated', 'alpha-mutation-restored', 'staged-baseline-window'):
            path = self.root / (label + '.log')
            original = path.read_text()
            for invalid in ('', original.replace('12 tests', '1 test'), original + '\n' + clean, 'FAILED arithmetic_bounds_and_bytes',
                            original.replace('bytes()', 'bytes_other()').replace('successful.', 'ignored.')):
                path.write_text(invalid)
                with self.assertRaises(ValueError):
                    verify.check_mutations(self.root)
            path.write_text(original)

    def test_enabled_controls_audit_the_run(self):
        script = Path(__file__).resolve().parents[3] / verify.PKG / 'controls.py'
        with patch.object(sys, 'argv', [str(script), str(self.root)]):
            controls = runpy.run_path(str(script))['mutation_checks']
        self.addCleanup(controls.__globals__['LOG'].close)
        clean = Mock(return_value=(0, 'All tests were successful'))
        audit, mutation = Mock(), Mock()
        with patch.dict(controls.__globals__, backdrop_test=clean, window_test=clean, stage_copy=Mock(),
                        mutation=mutation, check_backdrop_mutations=audit):
            controls()
        self.assertEqual(mutation.call_count, 8)
        audit.assert_called_once_with(self.root)

    def test_suite_defers_formal_commands(self):
        with (patch.object(verify, 'run', return_value='') as run,
              patch.object(verify.formal_part, 'replayed') as replayed):
            verify.verify(self.root, self.log, True, formal=False)
            self.assertEqual(run.call_count, 0)
            self.assertTrue((self.root / 'window-backdrop-contract.json').is_file())
            with patch.object(verify, 'check_isolation'):
                verify.verify(self.root, self.log, False, formal=False)
            self.assertFalse(any(call.args[1][:3] == ['bin/raven', 'quint', 'test']
                                for call in run.call_args_list))
            self.assertFalse(any(call.args[1][1:3] in (['lean', 'prove'], ['quint', 'check'])
                                 for call in run.call_args_list))
            replayed.assert_called_once_with(verify.PKG+'/appearance.qnt', verify.PKG+'/replay',
                                             samples=1000, traces=1000)

    def test_proof_must_be_current(self):
        with patch.object(verify, 'run') as run:
            with self.assertRaises(FileNotFoundError):
                verify.verify(self.root, self.log, False)
            verify.verify(self.root, self.log, True)
            self.assertEqual(run.call_count, 2)
            with patch.object(verify, 'check_isolation') as isolation:
                verify.verify(self.root, self.log, False)
                self.assertTrue(any(call.args[1][:3] == ['python', '-B', verify.PKG + '/controls.py']
                                    for call in run.call_args_list))
                isolation.assert_called_once()
            for name in verify.DESIGN:
                path = self.pkg / name
                path.write_text('changed')
                with self.assertRaisesRegex(ValueError, 'contract changed'):
                    verify.verify(self.root, self.log, False)
                path.write_text(name)
            run.side_effect = ValueError('proof failed')
            with self.assertRaisesRegex(ValueError, 'proof failed'):
                verify.verify(self.root, self.log, True)
            self.assertFalse((self.root / 'window-backdrop-contract.json').exists())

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

    def test_mid_run_change(self):
        with patch.object(verify, 'run', side_effect=lambda *_args: (self.pkg / 'file').touch()):
            with self.assertRaisesRegex(ValueError, 'inputs changed'):
                verify.verify(self.root, self.log, True)

    def test_consumer_needs_metal_validation(self):
        for text in ("ok", "Metal API Validation Enabled\nfailed assertion\nok"):
            result = subprocess.CompletedProcess([], 0, text)
            with patch.object(subprocess, 'run', return_value=result), self.assertRaises(ValueError):
                verify.run(self.log, ['odin', 'run', 'consumer'], '^ok$')

    def test_marker_and_status(self):
        for code, text in ((1, 'ok'), (0, ''), (0, 'not ok')):
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], code, text)):
                with self.assertRaises(ValueError):
                    verify.run(self.log, ['test'], '^ok$')


if __name__ == '__main__':
    unittest.main()
