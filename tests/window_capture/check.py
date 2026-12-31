#!/usr/bin/env python3
"""Run the window capture consumer, layout tests and lifecycle models."""
import os
from pathlib import Path
import re
import signal
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / 'scripts'))
import formal_part
import gate_verdicts  # noqa: E402
import odin_build
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
import check_runner
os.chdir(ROOT)


def capture_selections(run, env, names, binary=None):
    """One window test binary; each capture test then runs alone in its own process."""
    if binary is None:
        binary = str(raven_output.home() / 'window-capture-layout')
    run('capture-test-build', ['odin', 'build', 'window', '-vet', '-o:none', '-build-mode:test',
                               '-define:ODIN_TEST_INLINE=true', '-define:ODIN_TEST_THREADS=1',
                               '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:' + binary], env=env)
    for name in names:
        out = run(name, gate_verdicts.selection_argv(binary, 'window', [name]), env=env)
        gate_verdicts.tests_ran(out, [name])


def witness_tests(run, env):
    """The witness predicate of the consumer, with its own binary."""
    run('witness-test', ['odin', 'test', 'tests/window_capture', '-vet', '-o:none',
                         '-define:ODIN_TEST_INLINE=true', '-define:ODIN_TEST_THREADS=1',
                         '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                         '-out:' + str(raven_output.home() / 'window-capture-witness-tests')], env=env)


def main():
    evidence = raven_output.home()
    log = evidence / 'window-capture-gate.log'
    scratch = None
    result = 1
    with log.open('w', buffering=1) as output:
        def say(message):
            print(message, flush=True)
            print(message, file=output, flush=True)

        def run(name, args, timeout=shared_build.CHILD_SECONDS, env=None, expect_failure=False):
            if not expect_failure:
                args = odin_build.shared(args, ROOT)
            say(f'[{name}] $ ' + ' '.join(map(str, args)))
            output.flush()
            offset = log.stat().st_size
            proc = subprocess.Popen(args, stdout=output, stderr=subprocess.STDOUT,
                                    env=env)
            try:
                code = proc.wait(timeout=timeout)
            except (subprocess.TimeoutExpired, KeyboardInterrupt) as exc:
                # Walk the owned foreground child tree before terminating its root.
                listing = subprocess.run(['ps', '-axo', 'pid=,ppid='], capture_output=True, text=True)
                children = {}
                for line in listing.stdout.splitlines():
                    parts = line.split()
                    if len(parts) == 2:
                        pid, parent = map(int, parts)
                        children.setdefault(parent, []).append(pid)
                def terminate_tree(pid):
                    for child in children.get(pid, []):
                        terminate_tree(child)
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                terminate_tree(proc.pid)
                proc.wait()
                if isinstance(exc, KeyboardInterrupt):
                    raise
                say(f'[{name}] timeout after {timeout}s')
                raise RuntimeError(f'{name} timed out')
            say(f'[{name}] exit {code}')
            if (code != 0) != expect_failure:
                # Surface the compiler diagnostic directly in the caller's log.
                output.flush()
                print(log.read_text(errors='replace'), file=sys.stderr, flush=True)
                raise RuntimeError(f'{name} failed with exit {code}')
            with log.open('rb') as written:
                written.seek(offset)
                return written.read().decode(errors='replace')

        try:
            root_result = subprocess.run([sys.executable, '-B', 'scripts/odin_paths.py'],
                                         capture_output=True, text=True)
            if root_result.returncode:
                raise RuntimeError('odin_paths.py: ' + root_result.stderr.strip())
            root = root_result.stdout.strip()
            scratch = tempfile.mkdtemp(prefix='run.', dir=root)
            env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch, MTL_DEBUG_LAYER='1')
            deps = '.agents/skills/odin-package-design/scripts/deps.py'
            run('framework-imports', [sys.executable, '-B',
                '.agents/skills/odin-package-design/scripts/darwin_imports.py', '.'], env=env)
            closure = [sys.executable, '-B', deps, 'window', '--require', 'metal',
                       '--forbid-tests-under', '.', '--forbid', 'vendor/raven',
                       '--forbid', 'tests/window_capture', '--forbid', 'status_item',
                       '--forbid', 'scene_paint']
            run('package-closure', closure, env=env)
            run('package-closure-negative-control', closure + ['--forbid', 'metal'],
                env=env, expect_failure=True)
            run('consumer-build', ['odin', 'build', 'tests/window_capture', '-vet', '-o:none',
                                   '-define:CAPTURE_NATIVE_TEST_HOOKS=true',
                                   '-out:' + str(raven_output.home() / 'window-capture-probe')], env=env)
            witness_tests(run, env)
            names = []
            for source in sorted(Path('window').glob('capture*_test.odin')):
                names.extend(re.findall(r'@\(test\)\s*(\w+)\s*::\s*proc', source.read_text()))
            if not names or 'capture_replay_publication_and_identity' not in names:
                raise RuntimeError('capture tests or replay witness missing')
            capture_selections(run, env, names)
            say('proofs of window/capture/proofs/Capture.lean: verify:formal')
            model = 'window/capture/lifecycle.qnt'
            witnesses = ('reuse', 'abandon_unrelated', 'reuse_before_account', 'early',
                         'false_disposition', 'mismatched_identity', 'unread_close', 'drain')
            declared = re.findall(r'^\s*run\s+(\w+)\s*=', (ROOT / model).read_text(), re.MULTILINE)
            if set(declared) != set(witnesses) or len(declared) != len(witnesses):
                raise RuntimeError('Quint witnesses and replay inventory differ')
            try:
                formal_part.modelled(model, runs=len(witnesses))
            except formal_part.Missing as exc:
                raise RuntimeError(str(exc)) from exc
            say(f'{model}: verify:formal covers all {len(witnesses)} directed witnesses')
            with check_runner.exclusive("screen"):
                run('consumer', [str(raven_output.home() / 'window-capture-probe')], timeout=30, env=env)
                run('consumer-disabled', [str(raven_output.home() / 'window-capture-probe'), '--disabled'], timeout=30, env=env)
                run('consumer-unread', [str(raven_output.home() / 'window-capture-probe'), '--unread'], timeout=30, env=env)
            result = 0
        except KeyboardInterrupt:
            result = 130
            say('FAIL: interrupted')
        except (OSError, subprocess.SubprocessError, RuntimeError, gate_verdicts.Reject) as exc:
            say(f'FAIL: {exc}')
        finally:
            if scratch:
                shutil.rmtree(scratch)
            say(f'FINAL EXIT STATUS {result}; complete log: {log}')
    return result


if __name__ == '__main__':
    sys.exit(main())
