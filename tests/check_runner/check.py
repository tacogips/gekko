#!/usr/bin/env python3
"""Verification of scripts/check_runner.py (run: mise run verify:check-runner).

Run the three test files through the shared slot limit. Requested controls refute the lock
model and require each edited runner copy to fail a named assertion. Evidence stays in check-runner-verify.* under Raven home.
"""

import argparse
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
import formal_part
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
        'items[f"submodule:{name}"] = state', "pass",
        "test_inputs.Reuse.test_submodule_local_edit"),
    "M3 record digest not compared": (
        "if rest or sha(first.encode()) != second:", "if rest:",
        "test_inputs.Reuse.test_damaged_records_are_not_used"),
    "M4 missing result counts as passed": (
        "return {\"status\": \"stopped\"}", "return {\"status\": \"passed\", \"seconds\": 0}",
        "test_runner.Supervisor.test_killed_supervisor_is_stopped_never_passed"),
    "M5 sandbox allows the whole root": (
        '[root / name for name in (*top, *tree.submodules)])',
        '[root])',
        "test_inputs.Reuse.test_undeclared_read_is_fatal_by_policy"),
    "M6 inputs not compared after the run": (
        '        if changed:\n            return f", not recorded: inputs changed',
        '        if False:\n            return f", not recorded: inputs changed',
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
        'rule("allow file-read*", git_files, objects)',
        'rule("allow file-read*", {path for path in git_files if path.name != "HEAD"}, objects)',
        "test_inputs.Reuse.test_git_runs_in_a_clone_and_in_a_worktree"),
    "M12 Git state left out of bounded keys": (
        "self.git_used |= sub in GIT_STATE", "pass",
        "test_inputs.Reuse.test_git_state_is_an_input_of_git_tasks"),
    "M13 release setting left out of the key": (
        "if name not in ctx.fixed:",
        "if name not in ctx.fixed and name != RELEASE:",
        "test_inputs.Reuse.test_release_setting_is_part_of_the_key"),
    "M14 release setting not forwarded": (
        "self.base_env[RELEASE] = release", "pass",
        "test_inputs.Reuse.test_release_setting_is_part_of_the_key"),
    "M15 tools omitted from sandbox": (
        '    allow((ctx.root / name for name in task_tools(ctx.config, node.name, node.producers)), directories=True)',
        '    pass',
        "test_inputs.Reuse.test_tool_directory_requires_a_producer"),
    "M16 exact budget considered slow": (
        "if duration > limit:", "if duration >= limit:",
        "test_runner.Budget.test_boundary_and_exceptions"),
    "M17 budget verdict ignored": (
        'if unexplained and idle and not (environ.get(RELEASE) or environ.get(CONTROLS)):\n        return 1',
        'if unexplained and idle and not (environ.get(RELEASE) or environ.get(CONTROLS)):\n        return 0',
        "test_runner.Budget.test_boundary_and_exceptions"),
    "M18 controls setting not forwarded": (
        "self.base_env[CONTROLS] = controls", "pass",
        "test_inputs.Reuse.test_controls_setting_is_part_of_the_key"),
}


REUSE_SPEC = "tests/check_runner/reuse.qnt"
REUSE_FILES = ("test_reuse.py", "test_outside.py", "test_budget.py")
REUSE_CONTROLS = {
    "R1 directory entries omitted": (
        """items[f"entries:{directory or '.'}"] = tree.listing(directory)""", "pass",
        "test_reuse.Reuse.test_empty_folder"),
    "R2 no final recheck": (
        'reused = [node for node in self.nodes.values() if node.status == "reused"]', "reused = []",
        "test_reuse.Reuse.test_change_during_the_run"),
    "R3 always ignored": (
        'own = entry.get("always") or entry.get("nested_sandbox")', 'own = entry.get("nested_sandbox")',
        "test_outside.Outside.test_clock"),
    "R4 old policy accepted": (
        ' or record.get("policy") != INPUT_POLICY', '',
        "test_reuse.Reuse.test_old_policy_is_ignored"),
    "R5 outside default allowance": (
        '"(deny file-read*)", "(deny network-outbound)"', '"(deny network-outbound)"',
        "test_outside.Outside.test_outside_file_is_refused"),
    "R6 USER omitted": (
        "if name not in ctx.fixed:", 'if name not in ctx.fixed and name != "USER":',
        "test_outside.Outside.test_environment_is_keyed"),
    "R7 tool inventory omitted": (
        'items[f"tool-files:{name}"] = canonical(', 'discarded = canonical(',
        "test_outside.Outside.test_tool_replaced_in_place"),
    "R8 dependency keys omitted": (
        'items.update((f"dependency:{name}", key) for name, key in (dependencies or {}).items())', 'pass',
        "test_reuse.Reuse.test_dependency_source"),
    "R9 product comparisons omitted": (
        'changed = first_difference(node.record["products"], current)', 'changed = None',
        "test_reuse.Reuse.test_dependency_product"),
    "R10 retained output allowed": (
        'rule("deny file-read*", [ctx.build, ctx.raven], retained)\n    rule("allow file-read*", [root / name',
        'rule("allow file-read*", subpaths=retained)\n    rule("allow file-read*", [root / name',
        "test_outside.Outside.test_retained_output_is_refused"),
    "R11 ancestors listable": (
        'rule("allow file-read-metadata", metadata)', 'rule("allow file-read*", metadata)',
        "test_outside.Outside.test_parent_listing_is_refused"),
    "R12 all worktree Git metadata allowed": (
        'rule("allow file-read*", git_files, objects)', 'rule("allow file-read*", git_files, objects | {root / ".git"})',
        "test_outside.Outside.test_other_branch_is_refused"),
    "R13 only tracked files rechecked": (
        'first_difference(node.record["items"], after.inputs.items)\n'
        '                        or first_difference(node.record["products"], products(fresh.ctx, after))',
        'first_difference({k: v for k, v in node.record["items"].items() if k.startswith("file:")},\n'
        '                                          {k: v for k, v in after.inputs.items.items() if k.startswith("file:")})',
        "test_reuse.Reuse.test_listing_changes_during_the_run"),
    "R14 package child metadata refused": (
        '                    metadata.add(root / child)', '                    pass',
        "test_reuse.Reuse.test_package_child_metadata_without_contents"),
    "W1 waits summed": (
        "max(first, reached), min(last, end)", "max(first, start), min(last, end)",
        "test_budget.Budget.test_overlapping_waits_count_once"),
    "W2 waits not subtracted": (
        "n.name: max(0.0, n.seconds - n.waited) for n", "n.name: max(0.0, n.seconds) for n",
        "test_budget.Budget.test_waiting_task_is_not_charged_and_working_task_is"),
    "W3 damaged line skipped": (
        "except (ValueError, TypeError, RecursionError):\n            return None",
        "except (ValueError, TypeError, RecursionError):\n            continue",
        "test_budget.Budget.test_damaged_record_subtracts_nothing"),
    "W4 busy start judged": (
        "return load[0] <= idle_load()", "return True",
        "test_budget.Budget.test_only_an_idle_start_is_judged"),
    "W5 later load used": (
        "idle, most = idle_start(load),", "idle, most = idle_start(os.getloadavg()),",
        "test_budget.Budget.test_only_an_idle_start_is_judged"),
    "W6 resource wait not recorded": (
        "    with recorded_wait(name):\n", "    with contextlib.nullcontext():\n",
        "test_budget.Budget.test_waiting_task_is_not_charged_and_working_task_is"),
    "W7 lane wait not recorded": (
        'with recorded_wait("lane slot"):', "with contextlib.nullcontext():",
        "test_budget.Budget.test_lane_records_its_wait"),
}

RUNNER_MODELS = [(SPEC, "progressControl", "stepBuilderWaitsForSlot", "val progressControl =")]
REUSE_MODELS = [(REUSE_SPEC, "safe", step, f"action {step} =")
                for step in ("stepNoRecheck", "stepNoListing", "stepOldPolicy", "stepUnbounded")]


class Failure(Exception):
    pass


def environment(extra=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("CHECK_")}
    env.update(PYTHONDONTWRITEBYTECODE="1", **(extra or {}))
    return env


def run(evidence, name, argv, cwd=ROOT, env=None, fail=False, timeout=TIMEOUT):
    log = evidence / f"{name}.log"
    with log.open("w") as stream:
        print("$ " + " ".join(map(str, argv)), file=stream, flush=True)
        try:
            done = subprocess.run([str(a) for a in argv], cwd=cwd, env=env or environment(),
                                  stdout=stream, stderr=subprocess.STDOUT, timeout=timeout)
        except subprocess.TimeoutExpired:
            print("\n--- TIMED OUT ---", file=stream)
            raise
        print(f"\n--- EXIT {done.returncode} ---", file=stream)
    output = log.read_text(errors="replace")
    if (done.returncode != 0) != fail:
        raise Failure(f"{name}: exit {done.returncode}, log {log}\n{output[-4000:]}")
    return output


def model(evidence, spec, invariant, step):
    output = run(evidence, f"quint-{step}",
                 ["bin/raven", "quint", "refute", spec, invariant, "--step", step], timeout=180)
    if not re.search(rf"^violated {invariant}:", output, re.M):
        raise Failure(f"{step} did not violate {invariant}")


def tests(evidence, name):
    output = run(evidence, name.removesuffix(".py"), [sys.executable, "-B", HERE / name, "-v"], cwd=HERE,
                 env=environment({"TMPDIR": str(evidence)}))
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
                     env=environment({"CHECK_RUNNER_UNDER_TEST": str(copy), "TMPDIR": str(evidence)}), fail=fail)
        if not re.search(r"^Ran 1 test in", output, re.M):
            raise Failure(f"{name}: {label} did not run exactly the named test")
        if fail and not re.search(r"^FAILED \(failures=\d+\)", output, re.M):
            raise Failure(f"{name}: the mutant did not fail by assertion, log {evidence}/m{number}-mutant.log")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--part", choices=("runner", "reuse"), default="runner")
    part = parser.parse_args().part
    spec, files, mutations, models, task, label = (
        (SPEC, FILES, CONTROLS, RUNNER_MODELS, "verify:check-runner", "CHECK RUNNER") if part == "runner" else
        (REUSE_SPEC, REUSE_FILES, REUSE_CONTROLS, REUSE_MODELS, "test:check-runner", "CHECK REUSE"))
    evidence = Path(tempfile.mkdtemp(prefix=f"check-runner-{part}.", dir=raven_output.home()))
    print(f"evidence: {evidence}", flush=True)
    declared = sum(len(re.findall(r"^\s*def test_\w+", (HERE / f).read_text(), re.M)) for f in files)
    try:
        print(f"proofs of {spec}: verify:formal", flush=True)
        if part == "reuse":
            formal_part.modelled(spec)
        count = sum(check_runner.parallel([(name, lambda name=name: tests(evidence, name)) for name in files],
                                          width=3))
        if count != declared:
            raise Failure(f"ran {count} tests, the files declare {declared}")
        print(f"tests ok: {count}", flush=True)

        def controls():
            jobs = [(name, lambda i=i, name=name, rest=rest: control(evidence, i, name, *rest))
                    for i, (name, rest) in enumerate(mutations.items(), 1)]
            check_runner.parallel(jobs, width=3)
            check_runner.parallel([(step, lambda spec=spec, invariant=invariant, step=step:
                                    model(evidence, spec, invariant, step))
                                   for spec, invariant, step, _ in models], width=2)
            return len(jobs) + len(models)

        anchors = [fault_controls.Anchor(name, RUNNER.relative_to(ROOT), old)
                   for name, (old, _, _) in mutations.items()]
        anchors.extend(fault_controls.Anchor(step, spec, anchor) for spec, _, step, anchor in models)
        detected = fault_controls.gate(task, count, anchors, controls, root=ROOT)
    except (Failure, fault_controls.AnchorError, ValueError, subprocess.SubprocessError) as e:
        print(f"{label} FAIL: {e}")
        return 1
    print(f"{label} PASS tests={count} controls={detected or 0}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
