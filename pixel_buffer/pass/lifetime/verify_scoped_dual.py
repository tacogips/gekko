"""Generate and replay independent scoped two-pool traces in each selected mode."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from verify_pool import ROOT, audit_quint_output, require, run
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

SPEC = Path(__file__).with_name('scoped_two_pool.qnt').resolve()
NAMES = ('sharedScopeTest', 'foreignScopeTest', 'encodingPeerTest', 'pressureEpochTest', 'discardScopeTest', 'scopedRollbackTest', 'commandReuseTest', 'submittedDrawTest', 'immediateTerminalTest')


def audit_trace(path, length, seen):
    trace = json.loads(path.read_bytes())
    states = trace['states']
    require(trace['#meta']['status'] == 'ok' and len(states) == length + 1,
            f'incomplete scoped trace {path}')
    digest = hashlib.sha256(json.dumps([s['request'] for s in states], sort_keys=True).encode()).hexdigest()
    require(digest not in seen, f'duplicate scoped requests {path}')
    seen.add(digest)
    return digest


def audit_replay(output, count, steps):
    require(output.splitlines() == [f'Replayed {count} traces (scoped-two-pool) leaks=0 bad_frees=0',
                                    f'COVERAGE traces={count} steps={steps}'],
            'incomplete scoped replay')


def invalid_unabandoned_cancel(trace):
    """Reuse the directed bound-ticket setup but omit host abandonment."""
    states = trace['states']
    require(len(states) == 18 and states[12]['request']['kind'] == 'command' and
            states[12]['command']['#bigint'] == '4' and
            states[14]['request']['kind'] == 'pool' and
            states[14]['request']['input']['op'] == 'cancel',
            'discard witness shape changed')
    return {**trace, 'states': states[:12] + [states[14]]}


def audit_cancel_rejection(output):
    require(re.search(r'^.* step 12 action pool kind ACTION_REJECTED$', output, re.M) and
            'op = "Cancel"' in output and
            not re.search(r'^  field ', output, re.M),
            'unabandoned cancellation was not rejected at the action')


def audit_random_coverage(paths):
    """Require each seed to exercise shared command and retirement requests."""
    observed = set()
    for path in paths:
        for state in json.loads(path.read_bytes())['states']:
            request = state['request']
            if request['kind'] in ('pool', 'draw'):
                observed.add((request['kind'], request['pool']['#bigint']))
            if request['kind'] == 'draw':
                observed.add(('visible', request['visible']))
    required = {('pool', '0'), ('pool', '1'), ('draw', '0'), ('draw', '1'),
                ('visible', True), ('visible', False)}
    require(required <= observed, f'missing scoped random coverage: {sorted(required - observed)}')


def check(work, log):
    source = SPEC.read_text()
    matches = list(re.finditer(r'^  run (\w+) =', source, re.M))
    require(tuple(m.group(1) for m in matches) == NAMES, 'directed inventory changed')
    lengths = {m.group(1): source[m.end():matches[i + 1].start() if i + 1 < len(matches) else len(source)].count('.then(')
               for i, m in enumerate(matches)}
    run(log, [raven_output.RAVEN, 'quint', 'check', SPEC])
    files = {}
    for name in NAMES:
        output = run(log, ['quint', 'test', SPEC, '--backend', 'rust', '--seed', '41',
                           '--match', f'^{name}$', '--max-samples', '1',
                           '--out-itf', name + '.{}.itf.json'], cwd=work)
        audit_quint_output(output, name)
        paths = list(work.glob(name + '*.itf.json'))
        require(len(paths) == 1, f'missing directed trace {name}')
        files[paths[0]] = lengths[name]
    for seed in (41, 73):
        folder = work / str(seed)
        folder.mkdir()
        output = run(log, ['quint', 'run', SPEC, '--backend', 'rust', '--init', 'init',
                           '--step', 'step', '--invariant', 'safe', '--seed', seed,
                           '--max-samples', '100', '--n-traces', '100', '--max-steps', '50',
                           '--out-itf', 'random.{}.itf.json'], cwd=folder)
        audit_quint_output(output)
        paths = sorted(folder.glob('*.itf.json'))
        require(len(paths) == 100, f'incomplete scoped seed {seed}')
        audit_random_coverage(paths)
        files.update(dict.fromkeys(paths, 50))
    seen = set()
    for path, length in files.items():
        print(path, length, audit_trace(path, length, seen), file=log, flush=True)
    named = next(p for p in files if p.name.startswith('sharedScopeTest'))
    trace = json.loads(named.read_bytes())
    original = int(trace['states'][1]['status']['#bigint'])
    trace['states'][1]['status']['#bigint'] = str(1 if original != 1 else 2)
    bad = work / 'status.invalid.json'
    bad.write_text(json.dumps(trace))
    occupancy_trace = json.loads(named.read_bytes())
    occupancy_trace['states'][1]['occupancy'][0]['#bigint'] = '1'
    bad_occupancy = work / 'occupancy.invalid.json'
    bad_occupancy.write_text(json.dumps(occupancy_trace))
    discard = next(p for p in files if p.name.startswith('discardScopeTest'))
    invalid = work / 'unabandoned.invalid.json'
    invalid.write_text(json.dumps(invalid_unabandoned_cancel(json.loads(discard.read_bytes()))))
    for mode, flag in check_modes.select(('debug', '-debug'), ('speed', '-o:speed')):
        exe = work / ('replay-' + mode)
        run(log, ['odin', 'build', 'pixel_buffer/replay', '-vet', '-strict-style',
                  '-warnings-as-errors', '-define:GEKKO_SCOPED_TWO_POOL=true',
                  flag, f'-out:{exe}'])
        clean = run(log, [exe, *files])
        audit_replay(clean, len(files), sum(files.values()))
        failure = run(log, [exe, bad], expected=1)
        require('step 1' in failure and 'kind STATE_MISMATCH' in failure and
                re.findall(r'^  field (\w+):', failure, re.M) == ['status'],
                'wrong scoped mutation failure')
        failure = run(log, [exe, bad_occupancy], expected=1)
        require('step 1' in failure and 'kind STATE_MISMATCH' in failure and
                re.findall(r'^  field (\w+):', failure, re.M) == ['occupancy'],
                'wrong occupancy mutation failure')
        audit_cancel_rejection(run(log, [exe, invalid], expected=1))
        require(run(log, [exe, *files]) == clean, 'scoped restoration failed')


if __name__ == '__main__':
    base = subprocess.check_output([sys.executable, '-B', 'scripts/odin_paths.py'], cwd=ROOT, text=True).strip()
    _evidence = os.environ.get('GEKKO_PASS_EVIDENCE')
    _parent = Path(_evidence) if _evidence and Path(_evidence).is_dir() else raven_output.home()
    try:
        _scratch = tempfile.TemporaryDirectory(prefix='run.', dir=base)
    except OSError:
        _scratch = tempfile.TemporaryDirectory(prefix='run.', dir=_parent)
    with _scratch as scratch:
        os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch, MISE_JOBS='1')
        evidence = os.environ.get('GEKKO_PASS_EVIDENCE')
        parent = Path(evidence) if evidence and Path(evidence).is_dir() else raven_output.home()
        work = Path(tempfile.mkdtemp(prefix='pass-scoped-dual.', dir=parent))
        print(work, flush=True)
        with (work / 'check.log').open('x') as log:
            check(work, log)
    modes = dict(check_modes.select(('debug', '-debug'), ('speed', '-o:speed')))
    print(f'scoped two-pool replay passed in {" and ".join(modes)}')
