"""Exercise the plan contract without running Raven or compiling a package."""

from pathlib import Path
import json
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls
import formal_part

MODEL = "popup/owner.qnt"
REPLAY = "popup/replay"
FLAG = "-define:POPUP_TEST_HOOKS=true"
PLAN = f"""build        {REPLAY}
model        {MODEL} (simulate 1000x60, 1 run)
replay       {REPLAY} ({MODEL})
would run model {MODEL}
"""


class FormalPart(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / REPLAY).mkdir(parents=True)
        (self.root / MODEL).touch()
        self.plan = PLAN
        self.config = {"models": {MODEL: {"traces": 101}}, "replays": {REPLAY: {"flags": [FLAG]}}}
        self.mise = {"tasks": {"test": {"depends": ["verify:formal"]},
                               "verify:formal": {"run": "bin/raven verify"}}}
        tracking = patch.object(formal_part.subprocess, "run",
                                return_value=subprocess.CompletedProcess([], 0, b"tracked\0"))
        self.track = tracking.start()
        self.addCleanup(tracking.stop)

    def replay(self, traces=100):
        formal_part._check(self.plan, self.config, self.mise, self.root, "model", MODEL,
                           replay=REPLAY, profile=(100, 60, traces, 12345), flags=(FLAG,))

    def rejects(self):
        with self.assertRaisesRegex(formal_part.Missing, f"^{MODEL}: [^\n]+$"):
            self.replay()

    def test_admits_profile(self):
        self.replay()

    def test_indented_advice(self):
        self.plan += '  if it reads only its traces, add:\n  {"version":1}\n'
        self.replay()
        self.plan = PLAN.replace("model  ", "  model  ")
        self.rejects()
        self.plan = PLAN.replace(", 1 run", "")
        self.replay()

    def test_directed_run_count(self):
        plan = PLAN.replace("1 run", "8 runs")
        with patch.object(formal_part, "_read") as read:
            read.return_value = (plan, self.config, self.mise, self.root)
            formal_part.modelled(MODEL, runs=8)
            for weaker, count in ((plan.replace("8 runs", "7 runs"), 7),
                                  (plan.replace(", 8 runs", ""), 0)):
                with self.subTest(count=count):
                    read.return_value = (weaker, self.config, self.mise, self.root)
                    with self.assertRaisesRegex(formal_part.Missing, f"requires at least 8 directed runs; found {count}"):
                        formal_part.modelled(MODEL, runs=8)
            read.return_value = (plan, self.config, self.mise, self.root)
            self.config["models"][MODEL]["runs"] = "^oneWitness$"
            with self.assertRaisesRegex(formal_part.Missing, "sets a runs pattern"):
                formal_part.modelled(MODEL, runs=8)

    def test_other_replays_of_the_same_package(self):
        self.plan += f"replay       {REPLAY} (second.qnt)\nreplay       {REPLAY} (1 checked-in trace)\n"
        self.replay()
        self.plan = self.plan.replace(f"replay       {REPLAY} ({MODEL})\n", "")
        self.rejects()

    def test_missing_file(self):
        (self.root / MODEL).unlink()
        self.rejects()

    def test_untracked_file(self):
        self.track.return_value.stdout = b""
        self.rejects()

    def test_skipped_replay(self):
        self.config["skip"] = {REPLAY: "excluded"}
        self.rejects()

    def test_missing_model(self):
        self.plan = "\n".join(line for line in PLAN.splitlines() if not line.startswith("model"))
        self.rejects()

    def test_weaker_profile(self):
        for key, value, original in (("samples", 99, "1000x"), ("steps", 59, "x60"),
                                     ("traces", 99, None), ("seed", 12346, None)):
            with self.subTest(key=key):
                self.plan = PLAN
                options = {"traces": 101, key: value}
                if original == "1000x":
                    self.plan = PLAN.replace(original, "99x")
                elif original == "x60":
                    self.plan = PLAN.replace(original, "x59")
                self.config["models"][MODEL] = options
                self.rejects()

    def test_wrong_model(self):
        self.plan = PLAN.replace(f"({MODEL})", "(elsewhere.qnt)")
        self.rejects()

    def test_missing_flag(self):
        self.config["replays"] = {}
        self.rejects()

    def test_no_dependency(self):
        for dependencies in ([], "verify:formal-other"):
            self.mise["tasks"]["test"]["depends"] = dependencies
            self.rejects()

    def test_narrow_formal_task(self):
        self.mise["tasks"]["verify:formal"]["run"] += " popup"
        self.rejects()

    def test_garbled_plan(self):
        self.plan += "model      stray.qnt simulated"
        self.rejects()

    def test_plan_disagrees_with_config(self):
        self.plan = PLAN.replace("1000x60", "1200x60")
        self.rejects()

    def test_raven_configuration_controls(self):
        config_path = formal_part.ROOT / "raven.json"

        def rejects_mutants():
            path = self.root / "raven.json"
            original = json.loads(config_path.read_text())
            self.config = original
            self.assertIsNone(formal_part._check(self.plan, self.config, self.mise, self.root, "model", MODEL,
                                                replay=REPLAY, profile=(1000, 60, 1000, 12345)))
            for field, replacement in (("skip", {**original["skip"], REPLAY: "control"}),
                                       ("models", {**original["models"], MODEL: {"samples": 99, "traces": 1000}})):
                with self.subTest(field=field):
                    path.write_text(json.dumps({**original, field: replacement}))
                    self.config = json.loads(path.read_text())
                    if field == "models":
                        self.plan = PLAN.replace("1000x60", "99x60")
                    reason = "skipped" if field == "skip" else "requires samples"
                    with self.assertRaisesRegex(formal_part.Missing, reason):
                        formal_part._check(self.plan, self.config, self.mise, self.root, "model", MODEL,
                                           replay=REPLAY, profile=(1000, 60, 1000, 12345))

        fault_controls.gate("verify:check-modes", 1,
                            [fault_controls.Anchor("popup-profile", "raven.json", '"popup/owner.qnt":')],
                            rejects_mutants)

    def test_full_trace_profile_tracks_sample_count(self):
        config = self.config["models"][MODEL]
        config["traces"] = 1000
        kwargs = dict(replay=REPLAY, profile=(1000, 60, 1000, 12345), flags=(FLAG,))
        formal_part._check(self.plan, self.config, self.mise, self.root, "model", MODEL, **kwargs)
        config["samples"] = 1001
        with self.assertRaisesRegex(formal_part.Missing, "one replay trace per sample"):
            formal_part._check(self.plan.replace("1000x", "1001x"), self.config, self.mise,
                               self.root, "model", MODEL, **kwargs)


if __name__ == "__main__":
    unittest.main()
