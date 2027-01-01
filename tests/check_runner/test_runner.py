"""Scheduler, locks and supervisor, on small repositories."""
from contextlib import redirect_stdout
import io
import os
import signal
import subprocess
import sys
import unittest
from unittest.mock import patch

from support import toml, PYTHON, RUNNER, Case, alive, kill, wait_for

sys.path.insert(0, str(RUNNER.parent))


class Budget(unittest.TestCase):
    def test_boundary_and_exceptions(self):
        from check_runner import budget_exit, over_limit

        config = {"task_limit_seconds": 300, "tasks": {"explained": {"slow_reason": "fixture"}}}
        times = {"below": 299.9, "equal": 300, "above": 300.1, "explained": 300.1}
        explained, unexplained = over_limit(times, config)
        self.assertEqual(explained, [("explained", 300.1, "fixture")])
        self.assertEqual(unexplained, [("above", 300.1, None)])
        self.assertEqual(budget_exit({}, unexplained), 1)
        self.assertEqual(budget_exit({"ODIN_CHECK_CONTROLS": "1"}, unexplained), 0)

    def test_mise_times(self):
        from check_runner import log_times

        self.assertEqual(log_times([
            "[a] Finished in 5m 1s", "[b] Finished in 1h 2m", "[c] Finished in 301.5s",
            "[d] Finished in 900ms", "Finished in 50h", "[e] Finished in invalid",
        ]), {"a": 301, "b": 3720, "c": 301.5, "d": 0.9})
        self.assertEqual(log_times(["Finished in 5s"]), {})


class Scheduler(Case):
    def test_diamond_runs_each_once_and_last_is_last(self):
        repo = self.repo({"a": ([self.mark("a")], []), "b": ([self.mark("b")], ["a"]),
                          "c": ([self.mark("c")], ["a"]), "d": ([self.mark("d")], ["b", "c"])}, suite=["d"])
        self.run_check(repo)
        self.assertEqual(sorted(self.runs()), ["a", "b", "c", "d"])
        self.assertEqual((self.runs()[0], self.runs()[-1]), ("a", "d"))

    def test_dependency_only_task_completes(self):
        repo = self.repo({"build": ([self.mark("build")], []), "prepare": ([], ["build"]),
                          "verify": ([self.mark("verify")], ["prepare"])}, suite=["verify"])
        self.run_check(repo)
        self.assertEqual(self.runs(), ["build", "verify"])

    def stamp(self, name, seconds=1.5):
        code = ("import time,sys;s=time.time();time.sleep(%s);"
                "open(sys.argv[1],'a').write('%%f %%f\\n'%%(s,time.time()))" % seconds)
        return f"{PYTHON} -c \"{code}\" '{self.out}/{name}'"

    def overlap(self, *names):
        events = []
        for name in names:
            for line in (self.out / name).read_text().splitlines():
                start, end = map(float, line.split())
                events += [(start, 1), (end, -1)]
        level = best = 0
        for _, step in sorted(events):
            level += step
            best = max(best, level)
        return best

    def test_jobs_bound_the_overlap(self):
        repo = self.repo({f"t{i}": ([self.stamp("times")], []) for i in range(5)})
        self.slots(8)
        self.run_check(repo, "--jobs", "2")
        self.assertEqual(self.overlap("times"), 2)

    def test_two_repositories_share_the_slots(self):
        tasks = {f"t{i}": ([self.stamp("times")], []) for i in range(3)}
        first = self.repo(tasks, name="first")
        second = self.repo(tasks, name="second")
        running = [self.start(r, "--jobs", "3") for r in (first, second)]
        self.assertEqual([p.wait(timeout=600) for p in running], [0, 0])
        self.assertEqual(self.overlap("times"), 2)

    def test_helper_reports_wait_after_slots_are_released(self):
        import check_runner

        for busy in (False, True):
            with self.subTest(busy=busy):
                output = io.StringIO()
                with patch.dict(os.environ, self.env(), clear=True), \
                     patch.object(check_runner, "_own_slot", []) as acquired, \
                     redirect_stdout(output):
                    holders = []
                    try:
                        if busy:
                            for _ in range(2):
                                locks = check_runner.try_slot()
                                self.assertIsNotNone(locks)
                                holders.extend(locks)
                        finished = 11.4 if busy else 10.0
                        with patch.object(check_runner.time, "monotonic", side_effect=[10.0, finished]), \
                             patch.object(check_runner.time, "sleep",
                                          side_effect=lambda _: check_runner.close_all(holders)) as sleep:
                            check_runner.ensure_slot()
                            self.assertTrue(acquired)
                            self.assertEqual(sleep.call_count, int(busy))
                    finally:
                        check_runner.close_all(holders)
                        check_runner.close_all(acquired)
                expected = [
                    "check helper: waiting for a machine slot",
                    "check helper: waited 1.4 s for a machine slot",
                ] if busy else []
                self.assertEqual(output.getvalue().splitlines(), expected)

    def long_task(self):
        """Records its own pid and a grandchild in another session, then sleeps."""
        code = ("import subprocess,sys,time,os;c=subprocess.Popen(['/bin/sleep','300'],start_new_session=True);"
                "open(sys.argv[1],'w').write('%d %d %d'%(os.getpid(),c.pid,os.getppid()));time.sleep(300)")
        return f"exec {PYTHON} -c \"{code}\" '{self.out}/pids'"

    def pids(self):
        wait_for(lambda: (self.out / "pids").exists() and len((self.out / "pids").read_text().split()) == 3,
                 what="the task to start")
        return [int(p) for p in (self.out / "pids").read_text().split()]

    def test_killed_runner_frees_its_slot_and_processes(self):
        self.slots(1)
        repo = self.repo({"long": ([self.long_task()], [])})
        other = self.repo({"quick": ([self.mark("quick")], [])}, name="other")
        runner = self.start(repo)
        task, grandchild, _ = self.pids()
        kill(runner.pid)
        runner.wait()
        self.run_check(other)
        self.assertEqual(self.runs(), ["quick"])
        wait_for(lambda: not alive(task) and not alive(grandchild), what="the task's processes to stop")
        self.assertEqual(self.records(), [])

    def test_interrupt_stops_everything_and_records_nothing(self):
        repo = self.repo({"long": ([self.long_task()], [])})
        runner = self.start(repo)
        task, grandchild, _ = self.pids()
        runner.send_signal(signal.SIGINT)
        output = runner.communicate(timeout=120)[0]
        self.assertEqual(runner.returncode, 130, output)
        self.assertIn("stopped long", " ".join(output.split()))
        self.assertFalse(alive(task) or alive(grandchild))
        self.assertEqual(self.records(), [])

    def test_failure_blocks_only_dependants(self):
        repo = self.repo({"bad": (["exit 3"], []), "after": ([self.mark("after")], ["bad"]),
                          "free": ([self.mark("free")], [])})
        output = self.run_check(repo, code=1)
        self.assertEqual(self.runs(), ["free"])
        self.assertIn("blocked after", " ".join(output.split()))
        self.assertIn("failed 1, blocked 1", output)

    def test_timeout_is_reported_and_not_recorded(self):
        repo = self.repo({"slow": (["sleep 120"], [])}, config='[tasks.slow]\ntimeout_minutes = 0.03\n')
        output = self.run_check(repo, code=1)
        self.assertIn("timed out 1", output)
        self.assertEqual(self.records(), [])

    def test_output_of_each_task_stays_whole(self):
        def noisy(name):
            return f"i=0; while [ $i -lt 2000 ]; do echo {name}-$i; i=$((i+1)); done; exit 1"
        repo = self.repo({"x": ([noisy("x")], []), "y": ([noisy("y")], [])})
        lines = self.run_check(repo, code=1).splitlines()
        for name in ("x", "y"):
            first = lines.index(f"{name}-0")
            self.assertEqual(lines[first:first + 2000], [f"{name}-{i}" for i in range(2000)])

    def test_long_tasks_start_first(self):
        repo = self.repo({n: ([self.mark(n)], []) for n in ("a", "b", "c")})
        times = self.build / "check-runner" / "times" / "repo"
        times.mkdir(parents=True)
        for name, seconds in (("a", 1), ("b", 5), ("c", 3)):
            (times / name).write_text(str(seconds))
        self.run_check(repo, "--jobs", "1")
        self.assertEqual(self.runs(), ["b", "c", "a"])

    def test_screen_and_machine_tasks_never_overlap(self):
        config = '[tasks.s]\nexclusive = ["screen"]\n'
        first = self.repo({"s": ([self.stamp("screen")], [])}, config=config, name="first")
        second = self.repo({"s": ([self.stamp("screen")], [])}, config=config, name="second")
        self.slots(4)
        running = [self.start(r) for r in (first, second)]
        self.assertEqual([p.wait(timeout=600) for p in running], [0, 0])
        self.assertEqual(self.overlap("screen"), 1)
        third = self.repo({"m": ([self.stamp("all")], []), "n": ([self.stamp("all")], []),
                           "o": ([self.stamp("all")], [])}, config='[tasks.m]\nexclusive = ["machine"]\n',
                          name="third")
        fourth = self.repo({"p": ([self.stamp("all")], [])}, name="fourth")
        running = [self.start(r) for r in (third, fourth)]
        self.assertEqual([p.wait(timeout=600) for p in running], [0, 0])
        spans = sorted(tuple(map(float, line.split())) for line in (self.out / "all").read_text().splitlines())
        self.assertEqual(len(spans), 4)
        # One of the four spans (the machine task) touches no other.
        alone = [a for a in spans if all(a is b or a[1] <= b[0] or b[1] <= a[0] for b in spans)]
        self.assertTrue(alone, spans)

    def test_bad_definitions_run_nothing(self):
        for index, (config, extra) in enumerate((("[tasks.a]\nwhat = 1\n", ""),
                                                 ("[tasks.nope]\nexclusive = []\n", ""),
                                                 ("", 'usage = "arg"\n'))):
            tasks = f'[tasks.a]\nrun = "{self.mark("a")}"\n{extra}'
            repo = self.repo(tasks, config=config, suite=["a"], name=f"r{index}")
            self.run_check(repo, code=2)
        repo = self.repo({"a": ([self.mark("a")], [])}, name="unknown")
        self.run_check(repo, "missing", code=2)
        self.assertEqual(self.runs(), [])


class Supervisor(Case):
    def test_killed_supervisor_is_stopped_never_passed(self):
        self.slots(1)
        code = ("import subprocess,sys,time,os;c=subprocess.Popen(['/bin/sleep','300'],start_new_session=True);"
                "open(sys.argv[1],'w').write('%d %d %d'%(os.getpid(),c.pid,os.getppid()));"
                "time.sleep(300 if not os.path.exists(sys.argv[2]) else 0);c.kill()")
        long = f"exec {PYTHON} -c \"{code}\" '{self.out}/pids' '{self.out}/again'"
        repo = self.repo({"long": ([long], []), "after": ([self.mark("after")], ["long"]),
                          "free": ([self.mark("free")], [])}, suite=["long", "after", "free"],
                         config=f'[outside]\nkeyed = [{toml(str(self.out / "again"))}]\n')
        runner = self.start(repo, "--jobs", "1")
        wait_for(lambda: (self.out / "pids").exists() and len((self.out / "pids").read_text().split()) == 3,
                 what="the task to start")
        task, grandchild, supervisor = [int(p) for p in (self.out / "pids").read_text().split()]
        command = subprocess.run(["ps", "-o", "command=", "-p", str(supervisor)], capture_output=True,
                                 text=True).stdout
        self.assertIn("check_runner.py _task", command)
        kill(supervisor)
        output = " ".join(runner.communicate(timeout=300)[0].split())
        self.assertEqual(runner.returncode, 1, output)
        self.assertIn("stopped long", output)
        self.assertNotIn("pass long", output)
        self.assertIn("blocked after", output)
        self.assertEqual(self.runs(), ["free"])
        self.assertFalse(alive(task) or alive(grandchild))
        self.assertEqual([p.parent.name for p in self.records()], ["free"])
        (self.out / "again").write_text("")
        self.run_check(repo, "long")

    def test_unreadable_result_means_stopped(self):
        import check_runner
        path = self.out / "result"
        self.assertEqual(check_runner.read_result(path)["status"], "stopped")
        for text in ("", '{"status": "pas', "passed", '{"status": "fine"}', "{}", "[]"):
            path.write_text(text)
            self.assertEqual(check_runner.read_result(path)["status"], "stopped", text)
        path.write_text('{"status": "passed", "seconds": 1}')
        self.assertEqual(check_runner.read_result(path)["status"], "passed")


if __name__ == "__main__":
    unittest.main()
