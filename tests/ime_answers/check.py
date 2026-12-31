#!/usr/bin/env python3
"""Run the focused input method and process activation checks offscreen."""

import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import check_runner
import fault_controls
import formal_part
import gate_verdicts
import raven_output
import shared_build

INLINE = ("-define:ODIN_TEST_INLINE=true",)
TESTS = {
    "tests/ime_answers": ("ime_answers_test", (), INLINE),
    "ime": ("gekko_ime", (
        "gate_order", "gate_is_inert_when_absent", "test_native_selector_dispatch",
        "test_surrogate_interior_is_rejected_everywhere",
        "test_substring_limits", "test_substring_rect_and_hit", "test_route_rules",
        "test_query_callback_pin", "test_query_edit_settles_on_final_release",
        "test_native_range_queries_stop_at_their_range", "test_native_range_setup_refusals",
    ), INLINE),
    "tests/text_field": ("text_field_tests", (
        "swap_resolves_once", "blur_policy", "allocation_failure_is_atomic",
        "unmark_validator_veto_cancels_composition", "unmark_allocation_preserves_composition",
        "swap_reserves_view_during_discard",
    ), (*INLINE, "-define:TEXT_FIELD_COUNT_WORK=true")),
    "tests/text_panes": ("text_panes_test", (
        "focus_commits_then_moves", "refused_commit_cancels", "stuck_client_keeps_focus",
        "discard_cannot_edit", "resolve_cannot_edit", "busy_retirement_only_retries_detach",
    ), INLINE),
    "window": ("window", (
        "one_policy_and_one_request", "progress_first", "refused_activation_is_final",
        "refused_policy_acquires_nothing", "activation_table", "stop_before_first_turn",
        "refocus_reuses_live_window",
    ), INLINE),
    "tests/dialogs/state": ("state_test", ("activation_rule",), ()),
}
ANSWERS = "tests/ime_answers"
MUTANTS = (
    ("eager-discard", ANSWERS, "ime/discard.odin",
     "if s.pins > 0 || s.busy > 0 || s.delivering do return",
     "if s.busy > 0 || s.delivering do return",
     "discard_waits_for_the_message", "discard waits until interpretation returns"),
    ("double-discard", ANSWERS, "ime/discard.odin",
     "\ts.discard.owed = false\n\ts.discard.sending = true",
     "\ts.discard.sending = true",
     "host_end_discards_once", "each host end sends exactly one discard"),
    ("silent-refusal", ANSWERS, "ime/appkit.odin",
     "s.discard.refused = kind == .Mark || marked",
     "s.discard.refused = false",
     "refused_edit_ends_mark", "refused commit ends the mark"),
    ("split-pair", ANSWERS, "ime/ranges.odin",
     "\t\thigh = next\n",
     "\t\tif next > end {stop = i; high = unit; break}\n\t\thigh = next\n",
     "substring_widens", "substring widens to whole scalars"),
    ("unchecked-mark", ANSWERS, "ime/appkit.odin",
     "return !is_missing(query_ranges(self).mark)",
     "s := bound_session(self)\n\tif s == nil do return false\n\tv, ok := query_view(s)\n\treturn ok && v.has_mark",
     "answers_agree", "invalid mark invalidates the entire answer"),
    ("demoted-regular", "window", "window/activation.odin",
     "\tif now == .Regular do return .None\n", "",
     "one_policy_and_one_request", "progress preserves Regular"),
    ("repeated-request", "window", "window/activation.odin",
     "asked || (wanted && running)", "asked",
     "refused_activation_is_final", "a refused activation is final"),
)


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), NO_COLOR="1")
        self.builds = shared_build.Builds()

    def execute(self, label, args, expected=0):
        argv = list(map(str, args))
        log = self.evidence / f"{label}.log"
        with log.open("w") as output:
            output.write(f"$ {shlex.join(argv)}\n")
            output.flush()
            with subprocess.Popen(argv, cwd=ROOT, env=self.env, stdout=output,
                                  stderr=subprocess.STDOUT, process_group=0) as child:
                try:
                    status = child.wait(timeout=shared_build.CHILD_SECONDS)
                except BaseException as error:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    status = child.wait()
                    output.write(f"\n--- EXIT {status} ({type(error).__name__}) ---\n")
                    raise
            output.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}. See {log}")
        return log.read_text(errors="replace")

    def test(self, package, mode, control=None):
        namespace, names, extra = TESTS[package]
        flags = ("-vet", f"-o:{mode}", "-build-mode:test",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", *extra)
        label = f"{package.replace('/', '-')}-{mode}"
        root = ROOT
        if control is not None:
            key, _, path, before, after, test, assertion = control
            label = f"mut-{key}-{mode}"
            root = self.evidence / f"source-{key}-{mode}"
            rel = Path(path)
            root.mkdir()
            # Copy only directories along the mutation path. All other sources stay shared.
            current = Path()
            for component in (*rel.parts[:-1], rel.name):
                for entry in (ROOT / current).iterdir():
                    if entry.name.startswith(".") or entry.name == component:
                        continue
                    (root / current / entry.name).symlink_to(entry, target_is_directory=entry.is_dir())
                current /= component
                if current != rel:
                    (root / current).mkdir()
            (root / rel).write_text((ROOT / rel).read_text().replace(before, after, 1))
            names = (test,)
        elif not names:
            names = tuple(sorted(name for file in (ROOT / package).glob("*_test.odin")
                                 for name in re.findall(r"@\(test\)\s+(\w+) :: proc", file.read_text())))

        def build():
            exe = self.evidence / f"{label}.bin"
            self.execute(f"{label}-build", ["odin", "build", root / package, *flags, f"-out:{exe}"])
            return exe

        exe = self.builds.get(root, package, flags, build)
        output = self.execute(label, gate_verdicts.selection_argv(exe, namespace, names),
                              expected=0 if control is None else 1)
        gate_verdicts.tests_ran(output, names)
        if control is None:
            if not re.search(r"(All tests were|The test was) successful\.", output):
                raise gate_verdicts.Reject(f"{label}: missing test success receipt")
        elif assertion not in output or "The test failed" not in output:
            raise gate_verdicts.Reject(f"{label}: missing targeted failure {assertion!r}")


def main():
    output = raven_output.home()
    evidence = Path(tempfile.mkdtemp(dir=output, prefix="ime-answers."))
    print(f"IME answers evidence: {evidence}", flush=True)
    failure = None
    try:
        formal_part.proved("ime/Range.lean")
        formal_part.replayed("ime/discard.qnt", "ime/discard_replay", samples=1000, traces=1000)
        root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT,
                              check=True, capture_output=True, text=True,
                              timeout=shared_build.CHILD_SECONDS).stdout.strip()
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()
            check_runner.parallel([(f"{pkg}-{mode}", lambda p=pkg, m=mode: check.test(p, m))
                                   for mode in modes for pkg in TESTS], width=3)

            def controls():
                check_runner.parallel([(f"{spec[0]}-{mode}",
                                        lambda s=spec, m=mode: check.test(s[1], m, s))
                                       for mode in modes for spec in MUTANTS], width=3)

            anchors = [fault_controls.Anchor(key, path, before)
                       for key, _, path, before, *_ in MUTANTS]
            fault_controls.gate("verify:ime-answers", len(TESTS), anchors, controls, root=ROOT)
    except Exception as error:
        failure = str(error)
        print(failure, file=sys.stderr)
    finally:
        (evidence / "manifest.json").write_text(json.dumps({
            "exit": int(failure is not None), "error": failure,
            "logs": sorted(str(path) for path in evidence.glob("*.log")),
        }, indent=2) + "\n")
    return int(failure is not None)


if __name__ == "__main__":
    sys.exit(main())
