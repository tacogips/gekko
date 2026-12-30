"""Independent negative controls for the scope replay summary gate."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

spec = importlib.util.spec_from_file_location(
    'scope_verify_traces', Path(__file__).with_name('verify_traces.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ReplaySummaryAuditTest(unittest.TestCase):
    def test_stale_admission_must_fail_at_the_reused_serial(self):
        trace = Path("borrowTest.{}.itf.json")
        exe = Path("mutant")
        lines = [
            f"{trace} step 12 action draw kind STATE_MISMATCH",
            f"  trace: source={module.SPEC} state_index=12",
            '  action: Action{op = "draw", who = 3, raw = 0}',
            "  detail: implementation state differs from the model",
            "  field status: expected 16 actual 0",
            "  field cur.ph: expected 2 actual 4",
            f"  replay: {exe} {trace}",
        ]
        good = "\n".join(lines)
        module.audit_stale_failure(good, exe, trace)
        for bad in (good.replace("step 12", "step 11"), good.replace("draw", "paint"),
                    good.replace("expected 16", "expected 1"), good.replace("actual 4", "actual 3"),
                    good.replace("state_index=12", "state_index=11"), good + "\nwarning",
                    good.replace("who = 3", "who = 4"), "\n".join(lines[:-1])):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                module.audit_stale_failure(bad, exe, trace)

    def test_random_trace_sequences_must_be_distinct(self):
        seen = set()
        module.require_distinct([{'a': 1, 'b': 2}], seen, 'first')
        with self.assertRaisesRegex(ValueError, 'duplicate random trace'):
            module.require_distinct([{'b': 2, 'a': 1}], seen, 'duplicate')
        module.require_distinct([{'a': 1, 'b': 3}], seen, 'different')

    def test_distinct_trace_audit_preserves_sequence_order_and_set_on_failure(self):
        first = [{'action': 'open'}, {'action': 'close'}]
        reverse = list(reversed(first))
        seen = set()
        module.require_distinct(first, seen, 'first')
        module.require_distinct(reverse, seen, 'reverse')
        before = seen.copy()
        with self.assertRaisesRegex(ValueError, 'duplicate random trace'):
            module.require_distinct(first, seen, 'repeated')
        self.assertEqual(seen, before)
        module.require_distinct(first + [{'action': 'open'}], seen, 'longer')

    def test_exact_scope_summary(self):
        module.audit_replay_output(
            'Replayed 202 traces (pass-lifetime) leaks=0 bad_frees=0\n'
            'COVERAGE traces=202 steps=10032\n', 202, 10032, 'debug')

    def test_incomplete_or_foreign_summaries_are_rejected(self):
        good = ('Replayed 202 traces (pass-lifetime) leaks=0 bad_frees=0\n'
                'COVERAGE traces=202 steps=10032\n')
        cases = [good.replace('pass-lifetime', 'region'),
                 good.replace('traces=202', 'traces=201'),
                 good.replace('steps=10032', 'steps=10031'),
                 good.replace('leaks=0', 'leaks=1'),
                 good.replace('bad_frees=0', 'bad_frees=1'),
                 good.splitlines()[0], good + 'unexpected output\n']
        for summary in cases:
            with self.subTest(summary=summary), self.assertRaises(ValueError):
                module.audit_replay_output(summary, 202, 10032, 'debug')

    def test_trace_rejects_duplicate_keys_at_any_depth(self):
        samples = (
            '{"#meta":{"status":"ok"},"states":[],"states":[1]}',
            '{"#meta":{"status":"ok","status":"bad"},"states":[]}',
            '{"#meta":{"status":"ok"},"states":[{"act":{"op":"end","op":"draw"}}]}',
            '{"#meta":{"status":"ok"},"states":[{"act":{"op":"end","\\u006fp":"draw"}}]}',
        )
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            path = Path(tmp) / 'trace.json'
            for sample in samples:
                with self.subTest(sample=sample):
                    path.write_text(sample, encoding='utf-8')
                    with self.assertRaisesRegex(ValueError, 'duplicate JSON key'):
                        module.load(path)

    def test_trace_accepts_unique_keys(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            path = Path(tmp) / 'trace.json'
            path.write_text('{"#meta":{"status":"ok"},"states":[{"act":{"op":"end"}}]}',
                            encoding='utf-8')
            self.assertEqual(module.load(path), [{'act': {'op': 'end'}}])

    def test_trace_rejects_nonstandard_numeric_constants(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            path = Path(tmp) / 'trace.json'
            for value in ('NaN', 'Infinity', '-Infinity'):
                with self.subTest(value=value):
                    path.write_text('{"#meta":{"status":"ok"},"states":[' + value + ']}',
                                    encoding='utf-8')
                    with self.assertRaisesRegex(ValueError, 'invalid JSON constant'):
                        module.load(path)

    def test_numeric_constant_rejection_is_structural_not_textual(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            path = Path(tmp) / 'trace.json'
            path.write_text('{"#meta":{"status":"ok"},"states":[{"value":"NaN"}]}',
                            encoding='utf-8')
            self.assertEqual(module.load(path), [{'value': 'NaN'}])
            for value in ('NaN', 'Infinity', '-Infinity'):
                with self.subTest(value=value):
                    path.write_text('{"#meta":{"status":"ok","value":' + value +
                                    '},"states":[]}', encoding='utf-8')
                    with self.assertRaisesRegex(ValueError, 'invalid JSON constant'):
                        module.load(path)

    def test_trace_rejects_unsuccessful_generation(self):
        with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
            path = Path(tmp) / 'trace.json'
            path.write_text('{"#meta":{"status":"error"},"states":[{"act":{}}]}',
                            encoding='utf-8')
            with self.assertRaises(ValueError):
                module.load(path)


if __name__ == '__main__':
    unittest.main()
