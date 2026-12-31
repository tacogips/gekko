#!/usr/bin/env python3
"""Run the window tests, unattended consumer and behavioral mutation controls."""

import json
import os
from pathlib import Path
import re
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

CONSUMER = "tests/gekko_side/consumer"
SECONDS = 1800
TESTS = (
    "side_layout_table", "side_drag", "side_session", "side_ends_first", "side_keyboard",
    "side_refusals", "replace_order", "replace_refused_keeps_old", "replace_stop_points",
    "replace_held_input", "replace_twice_and_side",
)

# Build success and the actual failing assertion are both required for a killed mutant.
CONTROLS = (
    ("outstanding", "replace.odin", "if gpu_outstanding(&w.gpu) || g_close.quitting",
     "if g_close.quitting", "replace_order", "replacement waits for outstanding work"),
    ("early-close", "replace.odin",
     "\taccepted := true",
     "\tif w.hooks.close != nil do call_close(w, w.ctx, w.b.native(w.b, w), .Replaced)\n\taccepted := true",
     "replace_refused_keeps_old", "refusal precedes old close"),
    ("orphan", "session.odin", "\twindow_side_end(w)\n", "",
     "side_ends_first", "side closes before content"),
    ("minimum", "side.odin", "min(c.min_width, avail / 2)", "0",
     "side_layout_table", "narrow layout"),
    ("held-input", "session.odin",
     "\tif !replace_pointer_allowed(w, e.kind) do return false\n", "",
     "replace_held_input", "held input ignored by replacement"),
    ("held-pinch", "gesture.odin",
     "\tif !replace_pinch_allowed(w, event.phase) do return false\n", "",
     "replace_held_input", "held pinch ignored by replacement"),
)


def run(out, env, label, argv, cwd=REPO):
    argv = odin_build.shared(argv, cwd)
    log = out / f"{label}.log"
    with subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, process_group=0) as child:
        try:
            data, _ = child.communicate(timeout=SECONDS)
            code = child.returncode
        except subprocess.TimeoutExpired:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            data, _ = child.communicate()
            code, data = 124, data + b"\nTimed out.\n"
    log.write_bytes(data)
    (out / f"{label}.json").write_text(json.dumps({"exit": code, "log": str(log), "argv": argv}, default=str) + "\n")
    return code, data.decode(errors="replace")


def require_ok(out, env, label, argv, cwd=REPO):
    code, output = run(out, env, label, argv, cwd)
    if code != 0:
        raise RuntimeError(f"{label} exited {code} (see {out / (label + '.log')})")
    return output


def build_tests(out, env, label, root, mode):
    binary = out / label
    require_ok(out, env, label + "-build", [
        "odin", "build", "window", "-build-mode:test", "-vet", f"-o:{mode}",
        "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}",
    ], root)
    return binary


def baseline(out, env, mode):
    binary = build_tests(out, env, f"window-{mode}", REPO, mode)
    output = require_ok(out, env, f"window-{mode}-run", gate_verdicts.selection_argv(binary, "window", TESTS))
    gate_verdicts.tests_ran(output, TESTS)
    if not re.search(r"(All tests were|The test was) successful\.", output):
        raise RuntimeError(f"window-{mode} lacks a successful test summary")
    native = out / f"native-{mode}"
    require_ok(out, env, f"native-{mode}-build", [
        "odin", "build", CONSUMER, "-vet", f"-o:{mode}",
        "-define:WINDOW_UNATTENDED_OFFSCREEN_TEST=true", f"-out:{native}",
    ])
    output = require_ok(out, env, f"native-{mode}-run", [native])
    if output.splitlines().count("GEKKO SIDE NATIVE PASS") != 1:
        raise RuntimeError(f"native-{mode} lacks the native completion receipt")


def control(out, env, mode, spec):
    label, filename, before, after, name, message = spec
    root = out / f"copy-{label}"
    root.mkdir()
    for entry in REPO.iterdir():
        if entry.name.startswith(".") or not entry.is_dir():
            continue
        if entry.name == "window":
            shutil.copytree(entry, root / entry.name)
        else:
            (root / entry.name).symlink_to(entry)
    path = root / "window" / filename
    source = path.read_text()
    if source.count(before) != 1:
        raise RuntimeError(f"{label}: expected one mutation anchor")
    path.write_text(source.replace(before, after))
    binary = build_tests(out, env, f"mut-{label}", root, mode)
    code, output = run(out, env, f"mut-{label}-run", gate_verdicts.selection_argv(binary, "window", (name,)))
    gate_verdicts.tests_ran(output, (name,))
    if code != 1 or message not in output or not re.search(r"Finished 1 test\b.*The test failed", output):
        raise RuntimeError(f"{label}: expected the named mutation assertion to fail, exit={code}")


def main():
    modes = check_modes.modes()
    scratch = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=REPO, check=True,
                             text=True, capture_output=True, timeout=SECONDS).stdout.strip()
    evidence_root = raven_output.home()
    evidence_root.mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="gekko-side.", dir=evidence_root))
    print(f"evidence: {out}", flush=True)
    with tempfile.TemporaryDirectory(prefix="run.", dir=scratch) as tmp:
        env = dict(os.environ, TMPDIR=tmp, TMP=tmp, TEMP=tmp, MTL_DEBUG_LAYER="1")
        for mode in modes:
            baseline(out, env, mode)
        fault_controls.gate("verify:gekko-side", len(TESTS),
                            [fault_controls.Anchor(name, "window/" + path, old)
                             for name, path, old, *_ in CONTROLS],
                            lambda: check_runner.parallel([
                                (spec[0], lambda spec=spec: control(out, env, modes[0], spec))
                                for spec in CONTROLS]), root=REPO)
    print("GEKKO SIDE CHECK PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
