"""The time budget: recorded waits, their union, damaged records and the idle rule."""
import itertools
import json
import os
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from support import PYTHON, RUNNER, Case, wait_for

sys.path.insert(0, str(RUNNER.parent))

# Runs the fixture's runner with 10 cores and chosen loads: the first reading, then all later ones.
LOADED = """
import os, sys
loads = iter([{before!r}])
os.getloadavg = lambda: (next(loads, {after!r}), 0.0, 0.0)
os.cpu_count = lambda: 10
sys.path.insert(0, "scripts")
import check_runner
sys.exit(check_runner.main(sys.argv[1:]))
"""


def config(*tasks, limit=1):
    return f"task_limit_seconds = {limit}\n" + "".join(
        f'[tasks.{task}]\nalways = "fixture"\n' for task in tasks)


def script(code, *args):
    """A shell entry for Python code, which must contain no single quote."""
    return " ".join([f"exec {PYTHON} -B -c '{code}'", *(f"'{arg}'" for arg in args)])


HELPER = 'import sys, time; sys.path.insert(0, "scripts"); import check_runner as c\n'


def recording(seconds, statement):
    """Sleep, then write wait records relative to the start t."""
    return script("import json, os, time\nt = time.time()\n"
                  f"time.sleep({seconds})\n"
                  'with open(os.environ["CHECK_WAIT_LOG"], "a") as f:\n'
                  f"    {statement}")


class Budget(Case):
    def budget(self, repo, before=0.0, after=0.0, code=0):
        done = subprocess.run(
            [PYTHON, "-B", "-c", LOADED.format(before=before, after=after), "run"], cwd=repo,
            env=self.env(), capture_output=True, text=True, timeout=1800)
        output = done.stdout + done.stderr
        self.assertEqual(done.returncode, code, output)
        log = Path(output.split("log directory: ")[1].splitlines()[0])
        return output, json.loads((log / "summary.json").read_text())

    def test_waiting_task_is_not_charged_and_working_task_is(self):
        import check_runner

        with patch.dict(os.environ, self.env(), clear=True):
            screen = check_runner.Lock("res.screen")
        self.assertTrue(screen.try_lock())

        def release():
            try:
                wait_for((self.out / "asked").exists, what="the task to ask for the screen")
                time.sleep(6)
            finally:
                screen.close()

        holder = threading.Thread(target=release)
        holder.start()
        self.addCleanup(holder.join)
        waits = script(HELPER + 'open(sys.argv[1], "w").close()\nwith c.exclusive("screen"): pass',
                       self.out / "asked")
        repo = self.repo({"waits": ([waits], []), "works": (["sleep 6"], [])},
                         config=config("waits", "works", limit=5))
        output, data = self.budget(repo, code=1)
        self.assertEqual([slow["task"] for slow in data["slow_tasks"]], ["works"])
        slow = data["slow_tasks"][0]
        self.assertTrue(slow["judged"])
        self.assertEqual(slow["charged_seconds"], slow["seconds"] - slow["waited_seconds"])
        waited = data["tasks"]["waits"]
        self.assertGreater(waited["seconds"], 5)
        self.assertGreater(waited["waited_seconds"], 5)
        self.assertRegex(output, r"(?m)^pass    waits +\d+ s, waited \d+ s$")
        self.assertRegex(output, r"(?m)^above 5 s: works [\d.]+ s: no written reason$")

    def test_overlapping_waits_count_once(self):
        # [0, 1], [0, 1] and [0.5, 1.5] cover 1.5 s of 3 s: 1.5 s remain, above 1 s. Their sum is 3 s.
        entry = recording(3, '[f.write(json.dumps([t + i, t + i + 1, "x"]) + "\\n") for i in (0.0, 0.0, 0.5)]')
        repo = self.repo({"a": ([entry], [])}, config=config("a"))
        _, data = self.budget(repo, code=1)
        self.assertEqual(data["tasks"]["a"]["waited_seconds"], 1.5)

    def test_damaged_record_subtracts_nothing(self):
        entry = recording(2, 'f.write(json.dumps([t, t + 2, "x"]) + "\\n[1.0,\\n")')
        repo = self.repo({"a": ([entry], [])}, config=config("a"))
        output, data = self.budget(repo, code=1)
        self.assertEqual(data["tasks"]["a"]["waited_seconds"], 0)
        self.assertIn("wait record damaged and not used", output)

    def test_only_an_idle_start_is_judged(self):
        repo = self.repo({"a": (["sleep 2"], [])}, config=config("a"))
        # Half of 10 cores is 5. What the run itself does to the load decides nothing.
        _, data = self.budget(repo, before=5.0, after=40.0, code=1)
        self.assertTrue(data["idle_at_start"] and data["slow_tasks"][0]["judged"])
        output, data = self.budget(repo, before=5.1, after=0.0, code=0)
        self.assertFalse(data["idle_at_start"] or data["slow_tasks"][0]["judged"])
        self.assertEqual((data["load_before"][0], data["idle_load_limit"]), (5.1, 5))
        self.assertEqual(data["load_after"][0], 0.0)
        self.assertRegex(output, r"(?m)^above 1 s: a [\d.]+ s: no written reason; "
                                 r"not judged: load 5\.1 before the run, idle is at most 5$")

    def test_busy_start_does_not_hide_a_failed_check(self):
        repo = self.repo({"a": (["exit 3"], [])}, config=config("a"))
        self.budget(repo, before=99.0, code=1)

    def test_lane_records_its_wait(self):
        self.slots(1)
        entry = script(HELPER + "c.parallel([(str(i), lambda: time.sleep(2)) for i in range(2)], width=2)")
        repo = self.repo({"a": ([entry], [])}, config=config("a", limit=60))
        _, data = self.budget(repo)
        self.assertGreater(data["tasks"]["a"]["waits"].get("lane slot", 0), 1.5)

    def test_record_is_no_input_and_no_product(self):
        entry = script(HELPER + 'with c.exclusive("screen"): pass')
        repo = self.repo({"a": ([entry], [])}, config='[outside.stores]\n"$checks" = "fixture locks"\n'
                         '[tasks.a]\npass_env = ["CHECK_WAIT_LOG"]\n')
        decoy = self.out / "caller.waits"
        with patch.object(self, "env", return_value=self.env() | {"CHECK_WAIT_LOG": str(decoy)}):
            self.run_check(repo)
        logs = list(self.build.glob("*/check-runner/*/a.waits"))
        self.assertEqual(len(logs), 1)
        self.assertEqual(json.loads(logs[0].read_text())[2], "screen")
        record = self.records()[0].read_text()
        self.assertNotIn(".waits", record)
        self.assertNotIn("CHECK_WAIT_LOG", record)
        self.assertFalse(decoy.exists())
        logs[0].unlink()
        self.assertIn("ran 0, reused 1", self.run_check(repo))

    def test_own_slot_is_recorded_once(self):
        import check_runner

        path = self.out / "waits"
        with patch.dict(os.environ, self.env() | {"CHECK_WAIT_LOG": str(path)}, clear=True), \
             patch.object(check_runner, "_own_slot", []) as own:
            try:
                check_runner.ensure_slot()
                check_runner.ensure_slot()
            finally:
                check_runner.close_all(own)
        self.assertEqual([name for _, _, name in check_runner.read_waits(path)], ["machine slot"])

    def test_record_forms(self):
        import check_runner

        path, good = self.out / "waits", b'[1.0, 2.0, "x"]\n'
        self.assertEqual(check_runner.read_waits(path), [])
        path.write_bytes(good)
        self.assertEqual(check_runner.read_waits(path), [[1.0, 2.0, "x"]])
        for bad in (b"[1.0, 2.0", b'[1.0, 2.0, "x"]', b"\n", b'[2.0, 1.0, "x"]\n', b'[1.0, Infinity, "x"]\n',
                    b'[NaN, 2.0, "x"]\n', b'[true, 2.0, "x"]\n', b"[1.0, 2.0]\n", b"[1.0, 2.0, 3]\n",
                    b"7\n", b"{}\n", b"\xff\n", b'[1.0, 2.0, "x"]\r', b'[1, 2.0, "x"]\n'):
            with self.subTest(bad=bad):
                path.write_bytes(good + bad)
                self.assertIsNone(check_runner.read_waits(path))
        path.unlink()
        path.mkdir()
        self.assertIsNone(check_runner.read_waits(path))

    def test_union(self):
        from check_runner import covered

        self.assertEqual(covered([(105.0, 115.0), (100.0, 110.0), (120.0, 130.0)], 100.0, 140.0), 25)
        self.assertEqual(covered([(0.0, 500.0)], 100.0, 140.0), 40)
        # Independent count: unit ticks of [1, 5] that lie inside any wait.
        spans = [(float(a), float(b)) for a in range(6) for b in range(a, 6)]
        for size in range(4):
            for waits in itertools.combinations_with_replacement(spans, size):
                ticks = sum(any(a <= tick < b for a, b in waits) for tick in range(1, 5))
                self.assertEqual(covered(list(reversed(waits)), 1.0, 5.0), ticks, waits)


if __name__ == "__main__":
    unittest.main()
