#!/usr/bin/env python3
"""Verify the window full-screen API without showing a window."""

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
from shared_build import CHILD_SECONDS

TASK = "verify:full-screen"
SOURCE = "window/full_screen.odin"
DARWIN = "window/full_screen_darwin.odin"
MODEL = "tests/full_screen/full_screen.qnt"
REPLAY = "tests/full_screen/replay"
TICK_FLAG = "-define:FULL_SCREEN_TICKS=3"
RUNS = ("enterAndLeaveTest", "failuresTest", "silentTest", "refusedLateTest", "nestedTest", "stopTest")
TESTS = tuple("full_screen_" + name for name in (
    "answers", "unavailable", "journey", "failures", "silent", "nested", "stop",
    "side_and_content", "config", "unused", "delegate_calls", "native_facts",
    "native_toggle", "unordered_window",
))
CONTROLS = (
    ("lost-request", SOURCE, "s.failed = s.failed || failure || !reached",
     "s.failed = s.failed || failure\n\t_ = reached",
     "full_screen_failures", "refused or contradictory request reports failure"),
    ("no-deadline", SOURCE, "if s.ticks >= FULL_SCREEN_TICKS {", "if s.ticks < 0 {",
     "full_screen_silent", "thirtieth tick reports failure"),
    ("wrong-way", SOURCE, "if facts.full == (s.ask == .Leave) && (facts.full || facts.can) {",
     "if facts.full || facts.can {", "full_screen_failures", "refused request never toggles"),
    ("two-requests", SOURCE, "if s.ask != .None || s.now == .Entering || s.now == .Leaving {",
     "if s.ask != .None {", "full_screen_answers", "request follows the state table"),
    ("late-stop", "window/session.odin", "\twindow_full_screen_end(w)\n", "",
     "full_screen_stop", "stop clears the open request"),
    ("failure-sender", DARWIN, "if e >= .Enter_Failed else", "if e > .Leave_Failed else",
     "full_screen_delegate_calls", "failure selector takes the window"),
)


def stage_mutant(root, rel, before, after):
    """Link the checkout and replace only the source file under control."""
    rel = Path(rel)
    root.mkdir()
    current = Path()
    for component in rel.parts:
        for path in (ROOT / current).iterdir():
            if not path.name.startswith(".") and path.name != component:
                (root / current / path.name).symlink_to(path, target_is_directory=path.is_dir())
        current /= component
        if current != rel:
            (root / current).mkdir()
    (root / rel).write_text((ROOT / rel).read_text().replace(before, after, 1))


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.scratch = Path(scratch)
        self.env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch, NO_COLOR="1")

    def execute(self, label, args, expected=0):
        argv = list(map(str, args))
        log = self.evidence / f"{label}.log"
        with log.open("w") as output:
            output.write(f"$ {shlex.join(argv)}\n")
            output.flush()
            with subprocess.Popen(argv, cwd=ROOT, env=self.env, stdout=output,
                                  stderr=subprocess.STDOUT, process_group=0) as child:
                try:
                    status = child.wait(timeout=CHILD_SECONDS)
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

    def build_tests(self, root, label, mode):
        binary = self.evidence / f"{label}.bin"
        # The production check audits atomic access separately. Legacy window fixtures
        # access atomic GPU fields directly to seed and inspect their test state.
        self.execute(f"{label}-build", [
            "odin", "build", root / "window", "-vet", "-vet-nil-deref", "-vet-uninitialized",
            f"-o:{mode}", "-build-mode:test", "-define:ODIN_TEST_INLINE=true",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{binary}",
        ])
        return binary

    def tests(self, binary, label, names, failure=None):
        output = self.execute(label, gate_verdicts.selection_argv(binary, "window", names),
                              expected=int(failure is not None))
        gate_verdicts.tests_ran(output, names)
        if failure is None:
            success = "The test was successful." if len(names) == 1 else "All tests were successful."
            if success not in output:
                raise gate_verdicts.Reject(f"{label}: missing test success receipt")
        elif "The test failed" not in output or not any(
            f":{names[0]}()]" in line and failure in line for line in output.splitlines()
        ):
            raise gate_verdicts.Reject(f"{label}: missing targeted failure {failure!r}")

    def baseline(self, mode):
        label = f"window-{mode}"
        binary = self.build_tests(ROOT, label, mode)
        self.tests(binary, label, TESTS)
        return binary

    def control(self, spec, mode, baseline):
        key, rel, before, after, test, failure = spec
        label = f"{key}-{mode}"
        self.tests(baseline, f"{label}-baseline", (test,))
        root = self.scratch / label
        stage_mutant(root, rel, before, after)
        binary = self.build_tests(root, label, mode)
        self.tests(binary, label, (test,), failure)

    def replay(self):
        binary = self.evidence / "replay.bin"
        self.execute("replay-build", [ROOT / "bin/raven", "builds", "odin", "build",
                                      REPLAY, "-vet", "-o:none", TICK_FLAG, f"-out:{binary}"])
        directed = self.evidence / "directed"
        directed.mkdir()
        self.execute("quint-directed", [
            "quint", "test", MODEL, "--backend", "rust", "--seed", "12345", "--out-itf",
            directed / "{test}.itf.json",
        ])
        files = sorted(directed.glob("*.itf.json"))
        expected = {f"{name}.itf.json" for name in RUNS}
        if {p.name for p in files} != expected:
            raise gate_verdicts.Reject(f"expected directed runs {sorted(expected)}, got {[p.name for p in files]}")
        output = self.execute("replay-directed", [binary, *files])
        if not re.search(r"^Replayed 6 traces .*leaks=0 bad_frees=0$", output, re.M):
            raise gate_verdicts.Reject("expected six passing directed traces with clean memory accounting")
        data = json.loads((directed / "enterAndLeaveTest.itf.json").read_text())
        step = next(i for i, row in enumerate(data["states"]) if row["toggled"]["#bigint"] == "1")
        data["states"][step]["toggled"]["#bigint"] = "0"
        changed = self.evidence / "changed-toggle.itf.json"
        changed.write_text(json.dumps(data))
        output = self.execute("replay-changed-toggle", [binary, changed], expected=1)
        if (f"{changed} step {step} action tick " not in output or
                re.findall(r"^  field .+$", output, re.M) != ["  field toggled: expected 0 actual 1"]):
            raise gate_verdicts.Reject("corrupt replay did not report exactly the changed step and field")


def plan():
    formal_part.replayed(MODEL, REPLAY, samples=1000, steps=60, traces=1000,
                         seed=12345, flags=(TICK_FLAG,))


def source_rule():
    if re.search(r"^\s*import\b", (ROOT / SOURCE).read_text(), re.M):
        raise gate_verdicts.Reject(f"{SOURCE} must have no imports")
    paths = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.odin"],
        cwd=ROOT, check=True, capture_output=True, timeout=CHILD_SECONDS, text=True,
    ).stdout.split("\0")
    for path in sorted(set(paths)):
        if not path or path == DARWIN or path.endswith("_test.odin"):
            continue
        if "toggleFullScreen:" in (ROOT / path).read_text():
            raise gate_verdicts.Reject(f"{path}: only {DARWIN} may name the native toggle selector")


def main():
    evidence = raven_output.fresh("full-screen-check.")
    print(f"Full-screen evidence: {evidence}", flush=True)
    failure = None
    try:
        root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT,
                              check=True, capture_output=True, text=True,
                              timeout=CHILD_SECONDS).stdout.strip()
        with tempfile.TemporaryDirectory(dir=root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()

            # Keep the receipts from the baseline so controls can select single tests.
            def baseline(mode):
                return mode, check.baseline(mode)

            results = check_runner.parallel([
                *((f"tests {mode}", lambda m=mode: baseline(m)) for mode in modes),
                ("directed replay", check.replay), ("model plan", plan), ("source rule", source_rule),
            ], width=3)
            binaries = dict(result for result in results if result is not None)

            def controls():
                check_runner.parallel([
                    (f"{spec[0]}-{mode}", lambda s=spec, m=mode: check.control(s, m, binaries[m]))
                    for mode in modes for spec in CONTROLS
                ], width=3)

            anchors = [fault_controls.Anchor(key, path, old) for key, path, old, *_ in CONTROLS]
            fault_controls.gate(TASK, len(TESTS) * len(modes), anchors, controls, root=ROOT)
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
