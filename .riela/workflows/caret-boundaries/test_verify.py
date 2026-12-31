"""Exercise proof admission without accepting or modifying production evidence."""
import json
import os
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import verify
from raven_workflow import scratch_run
import check_modes


class Admission(unittest.TestCase):
    def setUp(self):
        work = scratch_run()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.pkg = self.root / verify.PKG
        (self.pkg / 'proofs').mkdir(parents=True)
        for name in (*verify.DESIGN, 'implementation.md', 'tests.md', 'design-review.md'):
            (self.pkg / name).write_text(name)
        # The proof imports a local module outside the snapshot, and is judged by these tools.
        (self.pkg / 'Caret.lean').write_text('import text.Index\n')
        self.imported = self.root / 'text/Index.lean'
        self.imported.write_text('index')
        for name in verify.TOOLS:
            (self.root / name).parent.mkdir(parents=True, exist_ok=True)
            (self.root / name).write_text(name)
        self.log = (self.root / 'checks.log').open('w')
        self.addCleanup(self.log.close)
        context = patch.multiple(verify, ROOT=self.root, INPUTS=(verify.PKG,))
        context.start()
        self.addCleanup(context.stop)

        self.bin = self.fake_tools(self.root / 'bin')
        self.fake_mise()
        path = patch.dict(os.environ, {'PATH': str(self.bin) + os.pathsep + os.environ['PATH']})
        path.start()
        self.addCleanup(path.stop)

    def script(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def fake_tools(self, directory):
        for name in ('lean', 'quint'):
            self.script(directory / name, '#!/bin/sh\nexit 0\n')
        self.script(directory / 'python', '#!/bin/sh\ncase "$*" in *check.py*) echo CARET_BOUNDARIES_OK;; esac\n')
        self.script(directory / 'odin', '#!/bin/sh\n'
                    'if [ "$1" = test ]; then echo "Finished 1 test in 1ms. All tests were successful."\n'
                    'else echo "CARET_EQUIVALENT cases=100 leaks=0 bad_frees=0"; fi\n')
        return directory

    def fake_mise(self):
        """Like mise: applies the `[env]` of its configuration to the environment it received."""
        self.config = self.root / 'mise_env.json'
        self.script(self.bin / 'mise', f'''#!{sys.executable}
import json, os, sys
config = {str(self.config)!r}
if os.path.exists(config):
    os.environ.update(json.load(open(config)))
if sys.argv[1:3] == ['exec', '--']:
    os.execvpe(sys.argv[3], sys.argv[3:], os.environ)
''')

    def recording_raven(self):
        """Selects its tools and import root from the environment, as the pinned Raven does."""
        self.record = self.root / 'raven.jsonl'
        self.script(self.root / 'bin/raven', f'''#!{sys.executable}
import json, os, shutil, subprocess, sys
args = sys.argv[1:]
with open({str(self.record)!r}, 'a') as record:
    print(json.dumps(dict(args=args, env=dict(os.environ))), file=record)

def tool(name, *arguments):
    path = os.environ.get('RAVEN_TOOL_' + name.upper()) or shutil.which(name)
    if subprocess.run([path, *arguments]).returncode:
        sys.exit(1)

if args[:2] == ['lean', 'prove']:
    tool('lean', 'prove')
    tool('python', 'audit')
    if open(os.path.join(os.environ.get('RAVEN_LEAN_SRC', '.'), 'text/Index.lean')).read() != 'index':
        sys.exit(1)
    print('axiom audit ok: ' + args[2] + ' (2 declarations, 1 theorem)')
elif args[:2] == ['quint', 'check']:
    tool('quint', 'typecheck')
else:
    tool('quint', 'run')
    print('Replayed 100 traces')
''')

    def conflicts(self):
        """One replacement for each variable that would redirect Raven. Each refuses if used."""
        other = self.root / 'other'
        self.script(other / 'quint', '#!/bin/sh\n[ "$1" != typecheck ]\n')
        for name in ('lean', 'python'):
            self.script(other / name, '#!/bin/sh\nexit 1\n')
        (other / 'src/text').mkdir(parents=True, exist_ok=True)
        (other / 'src/text/Index.lean').write_text('another index')
        return {'RAVEN_TOOL_QUINT': str(other / 'quint'), 'RAVEN_TOOL_LEAN': str(other / 'lean'),
                'RAVEN_TOOL_PYTHON': str(other / 'python'), 'RAVEN_LEAN_SRC': str(other / 'src')}

    def calls(self):
        return [json.loads(line) for line in self.record.read_text().splitlines()]

    def test_formal_keyword_defaults_to_the_review_gate(self):
        import inspect
        parameter = inspect.signature(verify.verify).parameters['formal']
        self.assertIs(parameter.default, True)

    def test_configured_overrides_never_reach_raven(self):
        self.recording_raven()
        stamp = self.root / 'caret-boundaries-contract.json'
        for name, value in self.conflicts().items():
            for injected_at_proof in (True, False):
                with self.subTest(name=name, injected_at_proof=injected_at_proof):
                    self.config.unlink(missing_ok=True)
                    self.record.unlink(missing_ok=True)
                    if injected_at_proof:
                        self.config.write_text(json.dumps({name: value}))
                    verify.verify(self.root, self.log, True)
                    self.assertTrue(stamp.is_file())
                    self.config.write_text(json.dumps({name: value}))
                    verify.verify(self.root, self.log, False)
                    kinds = [call['args'][:2] for call in self.calls()]
                    self.assertEqual(kinds, [['lean', 'prove'], ['quint', 'check'], ['quint', 'test']])
                    for call in self.calls():
                        self.assertNotEqual(call['env'].get(name), value, call['args'])

    def test_a_failed_proof_leaves_no_usable_record(self):
        self.recording_raven()
        verify.verify(self.root, self.log, True)
        self.script(self.bin / 'quint', '#!/bin/sh\n[ "$1" != typecheck ]\n')
        with self.assertRaisesRegex(ValueError, 'failed command'):
            verify.verify(self.root, self.log, True)
        with self.assertRaises(FileNotFoundError):
            verify.verify(self.root, self.log, False)

    def test_a_changed_tool_selection_refuses_the_record_before_any_command(self):
        self.recording_raven()
        verify.verify(self.root, self.log, True)
        selected = self.fake_tools(self.root / 'selected')
        self.script(selected / 'quint', '#!/bin/sh\n[ "$1" != typecheck ]\n')
        for name in ('lean', 'quint', 'python'):
            original = (self.bin / name).read_text()
            moved = self.root / ('selected-' + name)
            moved.mkdir(exist_ok=True)
            shutil.copy(selected / name, moved / name)
            changes = {
                'replaced': lambda: (self.bin / name).write_text(original + '# replaced\n'),
                'reselected': lambda: self.config.write_text(json.dumps(
                    {'PATH': str(moved) + os.pathsep + os.environ['PATH']})),
            }
            for change, apply in changes.items():
                with self.subTest(name=name, change=change):
                    self.record.unlink(missing_ok=True)
                    apply()
                    with self.assertRaisesRegex(ValueError, 'tools changed'):
                        verify.verify(self.root, self.log, False)
                    self.assertFalse(self.record.exists())
                    (self.bin / name).write_text(original)
                    self.config.unlink(missing_ok=True)

    def test_suite_defers_formal_commands(self):
        with (patch.object(verify, 'run') as run,
              patch.object(verify.formal_part, 'replayed') as replayed):
            verify.verify(self.root, self.log, True, formal=False)
            verify.verify(self.root, self.log, False, text_tested=True, formal=False)
        replayed.assert_called_once_with(verify.PKG+'/boundary.qnt', verify.PKG+'/replay',
                                         samples=1000, traces=1000)
        self.assertFalse(any(call.args[1][:2] == ['bin/raven', 'quint'] for call in run.call_args_list))

    def test_proof_must_be_current(self):
        with patch.object(verify, 'run') as run:
            with self.assertRaises(FileNotFoundError):
                verify.verify(self.root, self.log, False)
            verify.verify(self.root, self.log, True)
            self.assertEqual(run.call_count, 2)
            verify.verify(self.root, self.log, False)
            commands = [call.args[1] for call in run.call_args_list[2:]]
            self.assertIn(['bin/raven', 'quint', 'test', verify.PKG+'/boundary.qnt', 'safe', '100', '60', '12345'], commands)
            self.assertEqual(commands[-1][:3], ['python', '-B', verify.PKG+'/check.py'])
            controls = Path(commands[-1][-1])
            self.assertEqual(controls.name, 'controls')
            self.assertFalse(controls.exists())
            self.assertTrue(any('-out:'+str(controls.parent/'unit-none') in cmd for cmd in commands))
            for name in verify.DESIGN:
                path = self.pkg / name
                original = path.read_text()
                path.write_text('changed')
                with self.assertRaisesRegex(ValueError, 'contract changed'):
                    verify.verify(self.root, self.log, False)
                path.write_text(original)
            run.side_effect = ValueError('proof failed')
            with self.assertRaisesRegex(ValueError, 'proof failed'):
                verify.verify(self.root, self.log, True)
            self.assertFalse((self.root / 'caret-boundaries-contract.json').exists())

    def test_a_current_proof_is_reused_and_others_are_refused(self):
        stamp = self.root / 'caret-boundaries-contract.json'
        tool = self.root / 'mise.toml'
        tool.write_text('lean = 1')
        proofs = lambda calls: [c.args[1][1:3] for c in calls if c.args[1][1:3] in (['lean', 'prove'], ['quint', 'check'])]
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
            verify.verify(self.root, self.log, False)
            self.assertEqual(proofs(run.call_args_list), [['lean', 'prove'], ['quint', 'check']])
            good = stamp.read_text()
            tool.write_text('lean = 2')
            with self.assertRaisesRegex(ValueError, 'repeat'):
                verify.verify(self.root, self.log, False)
            tool.write_text('lean = 1')
            tool.unlink()
            with self.assertRaisesRegex(ValueError, 'repeat'):
                verify.verify(self.root, self.log, False)
            tool.write_text('lean = 1')
            other = self.root / 'elsewhere.json'
            stamp.replace(other)
            stamp.symlink_to(other)
            with self.assertRaisesRegex(ValueError, 'repeat'):
                verify.verify(self.root, self.log, False)
            stamp.unlink()
            with self.assertRaises(FileNotFoundError):
                verify.verify(self.root, self.log, False)
            stamp.write_text(good)
            verify.verify(self.root, self.log, False)
            run.side_effect = ValueError('proof failed')
            with self.assertRaisesRegex(ValueError, 'proof failed'):
                verify.verify(self.root, self.log, True)
            with self.assertRaises(FileNotFoundError):
                verify.verify(self.root, self.log, False)

    def test_evidence_covers_the_imported_source_and_the_tools(self):
        downstream = lambda calls: len(calls) - 2
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
            for path in (self.imported, *(self.root / name for name in verify.TOOLS)):
                original = path.read_text()
                for change in (lambda: path.write_text('changed'), path.unlink):
                    change()
                    with self.assertRaisesRegex(ValueError, 'repeat', msg=str(path)):
                        verify.verify(self.root, self.log, False)
                    self.assertEqual(downstream(run.call_args_list), 0, path)
                    path.write_text(original)
            verify.verify(self.root, self.log, False)
            self.assertEqual([c.args[1][1:3] for c in run.call_args_list].count(['lean', 'prove']), 1)
            self.assertEqual([c.args[1][1:3] for c in run.call_args_list].count(['quint', 'check']), 1)

    def test_overrides_never_reach_raven_in_either_phase(self):
        output = '\n'.join((
            'axiom audit ok: ' + verify.PKG + '/' + verify.DESIGN[1] + ' (2 declarations, 1 theorem)',
            'Replayed 100 traces', 'Finished 1 test in 1ms. All tests were successful.',
            'CARET_EQUIVALENT cases=100 leaks=0 bad_frees=0', 'CARET_BOUNDARIES_OK'))
        calls = []

        def child(command, **kwargs):
            if command[-2:] == ['/usr/bin/env', '-0']:
                return subprocess.CompletedProcess(command, 0, '\0'.join(
                    f'{key}={value}' for key, value in kwargs['env'].items()), '')
            calls.append((command, kwargs))
            return subprocess.CompletedProcess(command, 0, output)

        overrides = ('RAVEN_TOOL_LEAN', 'RAVEN_TOOL_QUINT', 'RAVEN_TOOL_PYTHON', 'RAVEN_LEAN_SRC',
                     'RAVEN_LEAN_OLEAN', 'RAVEN_RUNNER_BIN', 'LEAN_PATH', 'LEAN_SYSROOT', 'PYTHONPATH',
                     'PYTHONHOME', 'MISE_PYTHON_VERSION', 'MISE_ENV')
        for name in overrides:
            for phases in ((True,), (False,)):
                with self.subTest(name=name, prove=phases[0]), patch.object(subprocess, 'run', side_effect=child):
                    calls.clear()
                    if not phases[0]:
                        verify.verify(self.root, self.log, True)
                        calls.clear()
                    with patch.dict(os.environ, {name: '/elsewhere/' + name}):
                        verify.verify(self.root, self.log, phases[0])
                    self.assertTrue(calls)
                    pins = {'RAVEN_TOOL_'+tool.upper(): str((self.bin / tool).resolve())
                            for tool in verify.PINNED}
                    pins['RAVEN_LEAN_SRC'] = str(self.root)
                    for command, kwargs in calls:
                        # Direct commands carry the pin; a call through mise carries nothing.
                        expected = None if command[:2] == ['mise', 'exec'] else pins.get(name)
                        self.assertEqual(kwargs['env'].get(name), expected, f'{name} reached {command}')
                        self.assertEqual(Path(kwargs['cwd']), self.root, command)

    def test_a_changed_mise_config_repeats_the_proof(self):
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
            for name in verify.MISE_OVERRIDES:
                path = self.root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('[tools]')
                run.reset_mock()
                with self.assertRaisesRegex(ValueError, 'repeat', msg=name):
                    verify.verify(self.root, self.log, False)
                run.assert_not_called()
                path.unlink()
            verify.verify(self.root, self.log, False)

    def test_a_missing_input_stops_the_proof(self):
        for path in (self.imported, self.root / 'vendor/raven/lean-odin/Audit.lean'):
            original = path.read_text()
            path.unlink()
            with patch.object(verify, 'run') as run:
                with self.assertRaisesRegex(ValueError, 'missing'):
                    verify.verify(self.root, self.log, True)
                run.assert_not_called()
            path.write_text(original)

    def test_a_change_during_a_stage_is_not_published_or_accepted(self):
        stamp = self.root / 'caret-boundaries-contract.json'
        tool = self.root / 'bin/raven'

        def replace_tool(*_args, **_kwargs):
            tool.write_text('replaced')

        with patch.object(verify, 'run', side_effect=replace_tool):
            with self.assertRaisesRegex(ValueError, 'repeat'):
                verify.verify(self.root, self.log, True)
        self.assertFalse(stamp.exists())
        tool.write_text('bin/raven')
        with patch.object(verify, 'run'):
            verify.verify(self.root, self.log, True)
        with patch.object(verify, 'run', side_effect=replace_tool):
            with self.assertRaisesRegex(ValueError, 'repeat'):
                verify.verify(self.root, self.log, False)

    def test_the_text_tests_run_unless_the_task_already_ran_them(self):
        nested = ['mise', 'run', 'test:text']
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
            for tested in (False, True):
                run.reset_mock()
                verify.verify(self.root, self.log, False, text_tested=tested)
                self.assertEqual([c.args[1] for c in run.call_args_list].count(nested), int(not tested))

    def test_proof_marker_names_exact_source(self):
        with patch.object(verify, 'run') as run:
            verify.verify(self.root, self.log, True)
        _, command, pattern = run.call_args_list[0].args
        expected = verify.PKG + '/' + verify.DESIGN[1]
        self.assertEqual(command[-1], expected)
        line = 'axiom audit ok: ' + expected + ' (21 declarations, 4 theorems, only standard axioms)'
        self.assertRegex(line, pattern)
        self.assertNotRegex(line.replace(expected, 'odin/space/proofs/Space.lean'), pattern)
        self.assertNotRegex(line.replace('4 theorems', '0 theorems'), pattern)

    def test_modes_follow_the_setting(self):
        for value, expected in (('', {'unit-none'}), ('1', {'unit-none', 'unit-speed'})):
            with patch.dict(os.environ, {check_modes.VARIABLE: value}), patch.object(verify, 'run') as run:
                verify.verify(self.root, self.log, True)
                run.reset_mock()
                verify.verify(self.root, self.log, False)
                built = {Path(arg[len('-out:'):]).name for call in run.call_args_list for arg in call.args[1]
                         if str(arg).startswith('-out:') and Path(str(arg)).name.startswith('unit-')}
                self.assertEqual(built, expected, value)

    def test_mid_run_change(self):
        with patch.object(verify, 'run', side_effect=lambda *_args, **_kwargs: (self.pkg / 'file').touch()):
            with self.assertRaisesRegex(ValueError, 'inputs changed'):
                verify.verify(self.root, self.log, True)

    def test_marker_and_status(self):
        for code, text in ((1, 'ok'), (0, ''), (0, 'not ok'), (0, 'ok\nok')):
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], code, text)):
                with self.assertRaises(ValueError):
                    verify.run(self.log, ['test'], '^ok$')


if __name__ == '__main__':
    unittest.main()
