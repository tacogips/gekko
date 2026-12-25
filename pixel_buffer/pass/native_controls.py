"""Isolated native pass controls. Only a designated incorrect pixel is evidence."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
sys.path.insert(0, str(ROOT / "pixel_buffer"))
try:
    from raven_paths import evidence_path
finally:
    sys.path.pop(0)
ENTRY = 'pixel_buffer/pass/readback'
FLAGS = ['-vet', '-strict-style', '-warnings-as-errors', '-define:PIXEL_BUFFER_COUNTERS=true']
VALIDATION = {'MTL_DEBUG_LAYER': '1', 'MTL_SHADER_VALIDATION': '1'}
CASES = {
    'overlap': (ENTRY + '/matrix.odin',
                'region := s.regions[i]',
                'region := s.regions[i]\n\t\tif i == 1 {region.clip.x = i64(8*s.scale)}',
                'MISMATCH scene=128 x=6 y=1 channel=0 actual=45 expected=68'),
    'restore': ('pixel_buffer/scoped_pass.odin',
                '\t\tpass_restore()\n\t}\n\tres, issued', '\t}\n\tres, issued',
                'MISMATCH scene=0 x=8 y=3 channel=2 actual=74 expected=204'),
    'order': (ENTRY + '/matrix.odin',
              '\t\trequire(pb.paint_in_pass(cell, id, s.r, stripe, s) == .Ok)\n'
              '\t\tregion := s.regions[i]',
              '\t\tif i == 0 {require(pb.paint_in_pass(cell, id, s.r, stripe, s) == .Ok)}\n'
              '\t\tdefer if i == 1 {require(pb.paint_in_pass(cell, id, s.r, stripe, s) == .Ok)}\n'
              '\t\tregion := s.regions[i]',
              'MISMATCH scene=0 x=8 y=3 channel=0 actual=0 expected=49'),
}


def audit(code, stdout, stderr, case=None):
    """Metal diagnostics belong to stderr. Reject extra output on either stream."""
    if code != (0 if case is None else 1):
        raise ValueError(f'unexpected readback exit {code}')
    log = stderr.splitlines()
    if case is not None and (not log or log.pop() != CASES[case][3]):
        raise ValueError(f'missing exact {case} mismatch')
    if len(log) != 2 or not all(re.fullmatch(
            r'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ .+\[\d+:\d+\] Metal ' + layer + ' Validation Enabled', line)
            for layer, line in zip(('API', 'GPU'), log)):
        raise ValueError('unexpected Metal diagnostics')
    lines = stdout.splitlines()
    if not lines or not re.fullmatch(
            r'VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer hardware=\S[^\r\n]*',
            lines[0]):
        raise ValueError('missing Metal debug objects or hardware')
    if case is not None:
        if len(lines) != 1:
            raise ValueError('unexpected mutant output')
    elif (len(lines) != 4 or not re.fullmatch(
            r'matrix scenes=256 pixels=119680 video=512 host=768 overlap=3840 max_error=[012]', lines[1])
            or lines[2] != 'balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0'
            or lines[3] != 'scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands'):
        raise ValueError('incomplete or unexpected native output')
    return lines[0]


def audit_saved(out, label, case=None):
    """Recheck the persisted build and run records, including exact exit codes."""
    def record(stage, channel):
        path = out / f'{label}.{stage}.{channel}'
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'missing regular evidence: {path.name}')
        return path.read_bytes()

    if record('build', 'exit') != b'0\n' or record('build', 'stdout') or record('build', 'stderr'):
        raise ValueError('invalid build evidence')
    code = 0 if case is None else 1
    if record('run', 'exit') != f'{code}\n'.encode():
        raise ValueError('invalid run status')
    return audit(code, record('run', 'stdout').decode(), record('run', 'stderr').decode(), case)


def execute(root, out, label, flag, case=None):
    binary = out / label
    build = ['odin', 'build', str(root / ENTRY), flag, *FLAGS, '-out:' + str(binary)]
    for name, cmd in [('build', build), ('run', [str(binary)])]:
        proc = subprocess.run(cmd, cwd=ROOT, env={**os.environ, **VALIDATION},
                              capture_output=True, timeout=170)
        for channel in ('stdout', 'stderr'):
            data = getattr(proc, channel)
            (out / f'{label}.{name}.{channel}').write_bytes(data)
            if data:
                print(data.decode(), end='', flush=True)
        (out / f'{label}.{name}.exit').write_text(f'{proc.returncode}\n', encoding='ascii')
        print(f'{label} {name} exit={proc.returncode}', flush=True)
        if name == 'build' and (proc.returncode or proc.stdout or proc.stderr):
            raise ValueError('expected a clean build')
    device = audit(proc.returncode, proc.stdout.decode(), proc.stderr.decode(), case)
    if audit_saved(out, label, case) != device:
        raise ValueError('saved device identity changed')
    return device


def snapshot(tree):
    return {p.relative_to(tree): hashlib.sha256(p.read_bytes()).digest()
            for p in tree.rglob('*') if p.is_file()}


def controls(out):
    tree = out / 'src'
    for package in ('gpu', 'metal', 'gputest', 'pixel_buffer'):
        shutil.copytree(ROOT / package, tree / package)
    initial = snapshot(tree)
    for case, (rel, before, after, _) in CASES.items():
        path = tree / rel
        original = path.read_bytes()
        if original.count(before.encode()) != 1:
            raise ValueError(f'nonunique {case} mutation')
        hardware = execute(tree, out, case + '-before', '-debug')
        try:
            path.write_bytes(original.replace(before.encode(), after.encode()))
            if execute(tree, out, case, '-debug', case) != hardware:
                raise ValueError('device changed during mutation')
        finally:
            path.write_bytes(original)
        if snapshot(tree) != initial:
            raise ValueError('source restoration failed')
        if execute(tree, out, case + '-restored', '-debug') != hardware:
            raise ValueError('device changed after restoration')
        print(f'{case} exact mismatch and restored pixels verified', flush=True)


def main():
    _base = subprocess.check_output([sys.executable, '-B', 'scripts/odin_paths.py'], cwd=ROOT, text=True).strip()
    # The private run directory is removed on every exit path, including
    # argument and evidence errors (AGENTS.md temp-cleanup rule).
    with tempfile.TemporaryDirectory(prefix='run.', dir=_base) as _scratch:
        os.environ.update(TMPDIR=_scratch, TMP=_scratch, TEMP=_scratch)
        mode, directory = sys.argv[1:]
        out = evidence_path(ROOT, directory)
        out.mkdir()
        if mode == 'controls':
            controls(out)
        elif mode == 'native':
            devices = {label: execute(ROOT, out, label, flag)
                       for label, flag in check_modes.select(('debug', '-debug'), ('speed', '-o:speed'))}
            first, *rest = devices
            if any(devices[label] != devices[first] for label in rest):
                raise ValueError('device changed between builds')
            print(f'native {" and ".join(devices)} verified')
        else:
            raise ValueError(mode)


if __name__ == '__main__':
    main()
