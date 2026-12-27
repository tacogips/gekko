"""Focused controls for stage execution and output auditing."""
import importlib.util
import hashlib
import os
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location('pass_check', Path(__file__).with_name('check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
bounds_spec = importlib.util.spec_from_file_location('pass_boundaries', Path(__file__).with_name('boundaries.py'))
boundaries = importlib.util.module_from_spec(bounds_spec)
bounds_spec.loader.exec_module(boundaries)


class StageTests(unittest.TestCase):
    def test_scoped_two_pool_random_requires_both_seeded_invariant_results(self):
        good = (b'[ok] No violation found (100 tests)\nChecked invariants: safe\n'
                b'Trace length statistics: max=51, min=51, average=51.00\n')
        for code, output in ((0, good), (1, good), (0, b''),
                             (0, good.replace(b'Checked invariants: safe', b'Checked invariants: other')),
                             (0, good.replace(b'min=51', b'min=1'))):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                results = [subprocess.CompletedProcess([], 0, good),
                           subprocess.CompletedProcess([], code, output)]
                with mock.patch.object(check.subprocess, 'run', side_effect=results) as run:
                    if code == 0 and output == good:
                        self.assertEqual(check.run_scoped_two_pool_random(Path(tmp)), 'scoped-two-pool-random.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_two_pool_random(Path(tmp))
                    self.assertIn('41', run.call_args_list[0].args[0])
                    self.assertIn('73', run.call_args_list[1].args[0])
                    self.assertIn('rust', run.call_args_list[1].args[0])
                self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-two-pool-random.log').read_text())

    def test_scoped_reuse_runner_and_inventory(self):
        good = b'  ok commandReuseTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'commandReuseTest', b'discardScopeTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_reuse(Path(tmp)), 'scoped-reuse.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_reuse(Path(tmp))
                    self.assertIn('^commandReuseTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-reuse.log').read_text())
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            check.run_quint(Path(tmp))
            self.assertEqual(sum('^commandReuseTest$' in command and bool(required)
                                 for command, required in stage.call_args.args[2]), 1)

    def test_scoped_submitted_runner_and_inventory(self):
        good = b'  ok submittedDrawTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'submittedDrawTest', b'commandReuseTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_submitted(Path(tmp)), 'scoped-submitted.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_submitted(Path(tmp))
                    self.assertIn('^submittedDrawTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-submitted.log').read_text())
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            check.run_quint(Path(tmp))
            self.assertEqual(sum('^submittedDrawTest$' in command and bool(required)
                                 for command, required in stage.call_args.args[2]), 1)

    def test_scoped_immediate_runner(self):
        good = b'  ok immediateTerminalTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'immediateTerminalTest', b'submittedDrawTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_immediate(Path(tmp)), 'scoped-immediate.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_immediate(Path(tmp))
                    self.assertIn('^immediateTerminalTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-immediate.log').read_text())
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            check.run_quint(Path(tmp))
            self.assertEqual(sum('^immediateTerminalTest$' in command and bool(required)
                                 for command, required in stage.call_args.args[2]), 1)

    def test_scoped_rollback_runner(self):
        good = b'  ok scopedRollbackTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'scopedRollbackTest', b'discardScopeTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_rollback(Path(tmp)), 'scoped-rollback.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_rollback(Path(tmp))
                    self.assertIn('^scopedRollbackTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-rollback.log').read_text())

    def test_timeout_preserves_output_and_status(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=subprocess.TimeoutExpired(['tool'], 1200, output=b'partial output')):
                with self.assertRaisesRegex(ValueError, 'timed out'):
                    check.run_stage(Path(tmp), 'example', [(['tool'], [])])
            self.assertIn('partial output\nexit: timeout (process terminated)', (Path(tmp) / 'example.log').read_text())

    def test_scoped_discard_runner_and_inventory(self):
        good = b'  ok discardScopeTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'discardScopeTest', b'pressureEpochTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_discard(Path(tmp)), 'scoped-discard.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_discard(Path(tmp))
                    self.assertIn('^discardScopeTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-discard.log').read_text())
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            check.run_quint(Path(tmp))
            self.assertEqual(sum('^discardScopeTest$' in command and bool(required)
                                 for command, required in stage.call_args.args[2]), 1)

    def test_scoped_pressure_requires_exact_success_and_zero_exit(self):
        good = b'  ok pressureEpochTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'pressureEpochTest', b'encodingPeerTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_pressure(Path(tmp)), 'scoped-pressure.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_pressure(Path(tmp))
                    self.assertIn('^pressureEpochTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-pressure.log').read_text())

    def test_quint_includes_pressure_epoch(self):
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            check.run_quint(Path(tmp))
            commands = stage.call_args.args[2]
            self.assertEqual(sum('^pressureEpochTest$' in command and bool(required)
                                 for command, required in commands), 1)

    def test_scoped_peer_rejects_wrong_result_and_command_failure(self):
        good = b'  ok encodingPeerTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'encodingPeerTest', b'sharedScopeTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    if valid:
                        self.assertEqual(check.run_scoped_peer(Path(tmp)), 'scoped-peer.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_peer(Path(tmp))

    def test_quint_includes_encoding_peer_directed_case(self):
        with tempfile.TemporaryDirectory() as tmp, \
             mock.patch.object(check, 'run_stage', return_value='quint.log') as stage:
            self.assertEqual(check.run_quint(Path(tmp)), 'quint.log')
            commands = stage.call_args.args[2]
            matches = [(command, required) for command, required in commands
                       if '^encodingPeerTest$' in command]
            self.assertEqual(len(matches), 1)
            command, required = matches[0]
            self.assertIn('pixel_buffer/pass/lifetime/scoped_two_pool.qnt', command)
            self.assertIn('rust', command)
            self.assertTrue(any('encodingPeerTest' in pattern for pattern in required))

    def test_source_snapshot_rejects_changes_and_missing_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            with mock.patch.object(check, 'fingerprint_tree', return_value={'a': 'hash'}):
                with self.assertRaises(OSError):
                    check.audit_source_snapshot(evidence)
                inventory = {name: {'a': 'hash'} for name in
                             ('gpu', 'pixel_buffer', 'gputest', 'vendor/raven')}
                (evidence / 'sources.json').write_text(json.dumps(inventory))
                check.audit_source_snapshot(evidence)
                inventory['gpu']['a'] = 'different'
                (evidence / 'sources.json').write_text(json.dumps(inventory))
                with self.assertRaisesRegex(ValueError, 'changed'):
                    check.audit_source_snapshot(evidence)

    def test_runner_log_rejects_stale_missing_and_wrong_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            with self.assertRaises((OSError, ValueError)):
                check.validate_runner_log(evidence, 'lean', 'lean.log', 1)
            path = evidence / 'lean.log'
            path.write_text('exit: 0\n')
            with self.assertRaises(ValueError):
                check.validate_runner_log(evidence, 'lean', 'other.log', 1)
            with self.assertRaises(ValueError):
                check.validate_runner_log(evidence, 'lean', 'lean.log', path.stat().st_mtime_ns + 1)
            self.assertEqual(check.validate_runner_log(evidence, 'lean', 'lean.log', 1), 'lean.log')

    def test_main_stops_before_parent_on_command_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check, 'validate_evidence', return_value=Path(tmp)), \
                 mock.patch.object(check, 'run_provenance', return_value='provenance.log'), \
                 mock.patch.object(check, 'validate_runner_log'), \
                 mock.patch.object(check, 'audit_source_snapshot'), \
                 mock.patch.object(check, 'run_lean', side_effect=ValueError('command exited 2')), \
                 mock.patch.object(check, 'run_parent') as parent:
                self.assertEqual(check.main(), 1)
                parent.assert_not_called()
            self.assertIn('command exited 2', (Path(tmp) / 'incomplete.log').read_text())
            self.assertFalse((Path(tmp) / 'manifest.json').exists())

    def test_scoped_shared_requires_matching_success_and_zero_exit(self):
        good = b'  ok sharedCommandTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'sharedCommandTest', b'poolEdgesTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_shared(Path(tmp)), 'scoped-shared.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_shared(Path(tmp))
                    self.assertIn('^sharedCommandTest$', run.call_args.args[0])
                    self.assertIn('rust', run.call_args.args[0])
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-shared.log').read_text())

    def test_scoped_edges_requires_matching_success_and_zero_exit(self):
        good = b'  ok poolEdgesTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'poolEdgesTest', b'composedTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_edges(Path(tmp)), 'scoped-edges.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_edges(Path(tmp))
                    command = run.call_args.args[0]
                    self.assertIn('^poolEdgesTest$', command)
                    self.assertIn('rust', command)
                    self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-edges.log').read_text())

    def test_main_rejects_parent_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            stages = ('run_lean', 'run_vectors', 'run_quint', 'run_two_pool_witness', 'run_scoped_pool_witness', 'run_scoped_empty', 'run_scoped_edges', 'run_scoped_shared', 'run_scoped_peer', 'run_scoped_pressure', 'run_scoped_discard', 'run_scoped_rollback', 'run_scoped_reuse', 'run_scoped_submitted', 'run_scoped_immediate', 'run_scoped_random', 'run_scoped_two_pool_random', 'run_two_pool_random', 'run_replay', 'run_python_tests',
                      'run_debug', 'run_speed', 'run_deps', 'run_native', 'run_mutations',
                      'run_benchmark', 'run_parent')
            with mock.patch.object(check, 'validate_evidence', return_value=evidence):
                with mock.patch.multiple(check, **{name: mock.DEFAULT for name in stages}) as runners, \
                     mock.patch.object(check, 'run_provenance'), \
                     mock.patch.object(check, 'audit_source_snapshot'), \
                     mock.patch.object(check, 'validate_runner_log', side_effect=lambda evidence, name, value, started: name + '.log'), \
                     mock.patch.object(check, 'validate_stage_logs'):
                    runners['run_parent'].side_effect = ValueError('parent failed')
                    with mock.patch.object(check, 'audit_render_results'):
                        self.assertEqual(check.main(), 1)
                    for runner in runners.values():
                        runner.assert_called_once_with(evidence)
            self.assertTrue((evidence / 'incomplete.log').is_file())
            self.assertFalse((evidence / 'manifest.json').exists())

    def test_scoped_empty_requires_exact_directed_result(self):
        good = b'  ok emptyInvalidTest passed 1 test(s)\n  1 passing (191ms)\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'emptyInvalidTest', b'composedTest'), False),
                                    (0, good.replace(b'1 passing', b'0 passing'), False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_empty(Path(tmp)), 'scoped-empty.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_empty(Path(tmp))
                    self.assertIn('^emptyInvalidTest$', run.call_args.args[0])
                    self.assertIn('exit: ', (Path(tmp) / 'scoped-empty.log').read_text())

    def test_scoped_random_requires_both_seed_results(self):
        good = (b'[ok] No violation found (1s at 100 traces/second).\n'
                b'Checked invariants: safe\n'
                b'Trace length statistics: max=51, min=51, average=51.00\n')
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'invariants: safe', b'invariants: other'), False),
                                    (0, good.replace(b'min=51', b'min=1'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                results = [subprocess.CompletedProcess([], 0, good),
                           subprocess.CompletedProcess([], code, output)]
                with mock.patch.object(check.subprocess, 'run', side_effect=results) as run:
                    if valid:
                        self.assertEqual(check.run_scoped_random(Path(tmp)), 'scoped-random.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_random(Path(tmp))
                    self.assertEqual([call.args[0][call.args[0].index('--seed') + 1]
                                      for call in run.call_args_list], ['41', '73'])
                    self.assertIn('exit: ', (Path(tmp) / 'scoped-random.log').read_text())

    def test_scoped_witness_requires_both_updated_summaries(self):
        good = b'scoped pool production witness: 77 checks\n'
        for second in (good, b'scoped pool production witness: 28 checks\n', b''):
            with self.subTest(second=second), tempfile.TemporaryDirectory() as tmp:
                outputs = [b'', good, b'', second]
                with mock.patch.object(check.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0, x) for x in outputs]):
                    if second == good:
                        self.assertEqual(check.run_scoped_pool_witness(Path(tmp)), 'scoped-pool-witness.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_scoped_pool_witness(Path(tmp))

    def test_two_pool_random_audits_results_and_command(self):
        good = b'two-pool production replay passed 204 traces and 10063 transitions in debug and speed\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'204 traces', b'203 traces'), False),
                                    (0, good.replace(b'10063', b'10047'), False),
                                    (0, b'', False)):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)) as run:
                    if valid:
                        self.assertEqual(check.run_two_pool_random(Path(tmp)), 'two-pool-random.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_two_pool_random(Path(tmp))
                    command = run.call_args.args[0]
                    self.assertEqual(command[-1], 'pixel_buffer/pass/lifetime/verify_dual.py')
                    self.assertIn('exit: ', (Path(tmp) / 'two-pool-random.log').read_text())

    def test_two_pool_witness_requires_build_exit_and_exact_summary(self):
        good = b'two-pool directed production witness: 18 transitions\n'
        for build, code, output in ((1, 0, good), (0, 1, good),
                                    (0, 0, b'two-pool directed production witness: 17 transitions\n'),
                                    (0, 0, b''), (0, 0, good)):
            with self.subTest(build=build, code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                results = [subprocess.CompletedProcess([], build, b''),
                           subprocess.CompletedProcess([], code, output)]
                with mock.patch.object(check.subprocess, 'run', side_effect=results):
                    if build == 0 and code == 0 and output == good:
                        self.assertEqual(check.run_two_pool_witness(Path(tmp)), 'two-pool-witness.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_two_pool_witness(Path(tmp))
                self.assertIn('exit: ', (Path(tmp) / 'two-pool-witness.log').read_text())

    def test_quint_includes_two_pool_directed_test(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check, 'run_stage', return_value='quint.log') as run:
                check.run_quint(Path(tmp))
            commands = run.call_args.args[2]
            for name in ('crossPoolTest', 'independentRetirementTest', 'peerInitRollbackTest',
                         'peerImportRollbackTest'):
                self.assertTrue(any('pixel_buffer/pass/lifetime/two_pool.qnt' in command
                                    and f'^{name}$' in command and required
                                    for command, required in commands))

    def test_quint_inventory_rejects_unlisted_directed_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / 'pixel_buffer/pass/lifetime'
            folder.mkdir(parents=True)
            (folder / 'scope.qnt').write_text('  run unexpectedTest = init\n')
            with mock.patch.object(check, 'ROOT', root), mock.patch.object(check, 'run_stage') as run:
                with self.assertRaisesRegex(ValueError, 'directed test inventory changed'):
                    check.run_quint(root)
                run.assert_not_called()

    def test_quint_includes_new_failure_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check, 'run_stage', return_value='quint.log') as run:
                check.run_quint(Path(tmp))
            commands = run.call_args.args[2]
            for name in ('importFailuresTest', 'siblingFailureTest', 'encodingFailureTest', 'sharedCommandTest'):
                self.assertTrue(any(f'^{name}$' in command and required
                                    for command, required in commands))

    def test_parent_audits_manifest_logs_sources_and_status(self):
        for defect in ('none', 'exit', 'missing', 'incomplete', 'duplicate', 'source',
                       'duplicate-field', 'duplicate-stage', 'duplicate-source', 'old-manifest',
                       'old-controls', 'skipped-control', 'short-controls', 'swapped-logs'):
            with self.subTest(defect=defect), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / 'pixel_buffer').mkdir()
                source = root / 'pixel_buffer' / 'sample.odin'
                source.write_text('sample')
                evidence = root / 'evidence'
                evidence.mkdir()
                def execute(command, **kwargs):
                    parent = Path(kwargs['env']['RIELA_VIDEO_EVIDENCE'])
                    stages = {}
                    for stage in check.STAGES:
                        folder = {'lean': 'vectors', 'vectors': 'vectors', 'quint': 'traces',
                                  'replay': 'traces', 'benchmark': 'benchmark', 'native': 'native'}
                        name = str(Path(folder.get(stage, '')) / (stage + '.log'))
                        (parent / name).parent.mkdir(exist_ok=True)
                        (parent / name).write_text('success\n')
                        stages[stage] = name
                    if defect == 'duplicate':
                        stages['speed'] = stages['debug']
                    manifest = {'complete': defect != 'incomplete', 'skipped': [],
                                'failures': [], 'stages': stages}
                    if defect == 'swapped-logs':
                        stages['speed'], stages['debug'] = stages['debug'], stages['speed']
                    encoded = json.dumps(manifest)
                    if defect == 'duplicate-field':
                        encoded = '{"complete": false,' + encoded[1:]
                    if defect == 'duplicate-stage':
                        encoded = encoded.replace('"speed":', '"speed":"unknown", "speed":')
                    if defect != 'missing':
                        (parent / 'manifest.json').write_text(encoded)
                    digest = hashlib.sha256(source.read_bytes()).hexdigest()
                    inventory = json.dumps({'pixel_buffer/sample.odin': 'bad' if defect == 'source' else digest})
                    if defect == 'duplicate-source':
                        inventory = '{"pixel_buffer/sample.odin":"bad",' + inventory[1:]
                    (parent / 'sources.json').write_text(inventory)
                    controls = 'Ran 25 tests in 0.5s\n\nOK\n exit 0 seconds 0.6\n'
                    if defect == 'skipped-control':
                        controls = controls.replace('OK', 'OK (skipped=1)')
                    if defect == 'short-controls':
                        controls = controls.replace('25', '24')
                    (parent / 'controls.log').write_text(controls)
                    if defect in ('old-controls', 'old-manifest'):
                        os.utime(parent / ('controls.log' if defect == 'old-controls' else 'manifest.json'), (1, 1))
                    return subprocess.CompletedProcess(command, 1 if defect == 'exit' else 0, b'parent output\n')
                with mock.patch.object(check, 'ROOT', root), mock.patch.object(check.subprocess, 'run', side_effect=execute):
                    if defect == 'none':
                        with mock.patch.object(check, 'audit_parent_results') as audit:
                            self.assertEqual(check.run_parent(evidence), 'parent.log')
                            audit.assert_called_once()
                    else:
                        with self.assertRaises(ValueError):
                            check.run_parent(evidence)
                self.assertIn('exit: ', (evidence / 'parent.log').read_text())

    def test_benchmark_requires_success_and_both_audits(self):
        good = (b'baseline, 20 rejected mutations and restored baseline passed\n'
                b'benchmark streams audited and mutation controls passed\n')
        for code, output in ((1, good), (0, good.splitlines(keepends=True)[0]),
                             (0, good.splitlines(keepends=True)[1])):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    with self.assertRaises(ValueError):
                        check.run_benchmark(Path(tmp))
                self.assertIn(f'exit: {code}', (Path(tmp) / 'benchmark.log').read_text())
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, good)) as run:
                with self.assertRaises(FileNotFoundError):
                    check.run_benchmark(Path(tmp))
                self.assertEqual(run.call_args.args[0][-1], str(Path(tmp) / 'benchmark-artifacts'))

    def test_benchmark_rejects_truncation_aliases_stale_logs_and_diagnostics(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ('true', 'false'):
                (root / (name + '.log')).write_text(f'device {name} 1920 1080 Apple M4\n')
                (root / (name + '.err')).touch()
            (root / 'report.json').write_text('{}')
            with self.assertRaisesRegex(ValueError, 'truncated'):
                check.audit_benchmark(root, 0)
            with self.assertRaisesRegex(ValueError, 'true.log'):
                check.audit_benchmark(root, 2**63)
            (root / 'false.err').write_text('validation warning')
            with self.assertRaisesRegex(ValueError, 'false.err'):
                check.audit_benchmark(root, 0)
            (root / 'false.err').unlink()
            os.link(root / 'true.err', root / 'false.err')
            with self.assertRaisesRegex(ValueError, 'true.err'):
                check.audit_benchmark(root, 0)

    def test_mutations_require_success_and_precise_restored_summary(self):
        good = (b'definition audit ok: pixel_buffer/pass/PassLifetime.lean ok\n'
                b'parent-window exact mismatch and restored baseline verified\n'
                b'source-origin exact mismatch and restored baseline verified\n'
                b'visible-retry exact mismatch and restored baseline verified\n'
                b'Lean takeEnd: no_double_end and balanced rejected, restored proof passed\n'
                b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n')
        for code, output in ((1, good), (0, good.replace(b'23 retained', b'22 retained')),
                             (0, good.replace(b'visible-retry', b'unrelated')),
                             (0, good.replace(b'no_double_end', b'unrelated')),
                             (0, good.replace(b'restored', b'failed')),
                             (0, good.splitlines(keepends=True)[1])):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    with self.assertRaises(ValueError):
                        check.run_mutations(Path(tmp))
                self.assertIn(f'exit: {code}', (Path(tmp) / 'mutations.log').read_text())
        restored = (b'restore exact mismatch and restored pixels verified\n'
                    b'order exact mismatch and restored pixels verified\n'
                    b'overlap exact mismatch and restored pixels verified\n')
        for code, output in ((0, restored), (1, restored), (0, restored.splitlines()[0]),
                             (0, restored.splitlines()[1]), (0, restored.rsplit(b'overlap', 1)[0])):
            with tempfile.TemporaryDirectory() as tmp:
                results = [subprocess.CompletedProcess([], 0, good),
                           subprocess.CompletedProcess([], code, output)]
                with mock.patch.object(check.subprocess, 'run', side_effect=results) as run:
                    if code == 0 and output == restored:
                        self.assertEqual(check.run_mutations(Path(tmp)), 'mutations.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_mutations(Path(tmp))
                    self.assertIn('--mutations-only', run.call_args_list[0].args[0])
                    self.assertIn('controls', run.call_args_list[1].args[0])

    def test_native_requires_build_and_readback_success(self):
        good = b'debug run exit=0\nspeed run exit=0\nnative debug and speed verified\n'
        for code, output in ((0, good), (1, good), (0, good.replace(b'speed run exit=0', b'')),
                             (0, good.replace(b'debug run exit=0', b'')), (0, b'Unavailable')):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.CompletedProcess([], code, output)
                with mock.patch.object(check.subprocess, 'run', return_value=result) as run:
                    if code == 0 and output == good:
                        self.assertEqual(check.run_native(Path(tmp)), 'native.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_native(Path(tmp))
                    self.assertIn('pixel_buffer/pass/native_controls.py', run.call_args.args[0])
                self.assertIn(f'exit: {code}', (Path(tmp) / 'native.log').read_text())

    PRIVATE_OK = (b'Memory tracking is enabled.\nStarting test runner inline\n'
                  b'Metal API Validation Enabled\nMetal GPU Validation Enabled\n'
                  b'PASS_CASE pre_issue_sibling\nPASS_CASE open_nil_descriptor\nPASS_CASE open_attachment_mismatch\nPASS_CASE open_nil_encoder\nPASS_CASE open_foreign_encoder\nPASS_CASE capability_zero_observation\nPASS_CASE exit_damage_callbacks\nPASS_CASE empty_parent_precedence\nPASS_CASE simultaneous_observe_faults\nPASS_CASE serial_exhaustion\n'
                  b'Finished 1 test in 1ms. The test was successful.\n')

    # `odin test gpu` runs every declared test: three today, in the plural grammar.
    GPU_OK = (b'Memory tracking is enabled.\n'
              b'Finished 3 tests in 1ms. All tests were successful.\n')
    # The output of the earlier one-test package must no longer pass.
    GPU_STALE = (b'Memory tracking is enabled.\n'
                 b'Finished 1 test in 1ms. The test was successful.\n')

    def test_private_output_is_exact(self):
        good = self.PRIVATE_OK.decode()
        check.private_output(good)
        for bad in (good + good, good.replace('PASS_CASE', 'missing'),
                    good + 'PASS_CASE unexpected\n', good + 'skipped', good + '[ERROR]'):
            with self.assertRaises(ValueError):
                check.private_output(bad)

    def test_private_source_restores_idle_before_real_cases(self):
        source = (check.ROOT / 'pixel_buffer/pass_test.odin').read_text(encoding='utf-8')
        synthetic = source.rfind('pass_state = {phase = .Body, active_serial = 10}')
        restored = source.find('\t\tpass_state = saved\n\t\tpass_cell = 0\n\t\tscope = {}')
        first_real = source.find('\t\tpass_opening_failure_cases(t)')
        self.assertNotEqual(synthetic, -1)
        self.assertNotEqual(restored, -1)
        self.assertNotEqual(first_real, -1)
        self.assertLess(synthetic, restored)
        self.assertLess(restored, first_real)
        case = source.split('pass_simultaneous_case :: proc', 1)[1].split('\n}', 1)[0]
        # Each observe-fault pass discards its command explicitly before the
        # next begins; tickets are cancelled exactly once, after discard.
        self.assertEqual(case.count('gt.discard(&k)'), 1)
        self.assertEqual(case.count('cancel(&p, a.ticket)'), 1)
        self.assertEqual(case.count('cancel(&p, b.ticket)'), 1)
        self.assertLess(case.index('gt.discard(&k)'), case.index('cancel(&p, a.ticket)'))
        self.assertLess(case.index('src2 := '), case.index('alias_target(r, surf2'))
        self.assertIn('with_pass(r, gt.handle(&k2), alias_tex', case)
        # Seams live at the observe_draw predicate sites, not after its return.
        scoped = (check.ROOT / 'pixel_buffer/scoped_pass.odin').read_text(encoding='utf-8')
        pool = (check.ROOT / 'pixel_buffer/pool.odin').read_text(encoding='utf-8')
        self.assertNotIn('pass_force_observe_device', scoped + pool + source)
        for seam in ('pass_obs_device', 'pass_obs_phase', 'pass_obs_target'):
            self.assertIn(seam, pool)
        self.assertLess(pool.index('device_bad = device_bad || pass_obs_device'),
                        pool.index('if device_bad {return .Device}'))
        self.assertLess(pool.index('phase_bad = phase_bad || pass_obs_phase'),
                        pool.index('if phase_bad {return .Phase}'))
        self.assertLess(pool.index('extent_bad = extent_bad || pass_obs_target'),
                        pool.index('if extent_bad {return .Target}'))

    def test_review_findings_exit_damage_pool_reentry_and_inventories(self):
        # Findings 1, 3 and 4 of review.md. Each pin is source order/structure:
        # execution of these paths remains with the integrated verify run.
        source = (check.ROOT / 'pixel_buffer/pass_test.odin').read_text(encoding='utf-8')
        damage = source.split('damage_body :: proc', 1)[1].split('pass_exit_damage_cases :: proc', 1)[0]
        mode3 = damage.split('\tcase 3:', 1)[1].split('\tcase 4:', 1)[0]
        # Raw body byte 255 is returned directly after an Ok child, so
        # pass_body_exit normalization is the rejecting check; no child
        # latches first_error first via damage_paint. track_paint records
        # the call (ok_paint would leave Damage_Case.called false).
        self.assertIn('track_paint', mode3)
        self.assertIn('track_paint :: proc', source)
        self.assertIn('(^Damage_Case)(user).called = true', source)
        self.assertIn('return cast(Status)d.raw', mode3)
        self.assertNotIn('damage_paint', mode3)
        mode4 = damage.split('\tcase 4:', 1)[1].split('\tcase:', 1)[0]
        # Exit-only cell damage: one Ok child, then .Ok with no further
        # child call, so only pass_body_exit cell integrity can reject.
        self.assertIn('damage_paint', mode4)
        self.assertEqual(mode4.count('paint_in_pass('), 1)
        self.assertIn('return .Ok', mode4)
        self.assertIn('{3, 255, u8(Status.Input)}, {4, 0, u8(Status.Stale)}', source)
        self.assertIn('if entry[0] == 3 {want = .Input}', source)
        capability = source.split('capability_body :: proc', 1)[1].split('pass_capability_zero_case :: proc', 1)[0]
        self.assertIn('paint_in_pass(cell, id, c.other_r, ok_paint, nil) == .Owner', capability)
        self.assertIn('draw_region_in_pass(cell, id, c.other_r, nil, {}, .Straight, {})', capability)
        zero = source.split('pass_capability_zero_case :: proc', 1)[1].split('Damage_Case :: struct', 1)[0]
        self.assertIn('{.Idle, .Opening, .Body, .Painting, .Drawing, .Closing}', zero)
        self.assertIn('if phase == .Body {continue}', zero)
        self.assertIn('pass_native_observations == obs', zero)
        pool = (check.ROOT / 'pixel_buffer/pool.odin').read_text(encoding='utf-8')
        for proc in ('destroy :: proc', 'cancel :: proc'):
            segment = pool.split(proc, 1)[1].split('\n}\n', 1)[0]
            self.assertIn('tls_in_pool = true', segment, proc)
        here = Path(__file__).resolve().parent
        consumer = (here / 'readback/main.odin').read_text(encoding='utf-8')
        reentry = consumer.split('release_reentry :: proc', 1)[1].split('saved_allocator', 1)[0]
        self.assertIn('pb.with_pass(nil, nil, nil, {}, nil, nil) == .Busy', reentry)
        self.assertIn('for stage in 1 ..= 2', consumer)
        self.assertIn('p.release_stage = stage', consumer)
        self.assertIn('require(pb.cancel(&probe_pool, img.ticket) == .Ok)', consumer)
        self.assertIn('require(pb.destroy(&probe_pool) == .Ok)', consumer)
        self.assertIn('p.release_pool_ok', consumer)
        self.assertIn('require(pb.destroy(&probe_pool) == .Busy)', consumer)
        self.assertIn('require(!p.released_during_destroy)', consumer)
        self.assertIn('case 2: p.released_during_destroy = true', reentry)
        self.assertIn('require(pb.destroy(&pool3) == .Ok)\n\t\trequire(reentry_probed && reentry_result == .Busy)', consumer)
        self.assertIn('p.released_during_destroy', consumer)
        # Stage 2: apply_destroy rejects Busy while the slot is live, so
        # destroy cannot be the releasing operation. The probe pins the
        # refusal, the unfired callback, and the following cancel firing.
        stage2 = consumer.split('if stage == 1 {', 1)[1].split('\t\t\t} else {', 1)[1].split('\t\t\t}\n\t\t\tdelete(mem)', 1)[0]
        self.assertIn('require(pb.destroy(&probe_pool) == .Busy)', stage2)
        self.assertIn('require(!p.released_during_destroy)', stage2)
        self.assertIn('p.release_stage = 1', stage2)
        self.assertIn('require(pb.cancel(&probe_pool, img.ticket) == .Ok)', stage2)
        self.assertIn('require(p.release_pool_ok)', stage2)
        self.assertIn('require(pb.destroy(&probe_pool) == .Ok)', stage2)
        self.assertIn('bad_target(p.r, 6)', consumer)
        self.assertIn('buffered->buffer() != nil', consumer)
        fixture = (here / 'readback/source.odin').read_text(encoding='utf-8')
        self.assertIn('if kind == 6 {', fixture)
        self.assertIn('tex->buffer() != nil', fixture)
        self.assertIn('lifetime/scoped_clip_vector', boundaries.PACKAGES)
        self.assertIn('lifetime/scoped_pool_consumer', boundaries.PACKAGES)
        for symbol in ('pass_native_observations', 'pass_open_nil_descriptor',
                       'pass_open_attachment_mismatch', 'pass_open_nil_encoder',
                       'pass_open_foreign_encoder', 'pass_paint_command_not_ready',
                       'pass_obs_device', 'pass_obs_phase', 'pass_obs_target'):
            self.assertIn(symbol, boundaries.PRIVATE)
        decisions = (check.ROOT / 'pixel_buffer/decisions/decisions.odin').read_text(encoding='utf-8')
        self.assertIn('u64(t.slot) >= u64(MAX_SLOTS)', decisions)
        oracle = (here / 'lifetime/OracleScopedClip.lean').read_text(encoding='utf-8')
        self.assertIn('c.slot ≥ 16 ∨ c.cap ≤ c.slot', oracle)
        vector = (here / 'lifetime/scoped_clip_vector/main.odin').read_text(encoding='utf-8')
        self.assertNotIn('if cap == 17 && slot == 16 {continue}', vector)
        verifier = (here / 'lifetime/verify_scoped_clip.py').read_text(encoding='utf-8')
        self.assertIn('EXPECTED_CASES = 658', verifier)
        gate_text = (here / 'check.py').read_text(encoding='utf-8')
        self.assertIn(r"r'^debug 658 scoped-clip vectors matched$'", gate_text)
        self.assertNotIn(r'debug \d+ scoped-clip', gate_text)
        # Native fixture totals: 256 matrix + 256 legacy background + 9 run
        # modes + 2 mode-6 alias scopes = 523 encoder begins/ends. The
        # fixture, its auditor and the auditor's fixture must agree exactly;
        # a one-sided edit (the stale 521 failure) fails here without Metal.
        self.assertIn('expected := 2*256 + 9 + 2', consumer)
        self.assertIn('require(c.encoder_begins == u64(expected) && c.encoder_ends == u64(expected))', consumer)
        self.assertIn('balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0', consumer)
        self.assertIn('scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands', consumer)
        self.assertNotIn('importer=521', consumer)
        scoped = (check.ROOT / 'pixel_buffer/scoped_pass.odin').read_text(encoding='utf-8')
        opening = scoped.split('pass_open :: proc', 1)[1].split('with_pass :: proc', 1)[0]
        self.assertLess(opening.index('scope.enc = gpu.begin_overlay(cmd, desc)'),
                        opening.index('bump(&totals.encoder_begins)'))
        controls_text = (here / 'native_controls.py').read_text(encoding='utf-8')
        self.assertIn("'balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0'", controls_text)
        self.assertIn("'scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands'", controls_text)
        self.assertNotIn('importer=521', controls_text)
        native_test = (here / 'test_native_controls.py').read_text(encoding='utf-8')
        self.assertIn('balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0\\n', native_test)
        self.assertIn('scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands\\n', native_test)

    def test_speed_requires_optimized_tracked_successful_nonzero_tests(self):
        good = (b'Memory tracking is enabled.\n'
                b'Finished 47 tests in 1ms. All tests were successful.\n')
        for code, output in ((1, good),
                             (0, good.replace(b'Memory tracking is enabled.', b'tracking off')),
                             (0, good.replace(b'47 tests', b'0 tests')),
                             (0, good.replace(b'All tests were successful.', b'failed.'))):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    with self.assertRaises(ValueError):
                        check.run_speed(Path(tmp))
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0, good),
                    subprocess.CompletedProcess([], 0, self.GPU_OK), subprocess.CompletedProcess([], 0, self.PRIVATE_OK)]) as run:
                self.assertEqual(check.run_speed(Path(tmp)), 'speed.log')
                self.assertIn('-o:speed', run.call_args.args[0])
                self.assertIn('-define:ODIN_TEST_TRACK_MEMORY=true', run.call_args.args[0])
                self.assertIn('exit: 0', (Path(tmp) / 'speed.log').read_text())
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0, good),
                    subprocess.CompletedProcess([], 0, self.GPU_STALE)]):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_speed(Path(tmp))
    def test_debug_requires_tracked_nonzero_test_count_and_success(self):
        good = (b'Memory tracking is enabled.\n'
                b'Finished 47 tests in 1ms. All tests were successful.\n')
        for output in (good.replace(b'Memory tracking is enabled.', b'tracking off'),
                       good.replace(b'47 tests', b'0 tests'),
                       good.replace(b'All tests were successful.', b'failed.')):
            with self.subTest(output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output)):
                    with self.assertRaises(ValueError):
                        check.run_debug(Path(tmp))
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0, good),
                    subprocess.CompletedProcess([], 0, self.GPU_OK), subprocess.CompletedProcess([], 0, self.PRIVATE_OK)]):
                self.assertEqual(check.run_debug(Path(tmp)), 'debug.log')
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0, good),
                    subprocess.CompletedProcess([], 0, self.GPU_STALE)]):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_debug(Path(tmp))

    def test_replay_requires_both_summaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = [subprocess.CompletedProcess([], 0, b'scope replay passed in debug and speed\nborrowTest step 12 stale serial rejected and restored\n'),
                       subprocess.CompletedProcess([], 0, b'incomplete\n')]
            with mock.patch.object(check.subprocess, 'run', side_effect=results):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_replay(Path(tmp))

    def test_replay_requires_scoped_summary(self):
        with tempfile.TemporaryDirectory() as tmp:
            outputs = [b'scope replay passed in debug and speed\nborrowTest step 12 stale serial rejected and restored\n',
                       b'pool replay passed in debug and speed\n', b'incomplete\n']
            results = [subprocess.CompletedProcess([], 0, output) for output in outputs]
            with mock.patch.object(check.subprocess, 'run', side_effect=results):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_replay(Path(tmp))

    def test_execution_and_audit(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'proof ok\n')) as run:
                self.assertEqual(check.run_stage(evidence, 'lean', [(['tool', 'proof'], [r'^proof ok$'])]), 'lean.log')
                self.assertEqual(run.call_args.kwargs['cwd'], check.ROOT)
            self.assertIn('exit: 0', (evidence / 'lean.log').read_text())

    def test_nonzero_and_missing_output_fail_with_log(self):
        for code, output in ((1, b'proof ok\n'), (0, b'wrong\n')):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    with self.assertRaises(ValueError):
                        check.run_stage(Path(tmp), 'lean', [(['tool'], [r'^proof ok$'])])
                self.assertIn(f'exit: {code}', (Path(tmp) / 'lean.log').read_text())

    def test_vector_requires_each_build_and_mutation(self):
        good = (b'definition audit ok: pixel_buffer/pass/PassLifetime.lean (ok)\n'
                b'debug 48300 lifetime vectors matched\nspeed 48300 lifetime vectors matched\n'
                b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n'
                b'debug 658 scoped-clip vectors matched\nspeed 658 scoped-clip vectors matched\n')
        for omitted in (b'debug 48300 lifetime vectors matched\n',
                        b'speed 48300 lifetime vectors matched\n',
                        b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n',
                        b'debug 658 scoped-clip vectors matched\n',
                        b'speed 658 scoped-clip vectors matched\n'):
            with self.subTest(omitted=omitted), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, good.replace(omitted, b''))):
                    with self.assertRaises(ValueError):
                        check.run_vectors(Path(tmp))
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, good)):
                check.run_vectors(Path(tmp))

    def test_missing_tool_is_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(check.subprocess, 'run', side_effect=FileNotFoundError('tool')):
                with self.assertRaisesRegex(ValueError, 'lean toolchain not found'):
                    check.run_lean(Path(tmp))
            self.assertFalse((Path(tmp) / 'lean.log').exists())

    def test_lean_sets_toolchain_and_audits_both_models(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lean_dir = root / 'lean4'
            (lean_dir / 'bin').mkdir(parents=True)
            (lean_dir / 'bin' / 'lean').write_text('lean')
            evidence = root / 'evidence'
            evidence.mkdir()
            def fake(command, **kwargs):
                if 'where' in command:
                    return subprocess.CompletedProcess(command, 0, (str(lean_dir) + '\n').encode())
                path = command[-1]
                if 'prove' in command:
                    out = f'axiom audit ok: {path} (3 declarations, 2 theorems, only propext/Classical.choice/Quot.sound)\n'
                else:
                    out = f'definition audit ok: {path} (3 declarations, only propext/Classical.choice/Quot.sound)\n'
                return subprocess.CompletedProcess(command, 0, out.encode())
            with mock.patch.object(check.subprocess, 'run', side_effect=fake), \
                 mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop('RAVEN_TOOL_LEAN', None)
                self.assertEqual(check.run_lean(evidence), 'lean.log')
                self.assertEqual(os.environ.get('RAVEN_TOOL_LEAN'), str(lean_dir / 'bin' / 'lean'))
            self.assertEqual((evidence / 'lean.log').read_text().count('exit: 0'), 4)


    def test_readback_native_imports_stay_in_source_fixture(self):
        # Regression for the deps failure in pixel-pass.p46pfyv0: mode 6 put a
        # direct vendor:darwin/Metal import in the public consumer main.odin.
        boundaries.check_imports()
        here = Path(__file__).resolve().parent
        pattern = r'(?mi)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc))'
        for rel in ('probe/main.odin', 'benchmark/main.odin', 'readback/main.odin',
                    'readback/matrix.odin'):
            self.assertIsNone(re.search(pattern, (here / rel).read_text(encoding='utf-8')), rel)
        fixture = (here / 'readback/source.odin').read_text(encoding='utf-8')
        self.assertIn('import MTL "vendor:darwin/Metal"', fixture)
        self.assertIn('bad_target :: proc(r: ^gpu.Renderer, kind: int)', fixture)
        self.assertIn('bad_target_view :: proc(r: ^gpu.Renderer)', fixture)
        consumer = (here / 'readback/main.odin').read_text(encoding='utf-8')
        self.assertIn('for kind in 0 ..< 5', consumer)
        self.assertIn('bad_target(p.r, kind)', consumer)
        self.assertIn('bad_target_view(p.r)', consumer)
        self.assertNotIn('newTextureWithDescriptor', consumer)
        self.assertNotIn('newTextureViewWithPixelFormat', consumer)
        # The gate must not be vacuous: a native import in a consumer file fails.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel in ('probe', 'benchmark', 'readback'):
                (root / rel).mkdir()
                (root / rel / 'main.odin').write_text('package main\n')
            (root / 'readback' / 'main.odin').write_text(
                'package main\nimport MTL "vendor:darwin/Metal"\n')
            with mock.patch.object(boundaries, 'HERE', root):
                with self.assertRaisesRegex(ValueError, 'native import outside source fixture'):
                    boundaries.check_imports()


if __name__ == '__main__':
    unittest.main()
