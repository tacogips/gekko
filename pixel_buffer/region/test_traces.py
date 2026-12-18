"""Negative controls for the trace audit, independent of Quint execution."""
import importlib.util
import json
import io
import sys
from collections import Counter
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("region_traces", Path(__file__).with_name("check_traces.py"))
traces = importlib.util.module_from_spec(spec)
spec.loader.exec_module(traces)


def state(op, status=0, binding=None, legal=True, code=0, disposition=0):
    return {"act": {"op": op, "code": {"#bigint": str(code)}},
            "result": {"st": {"#bigint": str(status)}},
            "binding": binding or [0, 0], "legal": legal,
            "disposition": {"#bigint": str(disposition)}}


class TraceAuditTest(unittest.TestCase):
    def test_quint_uses_checkout_selection_in_external_trace_directory(self):
        # Stop at the first directed command. The external directory has no
        # mise.toml and the ITF filename must stay relative even in dotted paths.
        with tempfile.TemporaryDirectory(prefix="trace set.") as tmp:
            work = Path(tmp)
            selected = Path(sys.executable)
            with patch.object(traces.subprocess, "check_output", return_value=str(selected) + "\n") as lookup, \
                    patch.object(traces, "run", side_effect=["", RuntimeError("directed")]) as run, \
                    self.assertRaisesRegex(RuntimeError, "directed"):
                traces.generate(work, io.StringIO())
            lookup.assert_called_once_with(["mise", "which", "quint"], cwd=traces.ROOT, text=True, timeout=30)
            args, kwargs = run.call_args
            self.assertEqual(args[1][0], selected)
            self.assertEqual(kwargs["cwd"], work)
            self.assertFalse(Path(args[1][-1]).is_absolute())

    def test_tool_lookup_rejects_relative_shim(self):
        with patch.object(traces.subprocess, "check_output", return_value="quint\n"):
            with self.assertRaisesRegex(ValueError, "invalid mise executable"):
                traces.project_tool("quint")

    def inspect(self, doc, steps):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trace.json"
            path.write_text(json.dumps(doc))
            counts = Counter()
            digest = traces.inspect_trace(path, steps, counts)
            return digest, counts

    def test_counts_distinguish_skip_orientation_and_pending(self):
        rows = [state("init"), state("draw"), state("draw", binding=[1, 0], code=7),
                state("poll", 21, binding=[1, 0], disposition=1),
                state("poll", 21, binding=[1, 0], disposition=1)]
        digest, counts = self.inspect({"#meta": {"status": "ok"}, "states": rows}, 4)
        self.assertEqual(len(digest), 64)
        self.assertEqual(counts["skip"], 1)
        self.assertEqual(counts["orientation/7"], 1)
        self.assertEqual(counts["pending-repeat"], 1)

    def test_rejects_failed_truncated_uninitialized_and_illegal_traces(self):
        valid = [state("init"), state("draw")]
        cases = [({"#meta": {"status": "failed"}, "states": valid}, 1),
                 ({"#meta": {"status": "ok"}, "states": valid[:1]}, 1),
                 ({"#meta": {"status": "ok"}, "states": [state("draw"), valid[1]]}, 1),
                 ({"#meta": {"status": "ok"}, "states": [state("init", legal=False), valid[1]]}, 1),
                 ({"#meta": {"status": "ok"}, "states": [valid[0], state("init")]}, 1),
                 ({"#meta": {"status": "ok"}, "states": [valid[0], state("draw", legal=False)]}, 1)]
        for doc, steps in cases:
            with self.subTest(doc=doc), self.assertRaises(ValueError):
                self.inspect(doc, steps)

    def test_rejects_ambiguous_and_nonstandard_json(self):
        valid = json.dumps({"#meta": {"status": "ok"},
                            "states": [state("init"), state("draw")]})
        malformed = (valid.replace('"status": "ok"', '"status": "failed", "status": "ok"'),
                     valid.replace('"op": "draw"', '"op": "cancel", "op": "draw"'),
                     valid.replace('"legal": true', '"legal": true, "extra": NaN', 1),
                     valid.replace('"legal": true', '"legal": true, "extra": Infinity', 1))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trace.json"
            for raw in malformed:
                with self.subTest(raw=raw), self.assertRaises(ValueError):
                    path.write_text(raw)
                    traces.inspect_trace(path, 1, Counter())


class TraceRunnerTest(unittest.TestCase):
    inspect = TraceAuditTest.inspect

    def test_quint_output_requires_exact_unambiguous_results(self):
        good = "  ok retryTest passed 1 test(s)\n\n  1 passing (1514ms)\n"
        traces.audit_quint_output(good, "retryTest")
        for bad in (good.replace("1 passing", "11 passing"),
                    good.replace("retryTest", "otherTest"),
                    good + "  1 failing (1ms)\n", good + good,
                    good + "  fail retryTest failed\n", good + "  ok\n",
                    good + "  fail\n"):
            with self.subTest(output=bad), self.assertRaises(ValueError):
                traces.audit_quint_output(bad, "retryTest")
        good = "[ok] No violation found (10266ms at 10 traces/second).\nChecked invariants: safe\n"
        traces.audit_quint_output(good)
        for bad in (good.replace("safe", "safeExtra"), good + good,
                    good + "[error] violation found\n", good + "[error truncated\n",
                    good + "Checked invariants\n",
                    good.replace("10266ms at 10 traces/second", "failure concealed"),
                    good.replace("10266ms at 10 traces/second", "10266ms at -1 traces/second"),
                    good.replace("10266ms at 10 traces/second", "10266ms at 10 traces/second; error")):
            with self.subTest(output=bad), self.assertRaises(ValueError):
                traces.audit_quint_output(bad)

    def test_control_fields_reject_extra_missing_and_extended_discrepancies(self):
        for name, fields in traces.CONTROL_FIELDS.items():
            header = "/trace step 4 action draw kind STATE_MISMATCH\n"
            good = (header + '  trace: source=/spec state_index=4\n'
                    + '  action: Action{op = "draw", reg = 0}\n'
                    + '  detail: implementation state differs from the model\n'
                    + "".join("  " + field + "\n" for field in fields)
                    + '  replay: /exe /trace\n')
            traces.audit_control_fields(good, name)
            for bad in (good + "  field unexpected: expected 0 actual 1\n",
                        good.replace(fields[0], fields[0] + "0"),
                        good.replace("  " + fields[0] + "\n", ""),
                        good + header, good + "unrelated failure\n",
                        "unexpected warning\n" + good,
                        good.replace("state_index=4", "state_index=5"),
                        good.replace("  replay: /exe /trace\n", "")):
                with self.subTest(name=name, output=bad), self.assertRaises(ValueError):
                    traces.audit_control_fields(bad, name)

    def test_replay_summary_requires_unique_exact_records(self):
        good = "Replayed 204 traces (pixel-buffer-region) leaks=0 bad_frees=0\nCOVERAGE traces=204 steps=10055\n"
        traces.audit_replay_output(good, 204, 10055, "debug")
        for output in (good + "Replayed 1 traces leaks=1\n",
                       good + "Replayed\n",
                       good + "COVERAGE\n",
                       good + "COVERAGEcorrupt\n",
                       good + "COVERAGE malformed\n",
                       good.replace("bad_frees=0", "bad_frees=0 extra"),
                       good.replace("steps=10055", "steps=10054"),
                       good + "/trace step 4 action draw kind STATE_MISMATCH\n",
                       "unexpected replay diagnostic\n" + good,
                       "\n".join(reversed(good.splitlines())) + "\n",
                       good + good):
            with self.subTest(output=output), self.assertRaisesRegex(ValueError, "incomplete debug replay"):
                traces.audit_replay_output(output, 204, 10055, "debug")

    def test_run_records_output_and_exit_and_rejects_wrong_status(self):
        log = io.StringIO()
        log.name = "runner.log"
        result = traces.run(log, [sys.executable, "-c", "print('observed')"])
        self.assertIn("observed", result)
        self.assertIn("exit 0", log.getvalue())
        log = io.StringIO()
        log.name = "runner.log"
        with self.assertRaisesRegex(RuntimeError, "exit 3, expected 0"):
            traces.run(log, [sys.executable, "-c", "import sys; print('failure'); sys.exit(3)"])
        self.assertIn("failure", log.getvalue())
        self.assertIn("exit 3", log.getvalue())

    def test_audit_rejects_incomplete_coverage(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trace.json"
            path.write_text(json.dumps({"#meta": {"status": "ok"},
                                        "states": [state("init"), state("draw")]}))
            log = io.StringIO()
            with self.assertRaisesRegex(ValueError, "missing transition coverage"):
                traces.audit({path: 1}, log)
            self.assertIn('"skip": 1', log.getvalue())

    def test_inspection_rejects_malformed_payloads(self):
        cases = [
            {"#meta": {"status": "ok"}, "states": [state("init"), state("draw", legal=1)]},
            {"#meta": {"status": "ok"}, "states": [state("init"), {"act": {"op": "draw"}}]},
        ]
        for doc in cases:
            with self.subTest(doc=doc), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "trace.json"
                path.write_text(json.dumps(doc))
                with self.assertRaises((ValueError, KeyError, TypeError)):
                    traces.inspect_trace(path, 1, Counter())

    def test_coverage_rejects_noncanonical_bigints(self):
        for value in (True, 0, "00", "+0", "-0", " 0", "0\n", "٠"):
            row = state("draw")
            row["result"]["st"]["#bigint"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.inspect({"#meta": {"status": "ok"}, "states": [state("init"), row]}, 1)
        row = state("draw", binding=[1, 0])
        row["act"]["code"]["#bigint"] = "07"
        with self.assertRaises(ValueError):
            self.inspect({"#meta": {"status": "ok"}, "states": [state("init"), row]}, 1)
        row = state("cancel")
        row["disposition"]["#bigint"] = "04"
        with self.assertRaises(ValueError):
            self.inspect({"#meta": {"status": "ok"}, "states": [state("init"), row]}, 1)


if __name__ == "__main__":
    unittest.main()
