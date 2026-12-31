#!/usr/bin/env python3
"""Verification of scripts/check_runner.py (run: mise run verify:check-runner).

Run the three test files through the shared slot limit. Requested controls refute the lock
model and require each edited runner copy to fail a named assertion. Evidence stays in check-runner-verify.* under Raven home.
"""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import check_runner
import fault_controls
import raven_output

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RUNNER = ROOT / "scripts" / "check_runner.py"
SPEC = "tests/check_runner/locks.qnt"
FILES = ("test_runner.py", "test_inputs.py", "test_store.py")
TIMEOUT = 1800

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
        "test_inputs.Reuse.test_undeclared_read_is_fatal_by_policy"),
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
    "M16 exact budget considered slow": (
        "if duration > limit:", "if duration >= limit:",
        "test_runner.Budget.test_boundary_and_exceptions"),
    "M17 budget verdict ignored": (
        'if unexplained and not (environ.get(RELEASE) or environ.get(CONTROLS)):\n        return 1',
        'if unexplained and not (environ.get(RELEASE) or environ.get(CONTROLS)):\n        return 0',
        "test_runner.Budget.test_boundary_and_exceptions"),
    "M18 controls setting not forwarded": (
        "self.base_env[CONTROLS] = controls", "pass",
        "test_inputs.Reuse.test_controls_setting_is_part_of_the_key"),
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
        print(f"proofs of {SPEC}: verify:formal", flush=True)
        count = sum(check_runner.parallel([(name, lambda name=name: tests(evidence, name)) for name in FILES]))
        if count != declared:
            raise Failure(f"ran {count} tests, the files declare {declared}")
        print(f"tests ok: {count}", flush=True)

        def controls():
            jobs = [(name, lambda i=i, name=name, rest=rest: control(evidence, i, name, *rest))
                    for i, (name, rest) in enumerate(CONTROLS.items(), 1)]
            check_runner.parallel([*jobs, ("progressControl", lambda: model(evidence))])
            return len(jobs) + 1

        anchors = [fault_controls.Anchor(name, RUNNER.relative_to(ROOT), old)
                   for name, (old, _, _) in CONTROLS.items()]
        anchors.append(fault_controls.Anchor("progressControl", SPEC, "val progressControl ="))
        detected = fault_controls.gate("verify:check-runner", count, anchors, controls, root=ROOT)
    except (Failure, fault_controls.AnchorError, ValueError, subprocess.TimeoutExpired) as e:
        print(f"CHECK RUNNER FAIL: {e}")
        return 1
    print(f"CHECK RUNNER PASS tests={count} controls={detected or 0}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
