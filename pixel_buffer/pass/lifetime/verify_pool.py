"""Generate pool traces and replay public production decisions in each selected mode."""
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
sys.path.insert(0, str(ROOT / "pixel_buffer/region"))
from check_traces import audit_quint_output, inspect_trace, require

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

SPEC = Path(__file__).with_name("pool.qnt")
NAMES = ("parentTest", "retryTest", "discardTest", "submitTest", "rollbackTest",
         "capacityEpochTest", "acquireGateTest", "importFailuresTest", "epochExhaustionTest",
         "generationExhaustionTest", "identityReentryTest", "foreignTicketTest", "foreignRetirementTest", "siblingFailureTest")


def run(log, args, cwd=ROOT, expected=0):
    args = list(map(str, args))
    print(json.dumps({"argv": args, "cwd": str(cwd), "expected": expected}), file=log, flush=True)
    result = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=1800)
    print(result.stdout, "exit", result.returncode, file=log, flush=True)
    require(result.returncode == expected, f"unexpected exit {result.returncode}: {args}")
    return result.stdout


def check(work, log):
    source = SPEC.read_text()
    matches = list(re.finditer(r"^  run (\w+) =", source, re.M))
    require(tuple(m.group(1) for m in matches) == NAMES, "directed inventory changed")
    lengths = {m.group(1): source[m.end():matches[i+1].start() if i+1 < len(matches) else len(source)].count('.then(')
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
                           '--step', 'step', '--invariant', 'safe', '--seed', str(seed),
                           '--max-samples', '100', '--n-traces', '100', '--max-steps', '50',
                           '--out-itf', 'random.{}.itf.json'], cwd=folder)
        audit_quint_output(output)
        paths = sorted(folder.glob('*.itf.json'))
        require(len(paths) == 100, f'incomplete seed {seed}')
        files.update(dict.fromkeys(paths, 50))
    counts = Counter()
    digests = set()
    for path, length in files.items():
        digest = inspect_trace(path, length, counts)
        require(digest not in digests, f'duplicate trace {path}')
        digests.add(digest)
        print(path, length, digest, file=log)
    print(json.dumps(counts, sort_keys=True), file=log, flush=True)
    required = {'skip', 'shared-discard', 'pending-repeat', 'acquire/10', 'draw/16',
                'draw/18', 'draw/14', 'draw/20', 'poll/22', 'poll/0', 'cancel/17',
                'destroy/3', 'acquire/13', 'open/13', 'draw/8', 'draw/6', 'draw/4'}
    required.update(f'orientation/{i}' for i in range(8))
    require(required <= counts.keys(), f'missing coverage {required - counts.keys()}')
    for mode, flag in check_modes.select(('debug', '-debug'), ('speed', '-o:speed')):
        exe = work / ('replay-' + mode)
        run(log, ['odin', 'build', 'pixel_buffer/pass/lifetime/pool_replay', '-vet',
                  '-strict-style', '-warnings-as-errors', '-collection:gekko=.',
                  flag, f'-out:{exe}'])
        expected = [f'Replayed {len(files)} traces (pass-pool-scope) leaks=0 bad_frees=0',
                    f'COVERAGE traces={len(files)} steps={sum(files.values())}']
        require(run(log, [exe, *files]).splitlines() == expected, f'incomplete {mode} replay')
        trace = json.loads(next(p for p in files if p.name.startswith('parentTest')).read_bytes())
        trace['states'][1]['result']['st']['#bigint'] = '10'
        bad = work / (mode + '-status.invalid.json')
        bad.write_text(json.dumps(trace))
        output = run(log, [exe, bad], expected=1)
        require('field status: expected 10 actual 0' in output, 'wrong mutation failure')
        require(run(log, [exe, *files]).splitlines() == expected, f'incomplete restored {mode} replay')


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
        work = Path(tempfile.mkdtemp(prefix='pass-pool.', dir=parent))
        print(work, flush=True)
        with (work / 'check.log').open('x') as log:
            check(work, log)
    modes = dict(check_modes.select(('debug', '-debug'), ('speed', '-o:speed')))
    print(f'pool replay passed in {" and ".join(modes)}')
