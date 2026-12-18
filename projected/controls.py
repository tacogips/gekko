#!/usr/bin/env python3
"""Independent controls for the projected pass. Receives a fresh scratch
directory; every copy, mutation, binary and log stays inside it.

Controls, each pass -> mutate one expected field -> exact named discrepancy
-> restore -> pass again:
  1. Lean vectors: #eval Projected.vectors from a scratch copy vs constants.
  2. Directed Quint witnesses: upstream `quint test` on lifetime.qnt.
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


def lean_vectors(path):
    code, out = run('lean-' + path.name.replace('.lean', ''), ['mise', 'exec', '--', 'lean', str(path)])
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


def control_lean():
    work = SCRATCH / 'lean'
    work.mkdir(parents=True, exist_ok=True)
    source = work / 'Projected.lean'
    text = (ROOT / 'projected' / 'proofs' / 'Projected.lean').read_text()
    source.write_text(text + '\n#eval Projected.vectors\n')
    actual = lean_vectors(source)
    mismatch = vector_mismatch(EXPECTED_VECTORS, actual)
    require(mismatch is None, mismatch or 'lean vectors differ', str(actual))
    mutated = list(EXPECTED_VECTORS)
    mutated[1] += 1
    found = vector_mismatch(mutated, actual)
    require(found == 'LEAN_VECTOR_MISMATCH index=1 expected=385 actual=384',
            f'lean mutation discrepancy: {found}', str(actual))
    require(vector_mismatch(EXPECTED_VECTORS, actual) is None, 'lean vectors after restore')


def control_directed():
    code, out = run('quint-directed', ['mise', 'exec', '--', 'quint', 'test', 'projected/lifetime.qnt'])
    require(code == 0, 'directed quint test failed', out)


def control_replay():
    code, out = run('quint-simulate', [str(ROOT / '.raven' / 'raven'), 'quint', 'simulate',
                                       'projected/lifetime.qnt', 'safe', '1', '60', '12345'])
    require(code == 0, 'quint simulate failed', out)
    match = re.search(r'ITF directory (\S+)', out)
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
    control_lean()
    control_directed()
    control_replay()
    control_pixels()
    print('PROJECTED_CONTROLS_OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
