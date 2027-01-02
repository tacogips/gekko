"""Noninteractive checks for the smoke IPC decoder."""
import contextlib
import json
import errno
import struct
import stat
import subprocess
import sys
import socket
import time
import plistlib
import os
import re
import signal
import tempfile
from pathlib import Path

import background_smoke
import check
import smoke_bundle

from smoke_handshake import MAGIC, HandshakeError, accept_hello, native_clock
import unittest
from unittest import mock

from smoke_protocol import Decoder, ProtocolError, RESULT, MAX_CHUNK, MAX_OUTPUT

TOKEN = bytes(range(32))


def frame(kind, data):
    return bytes([kind]) + struct.pack('!I', len(data)) + data


def terminal(**kw):
    values = dict(token=TOKEN, reason=0, wait_kind=1, value=0, out=3, err=0, complete=3)
    values.update(kw)
    return frame(3, RESULT.pack(values['token'], values['reason'], values['wait_kind'],
                                values['value'], values['out'], values['err'], values['complete']))


class LauncherTests(unittest.TestCase):
    def test_contract_suite_cleans_nested_group_after_leader_exits(self):
        # Simulate an abruptly terminated suite with a separately grouped helper.
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as scratch:
            marker = Path(scratch) / 'helper.pid'
            script = '''import os, subprocess, sys, time
p = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], process_group=0)
with open(sys.argv[1], "w") as f:
    f.write(str(p.pid))
    f.flush()
os._exit(9)
'''
            pid = None
            try:
                result = check.run_contract_suite([sys.executable, '-c', script, str(marker)],
                                                  check.REPO, os.environ.copy(), 5)
                self.assertEqual(result.returncode, 9)
                pid = int(marker.read_text())
                deadline = time.monotonic() + 5
                while True:
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        break
                    # An orphan can remain as a zombie until its new parent reaps it.
                    # It has terminated, but kill(pid, 0) still reports it exists.
                    inspection = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'stat='],
                                                capture_output=True, text=True, timeout=2)
                    state = inspection.stdout.strip()
                    if inspection.returncode == 1 and not state:
                        break
                    if inspection.returncode != 0 or not state:
                        self.fail('could not inspect nested helper status')
                    if state.startswith('Z'):
                        break
                    if time.monotonic() >= deadline:
                        self.fail('nested helper remains live after suite cleanup')
                    time.sleep(0.05)
            finally:
                if pid is None and marker.exists():
                    pid = int(marker.read_text())
                if pid is not None:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_session_cleanup_excludes_independent_session(self):
        from types import SimpleNamespace
        listing = SimpleNamespace(stdout='42 43 44\n')
        with mock.patch.object(check.subprocess, 'run', return_value=listing), \
             mock.patch.object(check.os, 'getsid', side_effect=lambda pid: {0: 10, 43: 99, 44: 100}[pid]), \
             mock.patch.object(check.os, 'kill') as kill:
            check.cleanup_owned_session(42)
        kill.assert_not_called()

    @staticmethod
    def signal_fixture_leader(pid):
        # These fixtures spawn no descendants. Some worker sandboxes forbid
        # group signals even for owned processes; group handling is tested above.
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def test_darwin_eperm_only_accepts_sole_terminal_zombie(self):
        denial = PermissionError(errno.EPERM, 'denied')
        cases = (
            ('sole zombie', True, [(42, 5)], None, True),
            ('group absent', True, [], None, True),
            ('foreign zombie in group', True, [(43, 5)], None, False),
            ('duplicate leader', True, [(42, 5), (42, 5)], None, False),
            ('unknown leader state', True, [(42, 0)], None, False),
            ('live child', True, [(42, 5), (43, 2)], None, False),
            ('stopped leader', False, [(42, 5)], None, False),
            ('inspection unavailable', True, [], OSError('read failed'), False),
        )
        for name, status, members, failure, accepted in cases:
            with (self.subTest(name=name),
                  mock.patch.object(check.sys, 'platform', 'darwin'),
                  mock.patch.object(check.os, 'killpg', side_effect=denial),
                  mock.patch.object(check, 'child_exited', return_value=status),
                  mock.patch('owned_group.read_members', return_value=members,
                             side_effect=failure) as inspect):
                if accepted:
                    check.kill_owned_group(42)
                else:
                    with self.assertRaises(PermissionError) as raised:
                        check.kill_owned_group(42)
                    self.assertIs(raised.exception, denial)
                    if failure is not None:
                        self.assertIs(raised.exception.__cause__, failure)
                if not status:
                    inspect.assert_not_called()
                else:
                    inspect.assert_called_once()

    def test_darwin_exit_inspection_denied_preserves_group_error(self):
        denial = PermissionError(errno.EPERM, 'group denied')
        inspection = PermissionError(errno.EPERM, 'wait denied')
        with mock.patch.object(check.sys, 'platform', 'darwin'), \
             mock.patch.object(check.os, 'killpg', side_effect=denial) as kill, \
             mock.patch.object(check, 'child_exited', side_effect=inspection), \
             mock.patch('owned_group.read_members') as inspect:
            with self.assertRaises(PermissionError) as raised:
                check.kill_owned_group(42)
            self.assertIs(raised.exception, denial)
            self.assertIs(raised.exception.__cause__, inspection)
            kill.assert_called_once_with(42, signal.SIGKILL)
            inspect.assert_not_called()

    def test_darwin_non_eperm_does_not_inspect_zombie(self):
        failure = OSError(errno.EACCES, 'denied')
        with mock.patch.object(check.sys, 'platform', 'darwin'), \
             mock.patch.object(check.os, 'killpg', side_effect=failure), \
             mock.patch.object(check, 'child_exited') as exited, \
             mock.patch('owned_group.read_members') as inspect:
            with self.assertRaises(OSError) as raised:
                check.kill_owned_group(42)
            self.assertIs(raised.exception, failure)
            exited.assert_not_called()
            inspect.assert_not_called()

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_eperm_timeout_cleanup_forces_and_reaps_child(self, _session_cleanup):
        proc = mock.Mock(pid=42)
        denial = PermissionError(errno.EPERM, 'denied')
        with mock.patch.object(check.subprocess, 'Popen', return_value=proc), \
             mock.patch.object(check.sys, 'platform', 'darwin'), \
             mock.patch.object(check, 'child_exited', side_effect=[False, False, False, False, True, True]), \
             mock.patch.object(check.os, 'kill'), \
             mock.patch.object(check.os, 'killpg', side_effect=denial), \
             mock.patch.object(check.time, 'monotonic', side_effect=[0, 1, 2, 48, 49]), \
             mock.patch.object(check.time, 'sleep'):
            with self.assertRaises(PermissionError):
                check.run_contract_suite(['fixture'], check.REPO, {}, 1)
        proc.kill.assert_called_once_with()
        proc.wait.assert_called_once_with()

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_contract_suite_reaps_leader_when_group_signal_fails(self, _session_cleanup):
        proc = mock.Mock(pid=42)
        original_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
        with mock.patch.object(check.subprocess, 'Popen', return_value=proc), \
             mock.patch.object(check, 'child_exited', return_value=True), \
             mock.patch.object(check.os, 'killpg', side_effect=PermissionError):
            with self.assertRaises(PermissionError):
                check.run_contract_suite(['fixture'], check.REPO, {}, 1)
        proc.wait.assert_called_once_with()
        self.assertEqual({sig: signal.getsignal(sig) for sig in original_handlers}, original_handlers)

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_timeout_signal_failure_still_attempts_group_cleanup(self, _session_cleanup):
        proc = mock.Mock(pid=42, returncode=-9)
        denial = PermissionError(errno.EPERM, 'denied')
        with mock.patch.object(check.subprocess, 'Popen', return_value=proc), \
             mock.patch.object(check, 'child_exited', side_effect=[False, True, True, True, True]), \
             mock.patch.object(check.time, 'monotonic', side_effect=[0, 2, 3, 4]), \
             mock.patch.object(check.os, 'kill', side_effect=denial), \
             mock.patch.object(check, 'kill_owned_group') as group:
            with self.assertRaises(PermissionError) as failure:
                check.run_contract_suite(['fixture'], check.REPO, {}, 1)
        self.assertIs(failure.exception, denial)
        self.assertEqual(failure.exception.returncode, -9)
        group.assert_called_once_with(42)
        proc.wait.assert_called_once_with()

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_contract_cleanup_failure_preserves_capture_and_scratch_location(self, _session_cleanup):
        proc = mock.Mock(pid=42, returncode=7)
        def launch(*args, **kwargs):
            kwargs['stdout'].write(b'captured out')
            kwargs['stderr'].write(b'captured err')
            return proc
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as scratch:
            real_file = tempfile.TemporaryFile
            with mock.patch.object(check.tempfile, 'TemporaryFile', wraps=real_file) as files, \
                 mock.patch.object(check.subprocess, 'Popen', side_effect=launch), \
                 mock.patch.object(check, 'child_exited', return_value=True), \
                 mock.patch.object(check.os, 'killpg', side_effect=PermissionError('denied')):
                with self.assertRaises(PermissionError) as failure:
                    check.run_contract_suite(['fixture'], check.REPO, {'TMPDIR': scratch}, 1)
            self.assertEqual([call.kwargs['dir'] for call in files.call_args_list], [scratch, scratch])
        self.assertEqual((failure.exception.stdout, failure.exception.stderr,
                          failure.exception.returncode), (b'captured out', b'captured err', 7))

    def test_child_exited_rejects_absent_or_unrelated_status(self):
        from types import SimpleNamespace
        for result in (None, SimpleNamespace(si_pid=0, si_code=os.CLD_EXITED),
                       SimpleNamespace(si_pid=43, si_code=os.CLD_EXITED)):
            with self.subTest(result=result), mock.patch.object(check.os, 'waitid', return_value=result):
                self.assertFalse(check.child_exited(42))

    def test_child_exited_requires_terminal_status(self):
        from types import SimpleNamespace
        for code, expected in ((os.CLD_STOPPED, False), (os.CLD_EXITED, True),
                               (os.CLD_KILLED, True), (os.CLD_DUMPED, True)):
            with self.subTest(code=code), mock.patch.object(
                    check.os, "waitid", return_value=SimpleNamespace(si_pid=42, si_code=code)):
                self.assertEqual(check.child_exited(42), expected)

    @mock.patch.object(check, 'cleanup_owned_session')
    @mock.patch.object(check, 'kill_owned_group')
    @mock.patch.object(check, 'child_exited', return_value=True)
    def test_contract_records_signal_during_launch(self, _exited, _kill, _cleanup):
        proc = mock.Mock(pid=42, returncode=0)

        def launch(*args, **kwargs):
            kwargs['stdout'].write(b'ready\n')
            signal.raise_signal(signal.SIGINT)
            return proc

        previous = signal.getsignal(signal.SIGINT)
        with mock.patch.object(check.subprocess, 'Popen', side_effect=launch), \
             mock.patch.object(check.os, 'kill'):
            with self.assertRaises(check.ContractInterrupted) as failure:
                check.run_contract_suite(['fixture'], check.REPO, {}, 5)
        self.assertEqual(failure.exception.signum, signal.SIGINT)
        self.assertEqual(failure.exception.stdout, b'ready\n')
        proc.wait.assert_called_once_with()
        self.assertIs(signal.getsignal(signal.SIGINT), previous)

    @mock.patch.object(check, 'kill_owned_group', side_effect=signal_fixture_leader.__func__)
    def test_contract_suite_stopped_leader_times_out(self, _cleanup):
        def watchdog(*_):
            raise TimeoutError("contract suite watchdog expired")
        previous = signal.signal(signal.SIGALRM, watchdog)
        signal.alarm(5)
        try:
            with self.assertRaises(subprocess.TimeoutExpired):
                check.run_contract_suite([sys.executable, "-c",
                    "import os, signal; os.kill(os.getpid(), signal.SIGSTOP)"],
                    check.REPO, dict(os.environ), 0.5)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, previous)

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_timeout_resumes_stopped_leader_before_group_cleanup(self, _session_cleanup):
        proc = mock.Mock(pid=42, returncode=-signal.SIGTERM)
        events = []
        with mock.patch.object(check.subprocess, 'Popen', return_value=proc), \
             mock.patch.object(check, 'child_exited', side_effect=[False, True, True, True, True]), \
             mock.patch.object(check.time, 'monotonic', side_effect=[0, 2, 3, 4]), \
             mock.patch.object(check.os, 'kill', side_effect=lambda pid, sig: events.append(sig)), \
             mock.patch.object(check, 'kill_owned_group', side_effect=lambda pid: events.append('group')):
            with self.assertRaises(subprocess.TimeoutExpired) as failure:
                check.run_contract_suite(['fixture'], check.REPO, {}, 1)
        self.assertEqual(events, [signal.SIGTERM, signal.SIGCONT, 'group'])
        self.assertEqual(failure.exception.returncode, -signal.SIGTERM)
        proc.wait.assert_called_once_with()

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_timeout_preserves_both_output_streams(self, _session_cleanup):
        proc = mock.Mock(pid=42, returncode=-signal.SIGTERM)
        def launch(*args, **kwargs):
            kwargs['stdout'].write(b'partial stdout')
            kwargs['stderr'].write(b'partial stderr')
            return proc
        with mock.patch.object(check.subprocess, 'Popen', side_effect=launch), \
             mock.patch.object(check, 'child_exited', side_effect=[False, True, True, True, True]), \
             mock.patch.object(check.time, 'monotonic', side_effect=[0, 2, 3, 4]), \
             mock.patch.object(check.os, 'kill'), \
             mock.patch.object(check, 'kill_owned_group'):
            with self.assertRaises(subprocess.TimeoutExpired) as failure:
                check.run_contract_suite(['fixture'], check.REPO, {}, 1)
        self.assertEqual((failure.exception.stdout, failure.exception.stderr,
                          failure.exception.returncode),
                         (b'partial stdout', b'partial stderr', -signal.SIGTERM))

    @mock.patch.object(check, 'cleanup_owned_session')
    def test_contract_suite_owns_group_on_timeout_and_exit(self, _session_cleanup):
        proc = mock.Mock(pid=42, returncode=0)
        with mock.patch.object(check.subprocess, 'Popen', return_value=proc), \
             mock.patch.object(check, 'child_exited', return_value=True), \
             mock.patch.object(check.os, 'killpg') as killpg:
            result = check.run_contract_suite(['fixture'], check.REPO, {}, 2)
        killpg.assert_called_once_with(42, signal.SIGKILL)
        proc.wait.assert_called_once_with()
        self.assertEqual(result.returncode, 0)
        if not hasattr(os, 'waitid'):
            return
        with mock.patch.object(check, 'kill_owned_group', side_effect=self.signal_fixture_leader):
            with self.assertRaises(subprocess.TimeoutExpired):
                check.run_contract_suite([sys.executable, '-c', 'import time; time.sleep(10)'],
                                         check.REPO, dict(os.environ), 0.2)

    @mock.patch.object(check, 'kill_owned_group', side_effect=signal_fixture_leader.__func__)
    def test_contract_interruption_record(self, _cleanup):
        from types import SimpleNamespace
        for signum in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signum=signum), tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
                evidence = Path(tmp)
                (evidence / 'logs').mkdir()
                index = []
                h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                    commands=[], note_index=index.append)
                code = ("import os,signal,time; print('ready', flush=True); "
                        f"os.kill(os.getppid(), {signum}); time.sleep(10)")
                with self.assertRaises(SystemExit) as raised:
                    check.Harness.run(h, 'background-smoke-contract',
                                      [sys.executable, '-c', code], timeout=5)
                self.assertEqual(raised.exception.code, 128 + signum)
                self.assertEqual(h.commands[0]['exit'], 128 + signum)
                self.assertIn('ready', Path(h.commands[0]['log']).read_text())
                self.assertIn(f'--- EXIT {128 + signum} ---', Path(h.commands[0]['log']).read_text())
                self.assertTrue(index)

    def test_negative_control_rejects_timeout_exit(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                commands=[], note_index=lambda _: None)
            with self.assertRaisesRegex(check.Gate, 'timeout'):
                check.Harness.run(h, 'negative', [sys.executable, '-c', 'raise SystemExit(124)'],
                                  expect_fail=True)
            self.assertEqual(h.commands[0]['process_exit'], 124)

    def test_gate_timeout_preserves_partial_output(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                commands=[], note_index=lambda _: None)
            code = "import sys,time; print('before timeout', flush=True); time.sleep(10)"
            with self.assertRaisesRegex(check.Gate, 'timeout'):
                check.Harness.run(h, 'partial', [sys.executable, '-c', code], timeout=0.5)
            log = next((evidence / 'logs').iterdir()).read_text()
            self.assertIn('before timeout', log)
            self.assertIn('--- EXIT 124 ---', log)
            self.assertEqual(h.commands[0]['exit'], 124)

    @unittest.skipUnless(hasattr(os, 'waitid'), 'requires waitid')
    def test_real_helper_timeout(self):
        from types import SimpleNamespace
        from smoke_diagnostics import LIMIT
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            base = Path(tmp)
            driver = base / 'driver'
            driver.mkdir()
            # Only the test driver substitutes preparation and the open executable.
            (driver / 'background_smoke.py').write_text("""import signal, sys
from pathlib import Path
sys.path.insert(0, %r)
import background_smoke as real
root = Path(sys.argv[2]); root.mkdir()
real.smoke_bundle.prepare = lambda *args, **kwargs: '/unused.app'
for sig in (signal.SIGINT, signal.SIGTERM): signal.signal(sig, real.interrupt)
sys.exit(real.launch(Path(sys.argv[1]), root, open_tool=%r))
""" % (str(Path(background_smoke.__file__).parent), str(base / 'open-stub')))
            for mode in ('orderly', 'forced'):
                with self.subTest(mode=mode):
                    evidence = base / mode
                    evidence.mkdir()
                    (evidence / 'logs').mkdir()
                    root = evidence / ('smoke-run-' + mode)
                    stub = base / 'open-stub'
                    stub.write_text("""#!%s
import os, signal, time
from pathlib import Path
root = Path(%r)
(root / 'launcher.pid').write_text(str(os.getpid()))
os.write(2, b'x' * %d)
if %r == 'forced': os.kill(os.getppid(), signal.SIGSTOP)
signal.signal(signal.SIGTERM, signal.SIG_IGN)
while True: time.sleep(.1)
""" % (sys.executable, str(root), LIMIT * 3, mode))
                    stub.chmod(0o755)
                    h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                        commands=[], note_index=lambda _: None)
                    # The helper needs up to 2 s to stop its launcher and publish.
                    with mock.patch.multiple(check, PKG=driver, STOP_GRACE=4, REAP_WINDOW=0.5):
                        with self.assertRaisesRegex(check.Gate, 'gate timeout'):
                            check.run_smoke(h, 'unused', mode, timeout=2)
                    record = h.commands[0]
                    self.assertTrue(record['timeout'])
                    self.assertIn('timeout=True', Path(record['log']).read_text())
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int((root / 'launcher.pid').read_text()), 0)
                    if mode == 'orderly':
                        result = json.loads((root / 'result.json').read_text())
                        self.assertTrue(result['launcher_truncated'])
                        self.assertEqual(len((root / 'launcher.log').read_bytes()), LIMIT)
                    before = {p: p.read_bytes() for p in root.iterdir() if p.is_file()}
                    time.sleep(.2)
                    self.assertEqual(before, {p: p.read_bytes() for p in root.iterdir() if p.is_file()})

    @unittest.skipUnless(hasattr(os, 'waitid'), 'requires waitid')
    def test_live_gate_timeout(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            base = Path(tmp)
            (base / 'background_smoke.py').write_text('''import os, signal, sys, time
from pathlib import Path
root = Path(sys.argv[2]); root.mkdir()
pid = os.fork()
if pid == 0:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    (root / 'child').write_text(str(os.getpid()))
    time.sleep(20)
    (root / 'late').write_text('late')
    os._exit(0)
while not (root / 'child').exists(): time.sleep(.01)
(root / 'ready').write_text(str(os.getpid()))
if sys.argv[1] == 'stopped': os.kill(os.getpid(), signal.SIGSTOP)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
while True: time.sleep(.05)
''')
            for mode in ('orderly', 'stopped'):
                with self.subTest(mode=mode):
                    evidence = base / mode
                    evidence.mkdir()
                    (evidence / 'logs').mkdir()
                    root = evidence / ('smoke-run-' + mode)
                    ready = root / 'ready'
                    h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                        commands=[], note_index=lambda _: None)
                    monotonic = time.monotonic
                    gate_start = None

                    def gate_clock():
                        nonlocal gate_start
                        now = monotonic()
                        if gate_start is None:
                            if not ready.exists() and now < startup_deadline:
                                return 0.0
                            gate_start = now
                        return now - gate_start

                    def watchdog(*_):
                        raise TimeoutError('smoke watchdog expired')
                    previous = signal.signal(signal.SIGALRM, watchdog)
                    # Reserve the remaining watchdog time for the gate's 1 + 2 + 0.5 seconds.
                    startup_deadline = monotonic() + 8
                    signal.alarm(25)
                    try:
                        with mock.patch.multiple(
                            check, PKG=base, STOP_GRACE=2, REAP_WINDOW=0.5
                        ), mock.patch.object(check.time, 'monotonic', gate_clock):
                            with self.assertRaisesRegex(check.Gate, 'gate timeout'):
                                check.run_smoke(h, mode, mode, timeout=1)
                    finally:
                        signal.alarm(0)
                        signal.signal(signal.SIGALRM, previous)
                    self.assertTrue((root / 'ready').exists())
                    self.assertFalse((root / 'late').exists())
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int((root / 'child').read_text()), 0)
                    self.assertTrue(h.commands[0]['timeout'])
                    self.assertIn('timeout=True', Path(h.commands[0]['log']).read_text())

    @unittest.skipUnless(hasattr(os, 'waitid'), 'requires waitid')
    def test_forced_preparation_group(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            base = Path(tmp)
            (base / 'background_smoke.py').write_text("""import os, signal, sys, time
from pathlib import Path
root = Path(sys.argv[2]); root.mkdir()
child = os.fork()
if child == 0:
    grandchild = os.fork()
    if grandchild == 0:
        (root / 'grandchild').write_text(str(os.getpid()))
        time.sleep(30)
        (root / 'late').write_text('late')
        os._exit(0)
    (root / 'child').write_text(str(os.getpid()))
    time.sleep(30)
    os._exit(0)
while not (root / 'child').exists() or not (root / 'grandchild').exists(): time.sleep(.01)
os.kill(os.getpid(), signal.SIGSTOP)
""")
            evidence = base / 'evidence'
            evidence.mkdir()
            (evidence / 'logs').mkdir()
            h = SimpleNamespace(evidence=evidence, counter=0, env=dict(os.environ),
                                commands=[], note_index=lambda _: None)
            def watchdog(*_):
                raise TimeoutError('preparation group watchdog expired')
            previous = signal.signal(signal.SIGALRM, watchdog)
            signal.alarm(25)
            try:
                with mock.patch.multiple(check, PKG=base, STOP_GRACE=2, REAP_WINDOW=0.5):
                    with self.assertRaisesRegex(check.Gate, 'gate timeout'):
                        check.run_smoke(h, 'fixture', 'prepare', timeout=1)
            finally:
                signal.alarm(0)
                signal.signal(signal.SIGALRM, previous)
            root = evidence / 'smoke-run-prepare'
            self.assertFalse((root / 'late').exists())
            for name in ('child', 'grandchild'):
                with self.assertRaises(ProcessLookupError):
                    os.kill(int((root / name).read_text()), 0)
            self.assertTrue(h.commands[0]['timeout'])

    def test_missing_arguments_fail_closed(self):
        launcher = Path(__file__).with_name('background_smoke.py')
        result = subprocess.run([sys.executable, '-B', str(launcher)],
                                capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'usage: background_smoke.py', result.stderr)
        self.assertEqual(result.stdout, b'')


    def test_outside_evidence_directory_fails_before_launch(self):
        launcher = Path(__file__).with_name('background_smoke.py')
        result = subprocess.run([sys.executable, '-B', str(launcher), str(launcher), '/'],
                                capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'directory must be inside Raven home', result.stderr)
        self.assertEqual(result.stdout, b'')

    def test_interrupted_preparation_kills_and_reaps_command(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            def prepare(*args, run, **kwargs):
                run([sys.executable, '-c', 'import time; time.sleep(10)'], timeout=0.2, check=True)
            with mock.patch('background_smoke.smoke_bundle.prepare', side_effect=prepare):
                self.assertEqual(background_smoke.launch(root / 'smoke', root), 1)
            self.assertIn('EXIT -', (root / 'preparation.log').read_text())
            self.assertIsNone(json.loads((root / 'result.json').read_text())['wait_kind'])

    def test_truncated_preparation_fails_before_open(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            def prepare(*args, run, **kwargs):
                run([sys.executable, '-c', "import sys; sys.stdout.write('x' * (1024 * 1024 + 1))"],
                    timeout=10, check=True)
            with mock.patch('background_smoke.smoke_bundle.prepare', side_effect=prepare), \
                 mock.patch('background_smoke.subprocess.Popen', wraps=subprocess.Popen) as popen:
                self.assertEqual(background_smoke.launch(root / 'smoke', root), 1)
            self.assertEqual(popen.call_count, 1)
            self.assertIn('DIAGNOSTICS TRUNCATED', (root / 'preparation.log').read_text())
            result = json.loads((root / 'result.json').read_text())
            self.assertIn('preparation diagnostics truncated', result['error'])
            self.assertIsNone(result['wait_kind'])

    def test_failed_open_publishes_failure_without_child_evidence(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            with mock.patch('background_smoke.smoke_bundle.prepare', return_value='/unused.app'):
                self.assertEqual(background_smoke.launch(root / 'smoke', root,
                                                         open_tool='/usr/bin/false'), 1)
            result = json.loads((root / 'result.json').read_text())
            self.assertEqual(result['open_exit'], 1)
            self.assertIsNone(result['wait_kind'])
            self.assertIn('LaunchServices failed', result['error'])
            self.assertTrue(all(not stream['complete'] for stream in result['streams'].values()))

    def test_failed_launcher_drains_excess_diagnostics(self):
        from smoke_diagnostics import LIMIT
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            stub = root / 'open-stub'
            stub.write_text(f'#!{sys.executable}\nimport os\nos.write(2, b"x" * {LIMIT * 3})\nraise SystemExit(37)\n')
            stub.chmod(0o755)
            import signal
            handlers = {s: signal.getsignal(s) for s in (signal.SIGINT, signal.SIGTERM)}
            try:
                with mock.patch('background_smoke.smoke_bundle.prepare', return_value='/unused.app'):
                    self.assertEqual(background_smoke.launch(root / 'smoke', root, open_tool=str(stub)), 1)
            finally:
                for signum, handler in handlers.items():
                    signal.signal(signum, handler)
            result = json.loads((root / 'result.json').read_text())
            self.assertEqual(result['open_exit'], 37)
            self.assertEqual(result['error'], 'LaunchServices failed before handshake')
            self.assertTrue(result['launcher_truncated'])
            self.assertEqual(len((root / 'launcher.log').read_bytes()), LIMIT)
            self.assertIsNone(result['wait_kind'])

    def test_preparation_cap_prevents_launcher_invocation(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            with mock.patch('background_smoke.socket.socket') as listener, \
                 mock.patch('background_smoke.smoke_bundle.prepare', return_value='/unused.app'), \
                 mock.patch('background_smoke.native_clock', side_effect=[0, 20]), \
                 mock.patch('background_smoke.signal.signal'), \
                 mock.patch('background_smoke.subprocess.Popen') as launch:
                listener.return_value.__enter__.return_value.getsockname.return_value = ('127.0.0.1', 1234)
                self.assertEqual(background_smoke.launch(root / 'smoke', root), 1)
                launch.assert_not_called()
            result = json.loads((root / 'result.json').read_text())
            self.assertIsNone(result['open_exit'])
            self.assertIsNone(result['wait_kind'])
            self.assertEqual(result['error'], 'bundle preparation deadline exceeded')

    def test_near_limit_preparation_preserves_hello_window(self):
        from smoke_diagnostics import LIMIT
        for late in (False, True):
            with self.subTest(late=late), tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
                root = Path(tmp)
                now = [0.0]
                stub = root / 'open-stub'

                def prepare(_root, _exe, _source, port, hello, ack, deadline, **_kwargs):
                    self.assertEqual(deadline, 35)
                    now[0] = 19.9
                    stub.write_text(f'''#!{sys.executable}
import os, socket
data = memoryview(b'x' * {LIMIT * 3})
while data:
    data = data[os.write(2, data):]
s = socket.create_connection(('127.0.0.1', {port}))
s.sendall({(MAGIC + hello)!r})
reply = s.recv(100)
if reply:
    s.sendall({terminal(token=hello, out=0)!r})
s.close()
''')
                    stub.chmod(0o755)
                    return '/unused.app'

                real_accept = accept_hello
                def controlled_accept(conn, hello, ack, deadline, **kwargs):
                    self.assertAlmostEqual(deadline, 34.9)
                    now[0] = deadline if late else deadline - 0.01
                    return real_accept(conn, hello, ack, deadline, **kwargs)

                with mock.patch('background_smoke.smoke_bundle.prepare', side_effect=prepare), \
                     mock.patch('background_smoke.native_clock', side_effect=lambda: now[0]), \
                     mock.patch('smoke_handshake.native_clock', side_effect=lambda: now[0]), \
                     mock.patch('background_smoke.accept_hello', side_effect=controlled_accept), \
                     mock.patch('background_smoke.signal.signal'):
                    rc = background_smoke.launch(root / 'smoke', root, open_tool=str(stub))
                result = json.loads((root / 'result.json').read_text())
                self.assertEqual(rc, 1 if late else 0)
                self.assertEqual(result['error'], 'hello deadline exceeded' if late else None)
                self.assertTrue(result['launcher_truncated'])
                self.assertEqual(len((root / 'launcher.log').read_bytes()), LIMIT)

    def test_unavailable_listener_publishes_failed_evidence_without_launch(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            with mock.patch('background_smoke.socket.socket') as listener, \
                 mock.patch('background_smoke.signal.signal'), \
                 mock.patch('background_smoke.subprocess.Popen') as launch:
                listener.return_value.__enter__.return_value.bind.side_effect = PermissionError(
                    'loopback unavailable')
                self.assertEqual(background_smoke.launch(root / 'smoke', root), 1)
                launch.assert_not_called()
            result = json.loads((root / 'result.json').read_text())
            self.assertIsNone(result['wait_kind'])
            self.assertIsNone(result['open_exit'])
            self.assertEqual(result['helper_exit'], 1)
            self.assertIn('loopback unavailable', result['error'])
            for stream in result['streams'].values():
                self.assertFalse(stream['complete'])
                self.assertEqual((root / stream['path']).read_bytes(), b'')


class LimitTests(unittest.TestCase):
    def test_real_smoke_keeps_its_limits(self):
        # Other tests shorten these for themselves.
        self.assertEqual((check.STOP_GRACE, check.REAP_WINDOW), (10, 5))
        self.assertIn('#ifndef CHILD_LIMIT_SECONDS\n#define CHILD_LIMIT_SECONDS 45\n#endif\n',
                      background_smoke.SOURCE.read_text())
        self.assertNotIn('CHILD_LIMIT_SECONDS', Path(smoke_bundle.__file__).read_text())


class NativeSupervisorTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin supervisor')
    def test_live_disconnect_and_silent_deadline_reap_child(self):
        import signal
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            macos = root / 'Contents' / 'MacOS'
            resources = root / 'Contents' / 'Resources'
            macos.mkdir(parents=True)
            resources.mkdir(parents=True)
            source = root / 'child.c'
            source.write_text('''#include <stdio.h>
#include <unistd.h>
#include <signal.h>
int main(void) {
    signal(SIGTERM, SIG_IGN);
    dprintf(1, "%d %d\\n", getpid(), getpgrp());
    for (;;) {
#ifndef SILENT_CHILD
        if (write(1, "active\\n", 7) < 0) break;
#endif
        usleep(1000);
    }
    return 0;
}''')
            supervisor = macos / 'supervisor'
            reap_log = root / 'waitpid-evidence'
            wrapper = root / 'supervisor-test.c'
            wrapper.write_text('''#include <sys/types.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>
static pid_t observed_waitpid(pid_t child, int *status, int options) {
    pid_t result = waitpid(child, status, options);
    if (result > 0 && result == child) {
        int fd = open(%s, O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (fd >= 0) { write(fd, &result, sizeof result); close(fd); }
    }
    return result;
}
#define waitpid observed_waitpid
#include %s
''' % (json.dumps(str(reap_log)), json.dumps(str(background_smoke.SOURCE.resolve()))))
            child_limit = 2
            for args in ([f'-DCHILD_LIMIT_SECONDS={child_limit}', str(wrapper), '-o', str(supervisor)],
                         [str(source), '-o', str(macos / 'smoke')]):
                subprocess.run(['/usr/bin/clang', *args], check=True, capture_output=True, timeout=30)
            for disconnect, silent in ((True, False), (True, True), (False, False)):
                if silent:
                    subprocess.run(['/usr/bin/clang', '-DSILENT_CHILD', str(source), '-o',
                                    str(macos / 'smoke')], check=True, capture_output=True, timeout=30)
                elif disconnect is False:
                    subprocess.run(['/usr/bin/clang', str(source), '-o', str(macos / 'smoke')],
                                   check=True, capture_output=True, timeout=30)
                reap_log.unlink(missing_ok=True)
                with self.subTest(disconnect=disconnect, silent=silent), socket.socket() as listener:
                    listener.bind(('127.0.0.1', 0))
                    listener.listen(1)
                    listener.settimeout(5)
                    (resources / 'config').write_bytes(smoke_bundle.CONFIG.pack(
                        listener.getsockname()[1], TOKEN, bytes(reversed(TOKEN)), native_clock() + 10))
                    with subprocess.Popen([str(supervisor)], stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE) as process:
                        pid = None
                        try:
                            conn, _ = listener.accept()
                            with conn:
                                conn.settimeout(55)
                                accept_hello(conn, TOKEN, bytes(reversed(TOKEN)), native_clock() + 5)
                                conn.settimeout(55)
                                deadline = time.monotonic() + 55
                                decoder = Decoder(TOKEN)
                                while b'\n' not in decoder.stdout:
                                    conn.settimeout(max(0.001, deadline - time.monotonic()))
                                    self.assertLess(time.monotonic(), deadline)
                                    chunk = conn.recv(65536)
                                    self.assertTrue(chunk)
                                    decoder.feed(chunk)
                                started = time.monotonic()
                                pid, group = map(int, bytes(decoder.stdout).splitlines()[0].split())
                                self.assertEqual(group, os.getpgrp())
                                if disconnect:
                                    while not silent and b'active\n' not in decoder.stdout:
                                        conn.settimeout(max(0.001, deadline - time.monotonic()))
                                        self.assertLess(time.monotonic(), deadline)
                                        chunk = conn.recv(65536)
                                        self.assertTrue(chunk)
                                        decoder.feed(chunk)
                                    conn.shutdown(socket.SHUT_RDWR)
                                else:
                                    while True:
                                        conn.settimeout(max(0.001, deadline - time.monotonic()))
                                        self.assertLess(time.monotonic(), deadline)
                                        chunk = conn.recv(65536)
                                        if not chunk:
                                            break
                                        decoder.feed(chunk)
                                    self.assertEqual(decoder.finish()[:3], (1, 2, signal.SIGKILL))
                                    # Not stopped early: the child printed just after the limit began.
                                    self.assertGreater(time.monotonic() - started, child_limit - 0.5)
                            process.communicate(timeout=8)
                            self.assertEqual(process.returncode, 1 if disconnect else 0)
                            self.assertEqual(reap_log.read_bytes(), struct.pack('=i', pid))
                            with self.assertRaises(ProcessLookupError):
                                os.kill(pid, 0)
                        finally:
                            if process.poll() is None:
                                if pid is not None:
                                    try:
                                        os.kill(pid, signal.SIGKILL)
                                    except ProcessLookupError:
                                        pass
                                process.kill()
                                process.communicate(timeout=5)

    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin supervisor')
    def test_compiled_supervisor_contract(self):
        # The stub performs the open-side assertions before execing the signed
        # bundle entry point. FD 9 deliberately survives into the supervisor.
        fixture = r'''#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <fcntl.h>
#include <stdio.h>
extern char **environ;
int main(int argc, char **argv) {
    char cwd[1024], c;
    const char *expected[] = {"PATH=/usr/bin:/bin", "LANG=C", "MTL_DEBUG_LAYER=1", "ODIN_TEST_FAIL_ON_BAD_MEMORY=true"};
    if (argc != 1 || !strstr(argv[0], "/Contents/MacOS/smoke") ||
        !getcwd(cwd, sizeof cwd) || strcmp(cwd, "/") || read(0, &c, 1) != 0 ||
        fcntl(9, F_GETFD) != -1) return 90;
    int n = 0; for (char **e = environ; *e; ++e) {
        int found = 0; for (int i = 0; i < 4; ++i) found += !strcmp(*e, expected[i]);
        if (!found) return 91; ++n;
    }
    if (n != 4) return 92;
#if MODE == 1
    return 124;
#elif MODE == 2
    raise(SIGTERM); return 93;
#else
    unsigned char b[4096];
    for (int i = 0; i < 4096; ++i) b[i] = (unsigned char)i;
    for (int i = 0; i < BLOCKS; ++i) if (write(1, b, sizeof b) != sizeof b) return 94;
    if (write(2, b, sizeof b) != sizeof b) return 95;
    return 0;
#endif
}'''
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            base = Path(tmp)
            source = base / 'fixture.c'
            source.write_text(fixture)
            stub = base / 'open-tool'
            stub_source = base / 'open-tool.c'
            stub_source.write_text(r'''#include <unistd.h>
#include <string.h>
#include <fcntl.h>
#include <stdio.h>
#include <signal.h>
extern char **environ;
int main(int argc, char **argv) {
    char cwd[1024], c, path[4096];
    signal(SIGTERM, SIG_IGN);
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGTERM);
    if (sigprocmask(SIG_BLOCK, &blocked, NULL)) return 86;
    if (argc != 5 || strcmp(argv[1], "-g") || strcmp(argv[2], "-n") ||
        strcmp(argv[3], "-W")) return 80;
    if (!getcwd(cwd, sizeof cwd) || strcmp(cwd, "/")) return 81;
    int n = 0;
    for (char **e = environ; *e; ++e) {
        if (strcmp(*e, "PATH=/usr/bin:/bin") && strcmp(*e, "LANG=C")) return 81;
        ++n;
    }
    if (n != 2) return 81;
    if (read(0, &c, 1) != 0) return 82;
    int fd = open("/dev/null", O_RDONLY);
    if (fd < 0 || dup2(fd, 9) < 0) return 83;
    if (fd != 9) close(fd);
    if (snprintf(path, sizeof path, "%s/Contents/MacOS/SceneCheck", argv[4]) >= sizeof path) return 84;
    execl(path, path, (char *)0);
    return 85;
}''')
            subprocess.run(['/usr/bin/clang', str(stub_source), '-o', str(stub)],
                           check=True, capture_output=True, timeout=30)
            driver = base / 'driver.py'
            driver.write_text('import sys\nfrom pathlib import Path\n'
                              'sys.path.insert(0, sys.argv[1])\nimport background_smoke\n'
                              'raise SystemExit(background_smoke.launch(Path(sys.argv[2]), Path(sys.argv[3]), open_tool=sys.argv[4]))\n')
            for mode, blocks, expected in ((0, 64, 0), (1, 0, 124), (2, 0, 143), (0, 2049, 1)):
                with self.subTest(mode=mode, blocks=blocks):
                    root = base / f'run-{mode}-{blocks}'
                    root.mkdir()
                    child = base / f'fixture-{mode}-{blocks}'
                    subprocess.run(['/usr/bin/clang', f'-DMODE={mode}', f'-DBLOCKS={blocks}',
                                    str(source), '-o', str(child)], check=True, capture_output=True, timeout=30)
                    env = dict(os.environ, GEKKO_SENTINEL='must-not-leak')
                    run = subprocess.run([sys.executable, '-B', str(driver), str(Path(__file__).resolve().parent),
                                          str(child), str(root), str(stub)], env=env, capture_output=True, timeout=120)
                    self.assertEqual(run.returncode, expected, (run.stderr, (root / 'result.json').read_text()))
                    result = json.loads((root / 'result.json').read_text())
                    self.assertEqual(result['helper_exit'], expected)
                    self.assertEqual(result['open_exit'], 0)
                    if blocks == 2049:
                        self.assertTrue(result['reason'] == 2 or result['error'])
                        self.assertFalse(all(x['complete'] for x in result['streams'].values()))
                    else:
                        self.assertIsNone(result['error'])
                        self.assertEqual((result['reason'], result['wait_kind'], result['wait_value']),
                                         (0, 2 if mode == 2 else 1, 15 if mode == 2 else expected))
                        self.assertTrue(all(x['complete'] for x in result['streams'].values()))
                        pattern = bytes(range(256)) * 16
                        self.assertEqual((root / 'stdout.bin').read_bytes(), pattern * blocks)
                        self.assertEqual((root / 'stderr.bin').read_bytes(), pattern if mode == 0 else b'')

    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin supervisor')
    def test_forged_ack_never_starts_child(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            macos = root / 'Contents' / 'MacOS'
            resources = root / 'Contents' / 'Resources'
            macos.mkdir(parents=True)
            resources.mkdir(parents=True)
            supervisor = macos / 'supervisor'
            subprocess.run(['/usr/bin/clang', str(background_smoke.SOURCE), '-o', str(supervisor)],
                           check=True, capture_output=True, timeout=30)
            marker = root / 'child-ran'
            child = macos / 'smoke'
            child.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\n')
            child.chmod(0o755)
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen(1)
                listener.settimeout(5)
                (resources / 'config').write_bytes(smoke_bundle.CONFIG.pack(
                    listener.getsockname()[1], TOKEN, bytes(reversed(TOKEN)), native_clock() + 10))
                with subprocess.Popen([str(supervisor)], stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE) as process:
                    try:
                        conn, _ = listener.accept()
                        with conn:
                            conn.settimeout(5)
                            hello = bytearray()
                            while len(hello) < len(MAGIC) + len(TOKEN):
                                chunk = conn.recv(len(MAGIC) + len(TOKEN) - len(hello))
                                if not chunk:
                                    break
                                hello.extend(chunk)
                            self.assertEqual(hello, MAGIC + TOKEN)
                            conn.sendall(MAGIC + bytes(32))
                            self.assertEqual(conn.recv(1), b'')
                        process.communicate(timeout=5)
                        self.assertNotEqual(process.returncode, 0)
                        self.assertFalse(marker.exists())
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.communicate(timeout=5)

    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin supervisor')
    def test_queued_ack_and_disconnect_before_spawn(self):
        import signal
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            macos = root / 'Contents' / 'MacOS'
            resources = root / 'Contents' / 'Resources'
            macos.mkdir(parents=True)
            resources.mkdir(parents=True)
            supervisor = macos / 'supervisor'
            subprocess.run(['/usr/bin/clang', str(background_smoke.SOURCE), '-o', str(supervisor)],
                           check=True, capture_output=True, timeout=30)
            marker = root / 'child-ran'
            child = macos / 'smoke'
            child.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\n')
            child.chmod(0o755)
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen(1)
                listener.settimeout(5)
                (resources / 'config').write_bytes(smoke_bundle.CONFIG.pack(
                    listener.getsockname()[1], TOKEN, bytes(reversed(TOKEN)), native_clock() + 10))
                with subprocess.Popen([str(supervisor)], stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE) as process:
                    try:
                        conn, _ = listener.accept()
                        with conn:
                            conn.settimeout(5)
                            hello = b''
                            while len(hello) < len(MAGIC) + len(TOKEN):
                                chunk = conn.recv(len(MAGIC) + len(TOKEN) - len(hello))
                                self.assertTrue(chunk)
                                hello += chunk
                            self.assertEqual(hello, MAGIC + TOKEN)
                            os.kill(process.pid, signal.SIGSTOP)
                            deadline = time.monotonic() + 5
                            while True:
                                stopped, _ = os.waitpid(process.pid, os.WUNTRACED | os.WNOHANG)
                                if stopped:
                                    break
                                self.assertLess(time.monotonic(), deadline)
                                time.sleep(0.01)
                            conn.sendall(MAGIC + bytes(reversed(TOKEN)))
                            conn.shutdown(socket.SHUT_WR)
                            os.kill(process.pid, signal.SIGCONT)
                            process.communicate(timeout=5)
                        self.assertNotEqual(process.returncode, 0)
                        self.assertFalse(marker.exists())
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.communicate(timeout=5)

    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin supervisor')
    def test_invalid_configuration_never_starts_child(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            macos = root / 'Contents' / 'MacOS'
            resources = root / 'Contents' / 'Resources'
            macos.mkdir(parents=True)
            resources.mkdir(parents=True)
            supervisor = macos / 'supervisor'
            subprocess.run(['/usr/bin/clang', str(background_smoke.SOURCE), '-o', str(supervisor)],
                           check=True, capture_output=True, timeout=30)
            marker = root / 'child-ran'
            child = macos / 'smoke'
            child.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\n')
            child.chmod(0o755)
            config = resources / 'config'
            expired = smoke_bundle.CONFIG.pack(1234, TOKEN, bytes(reversed(TOKEN)),
                                               native_clock() - 1)
            for contents in (None, b'', bytes(73), bytes(75), expired):
                if contents is not None:
                    config.write_bytes(contents)
                result = subprocess.run([str(supervisor)], capture_output=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(marker.exists())


@mock.patch('check.os.waitid', return_value=mock.Mock(si_pid=123, si_code=os.CLD_EXITED))
class GateEvidenceTests(unittest.TestCase):
    @contextlib.contextmanager
    def recorded_screen_lock(self):
        entered = []

        @contextlib.contextmanager
        def exclusive(name):
            entered.append(name)
            yield

        with mock.patch.object(check.check_runner, 'exclusive', exclusive):
            yield entered

    @contextlib.contextmanager
    def recorded_cleanup(self, h, process):
        """Record cleanup instead of sending signals or sleeping for real.

        A 'note' event marks where run_smoke publishes the command record,
        which precedes evidence classification, so it must follow all cleanup.
        """
        events = []
        status = process.wait.return_value
        process.wait.side_effect = lambda *args, **kwargs: events.append(('wait',)) or status
        note_index = h.note_index
        h.note_index = lambda line: events.append(('note',)) or note_index(line)
        with mock.patch('check.os.kill', side_effect=lambda *args: events.append(('kill',) + args)), \
             mock.patch('check.os.killpg', side_effect=lambda *args: events.append(('killpg',) + args)), \
             mock.patch('check.time.sleep', side_effect=lambda seconds: events.append(('sleep', seconds))):
            yield events

    def assert_exit_cleanup(self, events, pid=123):
        """Exited leader: kill its group, reap it, wait 5s, then record.

        run_smoke publishes the LOG note and, when classification fails, a
        later OUTCOME note; both must come after the whole cleanup sequence.
        """
        self.assertEqual(events[:3], [('killpg', pid, signal.SIGKILL), ('wait',), ('sleep', 5)])
        notes = events[3:]
        self.assertTrue(notes)
        self.assertEqual(set(notes), {('note',)})

    def test_launcher_diagnostics_cannot_supply_smoke_evidence(self, _waitid):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            root = evidence / 'smoke-run-debug'
            root.mkdir()
            (root / 'launcher.log').write_text(
                'SMOKE_FIRST_SUBMITTED pid=123\n'
                'SMOKE ok frames=3 submitted=3 pid_samples=2\n'
                'Metal API Validation Enabled\n')
            (root / 'preparation.log').write_bytes(b'')
            for name in ('stdout', 'stderr'):
                (root / (name + '.bin')).write_bytes(b'')
            result = dict(helper_exit=0, open_exit=0, error=None, reason=0,
                          wait_kind=1, wait_value=0, launcher_log='launcher.log',
                          preparation_log='preparation.log', launcher_truncated=False,
                          streams={name: dict(path=name + '.bin', complete=True, bytes=0)
                                   for name in ('stdout', 'stderr')})
            (root / 'result.json').write_text(json.dumps(result))
            h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=lambda _: None)
            process = mock.Mock(pid=123)
            process.wait.return_value = 0
            with mock.patch('check.subprocess.Popen', return_value=process), \
                 self.recorded_cleanup(h, process) as events:
                with self.assertRaisesRegex(check.Gate, 'smoke assertion failure'):
                    check.run_smoke(h, 'smoke', 'debug')
            self.assert_exit_cleanup(events)
            self.assertEqual(h.commands[0]['outcome'], 'smoke assertion failure')

    def test_interrupted_gate_kills_and_reaps_launcher_group(self, _waitid):
        from types import SimpleNamespace
        import signal
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=lambda _: None)
            process = mock.Mock(pid=12345)
            process.wait.return_value = 7
            old = signal.getsignal(signal.SIGINT)

            def spawn(*args, **kwargs):
                self.assertEqual(kwargs['process_group'], 0)
                signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                return process

            with mock.patch('check.subprocess.Popen', side_effect=spawn), \
                 mock.patch('check.os.waitid', return_value=None), \
                 mock.patch('check.os.kill') as kill, \
                 mock.patch('check.os.killpg') as killpg, \
                 mock.patch('check.time.monotonic', side_effect=[0, 0, 11]), \
                 mock.patch('check.time.sleep') as sleep:
                with self.assertRaises(KeyboardInterrupt):
                    check.run_smoke(h, 'smoke', 'debug')
            sleep.assert_called_once_with(5)
            kill.assert_called_once_with(12345, signal.SIGTERM)
            killpg.assert_called_once_with(12345, signal.SIGKILL)
            process.wait.assert_called_once()
            self.assertIs(signal.getsignal(signal.SIGINT), old)
            self.assertIn('EXIT 7 timeout=False', next((evidence / 'logs').iterdir()).read_text())

    def test_signal_error_records_status(self, _waitid):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            notes = []
            h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=notes.append)
            process = mock.Mock(pid=123)
            process.wait.return_value = 7
            with mock.patch('check.subprocess.Popen', return_value=process), \
                 mock.patch('check.os.killpg', side_effect=PermissionError('group denied')) as killpg, \
                 mock.patch('check.time.sleep') as sleep:
                with self.assertRaises(PermissionError):
                    check.run_smoke(h, 'smoke', 'debug')
            # Signaling is attempted on the normal path and again during failure cleanup.
            self.assertEqual(killpg.call_args_list, [mock.call(123, signal.SIGKILL)] * 2)
            process.wait.assert_called_once_with(timeout=2)
            sleep.assert_called_once_with(5)
            self.assertEqual(h.commands[0]['exit'], 7)
            self.assertFalse(h.commands[0]['evidence_valid'])
            self.assertIn('EXIT 7', Path(h.commands[0]['log']).read_text())
            self.assertTrue(any('OUTCOME' in note for note in notes))

    def test_missing_result_is_recorded_in_index(self, _waitid):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            notes = []
            h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=notes.append)
            process = mock.Mock(pid=123)
            process.wait.return_value = 1
            with mock.patch('check.subprocess.Popen', return_value=process), \
                 self.recorded_cleanup(h, process) as events:
                with self.assertRaisesRegex(check.Gate, 'missing or invalid smoke evidence'):
                    check.run_smoke(h, 'smoke', 'debug')
            self.assert_exit_cleanup(events)
            self.assertEqual(h.commands[0]['outcome'], 'missing or invalid evidence')
            self.assertTrue(any(line.startswith('OUTCOME smoke-run-debug missing or invalid evidence') for line in notes))

    def test_timeout_without_result_is_written_to_manifest(self, _waitid):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            evidence = Path(tmp)
            (evidence / 'logs').mkdir()
            notes = []
            h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=notes.append,
                                run_id='test', started=0, notes={}, coverage={}, index=evidence / 'index',
                                manifest=evidence / 'manifest.json', run_tmp=evidence / 'private')
            process = mock.Mock(pid=12345)
            process.wait.return_value = -9
            with mock.patch('check.subprocess.Popen', return_value=process), \
                 mock.patch('check.os.waitid', return_value=None), \
                 mock.patch('check.os.kill') as kill, mock.patch('check.os.killpg') as killpg, \
                 mock.patch('check.time.monotonic', side_effect=[0, 1, 2, 13]), \
                 mock.patch('check.time.sleep') as sleep:
                with self.assertRaisesRegex(check.Gate, 'gate timeout'):
                    check.run_smoke(h, 'smoke', 'debug', timeout=1)
            kill.assert_called_once_with(12345, signal.SIGTERM)
            killpg.assert_called_once_with(12345, signal.SIGKILL)
            self.assertEqual(sleep.call_args_list[-1], mock.call(5))
            check.Harness.finish(h, False, 'gate timeout')
            record = json.loads(h.manifest.read_text())['commands'][0]
            self.assertTrue(record['timeout'])
            self.assertFalse(record['evidence_valid'])
            self.assertEqual(record['outcome'], 'gate timeout')
            self.assertTrue(any('OUTCOME smoke-run-debug gate timeout' in line for line in notes))

    def test_terminal_failures_are_classified(self, _waitid):
        from types import SimpleNamespace
        for reason, kind, value, complete, expected in ((0, 1, 7, True, 'child exit 7'),
                                                         (0, 1, 124, True, 'child exit 124'),
                                                         (0, 2, 9, True, 'child signal 9'),
                                                         (1, 2, 9, True, 'supervisor timeout'),
                                                         (1, 2, 9, False, 'supervisor timeout')):
            with self.subTest(expected=expected), tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
                evidence = Path(tmp)
                (evidence / 'logs').mkdir()
                root = evidence / 'smoke-run-debug'
                root.mkdir()
                for name in ('launcher.log', 'preparation.log', 'stdout.bin', 'stderr.bin'):
                    (root / name).write_bytes(b'')
                exit_code = 124 if reason == 1 else value if kind == 1 else 128 + value
                result = dict(helper_exit=exit_code, open_exit=0, error=None, reason=reason,
                              wait_kind=kind, wait_value=value, launcher_log='launcher.log', preparation_log='preparation.log',
                              launcher_truncated=False, streams={name: dict(path=name + '.bin',
                              complete=complete, bytes=0) for name in ('stdout', 'stderr')})
                (root / 'result.json').write_text(json.dumps(result))
                h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=lambda _: None)
                process = mock.Mock(pid=123)
                process.wait.return_value = exit_code
                with mock.patch('check.subprocess.Popen', return_value=process), \
                     self.recorded_cleanup(h, process) as events:
                    with self.assertRaisesRegex(check.Gate, expected):
                        check.run_smoke(h, 'smoke', 'debug')
                self.assert_exit_cleanup(events)
                self.assertEqual(h.commands[0]['outcome'], expected)

    def test_authenticated_prefixed_banner_and_diagnostics(self, _waitid):
        from types import SimpleNamespace
        marker = b'SMOKE_FIRST_SUBMITTED pid=123\nSMOKE ok frames=3 submitted=3 pid_samples=2\n'
        banner = b'2026-12-21 01:17:24.875 smoke[78695:52875665] Metal API Validation Enabled\n'
        for stderr, accepted in ((banner, True), (banner + b'MTLDebug error\n', False),
                                 (banner.replace(b'smoke[', b'other['), False)):
            with self.subTest(stderr=stderr), tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
                evidence = Path(tmp)
                (evidence / 'logs').mkdir()
                root = evidence / 'smoke-run-debug'
                root.mkdir()
                (root / 'launcher.log').write_bytes(b'')
                (root / 'preparation.log').write_bytes(b'')
                streams = {'stdout': marker, 'stderr': stderr}
                for name, data in streams.items():
                    (root / (name + '.bin')).write_bytes(data)
                result = dict(helper_exit=0, open_exit=0, error=None, reason=0,
                              wait_kind=1, wait_value=0, launcher_log='launcher.log',
                              preparation_log='preparation.log', launcher_truncated=False,
                              streams={name: dict(path=name + '.bin', complete=True, bytes=len(data))
                                       for name, data in streams.items()})
                (root / 'result.json').write_text(json.dumps(result))
                h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=lambda _: None)
                process = mock.Mock(pid=123)
                process.wait.return_value = 0
                with mock.patch('check.subprocess.Popen', return_value=process), \
                     self.recorded_cleanup(h, process) as events:
                    if accepted:
                        self.assertEqual(check.run_smoke(h, 'smoke', 'debug'),
                                         [marker.decode(), stderr.decode()])
                    else:
                        with self.assertRaisesRegex(check.Gate, 'smoke assertion failure'):
                            check.run_smoke(h, 'smoke', 'debug')
                self.assert_exit_cleanup(events)

    def test_metal_banner_must_be_wholly_in_one_child_stream(self, _waitid):
        from types import SimpleNamespace
        marker = 'SMOKE_FIRST_SUBMITTED pid=123\nSMOKE ok frames=3 submitted=3 pid_samples=2\n'
        for out, err, accepted in (
            (marker + 'Metal API Validation Enabled', '', True),
            (marker, 'Metal API Validation Enabled', True),
            (marker, '2026-12-21 01:17:24.875 smoke[78695:52875665] Metal API Validation Enabled', True),
            (marker + '2026-12-21 01:17:24.875 smoke[78695:52875665] Metal API Validation Enabled', '', True),
            (marker, '2026-12-21 01:17:24.875 other[78695:52875665] Metal API Validation Enabled', False),
            (marker, '2026-12-21 01:17:24.875 smoke[abc:52875665] Metal API Validation Enabled', False),
            (marker, '2026-12-21 01:17:24.87 smoke[78695:52875665] Metal API Validation Enabled', False),
            (marker, 'extra 2026-12-21 01:17:24.875 smoke[78695:52875665] Metal API Validation Enabled', False),
            (marker, '2026-12-21 01:17:24.875 smoke[78695:52875665] Metal API Validation Enabled extra', False),
            (marker + '2026-12-21 01:17:24.875 smoke[78695:', '52875665] Metal API Validation Enabled', False),
            (marker + 'Metal API Validation ', 'Enabled', False),
        ):
            with self.subTest(out=out, err=err):
                h = SimpleNamespace(coverage={})
                with mock.patch('check.build_exe'), mock.patch('check.check_otool'), \
                     mock.patch('check.run_smoke', return_value=(out, err)), \
                     self.recorded_screen_lock() as entered:
                    if accepted:
                        check.gate_smoke(h)
                        self.assertEqual(h.coverage['smoke_submitted_debug'], 3)
                    else:
                        with self.assertRaisesRegex(check.Gate, 'missing foreground PID or Metal validation'):
                            check.gate_smoke(h)
                self.assertEqual(entered, ['screen'])

    def test_metal_diagnostics_in_either_child_stream_fail(self, _waitid):
        from types import SimpleNamespace
        marker = ('SMOKE_FIRST_SUBMITTED pid=123\n'
                  'SMOKE ok frames=3 submitted=3 pid_samples=2\n'
                  'Metal API Validation Enabled\n')
        for out, err in ((marker + 'MTLDebug error\n', ''),
                         (marker, 'MTLDebug error\n'),
                         (marker, 'MTLDebug error Metal API Validation Enabled\n')):
            with self.subTest(out=out, err=err):
                h = SimpleNamespace(coverage={})
                with mock.patch('check.build_exe'), mock.patch('check.check_otool'), \
                     mock.patch('check.run_smoke', return_value=(out, err)), \
                     self.recorded_screen_lock() as entered:
                    with self.assertRaisesRegex(check.Gate, 'Metal validation diagnostics'):
                        check.gate_smoke(h)
                self.assertEqual(entered, ['screen'])

    def test_gate_rejects_incomplete_or_inconsistent_child_evidence(self, _waitid):
        from types import SimpleNamespace
        for defect in ('none', 'incomplete', 'size', 'status', 'launcher', 'boolean_reason', 'boolean_kind', 'error_type', 'unknown_reason', 'missing_status', 'missing_terminal'):
            with self.subTest(defect=defect), tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
                evidence = Path(tmp)
                (evidence / 'logs').mkdir()
                root = evidence / 'smoke-run-debug'
                root.mkdir()
                (root / 'launcher.log').write_bytes(b'')
                (root / 'preparation.log').write_bytes(b'')
                output = b'SMOKE_FIRST_SUBMITTED pid=123\nSMOKE ok frames=3 submitted=3 pid_samples=2\nMetal API Validation Enabled\n'
                (root / 'stdout.bin').write_bytes(output)
                (root / 'stderr.bin').write_bytes(b'')
                result = dict(helper_exit=0, open_exit=0, error=None, reason=0,
                              wait_kind=1, wait_value=0, launcher_log='launcher.log', preparation_log='preparation.log',
                              launcher_truncated=False, streams={
                                  'stdout': dict(path='stdout.bin', complete=True, bytes=len(output)),
                                  'stderr': dict(path='stderr.bin', complete=True, bytes=0)})
                if defect == 'incomplete': result['streams']['stdout']['complete'] = False
                if defect == 'size': result['streams']['stdout']['bytes'] = 11
                if defect == 'status': result['wait_value'] = 1
                if defect == 'launcher': result['open_exit'] = 1
                if defect == 'boolean_reason': result['reason'] = False
                if defect == 'boolean_kind': result['wait_kind'] = True
                if defect == 'error_type': result['error'] = 42
                if defect == 'unknown_reason': result['reason'] = 99
                if defect == 'missing_status': result['wait_value'] = None
                if defect == 'missing_terminal':
                    result.update(reason=None, wait_kind=None, wait_value=None,
                                  error='connection closed', helper_exit=1)
                (root / 'result.json').write_text(json.dumps(result))
                h = SimpleNamespace(evidence=evidence, counter=0, env={}, commands=[], note_index=lambda _: None)
                process = mock.Mock(pid=123)
                process.wait.return_value = 1 if defect == 'missing_terminal' else 0
                with mock.patch('check.subprocess.Popen', return_value=process), \
                     self.recorded_cleanup(h, process) as events:
                    if defect == 'none':
                        self.assertEqual(check.run_smoke(h, 'smoke', 'debug'), [output.decode(), ''])
                    else:
                        with self.assertRaises(check.Gate):
                            check.run_smoke(h, 'smoke', 'debug')
                    self.assert_exit_cleanup(events)
                    if defect != 'none':
                        if defect == 'missing_terminal':
                            self.assertFalse(h.commands[0]['evidence_valid'])
                            self.assertIn('connection closed', h.commands[0]['evidence_error'])


class DecoderTests(unittest.TestCase):
    def test_fragmented(self):
        d = Decoder(TOKEN)
        for b in frame(1, b'abc') + terminal():
            d.feed(bytes([b]))
        self.assertEqual(d.finish(), (0, 1, 0, 3))
        self.assertEqual(d.stdout, b'abc')

    def test_reject_invalid_results(self):
        for change in (dict(token=b'x' * 32), dict(out=4), dict(complete=1),
                       dict(wait_kind=0), dict(reason=1, wait_kind=0)):
            d = Decoder(TOKEN)
            with self.assertRaises(ProtocolError):
                d.feed(frame(1, b'abc') + terminal(**change))

    def test_missing_and_trailing(self):
        d = Decoder(TOKEN)
        with self.assertRaises(ProtocolError):
            d.finish()
        with self.assertRaises(ProtocolError):
            d.feed(frame(1, b'abc') + terminal() + b'x')

    def test_every_truncated_terminal_is_rejected(self):
        wire = terminal(out=0)
        for length in range(len(wire)):
            with self.subTest(length=length), self.assertRaises(ProtocolError):
                decoder = Decoder(TOKEN)
                decoder.feed(wire[:length])
                decoder.finish()

    def test_later_frames_after_terminal_are_rejected(self):
        for extra in (terminal(out=0), frame(1, b'x'), frame(2, b'x')):
            with self.subTest(extra=extra), self.assertRaises(ProtocolError):
                d = Decoder(TOKEN)
                d.feed(terminal(out=0))
                d.feed(extra)

    def test_frame_limits_and_truncation(self):
        for wire in (frame(9, b''), bytes([1]) + struct.pack('!I', 0),
                     bytes([2]) + struct.pack('!I', MAX_CHUNK + 1)):
            with self.subTest(wire=wire), self.assertRaises(ProtocolError):
                Decoder(TOKEN).feed(wire)
        d = Decoder(TOKEN)
        d.feed(frame(1, b'abc')[:-1])
        with self.assertRaises(ProtocolError):
            d.finish()
        d = Decoder(TOKEN)
        for _ in range(MAX_OUTPUT // MAX_CHUNK):
            d.feed(frame(1, b'a' * MAX_CHUNK))
        with self.assertRaises(ProtocolError):
            d.feed(frame(2, b'x'))

    def test_signal_and_timeout_status_are_preserved(self):
        for reason, kind, value in ((0, 2, 9), (1, 2, 15), (0, 1, 42)):
            d = Decoder(TOKEN)
            d.feed(terminal(reason=reason, wait_kind=kind, value=value, out=0))
            self.assertEqual(d.finish(), (reason, kind, value, 3))

    def test_reject_unknown_terminal_discriminants(self):
        for change in (dict(reason=3), dict(wait_kind=3)):
            with self.subTest(change=change), self.assertRaises(ProtocolError):
                Decoder(TOKEN).feed(terminal(out=0, **change))

    def test_reject_non_darwin_signal(self):
        for value in (0, 32, 127):
            with self.subTest(value=value), self.assertRaises(ProtocolError):
                Decoder(TOKEN).feed(terminal(wait_kind=2, value=value, out=0))

    def test_reject_invalid_exit_status_and_completeness_bits(self):
        for change in (dict(wait_kind=1, value=-1), dict(wait_kind=1, value=256),
                       dict(reason=2, wait_kind=0, value=1),
                       dict(reason=2, complete=4)):
            with self.subTest(change=change), self.assertRaises(ProtocolError):
                Decoder(TOKEN).feed(terminal(out=0, **change))

    def test_interleaved_streams_require_separate_exact_counts(self):
        wire = frame(2, b'err') + frame(1, b'out') + frame(2, b'!')
        d = Decoder(TOKEN)
        d.feed(wire + terminal(out=3, err=4))
        self.assertEqual(d.finish(), (0, 1, 0, 3))
        self.assertEqual(bytes(d.stdout), b'out')
        self.assertEqual(bytes(d.stderr), b'err!')
        for counts in (dict(out=4, err=3), dict(out=3, err=3)):
            with self.subTest(counts=counts), self.assertRaises(ProtocolError):
                Decoder(TOKEN).feed(wire + terminal(**counts))


class HandshakeTests(unittest.TestCase):
    def test_closed_ack_connection_fails_without_retrying(self):
        conn = mock.Mock()
        conn.recv.return_value = MAGIC + TOKEN
        conn.send.return_value = 0
        with self.assertRaisesRegex(HandshakeError, 'ack connection closed'):
            accept_hello(conn, TOKEN, TOKEN, native_clock() + 1,
                         ready=lambda *_: True)
        self.assertEqual(conn.send.call_count, 1)

    def test_short_ack_writes_are_completed(self):
        conn = mock.Mock()
        conn.recv.return_value = MAGIC + TOKEN
        sent = bytearray()

        def short_send(data):
            part = bytes(data[:3])
            sent.extend(part)
            return len(part)

        conn.send.side_effect = short_send
        accept_hello(conn, TOKEN, b'a' * 32, native_clock() + 1,
                     ready=lambda *_: True)
        self.assertEqual(sent, MAGIC + b'a' * 32)
        self.assertGreater(conn.send.call_count, 1)

    def test_wrong_protocol_magic_never_gets_acknowledgement(self):
        parent, peer = socket.socketpair()
        self.addCleanup(parent.close)
        self.addCleanup(peer.close)
        peer.sendall(b'X' + MAGIC[1:] + TOKEN)
        with self.assertRaises(HandshakeError):
            accept_hello(parent, TOKEN, TOKEN, native_clock() + 1)
        peer.setblocking(False)
        with self.assertRaises(BlockingIOError):
            peer.recv(100)

    def test_hello_just_before_deadline_and_late_hello(self):
        for now, accepted in ((0.99, True), (1.0, False)):
            with self.subTest(now=now):
                parent, peer = socket.socketpair()
                try:
                    peer.sendall(MAGIC + TOKEN)
                    with mock.patch('smoke_handshake.native_clock', return_value=now):
                        if accepted:
                            accept_hello(parent, TOKEN, TOKEN, 1, ready=lambda *_: True)
                            self.assertEqual(peer.recv(100), MAGIC + TOKEN)
                        else:
                            with self.assertRaises(HandshakeError):
                                accept_hello(parent, TOKEN, TOKEN, 1, ready=lambda *_: True)
                finally:
                    parent.close()
                    peer.close()

    def test_final_ack_must_finish_before_deadline(self):
        parent, peer = socket.socketpair()
        self.addCleanup(parent.close)
        self.addCleanup(peer.close)
        peer.sendall(MAGIC + TOKEN)
        with mock.patch('smoke_handshake.native_clock', side_effect=[0, 0, 0, 2]):
            with self.assertRaises(HandshakeError):
                accept_hello(parent, TOKEN, TOKEN, 1, ready=lambda *_: True)

    def test_valid_and_invalid_hello(self):
        for token, valid in ((TOKEN, True), (b'x' * 32, False)):
            with self.subTest(valid=valid):
                parent, peer = socket.socketpair()
                self.addCleanup(parent.close)
                self.addCleanup(peer.close)
                peer.sendall(MAGIC + token)
                if valid:
                    accept_hello(parent, TOKEN, b'a' * 32, native_clock() + 1)
                    self.assertEqual(peer.recv(100), MAGIC + b'a' * 32)
                else:
                    with self.assertRaises(HandshakeError):
                        accept_hello(parent, TOKEN, b'a' * 32, native_clock() + 1)

    def test_missing_and_expired_hello(self):
        if True:
            parent, peer = socket.socketpair()
            self.addCleanup(parent.close)
            self.addCleanup(peer.close)
            peer.close()
            with self.assertRaises(HandshakeError):
                accept_hello(parent, TOKEN, TOKEN, native_clock() + 1)
        if True:
            parent, peer = socket.socketpair()
            self.addCleanup(parent.close)
            self.addCleanup(peer.close)
            peer.sendall(MAGIC + TOKEN)
            with self.assertRaises(HandshakeError):
                accept_hello(parent, TOKEN, TOKEN, native_clock() - 1)

    def test_partial_hello_never_gets_acknowledgement(self):
        parent, peer = socket.socketpair()
        self.addCleanup(parent.close)
        self.addCleanup(peer.close)
        peer.sendall(MAGIC + TOKEN[:-1])
        peer.shutdown(socket.SHUT_WR)
        with self.assertRaises(HandshakeError):
            accept_hello(parent, TOKEN, b'a' * 32, native_clock() + 1)
        peer.setblocking(False)
        with self.assertRaises(BlockingIOError):
            peer.recv(100)

    def test_fragmented_terminal_must_be_complete(self):
        wire = terminal(out=0)
        for length in (1, 5, len(wire) - 1):
            with self.subTest(length=length):
                d = Decoder(TOKEN)
                d.feed(wire[:length])
                with self.assertRaises(ProtocolError):
                    d.finish()


class BundleTests(unittest.TestCase):
    def test_preparation_preserves_only_owned_temporary_environment(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            smoke = root / 'input'
            smoke.write_bytes(b'x')
            calls = []
            env = {'TMPDIR': tmp, 'TMP': tmp, 'TEMP': tmp, 'UNRELATED_SECRET': 'hidden'}
            with mock.patch.dict(os.environ, env, clear=True):
                smoke_bundle.prepare(root, smoke, root / 's.c', 1234, TOKEN, TOKEN, 100,
                                     run=lambda *a, **kw: calls.append(kw), clock=lambda: 0)
            for call in calls:
                self.assertEqual(call['env'], {'PATH': '/usr/bin:/bin', 'LANG': 'C',
                                               'TMPDIR': tmp, 'TMP': tmp, 'TEMP': tmp})

    def test_bundle_layout_and_signing_order(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            smoke = root / 'input'
            smoke.write_bytes(b'smoke executable')
            calls = []
            def run(argv, **kwargs):
                calls.append((argv, kwargs))
            app = smoke_bundle.prepare(root, smoke, root / 'supervisor.c', 1234,
                                       TOKEN, b'a' * 32, 100, run=run, clock=lambda: 0)
            contents = app / 'Contents'
            info = plistlib.loads((contents / 'Info.plist').read_bytes())
            self.assertIs(info['LSUIElement'], True)
            self.assertEqual(info['CFBundleExecutable'], 'SceneCheck')
            self.assertEqual((contents / 'MacOS' / 'smoke').read_bytes(), b'smoke executable')
            self.assertEqual(stat.S_IMODE((contents / 'Resources' / 'config').stat().st_mode), 0o600)
            self.assertEqual(smoke_bundle.CONFIG.unpack((contents / 'Resources' / 'config').read_bytes()),
                             (1234, TOKEN, b'a' * 32, 100))
            self.assertEqual([Path(c[0][0]).name for c in calls],
                             ['cc', 'codesign', 'codesign', 'codesign', 'codesign'])
            self.assertEqual([c[0][-1] for c in calls[1:]],
                             [str(contents / 'MacOS' / 'smoke'), str(app),
                              str(contents / 'MacOS' / 'smoke'), str(app)])
            self.assertTrue(all(c[1]['check'] and c[1]['timeout'] <= 20 for c in calls))

    def test_each_preparation_command_failure_stops_the_pipeline(self):
        for failure_index in range(5):
            with self.subTest(failure_index=failure_index), tempfile.TemporaryDirectory(
                    dir=background_smoke.raven_output.home()) as tmp:
                root = Path(tmp)
                smoke = root / 'input'
                smoke.write_bytes(b'x')
                calls = []
                def run(argv, **kwargs):
                    calls.append(argv)
                    if len(calls) == failure_index + 1:
                        raise subprocess.CalledProcessError(1, argv)
                with self.assertRaises(smoke_bundle.BundleError):
                    smoke_bundle.prepare(root, smoke, root / 's.c', 1234, TOKEN,
                                         TOKEN, 100, run=run, clock=lambda: 0)
                self.assertEqual(len(calls), failure_index + 1)

    def test_preparation_stops_when_command_finishes_after_deadline(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            smoke = root / 'input'
            smoke.write_bytes(b'x')
            calls = []
            clock = iter((0, 0, 21))
            with self.assertRaises(smoke_bundle.BundleError):
                smoke_bundle.prepare(root, smoke, root / 's.c', 1234, TOKEN, TOKEN, 100,
                                     run=lambda *a, **k: calls.append(a), clock=lambda: next(clock))
            self.assertEqual(len(calls), 1)

    def test_nonfinite_deadline_is_rejected_before_preparation(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            for cutoff in (float('nan'), float('inf'), float('-inf')):
                with self.subTest(cutoff=cutoff), self.assertRaises(smoke_bundle.BundleError):
                    smoke_bundle.prepare(root, root / 'input', root / 's.c', 1234, TOKEN, TOKEN, cutoff,
                                         run=lambda *a, **k: self.fail('unexpected command'), clock=lambda: 0)
            self.assertFalse((root / 'SceneCheck.app').exists())

    def test_invalid_configuration_and_failed_signing_fail_closed(self):
        with tempfile.TemporaryDirectory(dir=background_smoke.raven_output.home()) as tmp:
            root = Path(tmp)
            smoke = root / 'input'
            smoke.write_bytes(b'x')
            with self.assertRaises(smoke_bundle.BundleError):
                smoke_bundle.prepare(root, smoke, root / 's.c', 0, TOKEN, TOKEN, 100,
                                     run=lambda *a, **k: self.fail('unexpected command'), clock=lambda: 0)
            def fail(*args, **kwargs):
                raise OSError('signing failed')
            with self.assertRaises(smoke_bundle.BundleError):
                smoke_bundle.prepare(root, smoke, root / 's.c', 1234, TOKEN, TOKEN, 100,
                                     run=fail, clock=lambda: 0)


class DiagnosticTests(unittest.TestCase):
    def test_bounded_and_labelled(self):
        from smoke_diagnostics import Diagnostics
        d = Diagnostics(20)
        d.append('stdout', b'abc')
        d.append('stderr', b'0123456789')
        self.assertEqual(bytes(d.data), b'stdout: abcstderr: 0')
        self.assertTrue(d.truncated)
        d.append('stdout', b'excess')
        self.assertEqual(len(d.data), 20)
        with self.assertRaises(ValueError):
            d.append('other', b'x')


# These wait for real time limits and hardly compute. Longest first.
WAITING = (
    'NativeSupervisorTests.test_live_disconnect_and_silent_deadline_reap_child',
    'LauncherTests.test_real_helper_timeout',
    'LauncherTests.test_live_gate_timeout',
    'LauncherTests.test_forced_preparation_group',
)


def test_ids(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from test_ids(item)
        else:
            yield item.id().removeprefix('__main__.').removeprefix('test_check_smoke.')


def run_suite():
    """Every test once: each waiting test in its own process, beside one process with the others.

    Processes, because the tests own signal handlers, alarms and module patches.
    They stay in this process group, which the gate stops as a whole.
    """
    names = list(test_ids(unittest.defaultTestLoader.loadTestsFromModule(sys.modules['__main__'])))
    missing = set(WAITING) - set(names)
    if missing or len(set(names)) != len(names):
        raise SystemExit(f'waiting tests missing {sorted(missing)}, or a test is listed twice')
    groups = [[name] for name in WAITING] + [[name for name in names if name not in WAITING]]

    def run(group):
        done = subprocess.run([sys.executable, '-B', __file__, *group], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
        ran = re.findall(r'^Ran (\d+) tests? in ', done.stdout, re.MULTILINE)
        return done.returncode == 0 and ran == [str(len(group))], done.stdout

    # The gate that started this suite already holds its machine slot.
    os.environ.setdefault('CHECK_UNDER_RUNNER', '1')
    results = check.check_runner.parallel([(group[0], lambda group=group: run(group)) for group in groups])
    for _, output in results:
        print(output, end='', flush=True)
    passed = all(ok for ok, _ in results)
    print(f"{len(names)} tests in {len(groups)} processes: {'OK' if passed else 'FAILED'}", flush=True)
    return 0 if passed else 1


if __name__ == '__main__':
    # Include gate-level evidence and interruption regressions in the prescribed suite.
    from test_check_smoke import SmokeEvidenceTests
    if len(sys.argv) > 1:
        unittest.main()
    sys.exit(run_suite())
