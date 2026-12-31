#!/usr/bin/env python3
"""Focused canvas, accessibility wake, text-client and extension filter checks."""

import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import check_runner
import fault_controls
import odin_build
import check_modes
import raven_output
import gate_verdicts
import shared_build

MEMORY = ("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1")
INLINE = ("-define:ODIN_TEST_INLINE=true",)
SCENARIO = "validation"
NODES = "accessibility/nodes"
BRIDGE = "accessibility"
COEXIST = "tests/accessibility/coexist"
SHEET = "tests/file_sheet/state"
FIXTURE = "tests/file_sheet/fixture"
WAKE_TEST = "press_queues_before_waking"
IDENTITY_TEST = "queued_identity_revoked"
COEXIST_TEST = "ime_coexists_with_bridge"
SHEET_TEST = "text_and_extension_validation"

# One build per package and mode. Selection is set when starting the binary.
TESTS = {
    NODES: ("nodes", ("camera_clip_and_reading_order", IDENTITY_TEST,
                      "pass_keeps_ancestors", "allocation_rollback", "limits_and_fixed_fields",
                      "notices_are_bounded_and_coalesced"), ()),
    BRIDGE: ("accessibility", ("canvas_identity_and_moving_frames",
                               "canvas_reconciliation_and_bridge_detach", WAKE_TEST), INLINE),
    COEXIST: ("coexist", (COEXIST_TEST,), INLINE),
    SHEET: ("state_test", (SHEET_TEST,), ()),
}

# Each mutant must build, finish exactly the designated test, and emit its
# targeted assertion. An unknown test, crash, timeout or build error is not a rejection.
MUTANTS = (
    ("protocol", COEXIST, "accessibility/view_darwin.odin",
     (("ok = ObjC.class_addProtocol(s.subclass, protocol) && ok", "ok = ok && true"),),
     COEXIST_TEST, "bridge must preserve exact-class text protocol conformance"),
    ("serial", NODES, "accessibility/nodes/nodes.odin",
     (("found && s.slots[index].serial == queued.serial && action_allowed", "found && action_allowed"),),
     IDENTITY_TEST, "reused id must not deliver a stale press"),
    ("wake", BRIDGE, "accessibility/element_darwin.odin",
     ((" accepted := submit_press", """ if press_allowed(bridge_state(b).owner == rawptr(b) && !bridge_state(b).busy,
                  current && receiver == s.identity, s.box.enabled && pressable(s.box.role),
                  s.generation, bridge_state(b).generation, bridge_state(b).queue.count) {wake_host(b)}
 accepted := submit_press"""),
      (" if accepted {wake_host(b)}\n", "")),
     WAKE_TEST, "wake must observe the queued press"),
    ("extensions", SHEET, "dialogs/file_sheet/state/state.odin",
     (("MAX_EXTENSIONS :: 64", "MAX_EXTENSIONS :: 47"),),
     SHEET_TEST, "48 extensions must be accepted"),
)


class Check:
    def __init__(self, evidence, scratch):
        self.evidence = evidence
        self.env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch), NO_COLOR="1")
        self.builds = shared_build.Builds()

    def execute(self, label, argv, expected=0):
        if expected == 0:
            argv = odin_build.shared(argv, REPO)
        argv = [str(arg) for arg in argv]
        log = self.evidence / f"{label}.log"
        with log.open("w") as stream:
            stream.write(f"$ {shlex.join(argv)}\n")
            stream.flush()
            try:
                with subprocess.Popen(argv, cwd=REPO, env=self.env, stdout=stream,
                                      stderr=subprocess.STDOUT, process_group=0) as child:
                    try:
                        status = child.wait(timeout=shared_build.CHILD_SECONDS)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        status = 124
                    except BaseException:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        child.wait()
                        raise
            except OSError as error:
                stream.write(f"{error}\n")
                status = 127
            stream.write(f"\n--- EXIT {status} ---\n")
        if status != expected:
            raise gate_verdicts.Reject(f"{label}: exit {status}, expected {expected}; {log}")
        return log.read_text(errors="replace")

    def binary(self, label, root, package, mode):
        test = package != FIXTURE
        extra = (*MEMORY, *TESTS[package][2], "-build-mode:test") if test else (
            "-define:FILE_SHEET_TEST_HOOKS=true",
        )

        def build():
            binary = self.evidence / f"{label}.bin"
            self.execute(f"{label}-build", ["odin", "build", root / package,
                                           "-vet", f"-o:{mode}", *extra, f"-out:{binary}"])
            return binary

        return self.builds.get(root, package, (mode, *extra), build)

    def baseline(self, package, mode):
        label = f"{package.replace('/', '-')}-{mode}"
        binary = self.binary(label, REPO, package, mode)
        if package == FIXTURE:
            output = self.execute(label, [binary, SCENARIO])
            if not re.search(r"(?m)^FIXTURE validation OK checks=[1-9]\d*$", output):
                raise gate_verdicts.Reject(f"{label}: missing validation receipt")
            return
        name, tests, _ = TESTS[package]
        output = self.execute(label, gate_verdicts.selection_argv(binary, name, tests))
        gate_verdicts.tests_ran(output, tests)
        if "test was successful." not in output and "All tests were successful." not in output:
            raise gate_verdicts.Reject(f"{label}: missing test success receipt")

    def mutation(self, spec, mode, root):
        key, package, _, _, test, assertion = spec
        label = f"mut-{key}-{mode}"
        binary = self.binary(label, root, package, mode)
        output = self.execute(label, gate_verdicts.selection_argv(binary, TESTS[package][0], (test,)), expected=1)
        gate_verdicts.tests_ran(output, (test,))
        if assertion not in output:
            raise gate_verdicts.Reject(f"{label}: missing targeted assertion {assertion!r}")


def mutation_tree(evidence, spec):
    name, _, relative, edits, _, _ = spec
    root = evidence / f"source-{name}"
    skip = shutil.ignore_patterns(".git", ".raven", ".riela", "vendor", "_apalache-out",
                                  "__pycache__", "*.olean")
    shutil.copytree(REPO, root, ignore=skip, symlinks=True)
    (root / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    source = root / relative
    text = source.read_text()
    for before, after in edits:
        if text.count(before) != 1:
            raise gate_verdicts.Reject(f"{name}: mutation anchor must occur once in {relative}")
        text = text.replace(before, after, 1)
    source.write_text(text)
    return root


def complete_batch(jobs):
    def run(function, args):
        try:
            function(*args)
        except Exception as error:
            return str(error)
        return None

    errors = check_runner.parallel([(function.__name__, lambda function=function, args=args: run(function, args))
                                    for function, args in jobs])
    if any(error is not None for error in errors):
        raise gate_verdicts.Reject("\n".join(error for error in errors if error is not None))


def main():
    if sys.platform != "darwin":
        raise gate_verdicts.Reject("AppKit checks require macOS")
    build_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"],
                                cwd=REPO, check=True, text=True, capture_output=True,
                                timeout=shared_build.CHILD_SECONDS).stdout.strip()
    output_root = raven_output.home()
    output_root.mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(dir=output_root, prefix="gekko-ax-check."))
    print(f"Gekko AX evidence: {evidence}", flush=True)
    failure = None
    try:
        with tempfile.TemporaryDirectory(dir=build_root, prefix="run.") as scratch:
            check = Check(evidence, scratch)
            modes = check_modes.modes()
            complete_batch([(check.baseline, (package, mode))
                            for mode in modes for package in (*TESTS, FIXTURE)])
            def controls():
                sources = [(spec, mutation_tree(evidence, spec)) for spec in MUTANTS]
                complete_batch([(check.mutation, (spec, mode, root))
                                for mode in modes for spec, root in sources])

            fault_controls.gate("verify:gekko-ax", len(TESTS) + 1,
                                [fault_controls.Anchor(label, path, old)
                                 for label, _, path, edits, *_ in MUTANTS for old, _ in edits],
                                controls, root=REPO)
    except Exception as error:
        failure = str(error)
        print(failure, file=sys.stderr)
    finally:
        (evidence / "manifest.json").write_text(json.dumps({
            "exit": int(failure is not None),
            "error": failure,
            "logs": sorted(str(log) for log in evidence.glob("*.log")),
        }, indent=2) + "\n")
    return int(failure is not None)


if __name__ == "__main__":
    sys.exit(main())
