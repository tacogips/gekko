"""Run independent command checks and only admit evidence for unchanged inputs."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from raven_workflow import prepare_raven
from raven_workflow import snapshot, unchanged
import formal_part
import odin_build
import check_modes  # noqa: E402

PKG = 'window/retirement'
DESIGN = ('design.md', 'proofs/Retirement.lean', 'lifetime.qnt')
INPUTS = ('window', 'ime', 'text', 'paths', 'gpu', 'metal', 'gputest', 'vendor/raven', 'scripts', 'mise.toml',
          '.agents/skills/odin-package-design', '.riela/workflows/window-retirement')


def contract():
    return {name: hashlib.sha256((ROOT / PKG / name).read_bytes()).hexdigest()
            for name in DESIGN}


def run(log, command, required=None, **extra):
    command = odin_build.shared(command, ROOT)
    print('$', *command, file=log, flush=True)
    result = subprocess.run(['mise', 'exec', '--', *command], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            env={**os.environ, **extra, 'MISE_JOBS':'1', 'MTL_DEBUG_LAYER':'1'}, timeout=1800)
    print(result.stdout, file=log)
    print('exit', result.returncode, file=log, flush=True)
    if re.search(r'(?i)failed assertion|command buffer error|metal validation error', result.stdout):
        raise ValueError('Metal validation diagnostic')
    if result.returncode or (required and not re.search(required, result.stdout, re.M)):
        raise ValueError(f'failed command or missing evidence: {command}, {required}')


def verify(base, log, prove, *, formal=True):
    stamp = base / 'window-retirement-contract.json'
    if prove:
        stamp.unlink(missing_ok=True)
    before = snapshot(ROOT, INPUTS)
    inputs = contract()
    if not prove and (stamp.is_symlink() or json.loads(stamp.read_text()) != inputs):
        raise ValueError('contract changed since proof gate, repeat design and review')
    out = Path(tempfile.mkdtemp(dir=base, prefix='window-retirement.'))
    print('Evidence', out, file=log, flush=True)
    raven = 'bin/raven'
    source = PKG + '/' + DESIGN[1]
    if formal:
        run(log, [raven, 'lean', 'prove', source],
            r'^axiom audit ok: ' + re.escape(source) + r' .*\b[1-9]\d* theorems?\b')
        run(log, [raven, 'quint', 'check', PKG+'/lifetime.qnt'])
    else:
        print('proofs left to verify:formal', file=log, flush=True)
    if prove:
        unchanged(before, snapshot(ROOT, INPUTS))
        tmp = out / 'contract.json'
        tmp.write_text(json.dumps(inputs))
        tmp.replace(stamp)
        return
    for name in ('implementation.md', 'tests.md', 'design-review.md'):
        if not (ROOT / PKG / name).read_text().strip():
            raise ValueError('missing ' + name)
    run(log, ['python', '-B', '.agents/skills/odin-package-design/scripts/deps.py',
              PKG+'/consumer', '--require', PKG, '--require', 'window',
              '--forbid-tests-under', 'window'])
    for mode in check_modes.modes():
        flags = ['-vet', '-o:'+mode]
        run(log, ['odin', 'test', PKG, *flags, '-define:ODIN_TEST_RANDOM_SEED=12345',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out / ('unit-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'test', 'window', *flags, '-define:ODIN_TEST_INLINE=true', '-define:ODIN_TEST_THREADS=1',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out / ('window-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'run', PKG+'/consumer', *flags, '-out:'+str(out / ('consumer-'+mode))],
            r'^RETIREMENT_CONSUMER_OK$')
    if formal:
        run(log, [raven, 'quint', 'test', PKG+'/lifetime.qnt', 'safe', '100', '60', '12345'],
            r'^Replayed 100 traces$', RAVEN_RUNNER=PKG+'/replay')
    else:
        formal_part.replayed(PKG+'/lifetime.qnt', PKG+'/replay', samples=1000, traces=1000)
    controls = out / 'controls'
    controls.mkdir()
    run(log, ['python', '-B', PKG+'/controls.py', str(controls)], r'^RETIREMENT_CONTROLS_OK$')
    unchanged(before, snapshot(ROOT, INPUTS))


def main(prove):
    os.chdir(ROOT)
    result = dict(passed=False)
    try:
        base, build = prepare_raven()

        path = base / ('window-retirement-prove.log' if prove else 'window-retirement-verify.log')
        result['log'] = str(path)
        with path.open('w') as log:
            print(build, file=log)
            try:
                verify(base, log, prove)
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print('FAIL', exc, file=log)
                raise
        result['passed'] = True
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        result['error'] = str(exc)
    print(json.dumps(result))


if __name__ == '__main__':
    main('--prove' in sys.argv)
