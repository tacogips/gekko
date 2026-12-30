"""Replay both production ledgers and the global epoch against independent ITF."""
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import os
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

SPEC = Path(__file__).with_name('two_pool.qnt').resolve()

def isolated_work(prefix):
    """Private TMPDIR run dir via scripts/odin_paths.py; work under GEKKO_PASS_EVIDENCE when set."""
    import subprocess as _sp
    base = _sp.check_output([sys.executable, '-B', 'scripts/odin_paths.py'], cwd=ROOT, text=True).strip()
    evidence = os.environ.get('GEKKO_PASS_EVIDENCE')
    parent = Path(evidence) if evidence and Path(evidence).is_dir() else raven_output.home()
    try:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=base)
    except OSError:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=parent)
    os.environ.update(TMPDIR=scratch.name, TMP=scratch.name, TEMP=scratch.name)
    return scratch, Path(tempfile.mkdtemp(prefix=prefix, dir=parent))



def generate(work, log):
    run(log, [raven_output.RAVEN, 'quint', 'check', SPEC])
    directed = {'crossPoolTest': 18, 'independentRetirementTest': 14, 'peerInitRollbackTest': 15,
                'peerImportRollbackTest': 16}
    files = []
    for name in directed:
        output = run(log, ['quint', 'test', SPEC, '--backend', 'rust', '--seed', '41',
                           '--match', f'^{name}$', '--max-samples', '1',
                           '--out-itf', name + '.{}.itf.json'], cwd=work)
        audit_quint_output(output, name)
        paths = list(work.glob(name + '*.itf.json'))
        require(len(paths) == 1, f'missing directed trace {name}')
        files.extend(paths)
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
    summaries = [Counter() for _ in range(len(directed) + 1)]
    seen = set()
    for index, path in enumerate(files):
        trace = json.loads(path.read_bytes())
        states = trace['states']
        length = next((n for name, n in directed.items() if path.name.startswith(name)), 50)
        require(trace['#meta']['status'] == 'ok' and len(states) == length + 1,
                f'incomplete two-pool trace {path}')
        requests = [s['request'] for s in states]
        for state in states[1:]:
            summaries[min(index, len(directed))][state["request"]["input"]["op"],
                                         int(state["result"]["st"]["#bigint"])] += 1
        digest = hashlib.sha256(json.dumps(requests, sort_keys=True).encode()).hexdigest()
        require(digest not in seen, f'duplicate requests {path}')
        seen.add(digest)
        print(path, len(states)-1, digest, file=log)
    return files, summaries


def audit_links(output):
    libraries = [line.strip().split(' (', 1)[0] for line in output.splitlines()[1:] if line.strip()]
    require(libraries == ['/usr/lib/libSystem.B.dylib'], f'unexpected replay linkage {libraries}')


def audit(output, count, steps, expected):
    lines = output.splitlines()
    require(len(lines) >= 4, "incomplete replay output")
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
    require(hist == expected, 'operation and result histogram differs from Quint')
    if count == 200:
        require({('init', 0), ('destroy', 0), ('acquire', 0), ('draw', 0),
                 ('draw', 1), ('poll', 0), ('poll', 22), ('cancel', 0)} <= hist.keys(),
                'missing random production outcomes')
        for key in ('reuse', 'pending', 'owner', 'full', 'gpu_error', 'import_fail'):
            require(re.search(fr' {key}=[1-9]\d* ', lines[2]), 'missing random edge ' + key)


def check(work, log):
    (named, retirement, rollback, imports, *random), (directed_hist, retirement_hist, rollback_hist, imports_hist, random_hist) = generate(work, log)
    bad = work / 'peer.invalid.json'
    trace = json.loads(named.read_bytes())
    trace['states'][1]['pools'][1]['owner']['#bigint'] = '9'
    bad.write_text(json.dumps(trace))
    baseline = None
    for mode, flag in check_modes.select(('debug', '-debug'), ('speed', '-o:speed')):
        exe = work / mode
        run(log, ['odin', 'build', 'pixel_buffer/replay', '-vet', '-strict-style',
                  '-warnings-as-errors', '-define:GEKKO_TWO_POOL=true',
                  flag, f'-out:{exe}'])
        audit_links(run(log, ['otool', '-L', exe]))
        clean = run(log, [exe, named])
        audit(clean, 1, 18, directed_hist)
        audit(run(log, [exe, retirement]), 1, 14, retirement_hist)
        audit(run(log, [exe, rollback]), 1, 15, rollback_hist)
        audit(run(log, [exe, imports]), 1, 16, imports_hist)
        failure = run(log, [exe, bad], expected=1)
        require('step 1 action init kind STATE_MISMATCH' in failure and
                re.findall(r'^  field (\w+):', failure, re.M) == ['pool1'],
                'wrong peer mutation failure')
        require(run(log, [exe, named]) == clean, 'two-pool restoration failed')
        output = run(log, [exe, *random])
        audit(output, 200, 10000, random_hist)
        require(baseline is None or output == baseline, 'two-pool build divergence')
        baseline = output


if __name__ == '__main__':
    scratch, work = isolated_work('pass-dual.')
    print(work, flush=True)
    _log = (work / 'check.log').open('x')
    try:
        with _log as log:
            check(work, log)
    finally:
        scratch.cleanup()
    modes = dict(check_modes.select(('debug', '-debug'), ('speed', '-o:speed')))
    print(f'two-pool production replay passed 204 traces and 10063 transitions in {" and ".join(modes)}')
