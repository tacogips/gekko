#!/usr/bin/env python3
"""Verification of scripts/check_runner.py (run: mise run verify:check-runner).

The lock model type check and its refutation control, the three test files side by side, then the mutation controls: one exact edit
to a copy of the runner makes one named test fail by assertion while it passes unchanged.
At most three workers. Evidence stays in check-runner-verify.* under Raven home.
"""

import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RUNNER = ROOT / "scripts" / "check_runner.py"
SPEC = "tests/check_runner/locks.qnt"
FILES = ("test_runner.py", "test_inputs.py", "test_store.py")
TIMEOUT = 1800
WORKERS = 3

# name: (old, new, the test that must notice)
CONTROLS = {
    "M1 imports followed one level": (
        "                self.package(target)\n        for load",
        "                if name.startswith(\"pkg/\"):\n                    self.package(target)\n        for load",
        "test_inputs.Reuse.test_transitive_odin_import"),
    "M2 submodule item left out": (
        "items[f\"submodule:{name}\"] = canonical(submodule_state(tree.root / name, digests))", "pass",
        "test_inputs.Reuse.test_submodule_local_edit"),
    "M3 record digest not compared": (
        "if rest or sha(first.encode()) != second:", "if rest:",
        "test_inputs.Reuse.test_damaged_records_are_not_used"),
    "M4 missing result counts as passed": (
        "return {\"status\": \"stopped\"}", "return {\"status\": \"passed\", \"seconds\": 0}",
        "test_runner.Supervisor.test_killed_supervisor_is_stopped_never_passed"),
    "M5 sandbox allows the whole root": (
        "allow = [f\"(subpath {q(root / d)})\" for d in sorted(top)]", "allow = [f\"(subpath {q(root)})\"]",
        "test_inputs.Reuse.test_undeclared_read_kills_the_task"),
    "M6 inputs not compared after the run": (
        "        if changed:\n            return f\", not recorded: inputs changed",
        "        if False:\n            return f\", not recorded: inputs changed",
        "test_inputs.Reuse.test_inputs_changed_during_the_run_are_not_recorded"),
    "M7 selected tests not counted": (
        "if \"No test found\" in output or finished != [str(count)]:", "if not finished:",
        "test_store.RealOdin.test_exactly_the_named_tests_run"),
    "M8 key lock not taken": (
        "        lock = Lock(f\"key.{key}\").wait()\n", "        lock = Lock(f\"key.{key}\")\n",
        "test_store.Store.test_eight_callers_compile_once"),
    "M9 slot files per checkout": (
        "slot = try_named(f\"slot.{i}\")", "slot = try_named(f\"slot.{sha(os.fsencode(ROOT))[:8]}.{i}\")",
        "test_runner.Scheduler.test_two_repositories_share_the_slots"),
    "M10 unhashed sources are published": (
        "if missing or unresolved or odin_sources", "if unresolved or odin_sources",
        "test_store.RealOdin.test_unhashed_sources_are_not_published"),
    "M11 .git allowed as a literal only": (
        "for d in (\".git\", *tree.submodules)]", "for d in tree.submodules]\n"
        "    allow.append(f\"(literal {q(root / '.git')})\")",
        "test_inputs.Reuse.test_git_runs_in_a_clone_and_in_a_worktree"),
    "M12 Git state left out of bounded keys": (
        "self.git_used |= sub in GIT_STATE", "pass",
        "test_inputs.Reuse.test_git_state_is_an_input_of_git_tasks"),
    "M13 release setting left out of the key": (
        '("HOME", "USER", "LOGNAME", "MISE_TRUSTED_CONFIG_PATHS")',
        '("HOME", "USER", "LOGNAME", "MISE_TRUSTED_CONFIG_PATHS", RELEASE)',
        "test_inputs.Reuse.test_release_setting_is_part_of_the_key"),
    "M14 release setting not forwarded": (
        "self.base_env[RELEASE] = release", "pass",
        "test_inputs.Reuse.test_release_setting_is_part_of_the_key"),
    "M15 tools omitted from sandbox": (
        '    allow += [f"(subpath {q(root / d)})" for d in tools]', '    pass',
        "test_inputs.Reuse.test_tool_directory_requires_a_producer"),
}


class Failure(Exception):
    pass


def environment(extra=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("CHECK_")}
    env.update(PYTHONDONTWRITEBYTECODE="1", **(extra or {}))
    return env


def run(evidence, name, argv, cwd=ROOT, env=None, fail=False):
    done = subprocess.run([str(a) for a in argv], cwd=cwd, env=env or environment(), capture_output=True,
                          timeout=TIMEOUT)
    output = (done.stdout + done.stderr).decode("utf-8", "replace")
    log = evidence / f"{name}.log"
    log.write_text("$ " + " ".join(map(str, argv)) + f"\n{output}\n--- EXIT {done.returncode} ---\n")
    if (done.returncode != 0) != fail:
        raise Failure(f"{name}: exit {done.returncode}, log {log}\n{output[-4000:]}")
    return output


def model(evidence):
    run(evidence, "quint-check", ["bin/raven", "quint", "check", SPEC])
    output = run(evidence, "quint-control",
                 ["bin/raven", "quint", "refute", SPEC, "progressControl",
                  "--step", "stepBuilderWaitsForSlot"])
    if not re.search(r"^violated progressControl:", output, re.M):
        raise Failure("the builder that waits for a slot under the key lock was not caught")


def tests(evidence, name):
    output = run(evidence, name.removesuffix(".py"), [sys.executable, "-B", HERE / name], cwd=HERE)
    ran = re.search(r"^Ran (\d+) tests? in", output, re.M)
    if not ran or not re.search(r"^OK\s*$", output, re.M):
        raise Failure(f"{name}: tests were skipped or did not finish")
    return int(ran[1])


def control(evidence, number, name, old, new, test):
    source = RUNNER.read_text()
    if source.count(old) != 1:
        raise Failure(f"{name}: the anchor occurs {source.count(old)} times")
    copy = evidence / f"m{number}" / "check_runner.py"
    copy.parent.mkdir()
    for label, text, fail in (("baseline", source, False), ("mutant", source.replace(old, new), True)):
        copy.write_text(text)
        output = run(evidence, f"m{number}-{label}", [sys.executable, "-B", "-m", "unittest", test], cwd=HERE,
                     env=environment({"CHECK_RUNNER_UNDER_TEST": str(copy)}), fail=fail)
        if not re.search(r"^Ran 1 test in", output, re.M):
            raise Failure(f"{name}: {label} did not run exactly the named test")
        if fail and not re.search(r"^FAILED \(failures=1\)", output, re.M):
            raise Failure(f"{name}: the mutant did not fail by assertion, log {evidence}/m{number}-mutant.log")


def main():
    evidence = Path(tempfile.mkdtemp(prefix="check-runner-verify.", dir=raven_output.home()))
    print(f"evidence: {evidence}", flush=True)
    declared = sum(len(re.findall(r"^\s*def test_\w+", (HERE / f).read_text(), re.M)) for f in FILES)
    try:
        model(evidence)
        print("lock model ok", flush=True)
        with ThreadPoolExecutor(WORKERS) as pool:
            count = sum(pool.map(lambda name: tests(evidence, name), FILES))
        if count != declared:
            raise Failure(f"ran {count} tests, the files declare {declared}")
        print(f"tests ok: {count}", flush=True)
        with ThreadPoolExecutor(WORKERS) as pool:
            jobs = [pool.submit(control, evidence, i, name, *rest)
                    for i, (name, rest) in enumerate(CONTROLS.items(), 1)]
            for job in jobs:
                job.result()
    except (Failure, subprocess.TimeoutExpired) as e:
        print(f"CHECK RUNNER FAIL: {e}")
        return 1
    print(f"CHECK RUNNER PASS tests={count} controls={len(CONTROLS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
