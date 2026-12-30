"""Negative controls for the pass verification entry point."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
try:
    from raven_paths import benchmark_path, evidence_path
finally:
    sys.path.pop(0)
spec = importlib.util.spec_from_file_location('pass_check', HERE / 'check.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
# check.py is a release check: the entry processes these tests start run in that setting.
os.environ[check.check_modes.VARIABLE] = "1"


class PublicationTests(unittest.TestCase):
    def test_publication_requires_fresh_complete_distinct_logs(self):
        from unittest.mock import patch
        import json
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            evidence = Path(tmp)
            started = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (evidence / value).write_text('exit: 0\n')
            with patch.object(check, 'audit_source_snapshot'):
                with self.assertRaises(ValueError):
                    check.publish_manifest(evidence, dict(list(stages.items())[1:]), started, time.time_ns())
                stale = evidence / stages['lean']
                os.utime(stale, ns=(started - 1, started - 1))
                with self.assertRaises(ValueError):
                    check.publish_manifest(evidence, stages, started, time.time_ns())
                stale.write_text('exit: 0\n')
                check.publish_manifest(evidence, stages, started, time.time_ns())
                self.assertEqual(json.loads((evidence / 'manifest.json').read_text()),
                                 {'complete': True, 'failures': [], 'skipped': [], 'stages': stages})
                with self.assertRaises(FileExistsError):
                    check.publish_manifest(evidence, stages, started, time.time_ns())
                self.assertFalse((evidence / 'manifest.partial').exists())

    def test_publication_preserves_existing_partial_and_rejects_changed_sources(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            evidence = Path(tmp)
            started = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (evidence / value).write_text('exit: 0\n')
            with patch.object(check, 'audit_source_snapshot', side_effect=ValueError('changed')):
                with self.assertRaises(ValueError):
                    check.publish_manifest(evidence, stages, started, time.time_ns())
            partial = evidence / 'manifest.partial'
            partial.write_text('existing')
            with patch.object(check, 'audit_source_snapshot'):
                with self.assertRaises(FileExistsError):
                    check.publish_manifest(evidence, stages, started, time.time_ns())
            self.assertEqual(partial.read_text(), 'existing')
            self.assertFalse((evidence / 'manifest.json').exists())


class DependencyRunnerTests(unittest.TestCase):
    def test_main_publishes_after_parent_and_render_audits(self):
        from unittest.mock import patch
        from contextlib import redirect_stderr
        import io
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            names = ('run_lean', 'run_vectors', 'run_quint', 'run_two_pool_witness', 'run_scoped_pool_witness', 'run_scoped_empty', 'run_scoped_edges', 'run_scoped_shared', 'run_scoped_peer', 'run_scoped_pressure', 'run_scoped_discard', 'run_scoped_rollback', 'run_scoped_reuse', 'run_scoped_submitted', 'run_scoped_immediate', 'run_scoped_random', 'run_scoped_two_pool_random', 'run_two_pool_random', 'run_replay', 'run_python_tests',
                     'run_debug', 'run_speed', 'run_deps', 'run_native',
                     'run_mutations', 'run_benchmark', 'run_parent')
            from contextlib import ExitStack
            with ExitStack() as stack:
                mocks = [stack.enter_context(patch.object(check, name)) for name in names]
                stack.enter_context(patch.object(check, 'run_provenance'))
                stack.enter_context(patch.object(check, 'audit_source_snapshot'))
                stack.enter_context(patch.object(check, 'validate_runner_log', side_effect=lambda evidence, name, value, started: name + '.log'))
                stack.enter_context(patch.object(check, 'validate_stage_logs'))
                stack.enter_context(patch.dict(os.environ, GEKKO_PASS_EVIDENCE=tmp))
                stack.enter_context(redirect_stderr(io.StringIO()))
                audit = stack.enter_context(patch.object(check, 'audit_render_results'))
                self.assertEqual(check.main(), 0)
            for runner in mocks:
                runner.assert_called_once_with(Path(tmp).resolve())
            self.assertEqual(audit.call_count, 2)
            manifest = check.json.loads((Path(tmp) / 'manifest.json').read_text())
            self.assertEqual(set(manifest['stages']), set(check.STAGES))
            self.assertTrue(manifest['complete'])

    def test_closures_and_failure_controls(self):
        from unittest.mock import patch
        outputs = [b'pixel_buffer/decisions\n',
                   b'pixel_buffer/decisions\npixel_buffer/pass/lifetime/pool_replay\n'
                   b'vendor/raven/quint-odin\n',
                   b'Scoped pass closures, linked libraries and private names verified\n']
        class Result:
            returncode = 0
            stdout = b''
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            calls = []
            def fake(command, **kwargs):
                calls.append(command)
                result = Result()
                result.stdout = outputs[len(calls) - 1]
                return result
            with patch.object(check.subprocess, 'run', side_effect=fake):
                self.assertEqual(check.run_deps(Path(tmp)), 'deps.log')
            self.assertEqual(len(calls), 3)
            self.assertEqual(calls[2][-1], 'pixel_buffer/pass/boundaries.py')
            self.assertIn('--forbid-tests-under', calls[0])
            self.assertIn('metal', calls[1])
        for code, output, error in ((0, b'no closure\n', 'missing audited output'),
                                    (1, outputs[0], 'exited 1')):
            with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
                result = Result()
                result.returncode, result.stdout = code, output
                with patch.object(check.subprocess, 'run', return_value=result):
                    with self.assertRaisesRegex(ValueError, error):
                        check.run_deps(Path(tmp))
                self.assertIn(f'exit: {code}', (Path(tmp) / 'deps.log').read_text())


class ReplayRunnerTests(unittest.TestCase):
    def test_requires_success_summary_and_zero_exit(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            class Result:
                returncode = 0
                stdout = b'scope replay incomplete\n'
            with patch.object(check.subprocess, 'run', return_value=Result()):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_replay(Path(tmp))
            self.assertIn('exit: 0', (Path(tmp) / 'replay.log').read_text())

        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            Result.returncode = 3
            Result.stdout = b'scope replay passed in debug and speed\nborrowTest step 12 stale serial rejected and restored\n'
            with patch.object(check.subprocess, 'run', return_value=Result()):
                with self.assertRaisesRegex(ValueError, 'exited 3'):
                    check.run_replay(Path(tmp))
            self.assertIn('exit: 3', (Path(tmp) / 'replay.log').read_text())


class ScopedPoolWitnessTests(unittest.TestCase):
    def test_both_builds_and_failure_controls(self):
        from unittest.mock import patch
        class Result:
            returncode = 0
            stdout = b''
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            calls = []
            def fake(command, **kwargs):
                calls.append(command)
                result = Result()
                if len(calls) % 2 == 0:
                    result.stdout = b'scoped pool production witness: 77 checks\n'
                return result
            with patch.object(check.subprocess, 'run', side_effect=fake):
                self.assertEqual(check.run_scoped_pool_witness(Path(tmp)), 'scoped-pool-witness.log')
            self.assertEqual(len(calls), 4)
            self.assertIn('-debug', calls[0])
            self.assertIn('-o:speed', calls[2])
            self.assertEqual((Path(tmp) / 'scoped-pool-witness.log').read_text().count('exit: 0'), 4)
        for code, output, error in ((0, b'missing checks\n', 'missing audited output'),
                                    (2, b'scoped pool production witness: 77 checks\n', 'exited 2')):
            with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
                results = [Result(), Result()]
                results[1].returncode, results[1].stdout = code, output
                with patch.object(check.subprocess, 'run', side_effect=results):
                    with self.assertRaisesRegex(ValueError, error):
                        check.run_scoped_pool_witness(Path(tmp))
                self.assertIn(f'exit: {code}', (Path(tmp) / 'scoped-pool-witness.log').read_text())


class QuintRunnerTests(unittest.TestCase):
    def test_inventory_and_missing_audit(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            calls = []
            def fake_run(command, **kwargs):
                calls.append(command)
                class Result:
                    returncode = 0
                    stdout = b'no tests executed\n'
                return Result()
            with patch.object(check.subprocess, 'run', side_effect=fake_run):
                with self.assertRaisesRegex(ValueError, 'missing audited output'):
                    check.run_quint(Path(tmp))
            self.assertEqual(len(calls), 2)
            self.assertIn('failureTest', calls[1][calls[1].index('--match') + 1])
            self.assertIn('no tests executed', (Path(tmp) / 'quint.log').read_text())

    def test_nonzero_result_fails(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            class Result:
                returncode = 7
                stdout = b'failure\n'
            with patch.object(check.subprocess, 'run', return_value=Result()):
                with self.assertRaisesRegex(ValueError, 'exited 7'):
                    check.run_quint(Path(tmp))
            self.assertIn('exit: 7', (Path(tmp) / 'quint.log').read_text())


class SourceFingerprintTests(unittest.TestCase):
    def test_rename_with_identical_contents_changes_fingerprint(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-source-') as tmp:
            root = Path(tmp)
            original = root / 'original.odin'
            original.write_bytes(b'package example\n')
            before = check.fingerprint_tree(root)
            original.rename(root / 'renamed.odin')
            after = check.fingerprint_tree(root)
            self.assertEqual(before['original.odin'], after['renamed.odin'])
            self.assertNotEqual(before, after)

    def test_detects_edits_additions_and_removals(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-source-') as tmp:
            root = Path(tmp)
            (root / 'nested').mkdir()
            source = root / 'nested' / 'source.odin'
            source.write_text('before')
            before = check.fingerprint_tree(root)
            self.assertEqual(list(before), ['nested/source.odin'])
            source.write_text('after')
            self.assertNotEqual(check.fingerprint_tree(root), before)
            source.write_text('before')
            extra = root / 'new'
            extra.write_text('new')
            self.assertNotEqual(check.fingerprint_tree(root), before)
            extra.unlink()
            self.assertEqual(check.fingerprint_tree(root), before)
            source.unlink()
            self.assertNotEqual(check.fingerprint_tree(root), before)

    def test_rejects_symlinks_and_non_directory_root(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-source-') as tmp:
            root = Path(tmp)
            source = root / 'source'
            source.write_text('content')
            with self.assertRaises(ValueError):
                check.fingerprint_tree(source)
            (root / 'alias').symlink_to(source)
            with self.assertRaises(ValueError):
                check.fingerprint_tree(root)

    def test_rejects_symlink_as_source_root(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-source-') as tmp:
            root = Path(tmp)
            target = root / 'target'
            target.mkdir()
            (target / 'source.odin').write_text('content')
            alias = root / 'alias'
            alias.symlink_to(target, target_is_directory=True)
            with self.assertRaises(ValueError):
                check.fingerprint_tree(alias)

    def test_rejects_special_files_without_reading_them(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-source-') as tmp:
            root = Path(tmp)
            (root / 'nested').mkdir()
            os.mkfifo(root / 'nested' / 'pipe')
            with self.assertRaises(ValueError):
                check.fingerprint_tree(root)


class StageLogTests(unittest.TestCase):
    def test_rejects_special_file_as_stage_log(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, stages, start, end)
            native = root / stages['native']
            native.unlink()
            os.mkfifo(native)
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, time.time_ns())

    def test_rejects_stage_log_hardlinked_outside_inventory(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, stages, start, end)
            os.link(root / stages['native'], root / 'unlisted.log')
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, end)

    def test_nested_stage_logs_are_accepted_and_empty_nested_log_is_rejected(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            (root / 'stages').mkdir()
            start = time.time_ns()
            stages = {name: 'stages/' + name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            check.validate_stage_logs(root, stages, start, time.time_ns())
            (root / stages['native']).write_text('')
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, time.time_ns())

    def test_rejects_extra_stage_even_with_valid_fresh_log(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            stages['extra'] = 'extra.log'
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, {k: v for k, v in stages.items() if k != 'extra'},
                                      start, end)
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, end)

    def test_rejects_reversed_window_and_non_string_paths(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, stages, start, end)
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, end, start - 1)
            for value in (None, 0, [], ''):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check.validate_stage_logs(root, dict(stages, native=value), start, end)

    def test_rejects_logs_newer_than_verification_window(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, stages, start, end)
            future = end + 10_000_000_000
            os.utime(root / stages['native'], ns=(future, future))
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, end)

    def test_rejects_duplicate_and_missing_logs_and_symlink_parent(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            duplicate = dict(stages, lean=stages['vectors'])
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, duplicate, start, end)
            missing = dict(stages, lean='missing.log')
            with self.assertRaises(OSError):
                check.validate_stage_logs(root, missing, start, end)
            nested = root / 'nested'
            nested.mkdir()
            (nested / 'lean.log').write_text('complete\n')
            (root / 'alias').symlink_to(nested, target_is_directory=True)
            linked = dict(stages, lean='alias/lean.log')
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, linked, start, time.time_ns())

    def test_inventory_paths_links_and_timestamps(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-logs-') as tmp:
            root = Path(tmp)
            start = time.time_ns()
            stages = {name: name + '.log' for name in check.STAGES}
            for value in stages.values():
                (root / value).write_text('complete\n')
            end = time.time_ns()
            check.validate_stage_logs(root, stages, start, end)
            bad = dict(stages)
            bad.pop('lean')
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, bad, start, end)
            for path in ('../outside', '/absolute', 'a//b', './lean.log', 'lean.log/'):
                bad = dict(stages, lean=path)
                with self.subTest(path=path), self.assertRaises(ValueError):
                    check.validate_stage_logs(root, bad, start, end)
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, end + 1, end + 2)
            original = root / stages['lean']
            original.unlink()
            original.symlink_to(root / stages['vectors'])
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, time.time_ns())
            original.unlink()
            os.link(root / stages['vectors'], original)
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, time.time_ns())
            original.unlink()
            original.touch()
            with self.assertRaises(ValueError):
                check.validate_stage_logs(root, stages, start, time.time_ns())


class EvidenceTests(unittest.TestCase):
    def test_benchmark_accepts_only_new_directories_under_raven(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            project = Path(tmp).resolve()
            home = project / "external drive"
            run = home / "run"
            run.mkdir(parents=True)
            local = project / ".raven"
            local.symlink_to(home, target_is_directory=True)
            (home / "alias").symlink_to(run, target_is_directory=True)
            leaf = "benchmark-artifacts"
            with patch("raven_paths.active_home", return_value=home):
                self.assertEqual(benchmark_path(project, str(run / leaf)), run / leaf)
                for bad in (local / "run" / leaf, home / leaf, home / "alias" / leaf,
                            home / "missing" / leaf, run / "other", project / leaf, home / ".." / leaf):
                    with self.assertRaises(ValueError):
                        benchmark_path(project, str(bad))
                (run / leaf).mkdir()
                with self.assertRaises(ValueError):
                    benchmark_path(project, str(run / leaf))

    def test_external_raven_root_and_nested_alias(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            project = Path(tmp).resolve()
            home = project / "external storage"
            run = home / "run"
            run.mkdir(parents=True)
            local = project / ".raven"
            local.symlink_to(home, target_is_directory=True)
            (home / "alias").symlink_to(run, target_is_directory=True)
            with patch("raven_paths.active_home", return_value=home):
                self.assertEqual(evidence_path(project, str(run)), run)
                for bad in (local / "run", home, home / "alias", home / "alias" / "child",
                            home / ".." / "outside"):
                    with self.assertRaises(ValueError):
                        evidence_path(project, str(bad))

    def test_missing_raven_link_does_not_rewrite_into_configured_home(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            project = Path(tmp).resolve()
            external = project / "external"
            external.mkdir()
            with patch("raven_paths.active_home", return_value=external):
                self.assertEqual(evidence_path(project, str(external/"run")), external/"run")
                with self.assertRaises(ValueError):
                    evidence_path(project, str(project/".raven"/"run"))

    def test_empty_environment_does_not_write_to_working_directory(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            env = dict(os.environ, GEKKO_PASS_EVIDENCE='')
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')],
                                    cwd=tmp, env=env, capture_output=True, text=True,
                                    check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('GEKKO_PASS_EVIDENCE is required', result.stderr)
            self.assertEqual(result.stdout, '')
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_missing_environment_does_not_write_to_working_directory(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            env = dict(os.environ)
            env.pop('GEKKO_PASS_EVIDENCE', None)
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')],
                                    cwd=tmp, env=env, capture_output=True, text=True,
                                    check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('GEKKO_PASS_EVIDENCE is required', result.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_rejects_sibling_with_raven_prefix(self):
        with tempfile.TemporaryDirectory(dir=check.ROOT, prefix='.raven-sibling-') as tmp:
            with self.assertRaises(ValueError):
                check.validate_evidence(tmp)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_sibling_prefix_is_rejected_by_entry_point(self):
        with tempfile.TemporaryDirectory(dir=check.ROOT, prefix='.raven-sibling-') as tmp:
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=tmp)
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')],
                                    env=env, capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('strictly under Raven home', result.stderr)
            self.assertEqual(result.stdout, '')
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_rejects_missing_relative_and_outside_paths(self):
        for value in ('', 'relative', '/private/tmp', str(raven_output.home())):
            with self.subTest(value=value), self.assertRaises(ValueError):
                check.validate_evidence(value)

    def test_rejects_nonempty_and_symlink_components(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            (base / 'file').write_text('x')
            with self.assertRaises(ValueError):
                check.validate_evidence(str(base))
            empty = base / 'empty'
            empty.mkdir()
            alias = base / 'alias'
            alias.symlink_to(empty, target_is_directory=True)
            with self.assertRaises(ValueError):
                check.validate_evidence(str(alias))
            with self.assertRaises(ValueError):
                check.validate_evidence(str(base) + '/./empty')

    def test_requires_existing_empty_directory(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            self.assertEqual(check.validate_evidence(str(base)), base.resolve())
            with self.assertRaises(ValueError):
                check.validate_evidence(str(base / 'missing'))
            file = base / 'regular-file'
            file.write_text('x')
            with self.assertRaises(ValueError):
                check.validate_evidence(str(file))

    def test_rejects_parent_traversal_and_dangling_symlink(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            (base / 'dangling').symlink_to(base / 'missing', target_is_directory=True)
            for value in (str(base / 'dangling'), str(base) + '/../' + base.name):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check.validate_evidence(value)

    def test_rejects_symlink_ancestor_without_touching_target(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            target = base / 'target'
            target.mkdir()
            evidence = target / 'evidence'
            evidence.mkdir()
            alias = base / 'alias'
            alias.symlink_to(target, target_is_directory=True)
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=str(alias / 'evidence'))
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('symlink component', result.stderr)
            self.assertEqual(list(evidence.iterdir()), [])

    def test_rejects_symlink_evidence_without_touching_target(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            target = base / 'target'
            target.mkdir()
            alias = base / 'evidence'
            alias.symlink_to(target, target_is_directory=True)
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=str(alias))
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('symlink component', result.stderr)
            self.assertEqual(result.stdout, '')
            self.assertTrue(alias.is_symlink())
            self.assertEqual(list(target.iterdir()), [])

    def test_rejects_lexical_path_aliases(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            for value in (tmp + '/', tmp.replace('/', '//', 1), '/' + tmp):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check.validate_evidence(value)

    def test_rejected_nonempty_directory_is_not_modified(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            sentinel = Path(tmp) / 'manifest.json'
            sentinel.write_text('existing evidence\n', encoding='utf-8')
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=tmp)
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('existing empty directory', result.stderr)
            self.assertEqual(sentinel.read_text(encoding='utf-8'), 'existing evidence\n')
            self.assertEqual(list(Path(tmp).iterdir()), [sentinel])

    def test_hidden_dangling_symlink_makes_evidence_nonempty(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            sentinel = Path(tmp) / '.dangling'
            sentinel.symlink_to(Path(tmp) / 'missing')
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=tmp)
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('existing empty directory', result.stderr)
            self.assertTrue(sentinel.is_symlink())
            self.assertEqual(list(Path(tmp).iterdir()), [sentinel])

    def test_regular_file_ancestor_is_rejected_without_modification(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            sentinel = Path(tmp) / 'file'
            sentinel.write_text('preserve me\n', encoding='utf-8')
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=str(sentinel / 'evidence'))
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('existing empty directory', result.stderr)
            self.assertEqual(sentinel.read_text(encoding='utf-8'), 'preserve me\n')
            self.assertEqual(list(Path(tmp).iterdir()), [sentinel])

    def test_regular_file_evidence_is_rejected_without_modification(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            sentinel = Path(tmp) / 'evidence'
            sentinel.write_bytes(b'preserve evidence\n')
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=str(sentinel))
            result = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('existing empty directory', result.stderr)
            self.assertEqual(result.stdout, '')
            self.assertEqual(sentinel.read_bytes(), b'preserve evidence\n')
            self.assertEqual(list(Path(tmp).iterdir()), [sentinel])

    def test_fresh_evidence_is_independent_of_working_directory(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home(), prefix='pass-gate-test-') as tmp:
            base = Path(tmp)
            evidence = base / 'evidence'
            evidence.mkdir()
            cwd = base / 'cwd'
            cwd.mkdir()
            env = dict(os.environ, GEKKO_PASS_EVIDENCE=str(evidence))
            # Stub expensive stages in the child; this test checks path handling,
            # fail-closed output, and the working directory, not stage execution.
            child = '''import importlib.util, sys
s = importlib.util.spec_from_file_location("pass_check", sys.argv[1])
m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
m.run_provenance = lambda evidence: "provenance.log"
m.audit_source_snapshot = lambda evidence: None
m.validate_runner_log = lambda evidence, name, value, started: value if name == "provenance" else (_ for _ in ()).throw(ValueError(name + " returned an invalid log path"))
for name in ("run_lean", "run_vectors", "run_quint", "run_two_pool_witness",
             "run_scoped_pool_witness", "run_scoped_empty", "run_scoped_edges", "run_scoped_random",
             "run_two_pool_random", "run_replay", "run_python_tests", "run_debug", "run_speed",
             "run_deps", "run_native", "run_mutations", "run_benchmark", "run_parent"):
    setattr(m, name, lambda evidence: None)
sys.exit(m.main())'''
            result = subprocess.run([sys.executable, '-B', '-c', child, str(HERE / 'check.py')],
                                    cwd=cwd, env=env, capture_output=True, text=True,
                                    check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn('lean returned an invalid log path', result.stderr)
            self.assertNotIn('Stage failures:', result.stderr)
            self.assertFalse((evidence / 'manifest.json').exists())
            self.assertEqual(result.stdout, '')
            self.assertEqual(list(cwd.iterdir()), [])
            self.assertEqual({p.name for p in evidence.iterdir()}, {'incomplete.log'})
            self.assertIn((evidence / 'incomplete.log').read_text(encoding='utf-8'), result.stderr)
            # Retry the exact same incomplete directory, without another expensive
            # first run. Reject before writing or launching any verification stage.
            before = {p.name: p.stat().st_mtime_ns for p in evidence.iterdir()}
            second = subprocess.run([sys.executable, '-B', str(HERE / 'check.py')],
                                    env=env, capture_output=True, text=True, check=False)
            self.assertEqual(second.returncode, 1)
            self.assertIn('existing empty directory', second.stderr)
            self.assertIn((evidence / 'incomplete.log').read_text(encoding='utf-8'), result.stderr)
            self.assertEqual(before, {p.name: p.stat().st_mtime_ns for p in evidence.iterdir()})


if __name__ == '__main__':
    unittest.main()
