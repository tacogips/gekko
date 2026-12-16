"""Negative unit tests for Quint output auditing, strict ITF validation, and replay verdict parsing."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

from check_traces import (
    REQUIRED_EDGES,
    audit_falsified_state_mismatch,
    audit_quint_output,
    inspect_itf_trace,
    parse_replay_output,
)


class QuintOutputAuditTest(unittest.TestCase):
    def test_directed_and_random_output_audits(self):
        audit_quint_output("  ok steadyReuseTest passed 1 test(s)\n  1 passing (42ms)\n", directed="steadyReuseTest")
        audit_quint_output("Checked invariants: safe\n[ok] No violation found (120ms at 800 traces/second).\n")

        for bad in (
            "",
            "ok otherTest passed 1 test(s)\n1 passing (10ms)\n",
            "ok steadyReuseTest passed 1 test(s)\nfail extra\n1 passing (10ms)\n",
            "ok steadyReuseTest passed 1 test(s)\n0 passing (10ms)\n",
        ):
            with self.assertRaises(ValueError):
                audit_quint_output(bad, directed="steadyReuseTest")

        for bad in (
            "",
            "Checked invariants: safe\n[violation] Found an issue.\n",
            "[ok] No violation found (10ms at 100 traces/second).\n",
        ):
            with self.assertRaises(ValueError):
                audit_quint_output(bad, directed=None)


class StrictItfInspectTest(unittest.TestCase):
    def _write_and_check(self, raw_text, steps=1):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "t.itf.json"
            p.write_text(raw_text)
            return inspect_itf_trace(p, steps)

    def test_valid_itf_passes_and_corrupt_itf_fails(self):
        valid = {
            "#meta": {"status": "ok"},
            "states": [
                {"act": {"op": "init"}, "x": {"#bigint": "0"}},
                {"act": {"op": "open"}, "x": {"#bigint": "42"}},
            ],
        }
        digest = self._write_and_check(json.dumps(valid), steps=1)
        self.assertEqual(len(digest), 64)

        # Duplicate JSON key
        with self.assertRaises(ValueError):
            self._write_and_check('{"#meta":{"status":"ok"},"states":[{"act":{"op":"init"}},{"act":{"op":"open"},"a":1,"a":2}]}')

        # Non-finite JSON constant
        with self.assertRaises(ValueError):
            self._write_and_check('{"#meta":{"status":"ok"},"states":[{"act":{"op":"init"}},{"act":{"op":"open"},"a":NaN}]}')

        # Noncanonical #bigint leading zero
        bad_bi = json.loads(json.dumps(valid))
        bad_bi["states"][1]["x"]["#bigint"] = "01"
        with self.assertRaises(ValueError):
            self._write_and_check(json.dumps(bad_bi), steps=1)

        # Bad status
        bad_st = json.loads(json.dumps(valid))
        bad_st["#meta"]["status"] = "violation"
        with self.assertRaises(ValueError):
            self._write_and_check(json.dumps(bad_st), steps=1)

        # Wrong step count
        with self.assertRaises(ValueError):
            self._write_and_check(json.dumps(valid), steps=2)


class ReplayVerdictTest(unittest.TestCase):
    def test_parse_replay_and_falsified_mismatch(self):
        edges = " ".join(f"{e}=1" for e in REQUIRED_EDGES)
        good = f"Replayed 8 traces (pixel-buffer-staging) leaks=0 bad_frees=0\nCOVERAGE traces=8 steps=90 {edges}\n"
        cov = parse_replay_output(good, 8, 90, REQUIRED_EDGES)
        self.assertEqual(cov["steps"], 90)

        for bad in (
            good.replace("leaks=0", "leaks=1"),
            good.replace("bad_frees=0", "bad_frees=1"),
            good.replace("steps=90", "steps=89"),
            good.replace("reinit=1", "reinit=0"),
            good + "EXTRA\n",
        ):
            with self.assertRaises(ValueError):
                parse_replay_output(bad, 8, 90, REQUIRED_EDGES)

        mismatch = (
            "steady.itf.json step 5 action poll kind STATE_MISMATCH\n"
            "  trace: source=steady.itf.json state_index=5\n"
            '  action: Action{op = "poll"}\n'
            "  detail: implementation state differs from the model\n"
            "  field st.idle_bytes: expected 12345 actual 8294400\n"
            "  replay: failed\n"
        )
        audit_falsified_state_mismatch(mismatch)

        for bad_m in (
            mismatch.replace("step 5", "step 4"),
            mismatch.replace("action poll", "action draw"),
            mismatch.replace("st.idle_bytes", "st.live_bytes"),
            mismatch + "  field extra: expected 1 actual 0\n",
        ):
            with self.assertRaises(ValueError):
                audit_falsified_state_mismatch(bad_m)


if __name__ == "__main__":
    unittest.main()
