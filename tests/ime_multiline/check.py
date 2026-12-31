#!/usr/bin/env python3
"""Exercise the public multiline API, transaction proof, and model replay."""
import copy
import json
import os
from pathlib import Path
import subprocess
import sys

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import formal_part
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402

RAVEN = 'bin/raven'
MODEL = 'ime/multiline.qnt'
OUT = Path(os.environ['RAVEN_RUN_DIR'])


def run(args, *, env=None, expected=0):
    if expected == 0:
        args = odin_build.shared(args, REPO)
    print('+', ' '.join(map(str, args)), flush=True)
    result = subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout, end='', flush=True)
    if result.returncode != expected:
        raise RuntimeError(f'exit {result.returncode}, expected {expected}')
    return result.stdout


def main():
    print('proofs of ime/Transaction.lean: verify:formal', flush=True)
    oracle_env = dict(os.environ)
    check_tools.use_pinned_lean(REPO, oracle_env)
    receipts = run(['lean', '-DwarningAsError=true', '--run', 'ime/Transaction.lean'], env=oracle_env)
    if receipts != Path('tests/ime_multiline/receipts.txt').read_text():
        raise RuntimeError('tests/ime_multiline/receipts.txt differs from the Lean receipts')
    print(f'proofs of {MODEL}: verify:formal', flush=True)
    binary = OUT / 'ime-multiline-replay'
    run(['odin', 'build', 'ime/multiline_replay', '-o:none', '-out:' + str(binary)])
    trace_dir = OUT / 'ime-multiline-directed'
    trace_dir.mkdir()
    run(['quint', 'test', MODEL, '--backend', 'rust', '--match', '^requiredTrace$',
         '--max-samples', '1', '--out-itf', str(trace_dir / '{test}.itf.json')])
    trace = trace_dir / 'requiredTrace.itf.json'
    data = json.loads(trace.read_text())
    rows = data['states']
    denied = [i for i, row in enumerate(rows) if row['op'] == 'commit' and row['veto'] and row['hasSaved']]
    if len(denied) != 1 or not any(row['op'] == 'cancel' and row['result'] == 'ok' for row in rows[denied[0]+1:]):
        raise RuntimeError('directed trace lacks denial during composition and recovery')
    resets = [i for i, row in enumerate(rows) if i > 0 and row['op'] == 'reset']
    if not resets:
        raise RuntimeError('directed trace lacks a later reset')
    reset_index = resets[0]
    previous = rows[reset_index - 1]
    reset = rows[reset_index]
    if reset['before'] != {key: previous[key] for key in ('live', 'saved', 'hasSaved')}:
        raise RuntimeError('reset pre-state does not match the preceding state')
    if reset['before']['live'] == reset['live']:
        raise RuntimeError('directed reset must change the live state')
    run([str(binary), str(trace)])
    corrupted = copy.deepcopy(data)
    saved = corrupted['states'][denied[0]]['saved']
    saved['text'] += '!'
    bad = trace_dir / 'corrupt.itf.json'
    bad.write_text(json.dumps(corrupted, ensure_ascii=False))
    output = run([str(binary), str(bad)], expected=1)
    if 'saved.text expected' not in output or f'step {denied[0]} action commit' not in output:
        raise RuntimeError('corrupt rollback did not fail at the denied row with saved.text mismatch')
    corrupted_reset = copy.deepcopy(data)
    corrupted_reset['states'][reset_index]['before']['live']['text'] += '!'
    bad_reset = trace_dir / 'corrupt-reset.itf.json'
    bad_reset.write_text(json.dumps(corrupted_reset, ensure_ascii=False))
    output = run([str(binary), str(bad_reset)], expected=1)
    if 'before.live.text expected' not in output or f'step {reset_index} action reset' not in output:
        raise RuntimeError('corrupt reset pre-state did not fail at the reset row')
    run([str(binary), str(trace)])
    formal_part.replayed(MODEL, "ime/multiline_replay", samples=1000, traces=1000)
    for mode in check_modes.modes():
        # The replay's own refusal and accounting tests; its binary also fails on any leak.
        run(['odin', 'test', 'ime/multiline_replay', '-vet', '-o:' + mode,
             '-define:ODIN_TEST_THREADS=1', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
             '-out:' + str(OUT / ('ime-multiline-replay-test-' + mode))])
        run(['odin', 'test', 'tests/ime_multiline', '-vet', '-o:' + mode,
             '-define:ODIN_TEST_THREADS=1', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
             '-out:' + str(OUT / ('ime-multiline-' + mode))])


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as exc:
        print(f'ime multiline gate: {exc}', file=sys.stderr)
        sys.exit(1)
