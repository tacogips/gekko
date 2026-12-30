"""A failed process alone cannot establish an observed rendering defect."""
import sys
import tempfile
import subprocess
import unittest
from pathlib import Path
from unittest import mock

import native_controls as controls

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output


class NativeControls(unittest.TestCase):
    device = 'VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer hardware=Apple M4\n'
    diagnostics = ''.join(f'2026-12-17 06:52:05.163 pass[35881:11659319] Metal {kind} Validation Enabled\n'
                          for kind in ('API', 'GPU'))
    baseline = (device + 'matrix scenes=256 pixels=119680 video=512 host=768 overlap=3840 max_error=1\n'
                'balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0\n'
                'scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands\n')

    def test_audit_saved_requires_complete_clean_streams(self):
        with tempfile.TemporaryDirectory(dir=controls.raven_output.home()) as tmp:
            out = Path(tmp)
            for stage in ('build', 'run'):
                for channel, content in [('exit', '0\n'), ('stdout', self.baseline), ('stderr', self.diagnostics)]:
                    if stage == 'build' and channel != 'exit':
                        content = ''
                    (out / f'debug.{stage}.{channel}').write_text(content)
            controls.audit_saved(out, 'debug')
            for path in list(out.iterdir()):
                clean = path.read_bytes()
                path.unlink()
                with self.subTest(missing=path.name), self.assertRaises(ValueError):
                    controls.audit_saved(out, 'debug')
                path.write_bytes(clean + b'bad\n')
                with self.subTest(corrupt=path.name), self.assertRaises(ValueError):
                    controls.audit_saved(out, 'debug')
                path.write_bytes(clean)
            controls.audit_saved(out, 'debug')

    def test_requires_inventory_validation_and_balanced_resources(self):
        controls.audit(0, self.baseline, self.diagnostics)
        for token in ('MTLDebugDevice', 'MTLDebugCommandBuffer', 'Apple M4', 'scenes=256',
                      '119680', 'video=512', 'host=768', 'overlap=3840', 'commands=265', 'hot_allocations=0',
                      'readback=261', 'importer=523', '2 alias probes', '240 pixels', '4 discarded'):
            with self.subTest(token=token), self.assertRaises(ValueError):
                controls.audit(0, self.baseline.replace(token, ''), self.diagnostics)
        for out in (self.baseline.replace('max_error=1', 'max_error=3'), self.baseline * 2):
            with self.assertRaises(ValueError):
                controls.audit(0, out, self.diagnostics)
        for err in ('', self.diagnostics.splitlines()[0], self.diagnostics + 'validation error\n'):
            with self.assertRaises(ValueError):
                controls.audit(0, self.baseline, err)

    def test_only_one_exact_designated_mismatch(self):
        for case, mismatch in [('overlap', 'MISMATCH scene=128 x=6 y=1 channel=0 actual=45 expected=68'),
                               ('restore', 'MISMATCH scene=0 x=8 y=3 channel=2 actual=74 expected=204'),
                               ('order', 'MISMATCH scene=0 x=8 y=3 channel=0 actual=0 expected=49')]:
            err = self.diagnostics + mismatch + '\n'
            controls.audit(1, self.device, err, case)
            for status in (0, -6, 2, 124, 137):
                with self.assertRaises(ValueError):
                    controls.audit(status, self.device, err, case)
            for bad in (err + 'panic\n', err + mismatch, err.replace('x=', 'x=7'),
                        err.replace('actual=', 'actual=1'), err.replace('channel=', 'channel=3'),
                        self.diagnostics, err.replace('Validation', 'Fault')):
                with self.assertRaises(ValueError):
                    controls.audit(1, self.device, bad, case)
            with self.assertRaises(ValueError):
                controls.audit(1, self.baseline, err, case)

    def test_main_removes_scratch_run_directory_on_error(self):
        base = Path(subprocess.check_output(
            [sys.executable, '-B', 'scripts/odin_paths.py'], cwd=controls.ROOT, text=True).strip())
        before = set(base.glob('run.*'))
        result = subprocess.run(
            [sys.executable, '-B', 'pixel_buffer/pass/native_controls.py'],
            cwd=controls.ROOT, capture_output=True, timeout=60)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(set(base.glob('run.*')), before)

    def test_timeout_does_not_count_as_a_mismatch(self):
        with mock.patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('odin', 170)):
            with self.assertRaises(subprocess.TimeoutExpired):
                controls.execute(Path('.'), Path('.'), 'timeout', '-debug', 'order')
