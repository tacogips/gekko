#!/usr/bin/env python3
"""Independent controls for the projected pass. Receives a fresh scratch
directory; every copy, mutation, binary and log stays inside it.

Controls, each pass -> mutate one expected field -> exact named discrepancy
-> restore -> pass again:
  1. Lean vectors: #eval Projected.vectors from a scratch copy vs
     independent constants and vs production Odin outputs (the in-package
     vector test asserting checked_bytes/checked_axis/lt.apply for all 16
     vectors, run on a scratch copy of the package tree).
  2. Directed Quint witnesses: all four named witnesses on a scratch copy
     of lifetime.qnt; one mutated directed expectation fails naming its
     witness, then passes again after restore.
  3. Replay: one generated ITF trace replays; corrupting slots[0].ph in the
     last expected state is rejected naming that field and step.
  4. Pixel oracle: the consumer's canonical probe pixel matches a text
     expectation file; mutating bgra[0] is rejected as PIXEL_MISMATCH.

Prints PROJECTED_CONTROLS_OK only after every control passes.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import fault_controls
import raven_output

ROOT = Path(__file__).resolve().parent.parent
EXPECTED_VECTORS = [0, 384, 8388608, 0, 0, 0, 8192, 0, 3, 8, 0, 3, 3, 0, 4, 1]
SCRATCH = None
LOGS = None


def run(name, command, env_extra=None):
    env = {**os.environ, **(env_extra or {})}
    result = subprocess.run(command, cwd=ROOT, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, env=env, timeout=900)
    LOGS.mkdir(parents=True, exist_ok=True)
    with (LOGS / (name + '.log')).open('w') as log:
        log.write('$ ' + ' '.join(command) + '\n')
        log.write(result.stdout)
        log.write(f'exit {result.returncode}\n')
    return result.returncode, result.stdout


def fail(message, output=''):
    print('FAIL', message, file=sys.stderr)
    if output:
        print(output[-4000:], file=sys.stderr)
    sys.exit(1)


def require(cond, message, output=''):
    if not cond:
        fail(message, output)


def lean_vectors(path, label='lean'):
    code, out = run(label, ['mise', 'exec', '--', 'lean', str(path)])
    require(code == 0, 'lean eval failed', out)
    match = re.search(r'\[([0-9,\-\s]+)\]', out)
    require(match is not None, 'lean eval produced no vector list', out)
    return [int(x) for x in re.findall(r'-?\d+', match.group(1))]


def vector_mismatch(expected, actual):
    if len(expected) != len(actual):
        return f'LEAN_VECTOR_MISMATCH length expected={len(expected)} actual={len(actual)}'
    for i, (e, a) in enumerate(zip(expected, actual)):
        if e != a:
            return f'LEAN_VECTOR_MISMATCH index={i} expected={e} actual={a}'
    return None


def prod_test(label):
    """Run the in-package tests (including the production vector test) on
    the scratch package copy; returns (code, out)."""
    pkg = SCRATCH / 'prod' / 'projected'
    out_bin = SCRATCH / ('prod-test-' + label)
    return run('prod-test-' + label,
               ['mise', 'exec', '--', 'odin', 'test', str(pkg), '-vet',
                f'-out:{out_bin}'])


LEAN_VECTOR_ANCHOR = 'bytes 1 2 3'

ODIN_VECTOR_ANCHOR = 'checked_bytes(1, 2, 3), i64(384)'

DIRECTED_ANCHOR = 'slots.nth(0).ph == 2'

def control_lean():
    work = SCRATCH / 'lean'
    work.mkdir(parents=True, exist_ok=True)
    source = work / 'Projected.lean'
    text = (ROOT / 'projected' / 'proofs' / 'Projected.lean').read_text()
    # The scratch copy is an #eval harness only. Its vector_values proof
    # obligation is omitted here: mutating a vector input must let the
    # mutated #eval run to completion (exit 0, printing the mutated list)
    # so the exact named index discrepancy can be required. Leaving the
    # `by decide` theorem in would instead abort lean with a proof error
    # before any comparison. The pinned theorem itself is covered by
    # `raven lean prove` in the verify gate on the unmodified file.
    theorem = ('theorem vector_values :\n'
               '    vectors = [0,384,8388608,0,0,0,8192,0,3,8,0,3,3,0,4,1] := by decide')
    require(theorem in text, 'lean scratch anchor (vector_values) missing')
    text = text.replace(theorem,
                        '-- scratch eval copy: vector_values omitted (see controls.py)')
    original = text + '\n#eval Projected.vectors\n'
    source.write_text(original)
    actual = lean_vectors(source, 'lean-original')
    require(len(actual) == 16, f'lean vector count {len(actual)}', str(actual))
    mismatch = vector_mismatch(EXPECTED_VECTORS, actual)
    require(mismatch is None, mismatch or 'lean vectors differ', str(actual))

    # Production Odin outputs for all 16 vectors: copy the package tree
    # (projected + its gpu/metal dependencies) into scratch and run the
    # in-package vector test, which asserts checked_bytes, checked_axis
    # and lt.apply against the same independent constants.
    prod = SCRATCH / 'prod'
    for name in ('projected', 'gpu', 'metal'):
        shutil.copytree(ROOT / name, prod / name,
                        ignore=shutil.ignore_patterns('__pycache__'))
    code, out = prod_test('original')
    require(code == 0, 'production vector test failed', out)

    return source, original, prod


def vector_mutations(source, original, prod):
    # On-disk Lean mutation: one vector input changes (bytes 1 2 3 ->
    # bytes 1 1 3, i.e. 384 -> 256), #eval is re-run, and the exact named
    # index discrepancy is required.
    require(LEAN_VECTOR_ANCHOR in original, 'lean mutation anchor missing')
    source.write_text(original.replace(LEAN_VECTOR_ANCHOR, 'bytes 1 1 3', 1))
    mutated = lean_vectors(source, 'lean-mutant')
    found = vector_mismatch(EXPECTED_VECTORS, mutated)
    require(found == 'LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256',
            f'lean mutation discrepancy: {found}', str(mutated))
    source.write_text(original)
    restored = lean_vectors(source, 'lean-restored')
    require(vector_mismatch(EXPECTED_VECTORS, restored) is None,
            'lean vectors after restore', str(restored))

    # On-disk production mutation: one expected production output in the
    # scratch test copy changes; odin test must fail naming the vector
    # test, then pass again after the scratch copy is restored.
    test_file = prod / 'projected' / 'projected_test.odin'
    test_text = test_file.read_text()
    anchor = ODIN_VECTOR_ANCHOR
    require(anchor in test_text, 'production mutation anchor missing')
    test_file.write_text(test_text.replace(anchor, 'checked_bytes(1, 2, 3), i64(385)', 1))
    code, out = prod_test('mutant')
    require(code != 0, 'mutated production expectation was accepted', out)
    require('test_vectors_match_lean' in out or
            ('projected_test.odin' in out and ('385' in out or '384' in out)),
            'production mutation discrepancy does not name the vector test', out)
    test_file.write_text(test_text)
    code, out = prod_test('restored')
    require(code == 0, 'production vector test after restore failed', out)


WITNESSES = ('reverseTest', 'cancelPendingTest', 'discardTest', 'exhaustionTest')


def control_directed():
    work = SCRATCH / 'quint'
    work.mkdir(parents=True, exist_ok=True)
    source = work / 'lifetime.qnt'
    original = (ROOT / 'projected' / 'lifetime.qnt').read_text()
    source.write_text(original)

    def run_directed(label):
        code, out = run(label, ['mise', 'exec', '--', 'quint', 'test', str(source)])
        return code, out

    def require_witnesses(out, what):
        for name in WITNESSES:
            require(name in out, f'{name} missing from directed run ({what})', out)

    code, out = run_directed('quint-directed')
    require(code == 0, 'directed quint test failed', out)
    require_witnesses(out, 'original')

    return source, original, run_directed, require_witnesses


def directed_mutation(source, original, run_directed, require_witnesses):
    # Mutate one directed expectation (cancelPendingTest's phase check):
    # quint test must fail naming that exact witness.
    anchor = DIRECTED_ANCHOR
    require(anchor in original, 'directed mutation anchor missing')
    source.write_text(original.replace(anchor, 'slots.nth(0).ph == 3', 1))
    code, out = run_directed('quint-directed-mutant')
    require(code != 0, 'mutated directed expectation was accepted', out)
    require('cancelPendingTest' in out,
            'directed mutation discrepancy does not name cancelPendingTest', out)

    source.write_text(original)
    code, out = run_directed('quint-directed-restored')
    require(code == 0, 'directed quint test after restore failed', out)
    require_witnesses(out, 'restored')


def control_replay():
    code, out = run('quint-simulate', [str(raven_output.RAVEN), 'quint', 'simulate',
                                       'projected/lifetime.qnt', 'safe', '1', '60', '12345'])
    require(code == 0, 'quint simulate failed', out)
    match = re.search(r'ITF directory (.+) \(seed \d+\)', out)
    require(match is not None, 'simulate printed no ITF directory', out)
    traces = sorted(Path(match.group(1)).glob('*.itf.json'))
    require(len(traces) == 1, f'simulate trace count {len(traces)}', out)
    original = SCRATCH / 'trace.itf.json'
    shutil.copyfile(traces[0], original)

    replay_bin = SCRATCH / 'replay'
    code, out = run('build-replay', ['mise', 'exec', '--', 'odin', 'build',
                                     'projected/replay', '-vet', f'-out:{replay_bin}'])
    require(code == 0, 'replay build failed', out)
    code, out = run('replay-original', [str(replay_bin), str(original)])
    require(code == 0 and 'Replayed 1 traces' in out, 'original replay failed', out)

    data = json.loads(original.read_text())
    states = data['states']
    idx = len(states) - 1
    raw_ph = states[idx]['slots'][0]['ph']
    orig_ph = int(raw_ph['#bigint']) if isinstance(raw_ph, dict) else int(raw_ph)
    mut_ph = 1 if orig_ph == 0 else 0
    states[idx]['slots'][0]['ph'] = {'#bigint': str(mut_ph)}
    corrupt = SCRATCH / 'corrupt.itf.json'
    corrupt.write_text(json.dumps(data))
    code, out = run('replay-corrupt', [str(replay_bin), str(corrupt)])
    field = f'field slots[0].ph: expected {mut_ph} actual {orig_ph}'
    require(code != 0, 'corrupted replay was accepted', out)
    require(field in out, f'corrupt discrepancy missing {field!r}', out)
    require(f'step {idx}' in out, f'corrupt step {idx} missing', out)

    code, out = run('replay-restored', [str(replay_bin), str(original)])
    require(code == 0 and 'Replayed 1 traces' in out, 'restored replay failed', out)


def control_pixels():
    consumer_bin = SCRATCH / 'consumer'
    code, out = run('build-consumer', ['mise', 'exec', '--', 'odin', 'build',
                                       'projected/consumer', '-vet', f'-out:{consumer_bin}'])
    require(code == 0, 'consumer build failed', out)
    env = {'MTL_DEBUG_LAYER': '1'}
    expect = SCRATCH / 'expect.txt'
    expect.write_text('width=16\nheight=16\nx=8\ny=8\nbgra=30,60,90,255\n')
    code, out = run('consumer-original', [str(consumer_bin), '--expect', str(expect)], env)
    require(code == 0 and re.search(r'^PROJECTED_CONSUMER_OK$', out, re.M),
            'original pixel expectation failed', out)

    mutant = SCRATCH / 'expect-mutant.txt'
    mutant.write_text(expect.read_text().replace('bgra=30,', 'bgra=31,', 1))
    code, out = run('consumer-mutant', [str(consumer_bin), '--expect', str(mutant)], env)
    require(code != 0, 'mutated pixel expectation was accepted', out)
    require('PIXEL_MISMATCH field=bgra[0] expected=31 actual=30' in out,
            'pixel discrepancy naming missing', out)
    require(not re.search(r'^PROJECTED_CONSUMER_OK$', out, re.M),
            'mutant run printed the success line', out)

    code, out = run('consumer-restored', [str(consumer_bin), '--expect', str(expect)], env)
    require(code == 0 and re.search(r'^PROJECTED_CONSUMER_OK$', out, re.M),
            'restored pixel expectation failed', out)


def main():
    global SCRATCH, LOGS
    if len(sys.argv) != 2:
        print(f'usage: {sys.argv[0]} SCRATCH_DIR', file=sys.stderr)
        return 2
    SCRATCH = Path(sys.argv[1]).resolve()
    SCRATCH.mkdir(parents=True, exist_ok=True)
    LOGS = SCRATCH / 'logs'
    vectors = control_lean()
    directed = control_directed()
    control_replay()
    control_pixels()
    def mutations():
        vector_mutations(*vectors)
        directed_mutation(*directed)

    fault_controls.gate("verify:projected-pass", len(EXPECTED_VECTORS), [
        fault_controls.Anchor("lean vector anchor", 'projected/proofs/Projected.lean', LEAN_VECTOR_ANCHOR, 1),
        fault_controls.Anchor("odin vector anchor", 'projected/projected_test.odin', ODIN_VECTOR_ANCHOR, 1),
        fault_controls.Anchor("directed anchor", 'projected/lifetime.qnt', DIRECTED_ANCHOR, 1),
    ], mutations, root=ROOT)
    print('PROJECTED_CONTROLS_OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
