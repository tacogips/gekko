"""Launch the signed scene smoke bundle and publish parent-owned evidence."""
import json
import os
from pathlib import Path
import secrets
import selectors
import signal
import socket
import subprocess
import sys
import time

import smoke_bundle
from smoke_diagnostics import Diagnostics
from smoke_handshake import HandshakeError, accept_hello, native_clock
from smoke_protocol import Decoder, ProtocolError

import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import raven_output

OPEN = '/usr/bin/open'
SOURCE = Path(__file__).with_name('smoke_supervisor.c')


class LaunchError(RuntimeError):
    pass


def interrupt(signum, _frame):
    raise LaunchError(f'interrupted by signal {signum}')


def launch(executable, root, *, open_tool=OPEN):
    previous_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
    start = native_clock()
    hello, ack = secrets.token_bytes(32), secrets.token_bytes(32)
    decoder = Decoder(hello)
    diagnostics = Diagnostics()
    launcher = None
    terminal = None
    attempting_ack = False
    cleanup_until = None
    error = None

    with (root / 'preparation.log').open('wb') as prep_log:
        def prepare_command(argv, **options):
            options.update(stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            prep_log.write(('$ ' + ' '.join(map(str, argv)) + '\n').encode())
            prep_log.flush()
            process = subprocess.Popen(argv, **{key: val for key, val in options.items()
                                                if key not in ('check', 'timeout')})
            eof = False
            remaining_bytes = 1024 * 1024
            truncated = False

            def drain(deadline):
                nonlocal eof, remaining_bytes, truncated
                with selectors.DefaultSelector() as pipe_events:
                    pipe_events.register(process.stdout, selectors.EVENT_READ)
                    while not eof:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0 or not pipe_events.select(remaining):
                            raise subprocess.TimeoutExpired(argv, options['timeout'])
                        data = os.read(process.stdout.fileno(), 65536)
                        if data:
                            truncated |= len(data) > remaining_bytes
                            prep_log.write(data[:remaining_bytes])
                            remaining_bytes -= min(len(data), remaining_bytes)
                        else:
                            eof = True

            try:
                deadline = time.monotonic() + options['timeout']
                drain(deadline)
                rc = process.wait(timeout=max(0, deadline - time.monotonic()))
            except BaseException:
                try:
                    process.kill()
                except ProcessLookupError:
                    pass
                cleanup_deadline = time.monotonic() + 2
                try:
                    if not eof:
                        drain(cleanup_deadline)
                except (OSError, subprocess.TimeoutExpired):
                    pass
                process.wait()
                raise
            finally:
                process.stdout.close()
                if truncated:
                    prep_log.write(b'\n--- DIAGNOSTICS TRUNCATED ---\n')
                if not eof:
                    prep_log.write(b'\n--- DIAGNOSTICS INCOMPLETE ---\n')
                if process.returncode is not None:
                    prep_log.write(f'\n--- EXIT {process.returncode} ---\n'.encode())
                prep_log.flush()
            if truncated:
                raise LaunchError("preparation diagnostics truncated")
            if rc:
                raise subprocess.CalledProcessError(rc, argv)

        with selectors.DefaultSelector() as events:
            def service(deadline):
                remaining = deadline - native_clock()
                if remaining <= 0:
                    return []
                ready = []
                for key, mask in events.select(remaining):
                    if key.data in ('stdout', 'stderr'):
                        data = os.read(key.fd, 65536)
                        if data:
                            diagnostics.append(key.data, data)
                        else:
                            events.unregister(key.fileobj)
                    else:
                        ready.append((key, mask))
                return ready

            try:
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
                    listener.bind(('127.0.0.1', 0))
                    listener.listen(1)
                    app = smoke_bundle.prepare(root, executable, SOURCE, listener.getsockname()[1],
                                               hello, ack, start + 35, run=prepare_command)
                    launched = native_clock()
                    if launched >= start + 20:
                        raise LaunchError('bundle preparation deadline exceeded')
                    handshake_deadline = launched + 15
                    launcher = subprocess.Popen(
                        [open_tool, '-g', '-n', '-W', app], cwd='/',
                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                        env={'PATH': '/usr/bin:/bin', 'LANG': 'C'})
                    events.register(launcher.stdout, selectors.EVENT_READ, 'stdout')
                    events.register(launcher.stderr, selectors.EVENT_READ, 'stderr')
                    events.register(listener, selectors.EVENT_READ)
                    try:
                        while not service(min(handshake_deadline, native_clock() + 0.1)):
                            if launcher.poll() not in (None, 0):
                                raise LaunchError('LaunchServices failed before handshake')
                            if native_clock() >= handshake_deadline:
                                raise LaunchError('supervisor connection deadline exceeded')
                        conn, _ = listener.accept()
                    finally:
                        events.unregister(listener)
                    listener.close()
                    with conn:
                        def handshake_ready(writing, deadline):
                            nonlocal attempting_ack
                            if writing:
                                attempting_ack = True
                            events.register(conn, selectors.EVENT_WRITE if writing else selectors.EVENT_READ)
                            try:
                                while native_clock() < deadline:
                                    if service(deadline):
                                        return True
                                return False
                            finally:
                                events.unregister(conn)

                        accept_hello(conn, hello, ack, handshake_deadline, ready=handshake_ready)
                        events.register(conn, selectors.EVENT_READ)
                        try:
                            while native_clock() < start + 90:
                                if not service(start + 90):
                                    continue
                                try:
                                    data = conn.recv(65536)
                                except BlockingIOError:
                                    continue
                                if not data:
                                    terminal = decoder.finish()
                                    break
                                decoder.feed(data)
                            else:
                                raise LaunchError('supervisor result deadline exceeded')
                        finally:
                            events.unregister(conn)
                while events.get_map() and native_clock() < start + 90:
                    service(start + 90)
                if events.get_map():
                    raise LaunchError('launcher diagnostic deadline exceeded')
                launcher.wait(timeout=max(0, start + 90 - native_clock()))
                if launcher.returncode:
                    raise LaunchError('LaunchServices returned a failure')
            except (HandshakeError, LaunchError, ProtocolError, OSError,
                    smoke_bundle.BundleError, subprocess.SubprocessError) as exc:
                error = str(exc)
                if attempting_ack and terminal is None:
                    cleanup_until = native_clock() + 5
            finally:
                # A second cancellation must not interrupt local reaping or publication.
                for signum in (signal.SIGINT, signal.SIGTERM):
                    signal.signal(signum, signal.SIG_IGN)
                if launcher is not None:
                    if launcher.poll() is None:
                        launcher.terminate()
                    local_deadline = native_clock() + 1
                    try:
                        while events.get_map() and native_clock() < local_deadline:
                            service(local_deadline)
                    except OSError as exc:
                        error = error or f'launcher diagnostics: {exc}'
                    if launcher.poll() is None:
                        launcher.kill()
                    launcher.wait()
                    drain_deadline = native_clock() + 1
                    try:
                        while events.get_map() and native_clock() < drain_deadline:
                            service(drain_deadline)
                    except OSError as exc:
                        error = error or f'launcher diagnostics: {exc}'
                    if events.get_map():
                        error = error or 'incomplete launcher diagnostics'
                    launcher.stdout.close()
                    launcher.stderr.close()
                if cleanup_until is not None:
                    time.sleep(max(0, cleanup_until - native_clock()))

    for sig, handler in previous_handlers.items():
        signal.signal(sig, handler)

    reason, kind, value, complete = terminal or (None, None, None, 0)
    streams = {}
    for name, data, bit in (('stdout', decoder.stdout, 1), ('stderr', decoder.stderr, 2)):
        path = root / f'{name}.bin'
        path.write_bytes(data)
        streams[name] = {'path': path.name, 'bytes': len(data), 'complete': bool(complete & bit)}
    (root / 'launcher.log').write_bytes(diagnostics.data)
    if error is not None or reason in (None, 2):
        rc = 1
    elif reason == 1:
        rc = 124
    else:
        rc = value if kind == 1 else 128 + value
    result = {
        'reason': reason, 'wait_kind': kind, 'wait_value': value, 'error': error,
        'streams': streams, 'open_exit': launcher.returncode if launcher else None,
        'launcher_log': 'launcher.log', 'launcher_truncated': diagnostics.truncated,
        'preparation_log': 'preparation.log', 'helper_exit': rc,
    }
    pending = root / 'result.pending'
    pending.write_text(json.dumps(result) + '\n')
    pending.replace(root / 'result.json')
    return rc


def main():
    if len(sys.argv) != 3:
        sys.exit('usage: background_smoke.py SMOKE EVIDENCE_DIRECTORY')
    executable = Path(sys.argv[1]).resolve(strict=True)
    root = Path(sys.argv[2]).resolve()
    home = raven_output.home()
    if not root.is_relative_to(home) or root == home:
        sys.exit('smoke evidence directory must be inside Raven home')
    root.mkdir(mode=0o700)
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupt)
    return launch(executable, root)


if __name__ == '__main__':
    sys.exit(main())
