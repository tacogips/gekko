import importlib.util
import signal
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

spec = importlib.util.spec_from_file_location('scene_check', Path(__file__).with_name('check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class TestLogBannerTests(unittest.TestCase):
    def test_replay_banners_preserve_diagnostics(self):
        for mode in ('debug', 'speed'):
            process = f'replay-{mode}'
            banner = f'2026-12-21 01:11:43.812 {process}[67071:52818028] Metal API Validation Enabled'
            pattern = check.banner_pattern(process)
            self.assertEqual(pattern.sub('', banner), '')
            for line in (banner.replace(process, 'smoke'), banner + ' extra',
                         banner + '\nMTLDebug validation error',
                         banner.replace('[67071:52818028]', '[bad]')):
                with self.subTest(mode=mode, line=line):
                    self.assertRegex(pattern.sub('', line), r'(?i)validation|mtldebug')
            self.assertIsNone(check.BANNER.search(banner))

    def test_consumer_banner_preserves_diagnostics(self):
        prefix = '2026-12-21 01:38:34.065 consumer-debug[28393:53111387] '
        pattern = check.banner_pattern('consumer-debug')
        banner = prefix + 'Metal API Validation Enabled'
        self.assertEqual(pattern.sub('', banner), '')
        for line in (banner + ' extra', banner + '\nMTLDebug validation error',
                     banner.replace('consumer-debug', 'other')):
            with self.subTest(line=line):
                self.assertRegex(pattern.sub('', line), r'(?i)validation|mtldebug')

    def test_consumer_gate_accepts_banner_and_rejects_diagnostic(self):
        banner = '2026-12-21 01:38:34.065 consumer-debug[28393:53111387] Metal API Validation Enabled\n'
        success = 'Finished 1 test. The test was successful.\n'
        for diagnostic in ('', 'MTLDebug validation error\n'):
            with self.subTest(diagnostic=diagnostic), tempfile.TemporaryDirectory(dir=raven_output.home().resolve()) as tmp:
                h = SimpleNamespace(evidence=Path(tmp), coverage={}, run=unittest.mock.Mock(
                    side_effect=[success, banner + 'CONSUMER ok checks=30\n' + diagnostic]))
                (h.evidence / 'bin').mkdir()
                with patch.object(check, 'MODES', {'debug': []}), patch.object(check, 'build_obj'), \
                     patch.object(check, 'build_exe', return_value='consumer'), \
                     patch.object(check, 'check_otool'), patch.object(check.Path, 'glob', side_effect=RuntimeError('consumer passed')):
                    if diagnostic:
                        with self.assertRaisesRegex(check.Gate, 'Metal validation diagnostics'):
                            check.gate_builds(h)
                    else:
                        with self.assertRaisesRegex(RuntimeError, 'consumer passed'):
                            check.gate_builds(h)

    def test_test_executable_banner_and_diagnostics(self):
        label = 'consumer-test-debug'
        prefix = '2026-12-21 01:28:59.080 consumer-test-debug[4716:52999373] '
        success = '\nFinished 1 test. The test was successful.\n'
        check.check_test_log(prefix + 'Metal API Validation Enabled' + success, 1, label)
        for line in (prefix.replace(label, 'other') + 'Metal API Validation Enabled',
                     prefix + 'Metal API Validation Enabled extra',
                     prefix + 'Metal API Validation Enabled\nMTLDebug validation error'):
            with self.subTest(line=line), self.assertRaises(check.Gate):
                check.check_test_log(line + success, 1, label)


    def test_test_process_name_is_literal_and_does_not_relax_smoke(self):
        label = 'control.case-baseline'
        prefix = '2026-12-21 01:28:59.080 '
        banner = 'Metal API Validation Enabled'
        success = '\nFinished 1 test. The test was successful.\n'
        line = prefix + label + '[4716:52999373] ' + banner
        check.check_test_log(line + success, 1, label)
        with self.assertRaises(check.Gate):
            check.check_test_log(line.replace('control.case', 'controlXcase') + success, 1, label)
        self.assertIsNone(check.BANNER.search(line))
        self.assertIsNotNone(check.BANNER.search(prefix + 'smoke[4716:52999373] ' + banner))


class SmokeEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=raven_output.home().resolve())
        root = Path(self.tmp.name)
        (root / 'logs').mkdir()
        self.h = SimpleNamespace(evidence=root, counter=0, env={}, commands=[], note_index=lambda line: None)
        self.addCleanup(self.tmp.cleanup)
        for key in ('P_PID', 'WEXITED', 'WNOHANG', 'WNOWAIT'):
            patcher = patch.object(check.os, key, 1, create=True)
            patcher.start()
            self.addCleanup(patcher.stop)

    import contextlib

    @contextlib.contextmanager
    def recorded_cleanup(self):
        """Record group kills, process waits and grace sleeps without real signals or delays."""
        events = []
        with patch.object(check.os, 'kill', side_effect=lambda *args: events.append(('kill',) + args)), \
             patch.object(check.os, 'killpg', side_effect=lambda *args: events.append(('killpg',) + args)), \
             patch.object(check.time, 'sleep', side_effect=lambda seconds: events.append(('sleep', seconds))):
            yield events

    def recording_process(self, events, status):
        return SimpleNamespace(pid=123, wait=lambda *args, **kwargs: events.append(('wait',)) or status)

    def assert_group_kill_wait_sleep(self, events):
        """Cleanup kills the group, reaps the leader, then waits the 5s native supervisor window."""
        self.assertEqual(events, [('killpg', 123, signal.SIGKILL), ('wait',), ('sleep', 5)])

    def assert_record(self, outcome, exit_status):
        record, = self.h.commands
        self.assertEqual(record['outcome'], outcome)
        self.assertEqual(record['exit'], exit_status)
        self.assertFalse(record['evidence_valid'])
        for key in ('log', 'result', 'launcher_log', 'preparation_log', 'stdout', 'stderr'):
            self.assertTrue(record[key])
        self.assertIn(f'--- EXIT {exit_status}', Path(record['log']).read_text())

    def test_spawn_error(self):
        with patch.object(check.subprocess, 'Popen', side_effect=OSError('spawn')):
            with self.assertRaises(OSError):
                check.run_smoke(self.h, 'exe', 'debug')
        self.assert_record('spawn or execution error', None)

    def test_malformed_result(self):
        exited = SimpleNamespace(si_pid=123, si_code=check.os.CLD_EXITED)
        with self.recorded_cleanup() as events:
            proc = self.recording_process(events, 7)
            with patch.object(check.subprocess, 'Popen', return_value=proc), patch.object(check.os, 'waitid', return_value=exited, create=True):
                with self.assertRaises(check.Gate):
                    check.run_smoke(self.h, 'exe', 'debug')
        self.assert_group_kill_wait_sleep(events)
        self.assert_record('missing or invalid evidence', 7)

    def test_timeout(self):
        proc = SimpleNamespace(pid=123, wait=lambda timeout=None: -9)
        with patch.object(check.subprocess, 'Popen', return_value=proc), patch.object(check.os, 'waitid', return_value=None, create=True), patch.object(check.os, 'kill') as kill, patch.object(check.os, 'killpg') as killpg, patch.object(check.time, 'sleep') as sleep, patch.object(check.time, 'monotonic', side_effect=[0, 1, 20, 31]):
            with self.assertRaisesRegex(check.Gate, 'gate timeout'):
                check.run_smoke(self.h, 'exe', 'debug', timeout=0)
        kill.assert_called_once_with(123, signal.SIGTERM)
        killpg.assert_called_once_with(123, signal.SIGKILL)
        self.assertEqual(sleep.call_args_list[-1], unittest.mock.call(5))
        self.assert_record('gate timeout', -9)

    def test_interrupt_during_wait(self):
        with self.recorded_cleanup() as events:
            proc = self.recording_process(events, -9)
            with patch.object(check.subprocess, 'Popen', return_value=proc), patch.object(check.os, 'waitid', side_effect=KeyboardInterrupt, create=True):
                with self.assertRaises(KeyboardInterrupt):
                    check.run_smoke(self.h, 'exe', 'debug')
        self.assert_group_kill_wait_sleep(events)
        self.assert_record('interrupted', -9)

    def test_execution_error_waits_for_native_cleanup(self):
        proc = SimpleNamespace(pid=123, wait=lambda timeout=None: -9)
        events = []
        def sleep(seconds):
            events.append(('sleep', seconds))
        with patch.object(check.subprocess, 'Popen', return_value=proc), patch.object(check.os, 'waitid', side_effect=OSError('wait failed'), create=True), patch.object(check.os, 'killpg', side_effect=lambda *args: events.append(('killpg', args))), patch.object(check.time, 'sleep', side_effect=sleep):
            with self.assertRaises(OSError):
                check.run_smoke(self.h, 'exe', 'debug')
        self.assertEqual(events, [('killpg', (123, signal.SIGKILL)), ('sleep', 5)])
        self.assertLess(next(i for i, event in enumerate(events) if event[0] == 'killpg'), events.index(('sleep', 5)))
        self.assert_record('spawn or execution error', -9)

    def test_denied_group_signal_still_records_failure(self):
        proc = SimpleNamespace(pid=123, wait=lambda timeout=None: -9)
        exited = SimpleNamespace(si_pid=123, si_code=check.os.CLD_EXITED)
        with patch.object(check.subprocess, 'Popen', return_value=proc), patch.object(check.os, 'waitid', return_value=exited, create=True), patch.object(check.os, 'killpg', side_effect=PermissionError('denied')) as killpg, patch.object(check.time, 'sleep') as sleep:
            with self.assertRaises(PermissionError):
                check.run_smoke(self.h, 'exe', 'debug')
        self.assertEqual(killpg.call_args_list, [unittest.mock.call(123, signal.SIGKILL)] * 2)
        sleep.assert_called_once_with(5)
        self.assert_record('spawn or execution error', -9)
        self.assertIn('cleanup signaling error', Path(self.h.commands[0]['log']).read_text())

    def test_signal_interrupt(self):
        proc = SimpleNamespace(pid=123, wait=lambda timeout=None: -9)
        handlers = {}
        def install(sig, handler):
            if callable(handler):
                handlers[sig] = handler
            return signal.SIG_DFL
        def launch(*args, **kwargs):
            handlers[signal.SIGTERM](signal.SIGTERM, None)
            return proc
        with patch.object(check.signal if hasattr(check, 'signal') else signal, 'signal', side_effect=install), patch.object(check.subprocess, 'Popen', side_effect=launch), patch.object(check.os, 'kill') as kill, patch.object(check.os, 'killpg') as killpg, patch.object(check.time, 'sleep') as sleep, patch.object(check.time, 'monotonic', side_effect=[0, 0, 11]):
            with self.assertRaises(SystemExit):
                check.run_smoke(self.h, 'exe', 'debug')
        kill.assert_called_once_with(123, signal.SIGTERM)
        killpg.assert_called_once_with(123, signal.SIGKILL)
        sleep.assert_called_once_with(5)
        self.assert_record('interrupted', -9)


if __name__ == '__main__':
    unittest.main()
