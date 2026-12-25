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
import check_modes  # noqa: E402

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

    return result.stdout


def check_isolation(log):
    scripts = '.agents/skills/odin-package-design/scripts/'
    sources = sorted((ROOT / PKG).glob('*.odin'))
    if not sources:
        raise ValueError('no portable backdrop sources')
    for path in sources:
        text = path.read_text()
        if re.search(r'\bforeign\s+import\b|["\x60](?:vendor:darwin|core:sys/darwin|framework:|system:)|\.framework["\x60]', text):
            raise ValueError('native import in ' + path.name)
    print('Portable backdrop sources checked:', len(sources), file=log)
    output = run(log, ['python', '-B', scripts+'deps.py', PKG, '--forbid-tests-under', PKG])
    if output.splitlines() != [PKG]:
        raise ValueError(f'unexpected portable package closure: {output!r}')
    run(log, ['python', '-B', scripts+'darwin_imports.py', '.'],
        r'^Darwin imports checked in [1-9]\d* production files$')


MUTATIONS = {
    'alpha': ('backdrop', 'arithmetic_bounds_and_bytes'),
    'ownership': ('backdrop', 'setup_plans_and_snapshot'),
    'protocol': ('window', 'backdrop_alpha_text_client_class_ime_round_trip'),
    'snapshot-gate': ('backdrop', 'snapshot_gate_counterexamples'),
    'blend-rejection': ('backdrop', 'blend_rejection_counterexamples'),
    'byte-round': ('backdrop', 'byte_oracle_ties_and_bounds'),
    'darwin-alpha': ('window', 'backdrop_darwin_layer_flags_and_solid_backing'),
    'darwin-ownership': ('window', 'backdrop_darwin_blurred_hierarchy_downgrade_and_token_unwind'),
}


def check_mutations(directory):
    """Require an actual assertion failure, even when the controls script reports success."""
    events = (directory / 'controls.log').read_text().splitlines()
    cursor = -1
    counts = {}

    def report(package, label, status, target=None):
        nonlocal cursor
        entries = [(i, line) for i, line in enumerate(events) if line.startswith(label + ': exit ')]
        if len(entries) != 1 or entries[0][0] <= cursor or entries[0][1] != f'{label}: exit {status}':
            raise ValueError(f'missing, ambiguous or unexpected exit for {label}')
        cursor = entries[0][0]
        assertion = re.compile(r'^\[ERROR\] [^\n]*? \[\w+_test\.odin:\d+:' + re.escape(target) + r'\(\)\] ') if target else None
        found = False
        summaries = []
        with (directory / (label + '.log')).open() as stream:
            for line in stream:
                if line.startswith('Finished '):
                    summaries.append(line.rstrip('\n'))
                elif assertion and not found and assertion.match(line):
                    found = True
        if target and not found:
            raise ValueError(f'missing assertion failure in {target}')
        ending = r'[1-9]\d* tests? failed\.' if status else r'All tests were successful\.'
        if len(summaries) != 1 or not re.fullmatch(r'Finished [1-9]\d* tests? in .+\. ' + ending, summaries[0]):
            raise ValueError(f'invalid test summary for {label}')
        count = int(summaries[0].split()[1])
        if counts.setdefault(package, count) != count:
            raise ValueError(f'test count changed for {label}')

    for package in ('backdrop', 'window'):
        report(package, 'staged-baseline-' + package, 0)
    for name, (package, target) in MUTATIONS.items():
        report(package, name + '-mutation-mutated', 1, target)
        report(package, name + '-mutation-restored', 0)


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
    check_isolation(log)
    run(log, ['python', '-B', '.agents/skills/odin-package-design/scripts/deps.py',
              PKG+'/consumer', '--require', PKG, '--require', 'window', '--require', 'scene_paint',
              '--forbid-tests-under', 'window'])
    for mode in check_modes.modes():
        flags = ['-vet', '-o:'+mode]
        run(log, ['odin', 'test', PKG, *flags, '-define:ODIN_TEST_RANDOM_SEED=12345',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out / ('unit-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.')
        run(log, ['odin', 'test', 'window', *flags, '-define:ODIN_TEST_THREADS=1', '-define:ODIN_TEST_INLINE=true',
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
