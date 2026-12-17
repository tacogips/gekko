"""Focused controls for stage execution and output auditing."""
import importlib.util
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location('pass_check', Path(__file__).with_name('check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class StageTests(unittest.TestCase):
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

    def test_main_runs_speed_and_still_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            stages = ('run_lean', 'run_vectors', 'run_quint', 'run_two_pool_witness', 'run_scoped_pool_witness', 'run_scoped_empty', 'run_scoped_edges', 'run_scoped_shared', 'run_scoped_random', 'run_two_pool_random', 'run_replay',
                      'run_debug', 'run_speed', 'run_deps', 'run_native', 'run_mutations',
                      'run_benchmark', 'run_parent')
            with mock.patch.object(check, 'validate_evidence', return_value=evidence):
                with mock.patch.multiple(check, **{name: mock.DEFAULT for name in stages}) as runners:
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
                                      for call in run.call_args_list], ['41', '42'])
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
        good = b'two-pool production replay passed 203 traces and 10047 transitions in debug and speed\n'
        for code, output, valid in ((0, good, True), (1, good, False),
                                    (0, good.replace(b'203 traces', b'202 traces'), False),
                                    (0, good.replace(b'10047', b'10032'), False),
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
            for name in ('crossPoolTest', 'independentRetirementTest', 'peerInitRollbackTest'):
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
        for defect in ('none', 'exit', 'missing', 'incomplete', 'duplicate', 'source'):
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
                        name = stage + '.log'
                        (parent / name).write_text('success\n')
                        stages[stage] = name
                    if defect == 'duplicate':
                        stages['speed'] = stages['debug']
                    manifest = {'complete': defect != 'incomplete', 'skipped': [],
                                'failures': [], 'stages': stages}
                    if defect != 'missing':
                        (parent / 'manifest.json').write_text(json.dumps(manifest))
                    digest = hashlib.sha256(source.read_bytes()).hexdigest()
                    (parent / 'sources.json').write_text(json.dumps(
                        {'pixel_buffer/sample.odin': 'bad' if defect == 'source' else digest}))
                    return subprocess.CompletedProcess(command, 1 if defect == 'exit' else 0, b'parent output\n')
                with mock.patch.object(check, 'ROOT', root), mock.patch.object(check.subprocess, 'run', side_effect=execute):
                    if defect == 'none':
                        self.assertEqual(check.run_parent(evidence), 'parent.log')
                    else:
                        with self.assertRaises(ValueError):
                            check.run_parent(evidence)
                self.assertIn('exit: ', (evidence / 'parent.log').read_text())

    def test_benchmark_requires_success_and_both_audits(self):
        good = (b'baseline, 16 rejected mutations and restored baseline passed\n'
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
                self.assertEqual(check.run_benchmark(Path(tmp)), 'benchmark.log')
                self.assertIn('pixel_buffer/pass/benchmark/run.sh', run.call_args.args[0])

    def test_mutations_require_success_and_precise_restored_summary(self):
        good = (b'definition audit ok: pixel_buffer/pass/PassLifetime.lean ok\n'
                b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n')
        for code, output in ((1, good), (0, good.replace(b'23 retained', b'22 retained')),
                             (0, good.replace(b'restored', b'failed')),
                             (0, good.splitlines(keepends=True)[1])):
            with self.subTest(code=code, output=output), tempfile.TemporaryDirectory() as tmp:
                with mock.patch.object(check.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)):
                    with self.assertRaises(ValueError):
                        check.run_mutations(Path(tmp))
                self.assertIn(f'exit: {code}', (Path(tmp) / 'mutations.log').read_text())
        restored = (b'restore exact mismatch and restored pixels verified\n'
                    b'order exact mismatch and restored pixels verified\n')
        for code, output in ((0, restored), (1, restored), (0, restored.splitlines()[0]),
                             (0, restored.splitlines()[1])):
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
                  b'PASS_CASE pre_issue_sibling\nFinished 1 test in 1ms. The test was successful.\n')

    def test_private_output_is_exact(self):
        good = self.PRIVATE_OK.decode()
        check.private_output(good)
        for bad in (good + good, good.replace('PASS_CASE', 'missing'),
                    good + 'PASS_CASE unexpected\n', good + 'skipped', good + '[ERROR]'):
            with self.assertRaises(ValueError):
                check.private_output(bad)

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
                    subprocess.CompletedProcess([], 0, self.PRIVATE_OK)]) as run:
                self.assertEqual(check.run_speed(Path(tmp)), 'speed.log')
                self.assertIn('-o:speed', run.call_args.args[0])
                self.assertIn('-define:ODIN_TEST_TRACK_MEMORY=true', run.call_args.args[0])
                self.assertIn('exit: 0', (Path(tmp) / 'speed.log').read_text())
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
                    subprocess.CompletedProcess([], 0, self.PRIVATE_OK)]):
                self.assertEqual(check.run_debug(Path(tmp)), 'debug.log')

    def test_replay_requires_both_summaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = [subprocess.CompletedProcess([], 0, b'scope replay passed in debug and speed\n'),
                       subprocess.CompletedProcess([], 0, b'incomplete\n')]
            with mock.patch.object(check.subprocess, 'run', side_effect=results):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_replay(Path(tmp))

    def test_replay_requires_scoped_summary(self):
        with tempfile.TemporaryDirectory() as tmp:
            outputs = [b'scope replay passed in debug and speed\n',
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
                b'none 48300 lifetime vectors matched\nspeed 48300 lifetime vectors matched\n'
                b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n')
        for omitted in (b'none 48300 lifetime vectors matched\n',
                        b'speed 48300 lifetime vectors matched\n',
                        b'23 retained end obligations detected and restored ' + b'a' * 64 + b'\n'):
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
                with self.assertRaises(ValueError):
                    check.run_lean(Path(tmp))
            self.assertIn('execution failed', (Path(tmp) / 'lean.log').read_text())


if __name__ == '__main__':
    unittest.main()
