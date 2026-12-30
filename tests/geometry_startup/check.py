#!/usr/bin/env python3
"""Gate for the geometry startup portion and the Startup teardown hold.

Run as

    mise exec -- bin/raven builds run -- python -B tests/geometry_startup/check.py

from the checkout root. It needs the managed output directory (RAVEN_RUN_DIR) that
`raven builds run` provides; it writes only there and under Raven home. One PASS or FAIL line
is printed per exact check or control, every check always runs, and the exit status is
nonzero if any check failed, was skipped or produced a missing or malformed trace.

Checks, in order:
  frozen-models        window/geometry/{Geometry.lean,geometry.qnt} are unmodified
  lean-prove           bin/raven lean prove window/geometry/Geometry.lean
  quint-check          bin/raven quint check window/geometry/geometry.qnt
  itf:<name>           quint test exports the four startup traces and the race and failure
                       scripts, each with its full exact ops
  window-tests         the focused geometry_startup_* window tests and the replay pass
  replay:<name>        each exported trace (the race and failure ones up to the end of
                       their sample callout) replayed row by row through production
                       window_go_live on the fake backend (window/geometry_startup_replay_test.odin)
  control:<id>:pristine / :mutated / :restored
                       negative controls on isolated copies, never on the checkout
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import gate_verdicts  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
RAVEN = raven_output.RAVEN
LEAN_FILE = "window/geometry/Geometry.lean"
QNT_FILE = "window/geometry/geometry.qnt"
FROZEN = [LEAN_FILE, QNT_FILE]
PIN_FILE = "geometry-frozen.sha256"
TIMEOUT = 1800

COLS = ["phase", "token", "dirty", "failed", "rev", "stale", "live", "gen", "fronts", "samples",
        "resizes", "borrows", "acquisitions", "abandons", "draws", "attaches", "submitted", "negative"]
# The traces and their exact rows (op, arg). Any other shape is a failure.
TRACES = {
    "startupTest": [("init", 0), ("request", 0), ("frame", 0), ("front", 0), ("frame", 0), ("sample", 1),
                    ("notify", 0), ("frame", 0), ("resize_return", 0)],
    "stoppedFrontTest": [("init", 0), ("stop", 0), ("front", 0)],
    "stoppedSampleTest": [("init", 0), ("front", 0), ("stop", 0), ("sample", 0)],
    "stoppedInitialResizeTest": [("init", 0), ("front", 0), ("sample", 1), ("stop", 0), ("resize_return", 0)],
    "raceTest": [("init", 0), ("front", 0), ("notify", 0), ("sample", 1), ("frame", 0), ("renderer_return", 0),
                 ("drawable_return", 1), ("abandon_return", 0), ("resize_return", 0), ("retry", 0),
                 ("renderer_return", 0), ("drawable_return", 1)],
    "failureTest": [("init", 0), ("front", 0), ("notify", 0), ("sample", 0), ("frame", 0)],
}
# Scripts that run past startup: only their rows up to the end of the sample callout are replayed.
PREFIX = {"raceTest": 4, "failureTest": 4}


def replayed_rows(name):
    return PREFIX.get(name, len(TRACES[name]))
# Window tests that must exist and run (scanned from the test files, never silently shorter).
REQUIRED_TESTS = [
    "geometry_startup_front_defers_nested_frame",
    "geometry_startup_front_invalidation_defers_nested_frame",
    "geometry_startup_reentry_each_callout",
    "geometry_startup_capture_drawable_stays_blocked",
    "geometry_startup_health_tick_and_dispatch_end_are_held",
    "geometry_startup_stop_from_each_callout",
    "geometry_startup_raced_sample_is_dropped",
    "geometry_startup_invalid_sample_fails_cleanly",
    "geometry_startup_go_live_is_guarded_against_reentry",
    "geometry_startup_resident_entry_holds_teardown",
    "geometry_startup_retained_entry_holds_teardown",
    "geometry_startup_replay",
    "geometry_startup_control_frame_cycle_guard",
    "geometry_startup_control_callback_active_guard",
    "geometry_startup_control_publish_raced_sample",
]
TEST_FILES = ["window/geometry_startup_test.odin", "window/geometry_startup_replay_test.odin"]
# Negative controls: (id, file, exact old text, new text, focused test). Each focused test is finite
# and asserts one invariant with a `CONTROL <id>: field=value` diagnostic before any GPU drain,
# resident turn or other cleanup. Controls never run the resident or retained tests.
CONTROLS = [
    ("frame-cycle-guard", "window/session.odin",
     "if !deliverable(w) || w.startup_frame_guard || (w.config.capture_drawable && !w.loop_ever) {",
     "if !deliverable(w) || (w.config.capture_drawable && !w.loop_ever) {",
     "geometry_startup_control_frame_cycle_guard"),
    ("callback-active-guard", "window/session.odin",
     "return w.depth > 0 || w.startup_frame_guard",
     "return w.depth > 0",
     "geometry_startup_control_callback_active_guard"),
    ("publish-raced-sample", "window/session.odin",
     "if w.startup_invalidations != inv0 {",
     "if w.startup_invalidations != inv0 && false {",
     "geometry_startup_control_publish_raced_sample"),
]
# Process limits, not deadlines of the behaviour under test: a loaded machine compiles slowly.
BUILD_TIMEOUT = 1800
TEST_TIMEOUT = 1800
# Every test binary of this driver, pristine or mutated.
BUILD_FLAGS = ["-vet", "-o:none", "-build-mode:test", "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]

results = []  # (name, ok, detail)
logs = []
state = {"run_dir": None, "counter": 0}


def rel(path):
    p = Path(path)
    run = state["run_dir"]
    try:
        return str(p.resolve())
    except (ValueError, AttributeError):
        pass
    try:
        return str(p.resolve().relative_to(REPO))
    except ValueError:
        return p.name


def report(name, ok, detail=""):
    results.append((name, ok, detail))
    line = ("PASS " if ok else "FAIL ") + name
    if detail:
        line += ": " + detail
    print(line, flush=True)


def run(name, argv, cwd=None, env=None, timeout=TIMEOUT):
    """One foreground child in its own process group; the full output goes to a log in the managed
    run directory. On timeout the whole group is killed and the group is swept on every exit, so
    no grandchild (the odin test binary) outlives the check. rc is 124 on timeout, 128+signal when
    the child died of a signal, 127 when it could not start."""
    state["counter"] += 1
    log = state["run_dir"] / "logs" / f"{state['counter']:03d}-{re.sub(r'[^A-Za-z0-9_.-]', '_', name)}.log"
    argv = [str(a) for a in argv]
    out = ""
    try:
        p = subprocess.Popen(argv, cwd=cwd or REPO, env=env or os.environ, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, start_new_session=True)
    except OSError as e:
        rc, out = 127, str(e)
    else:
        try:
            out, _ = p.communicate(timeout=timeout)
            rc = p.returncode
            if rc < 0:
                rc = 128 - rc
        except subprocess.TimeoutExpired:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            out, _ = p.communicate()
            rc, out = 124, (out or "") + f"\ntimeout after {timeout}s, process group killed"
        finally:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
    out = out or ""
    log.write_text(f"$ {' '.join(Path(a).name if a.startswith('/') else a for a in argv)}\n{out}\n--- EXIT {rc} ---\n")
    logs.append(rel(log))
    return rc, out, log


def sha256(path):
    import hashlib
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


# ---- frozen models -------------------------------------------------------------------

def check_frozen():
    for f in FROZEN:
        if not (REPO / f).is_file():
            report("frozen-models", False, f"missing {f}")
            return
    tracked = subprocess.run(["git", "ls-files", "--error-unmatch", "--", *FROZEN], cwd=REPO,
                             capture_output=True, text=True).returncode == 0
    if tracked:
        rc = subprocess.run(["git", "diff", "--quiet", "HEAD", "--", *FROZEN], cwd=REPO).returncode
        report("frozen-models", rc == 0, "tracked content compared with HEAD" if rc == 0 else "differs from HEAD")
        return
    # Untracked models: compare with the digests recorded under Raven home at the first run.
    digests = {f: sha256(REPO / f) for f in FROZEN}
    pin_file = raven_output.home() / PIN_FILE
    if pin_file.is_file():
        pinned = dict(line.split("  ", 1)[::-1] for line in pin_file.read_text().splitlines() if "  " in line)
        bad = [f for f in FROZEN if pinned.get(f) != digests[f]]
        report("frozen-models", not bad, "unmodified against recorded digests" if not bad else f"changed: {bad}")
    else:
        pin_file.write_text("".join(f"{digests[f]}  {f}\n" for f in FROZEN))
        report("frozen-models", True, "untracked: digests recorded now (first run, no earlier baseline to compare)")


# ---- ITF export -----------------------------------------------------------------------

# The columns the model declares as bool; every other column and each row argument is an integer.
BOOL_COLS = {"dirty", "failed", "stale", "live"}
DECIMAL = re.compile(r"-?(0|[1-9][0-9]*)")


def itf_int(v, where):
    """A JSON integer or an ITF tagged decimal string. Nothing else is converted."""
    if type(v) is int:  # not bool, which is a subclass
        return v
    if isinstance(v, dict) and set(v) == {"#bigint"} and isinstance(v["#bigint"], str) \
            and DECIMAL.fullmatch(v["#bigint"]):
        return int(v["#bigint"])
    raise ValueError(f"{where}: not an integer: {v!r}")


def itf_bool(v, where):
    if type(v) is bool:
        return int(v)
    raise ValueError(f"{where}: not a bool: {v!r}")


def load_rows(path, name):
    doc = json.loads(Path(path).read_text())
    states = doc.get("states", [])
    while states and states[0].get("op", "") != "init":
        states = states[1:]  # a pre-init state carries no row
    want = TRACES[name]
    if len(states) != len(want):
        raise ValueError(f"{name}: {len(states)} rows, expected {len(want)}")
    rows = []
    for i, (st, (op, arg)) in enumerate(zip(states, want)):
        got = (st["op"], itf_int(st["arg"], f"{name} row {i} arg"))
        if got != (op, arg):
            raise ValueError(f"{name} row {i}: {got}, expected {(op, arg)}")
        s = st["s"]
        vals = [(itf_bool if c in BOOL_COLS else itf_int)(s[c], f"{name} row {i} {c}") for c in COLS]
        rows.append((op, arg, vals))
    return rows


def export_traces(out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    quint = shutil.which("quint")
    if quint is None:
        for n in TRACES:
            report(f"itf:{n}", False, "quint not found on PATH")
        return None
    rc, out, _ = run("quint-test-itf", [quint, "test", QNT_FILE, "--main", "geometry", "--backend", "rust",
                                         "--out-itf", f"{out_dir}/{{test}}.itf.json", "--max-samples", "1"])
    rows_by_name = {}
    for n in TRACES:
        files = sorted(out_dir.glob(f"{n}.itf.json"))
        if rc != 0:
            report(f"itf:{n}", False, "quint test failed")
        elif len(files) != 1 or files[0].stat().st_size == 0:
            report(f"itf:{n}", False, f"expected one non-empty trace, found {len(files)}")
        else:
            try:
                rows_by_name[n] = load_rows(files[0], n)[:replayed_rows(n)]
                report(f"itf:{n}", True, f"{len(rows_by_name[n])} rows")
            except (ValueError, KeyError, json.JSONDecodeError) as e:
                report(f"itf:{n}", False, str(e))
    if len(rows_by_name) != len(TRACES):
        return None
    text = []
    for n in TRACES:
        text.append(f"trace {n} {len(rows_by_name[n])}")
        for op, arg, vals in rows_by_name[n]:
            text.append(f"row {op} {arg} " + " ".join(str(v) for v in vals))
    rows_file = out_dir / "rows.txt"
    rows_file.write_text("\n".join(text) + "\n")
    return rows_file


# ---- window tests -----------------------------------------------------------------------

def test_names():
    found = []
    for tf in TEST_FILES:
        p = REPO / tf
        if p.is_file():
            found += re.findall(r"@\(test\)\s*\n(\w+)\s*::", p.read_text())
    return found


def odin_build(name, root, out):
    """Compile the window test binary of the sources under `root`. Nothing runs."""
    out.unlink(missing_ok=True)  # a failed build must never leave an earlier binary to run
    return run(name, ["odin", "build", "window", *BUILD_FLAGS, f"-out:{out}"], cwd=root, timeout=BUILD_TIMEOUT)


def odin_select(name, root, binary, names, rows_file):
    """Run exactly `names` of a built binary."""
    env = dict(os.environ)
    if rows_file is not None:
        env["GEKKO_GEOMETRY_TRACES"] = str(rows_file)
    else:
        env.pop("GEKKO_GEOMETRY_TRACES", None)
    argv = gate_verdicts.selection_argv(binary, "window", names)
    rc, out, log = run(name, argv, cwd=root, env=env, timeout=TEST_TIMEOUT)
    if rc == 0:
        try:
            gate_verdicts.tests_ran(out, names)
        except gate_verdicts.Reject as e:
            rc, out = 1, f"{out}\n{e}"
    return rc, out, log


def sources(root):
    """Digest of every source the window binary of `root` is compiled from."""
    return {str(p.relative_to(root)): sha256(p) for d in odin_closure() for p in sorted((root / d).rglob("*"))
            if p.is_file() and not {".raven", ".git", "_apalache-out"} & set(p.relative_to(root).parts)}


def finished_count(out):
    m = re.search(r"Finished (\d+) tests?", out)
    return int(m.group(1)) if m else None


COMPILE_ERROR = re.compile(r"\)\s*(Syntax )?Error:")


def replay_lines(out):
    return {m.group(1): (int(m.group(2)), m.group(3))
            for m in re.finditer(r"GEOMETRY_REPLAY (\w+) rows=(\d+) (PASS|FAIL)", out)}


def check_window_tests(rows_file, pristine):
    names = test_names()
    missing = [n for n in REQUIRED_TESTS if n not in names]
    if missing:
        report("window-tests", False, f"missing tests {missing}")
        report_replay_missing("tests are missing")
        return
    if rows_file is None:
        report("window-tests", False, "no traces to replay, replay test would be skipped")
        report_replay_missing("no traces")
        return
    rc, out, log = pristine.built
    if rc == 0:
        rc, out, log = odin_select("window-tests", REPO, pristine.binary, names, rows_file)
    n = finished_count(out)
    ok = rc == 0 and n == len(names) and not COMPILE_ERROR.search(out)
    report("window-tests", ok, f"{n} of {len(names)} tests finished, exit {rc}, log {rel(log)}")
    lines = replay_lines(out)
    for name in TRACES:
        got = lines.get(name)
        want_rows = replayed_rows(name)
        report(f"replay:{name}", rc == 0 and got == (want_rows, "PASS"),
               f"{got[0]} rows {got[1]}" if got else "no replay line (trace missing or not run)")


def report_replay_missing(why):
    for name in TRACES:
        report(f"replay:{name}", False, why)


# ---- negative controls -------------------------------------------------------------------

def odin_closure(start="window"):
    seen, todo = set(), [start]
    root = REPO.resolve()
    while todo:
        d = todo.pop()
        if d in seen:
            continue
        seen.add(d)
        for f in (REPO / d).rglob("*.odin"):
            for m in re.finditer(r'"(\.{1,2}/[^"]*)"', f.read_text(errors="replace")):
                try:
                    top = (f.parent / m.group(1)).resolve().relative_to(root).parts[0]
                except (ValueError, IndexError):
                    continue
                if top not in seen and (REPO / top).is_dir():
                    todo.append(top)
    return sorted(seen)


def make_copy(dest):
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    for d in odin_closure():
        shutil.copytree(REPO / d, dest / d, ignore=shutil.ignore_patterns(".raven", ".git", "_apalache-out"))
    return dest


FINISHED_LINE = re.compile(r"Finished 1 test in [^\n]*")


def control_clean(rc, out):
    """The focused test ran alone and passed: exit 0, one test finished, none failed."""
    m = FINISHED_LINE.search(out)
    return (rc == 0 and m is not None and "failed" not in m.group(0) and not COMPILE_ERROR.search(out)
            and "CONTROL " not in out)


def control_failure(cid, test, rc, out):
    """The `field=value` evidence when, and only when, the focused test failed by its own assertion.
    Timeouts, signals, start failures, compile errors, a missing test and unrelated failures
    all return None."""
    if rc <= 0 or rc >= 124:
        return None
    m = FINISHED_LINE.search(out)
    if m is None or "failed" not in m.group(0) or COMPILE_ERROR.search(out):
        return None
    d = re.search(r"\[ERROR\][^\n]*\[geometry_startup_test\.odin:\d+:" + re.escape(test) + r"\(\)\] CONTROL "
                  + re.escape(cid) + r": (\w+=\S+)", out)
    return d.group(1) if d else None


class Pristine:
    """The one binary of the unaltered checkout, and the source digests it was compiled from."""

    def __init__(self, bin_dir):
        self.binary = bin_dir / "geometry-startup-test"
        self.sources = sources(REPO)
        self.built = odin_build("build-pristine", REPO, self.binary)


def run_control(cid, relfile, old, new, test, rows_file, ctl_dir, pristine):
    names = test_names()
    if rows_file is None or any(n not in names for n in REQUIRED_TESTS):
        for phase in ("pristine", "mutated", "restored"):
            report(f"control:{cid}:{phase}", False, "no traces or tests to run the control")
        return
    root = make_copy(ctl_dir / cid)
    target = root / relfile
    original = target.read_text()
    bin_dir = ctl_dir / "bin"
    bin_dir.mkdir(exist_ok=True)

    def reused(label):
        """The pristine binary, only for a tree whose bytes equal the ones it was built from."""
        if pristine.built[0] != 0:
            return pristine.built
        if sources(root) != pristine.sources:
            return 1, "the copy differs from the sources of the pristine binary", ctl_dir / cid
        return odin_select(f"control-{cid}-{label}", root, pristine.binary, [test], rows_file)

    def mutant():
        binary = bin_dir / f"mutant-{cid}"
        built = odin_build(f"control-{cid}-build", root, binary)
        return built if built[0] != 0 else odin_select(f"control-{cid}-mutated", root, binary, [test], rows_file)

    rc, out, log = reused("pristine")
    report(f"control:{cid}:pristine", control_clean(rc, out), f"{test} exit {rc}, log {rel(log)}")
    if original.count(old) != 1:
        report(f"control:{cid}:mutated", False, f"mutation target found {original.count(old)} times in {relfile}")
        report(f"control:{cid}:restored", False, "mutation was not applied")
        return
    try:
        target.write_text(original.replace(old, new))
        rc, out, log = mutant()
    finally:
        target.write_text(original)
    field = control_failure(cid, test, rc, out)
    report(f"control:{cid}:mutated", field is not None,
           f"{test} failed its assertion as expected ({field}), exit {rc}, log {rel(log)}" if field
           else f"{test} must exit nonzero with a `CONTROL {cid}: field=value` assertion diagnostic "
                f"(timeouts, signals, compile errors, unrelated failures do not count); exit {rc}, log {rel(log)}")
    rc, out, log = reused("restored")
    report(f"control:{cid}:restored", control_clean(rc, out), f"{test} exit {rc}, log {rel(log)}")


# ---- main --------------------------------------------------------------------------------

def main():
    os.chdir(REPO)
    hint = os.environ.get("RAVEN_RUN_DIR", "")
    if not hint or not Path(hint).is_dir():
        print("FAIL managed-output: run under `bin/raven builds run --` (RAVEN_RUN_DIR is not set)")
        return 1
    state["run_dir"] = Path(hint)
    for sub in ("logs", "traces", "controls", "bin"):
        (state["run_dir"] / sub).mkdir(exist_ok=True)
    print(f"geometry startup check, output {rel(state['run_dir'])}")
    if not RAVEN.is_file():
        report("raven-cli", False, "bin/raven is missing (mise run build:raven)")
    else:
        report("raven-cli", True)
    check_frozen()
    if RAVEN.is_file():
        rc, out, log = run("lean-prove", [RAVEN, "lean", "prove", LEAN_FILE])
        report("lean-prove", rc == 0, f"exit {rc}, log {rel(log)}")
        rc, out, log = run("quint-check", [RAVEN, "quint", "check", QNT_FILE])
        report("quint-check", rc == 0, f"exit {rc}, log {rel(log)}")
    else:
        report("lean-prove", False, "no raven CLI")
        report("quint-check", False, "no raven CLI")
    rows_file = export_traces(state["run_dir"] / "traces")
    pristine = Pristine(state["run_dir"] / "bin")
    check_window_tests(rows_file, pristine)
    for cid, relfile, old, new, test in CONTROLS:
        run_control(cid, relfile, old, new, test, rows_file, state["run_dir"] / "controls", pristine)
    failed = [n for n, ok, _ in results if not ok]
    expected = 3 + 1 + len(TRACES) + 1 + len(TRACES) + 3 * len(CONTROLS)
    if len(results) != expected:
        print(f"FAIL check-count: {len(results)} results, expected {expected}")
        failed.append("check-count")
    summary = state["run_dir"] / "summary.txt"
    summary.write_text("".join(("PASS " if ok else "FAIL ") + n + (": " + d if d else "") + "\n"
                               for n, ok, d in results))
    print(f"{'FAIL' if failed else 'PASS'} geometry startup: {len(results) - len(failed)} of {len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
