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

PKG = 'text/positions'
DESIGN = ('design.md', 'Positions.lean', 'positions.qnt')
INPUTS = ('pixel_buffer', 'window', 'scene_paint', 'ui', 'text', 'gpu', 'metal', 'gputest', 'vendor/raven', 'scripts', 'mise.toml',
          '.agents/skills/odin-package-design', '.riela/workflows/caret-positions')


def contract():
    return {name: hashlib.sha256((ROOT / PKG / name).read_bytes()).hexdigest()
            for name in DESIGN}


def run(log, command, required=None, **extra):
    print('$', *command, file=log, flush=True)
    result = subprocess.run(['mise', 'exec', '--', *command], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            env={**os.environ, **extra, 'MISE_JOBS':'1', 'MTL_DEBUG_LAYER':'1'}, timeout=5400)
    print(result.stdout, file=log)
    print('exit', result.returncode, file=log, flush=True)
    if re.search(r'(?i)failed assertion|command buffer error|metal validation error', result.stdout):
        raise ValueError('Metal validation diagnostic')
    if result.returncode or (required and len(re.findall(required, result.stdout, re.M)) != 1):
        raise ValueError(f'failed command or missing evidence: {command}, {required}')

    return result.stdout


def verify(base, log, prove):
    stamp = base / 'caret-positions-contract.json'
    if prove:
        stamp.unlink(missing_ok=True)
    before = snapshot(ROOT, INPUTS)
    inputs = contract()
    if not prove and (stamp.is_symlink() or json.loads(stamp.read_text()) != inputs):
        raise ValueError('contract changed since proof gate, repeat design and review')
    out = Path(tempfile.mkdtemp(dir=base, prefix='caret-positions.'))
    print('Evidence', out, file=log, flush=True)
    raven = '.raven/raven'
    source = PKG + '/' + DESIGN[1]
    run(log, [raven, 'lean', 'prove', source],
        r'^axiom audit ok: ' + re.escape(source) + r' .*\b[1-9]\d* theorems?\b')
    run(log, [raven, 'quint', 'check', PKG+'/positions.qnt'])
    if prove:
        unchanged(before, snapshot(ROOT, INPUTS))
        tmp = out / 'contract.json'
        tmp.write_text(json.dumps(inputs))
        tmp.replace(stamp)
        return
    for name in ('implementation.md', 'tests.md', 'design-review.md'):
        if not (ROOT / PKG / name).read_text().strip():
            raise ValueError('missing ' + name)
    run(log, ['mise', 'run', 'test:text'])
    for mode in ('none', 'speed'):
        run(log, ['odin', 'test', 'text', '-o:'+mode, '-define:ODIN_TEST_THREADS=1',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out/('unit-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'run', PKG+'/consumer', '-vet', '-o:'+mode,
                  '-out:'+str(out/('consumer-'+mode))],
            r'^POSITIONS_EQUIVALENT cases=[1-9]\d{2,} leaks=0 bad_frees=0$')
    run(log, [raven, 'quint', 'test', PKG+'/positions.qnt', 'safe', '100', '60', '12345'],
        r'^Replayed 100 traces$', RAVEN_RUNNER=PKG+'/replay')
    run(log, ['python', '-B', PKG+'/check.py', str(out)], r'^CARET_POSITIONS_OK$')
    run(log, ['odin', 'run', 'text/boundaries/consumer', '-vet', '-o:speed',
              '-out:'+str(out/'original-consumer')], r'^CARET_EQUIVALENT cases=[1-9]\d{2,} leaks=0 bad_frees=0$')
    unchanged(before, snapshot(ROOT, INPUTS))


def main(prove):
    os.chdir(ROOT)
    result = dict(passed=False)
    try:
        base, build = prepare_raven()
        if not base.samefile('.raven'):
            raise ValueError('Raven home mismatch')
        path = base / ('caret-positions-prove.log' if prove else 'caret-positions-verify.log')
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
