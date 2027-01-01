#!/usr/bin/env python3
"""External importers of `window` (run by verify:packages). One importer type checks every
public name that hosts use, with its signature; each name `window` keeps to itself is then
referenced alone and must be refused by that name. Nothing is built or run.

Usage: check_hidden.py OUT [ROOT]. OUT receives the importers; ROOT is the tree to import.
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import check_runner

USED = '''package importer

import "gekko:window"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

used :: proc() {
	bound: proc "contextless" (view: rawptr) -> ^window.Window = window.bound_window
	point: proc(view: ^MTK.View, event: ^AK.Event) -> (f64, f64, bool) = window.event_point
	init: proc(f: ^window.Fake) = window.fake_init
	destroy: proc(f: ^window.Fake) = window.fake_destroy
	backend: proc(f: ^window.Fake) -> window.Backend = window.fake_backend
	owner: proc(b: ^window.Backend) -> ^window.Fake = window.fake_of
	note: proc(f: ^window.Fake, op: window.Fake_Op, slot: window.Slot) = window.fake_note
	complete: proc(w: ^window.Window, ok: bool) = window.fake_complete
	frame: proc(w: ^window.Window, f: ^window.Fake, id: int, now_us, interval_us: i64) -> bool = window.fake_frame
	current: proc(w: ^window.Window) -> window.Appearance = window.current_appearance
	full: proc(w: ^window.Window) -> window.Full_Screen = window.full_screen
	ask_full: proc(w: ^window.Window, want: window.Full_Screen_Request) -> window.Full_Screen_Answer = window.request_full_screen
	_, _ = full, ask_full
	run: proc(config: window.Config, hooks: window.Retained_Hooks, user: rawptr, budget_ns: i64) -> window.Retirement_Report = window.run_retained
	progress: proc(owner: window.Retirement) -> window.Retirement_Report = window.retirement_progress
	status := window.Retirement_Status.Pending
	_, _, _, _, _, _ = bound, point, init, destroy, backend, owner
	_, _, _, _, _, _, _ = note, complete, frame, current, run, progress, status
}
'''

PROBE = '''package importer

import "gekko:window"

probe :: proc() {
	_ = %s
}
'''

HIDDEN = {
    "slot_for": "window.slot_for",
    "unbind_view": "window.unbind_view",
    "imp_will_close": "window.imp_will_close",
    "full_screen_settle": "window.full_screen_settle",
    "bd_token_remove": "window.bd_token_remove",
    "bd_release_one": "window.bd_release_one",
    "gpu_record": "window.gpu_record",
    "Retained_Owner": "size_of(window.Retained_Owner)",
    "ret_run_retained": "window.ret_run_retained",
    "ret_free_owner": "window.ret_free_owner",
}


def check(folder, root, name, text):
    package = folder / name
    package.mkdir()
    (package / "importer.odin").write_text(text)
    done = subprocess.run(["odin", "check", str(package), f"-collection:gekko={root}", "-vet", "-no-entry-point"],
                          cwd=REPO, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=1800)
    (package / "check.log").write_text(done.stdout + f"--- EXIT {done.returncode} ---\n")
    return done.returncode, done.stdout


def refused(name, code, output):
    """True only when the importer failed normally with one diagnostic, and that diagnostic,
    after its location, is exactly that `window` does not export `name`. The path of the
    importer holds `name` too, so nothing before the location counts."""
    errors = [line for line in output.splitlines() if re.search(r"\bError:", line)]
    want = rf".*importer\.odin\(\d+:\d+\) Error: '{re.escape(name)}' is not exported by 'window'\s*"
    return code == 1 and len(errors) == 1 and re.fullmatch(want, errors[0]) is not None


def main(argv):
    if len(argv) not in (1, 2):
        print("usage: check_hidden.py OUT [ROOT]", file=sys.stderr)
        return 2
    folder = Path(tempfile.mkdtemp(prefix="hidden.", dir=Path(argv[0]).resolve()))
    root = Path(argv[1]).resolve() if len(argv) == 2 else REPO
    cases = {"used": USED, **{name: PROBE % reference for name, reference in HIDDEN.items()}}
    results = dict(zip(cases, check_runner.parallel([
        (name, lambda name=name, text=text: check(folder, root, name, text)) for name, text in cases.items()])))
    failed = []
    for name, (code, output) in results.items():
        errors = [line for line in output.splitlines() if re.search(r"\bError:", line)]
        if name == "used":
            if code != 0:
                failed.append(f"the public names no longer check: {errors[:3]}")
        elif code == 0:
            failed.append(f"{name} is reachable from outside window")
        elif not refused(name, code, output):
            failed.append(f"{name}: refused for another reason: {errors[:3]}")
    for line in failed:
        print(f"FAIL {line}")
    print(f"hidden names: {len(HIDDEN)} probes, {len(failed)} failures, logs in {folder}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
