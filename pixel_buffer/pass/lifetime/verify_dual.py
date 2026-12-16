"""Replay both production ledgers and the global epoch against independent ITF."""
import hashlib
import json
from pathlib import Path
import re
import tempfile

from verify_pool import ROOT, audit_quint_output, require, run

SPEC = Path(__file__).with_name('two_pool.qnt').resolve()


def generate(work, log):
    run(log, [ROOT / '.raven/raven', 'quint', 'check', SPEC])
    directed = 'crossPoolTest'
    output = run(log, ['quint', 'test', SPEC, '--backend', 'rust', '--seed', '41',
                       '--match', '^crossPoolTest$', '--max-samples', '1',
                       '--out-itf', 'named.{}.itf.json'], cwd=work)
    audit_quint_output(output, directed)
    named, = work.glob('named*.itf.json')
    files = [named]
    for seed in (41, 73):
        folder = work / str(seed)
        folder.mkdir()
        output = run(log, ['quint', 'run', SPEC, '--backend', 'rust', '--init', 'init',
                           '--step', 'step', '--invariant', 'safe', '--seed', seed,
                           '--max-samples', '100', '--n-traces', '100', '--max-steps', '50',
                           '--out-itf', 'random.{}.itf.json'], cwd=folder)
        audit_quint_output(output)
        paths = sorted(folder.glob('*.itf.json'))
        require(len(paths) == 100, f'incomplete two-pool seed {seed}')
        files.extend(paths)
    seen = set()
    for path in files:
        trace = json.loads(path.read_bytes())
        states = trace['states']
        require(trace['#meta']['status'] == 'ok' and len(states) == (19 if path == named else 51),
                f'incomplete two-pool trace {path}')
        requests = [s['request'] for s in states]
        digest = hashlib.sha256(json.dumps(requests, sort_keys=True).encode()).hexdigest()
        require(digest not in seen, f'duplicate requests {path}')
        seen.add(digest)
        print(path, len(states)-1, digest, file=log)
    return files


def audit(output, count, steps):
    lines = output.splitlines()
    require(lines[0] == f'Replayed {count} traces (two-pool) leaks=0 bad_frees=0',
            'missing clean two-pool replay')
    require(re.fullmatch(fr'COVERAGE traces={count} steps={steps} reordered=\d+ '
                         fr'scenario0={count} scenario1=0 scenario2=0', lines[1]),
            'wrong transition count')
    require(lines[2].startswith('EDGES ') and lines[2].endswith(' empty_traces=0'),
            'missing transition evidence')
    hist = {}
    for line in lines[3:]:
        tag, op, status, value = line.split()
        key = (op, int(status))
        require(tag == 'HIST' and key not in hist and int(value) > 0, 'invalid histogram')
        hist[key] = int(value)
    require(sum(hist.values()) == steps, 'incomplete histogram')
    if count == 200:
        require({('init', 0), ('destroy', 0), ('acquire', 0), ('draw', 0),
                 ('draw', 1), ('poll', 0), ('poll', 22), ('cancel', 0)} <= hist.keys(),
                'missing random production outcomes')
        for key in ('reuse', 'pending', 'owner', 'full', 'gpu_error', 'import_fail'):
            require(re.search(fr' {key}=[1-9]\d* ', lines[2]), 'missing random edge ' + key)


def check(work, log):
    named, *random = generate(work, log)
    bad = work / 'peer.invalid.json'
    trace = json.loads(named.read_bytes())
    trace['states'][1]['pools'][1]['owner']['#bigint'] = '9'
    bad.write_text(json.dumps(trace))
    baseline = None
    for mode in ('debug', 'speed'):
        exe = work / mode
        run(log, ['odin', 'build', 'pixel_buffer/replay', '-vet', '-strict-style',
                  '-warnings-as-errors', '-define:GEKKO_TWO_POOL=true',
                  '-debug' if mode == 'debug' else '-o:speed', f'-out:{exe}'])
        clean = run(log, [exe, named])
        audit(clean, 1, 18)
        failure = run(log, [exe, bad], expected=1)
        require('step 1 action init kind STATE_MISMATCH' in failure and
                re.findall(r'^  field (\w+):', failure, re.M) == ['pool1'],
                'wrong peer mutation failure')
        require(run(log, [exe, named]) == clean, 'two-pool restoration failed')
        output = run(log, [exe, *random])
        audit(output, 200, 10000)
        require(baseline is None or output == baseline, 'two-pool build divergence')
        baseline = output


if __name__ == '__main__':
    work = Path(tempfile.mkdtemp(prefix='pass-dual.', dir=ROOT / '.raven'))
    print(work, flush=True)
    with (work / 'check.log').open('x') as log:
        check(work, log)
    print('two-pool production replay passed 201 traces and 10018 transitions in debug and speed')
