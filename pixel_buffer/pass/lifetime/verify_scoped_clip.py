"""Differential vectors for prepare_scoped_region: Lean model vs production Odin."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODEL = HERE.parent / "ScopedClip.lean"
# Families A-D (108+120+90+120) + LCG E (200) + slot-limit F (20, full
# 4x5 grid). An exact count, never a bare \d+.
EXPECTED_CASES = 658


def isolated_work(prefix):
    """Private TMPDIR run dir via scripts/odin_paths.py; work under GEKKO_PASS_EVIDENCE when set."""
    base = subprocess.check_output([sys.executable, '-B', 'scripts/odin_paths.py'],
                                   cwd=ROOT, text=True).strip()
    evidence = os.environ.get('GEKKO_PASS_EVIDENCE')
    parent = Path(evidence) if evidence and Path(evidence).is_dir() else raven_output.home()
    try:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=base)
    except OSError:
        scratch = tempfile.TemporaryDirectory(prefix='run.', dir=parent)
    os.environ.update(TMPDIR=scratch.name, TMP=scratch.name, TEMP=scratch.name)
    return scratch, Path(tempfile.mkdtemp(prefix=prefix, dir=parent))


def table(data):
    rows = {}
    for line in data.decode('ascii').splitlines():
        parts = line.split(' ')
        if len(parts) != 14 or parts[0] != 'case' or line != ' '.join(parts):
            raise ValueError(f'malformed scoped-clip record {line!r}')
        idx = int(parts[1])
        if idx in rows:
            raise ValueError(f'duplicate scoped-clip case {idx}')
        rows[idx] = tuple(map(int, parts[2:]))
    if len(rows) != EXPECTED_CASES or sorted(rows) != list(range(EXPECTED_CASES)):
        raise ValueError(f'scoped-clip case inventory gap ({len(rows)} rows, want {EXPECTED_CASES})')
    return rows


def run(*args, env=None):
    return subprocess.run(args, check=True, cwd=ROOT, env=env, timeout=600,
                          stdout=subprocess.PIPE).stdout


def verify(out):
    lean = Path(run('mise', 'where', 'github:leanprover/lean4').decode().strip()) / 'bin/lean'
    env = dict(os.environ, RAVEN_TOOL_LEAN=str(lean))
    run(lean, '-DwarningAsError=true', '-o', out / 'ScopedClip.olean', MODEL)
    data = run(lean, '-DwarningAsError=true', '--run', HERE / 'OracleScopedClip.lean',
               env=dict(env, LEAN_PATH=str(out)))
    (out / 'lean.txt').write_bytes(data)
    expected = table(data)
    for label, flag in check_modes.select(('debug', '-debug'), ('speed', '-o:speed')):
        exe = out / label
        run('odin', 'build', 'pixel_buffer/pass/lifetime/scoped_clip_vector', flag,
            '-vet', '-strict-style', '-warnings-as-errors', '-out:' + str(exe))
        body = run(exe)
        (out / (label + '.txt')).write_bytes(body)
        rows = table(body)
        if rows != expected:
            key = next(k for k in sorted(expected) if rows.get(k) != expected[k])
            raise ValueError(f'{label} case {key} got {rows.get(key)} expected {expected[key]}')
        print(label, len(rows), 'scoped-clip vectors matched', flush=True)


if __name__ == '__main__':
    if sys.argv[1:]:
        raise SystemExit('usage: verify_scoped_clip.py')
    scratch, work = isolated_work('scoped-clip.')
    print(work, flush=True)
    try:
        verify(work)
    finally:
        scratch.cleanup()
