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
import odin_build
from raven_workflow import prepare_raven
from raven_workflow import snapshot, unchanged

PKG = 'pixel_buffer/pass/stalls'
DESIGN = ('design.md', 'Timing.lean',)
INPUTS = ('pixel_buffer', 'window', 'scene_paint', 'ui', 'text', 'gpu', 'metal', 'gputest', 'vendor/raven', 'scripts', 'mise.toml',
          '.agents/skills/odin-package-design', '.riela/workflows/copy-stalls')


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
    if command[:2] == ['odin', 'run'] and 'Metal API Validation Enabled' not in result.stdout:
        raise ValueError('missing native Metal validation')
    if result.returncode or (required and not re.search(required, result.stdout, re.M)):
        raise ValueError(f'failed command or missing evidence: {command}, {required}')

    return result.stdout


def verify(base, log, prove, *, formal=True):
    stamp = base / 'copy-stalls-contract.json'
    if prove:
        stamp.unlink(missing_ok=True)
    before = snapshot(ROOT, INPUTS)
    inputs = contract()
    if not prove and (stamp.is_symlink() or json.loads(stamp.read_text()) != inputs):
        raise ValueError('contract changed since proof gate, repeat design and review')
    out = Path(tempfile.mkdtemp(dir=base, prefix='copy-stalls.'))
    print('Evidence', out, file=log, flush=True)
    raven = 'bin/raven'
    source = PKG + '/' + DESIGN[1]
    if formal:
        run(log, [raven, 'lean', 'prove', source],
            r'^axiom audit ok: ' + re.escape(source) + r' .*\b[1-9]\d* theorems?\b')
        run(log, [raven, 'quint', 'check', 'pixel_buffer/optimization/staging.qnt'])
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
    run(log, ['sh', 'pixel_buffer/pass/benchmark/run.sh'],
        r'^benchmark streams audited and mutation controls passed$')
    run(log, ['python', '-B', PKG+'/check.py', str(out)],
        r'^COPY_STALLS_OK$')
    unchanged(before, snapshot(ROOT, INPUTS))


def main(prove):
    os.chdir(ROOT)
    result = dict(passed=False)
    try:
        base, build = prepare_raven()

        path = base / ('copy-stalls-prove.log' if prove else 'copy-stalls-verify.log')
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
