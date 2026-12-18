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

PKG = 'window/backdrop'
DESIGN = ('design.md', 'proofs/Backdrop.lean', 'appearance.qnt')
INPUTS = ('window', 'scene_paint', 'ui', 'text', 'gpu', 'metal', 'gputest', 'vendor/raven', 'scripts', 'mise.toml',
          '.agents/skills/odin-package-design', '.riela/workflows/window-backdrop')


def contract():
    return {name: hashlib.sha256((ROOT / PKG / name).read_bytes()).hexdigest()
            for name in DESIGN}


def run(log, command, required=None, **extra):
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


MUTATIONS = {
    'alpha': 'arithmetic_bounds_and_bytes',
    'ownership': 'setup_plans_and_snapshot',
    'protocol': 'backdrop_alpha_text_client_class_ime_round_trip',
    'snapshot-gate': 'snapshot_gate_counterexamples',
    'blend-rejection': 'blend_rejection_counterexamples',
    'byte-round': 'byte_oracle_ties_and_bounds',
}


def check_mutations(directory):
    """Require an actual assertion failure, even when the controls script reports success."""
    events = (directory / 'controls.log').read_text().splitlines()
    cursor = -1

    def report(label, status):
        nonlocal cursor
        entries = [(i, line) for i, line in enumerate(events) if line.startswith(label + ': exit ')]
        if len(entries) != 1 or entries[0][0] <= cursor or entries[0][1] != f'{label}: exit {status}':
            raise ValueError(f'missing, ambiguous or unexpected exit for {label}')
        cursor = entries[0][0]
        text = (directory / (label + '.log')).read_text()
        summaries = [line for line in text.splitlines() if line.startswith('Finished ')]
        ending = r'[1-9]\d* tests? failed\.' if status else r'All tests were successful\.'
        if len(summaries) != 1 or not re.fullmatch(r'Finished [1-9]\d* tests? in .+\. ' + ending, summaries[0]):
            raise ValueError(f'invalid test summary for {label}')
        return text

    for package in ('backdrop', 'window'):
        report('staged-baseline-' + package, 0)
    for name, target in MUTATIONS.items():
        output = report(name + '-mutation-mutated', 1)
        if not re.search(r'^\[ERROR\] .* \[\w+_test\.odin:\d+:' + re.escape(target) + r'\(\)\] ', output, re.M):
            raise ValueError(f'missing assertion failure in {target}')
        report(name + '-mutation-restored', 0)


def verify(base, log, prove):
    stamp = base / 'window-backdrop-contract.json'
    if prove:
        stamp.unlink(missing_ok=True)
    before = snapshot(ROOT, INPUTS)
    inputs = contract()
    if not prove and (stamp.is_symlink() or json.loads(stamp.read_text()) != inputs):
        raise ValueError('contract changed since proof gate, repeat design and review')
    out = Path(tempfile.mkdtemp(dir=base, prefix='window-backdrop.'))
    print('Evidence', out, file=log, flush=True)
    raven = '.raven/raven'
    source = PKG + '/' + DESIGN[1]
    run(log, [raven, 'lean', 'prove', source],
        r'^axiom audit ok: ' + re.escape(source) + r' .*\b[1-9]\d* theorems?\b')
    run(log, [raven, 'quint', 'check', PKG+'/appearance.qnt'])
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
              PKG+'/consumer', '--require', PKG, '--require', 'window', '--require', 'scene_paint',
              '--forbid-tests-under', 'window'])
    for mode in ('none', 'speed'):
        flags = ['-vet', '-o:'+mode]
        run(log, ['odin', 'test', PKG, *flags, '-define:ODIN_TEST_RANDOM_SEED=12345',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out / ('unit-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'test', 'window', *flags, '-define:ODIN_TEST_THREADS=1',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out / ('window-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'run', PKG+'/consumer', *flags, '-out:'+str(out / ('consumer-'+mode))],
            r'^BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1$')
    run(log, [raven, 'quint', 'test', PKG+'/appearance.qnt', 'safe', '100', '60', '12345'],
        r'^Replayed 100 traces$', RAVEN_RUNNER=PKG+'/replay')
    controls = out / 'controls'
    controls.mkdir()
    run(log, ['python', '-B', PKG+'/controls.py', str(controls)], r'^BACKDROP_CONTROLS_OK$')
    check_mutations(controls)
    unchanged(before, snapshot(ROOT, INPUTS))


def main(prove):
    os.chdir(ROOT)
    result = dict(passed=False)
    try:
        base, build = prepare_raven()
        if not base.samefile('.raven'):
            raise ValueError('Raven home mismatch')
        path = base / ('window-backdrop-prove.log' if prove else 'window-backdrop-verify.log')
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
