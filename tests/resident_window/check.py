#!/usr/bin/env python3
"""Executable gate of the resident window lifecycle (tests/resident_window/design.md).

Run as `mise exec -- python -B tests/resident_window/check.py` from anywhere. Exit status 0 only if
every gate passed; the last line of the output is PASS or FAIL.

The native consumer is built with -define:WINDOW_HIDDEN_PRESENTATION=true: its window is never
ordered, made key or activated, and the `ordinary` scenario (regular policy, application loop) is
left out. `check.py --interactive` shows real windows, takes focus and adds `ordinary`; run it only
where that is acceptable.

Gates, in order (each failure stops the run with the name of the gate and the log path):

  tools        odin dev-2026-12, quint 0.35, lean, the local .raven/raven
  hygiene      package closure checks (deps.py), no AppKit or Metal type in the public surface of
               window/resident.odin, no NSApplication run, Lean forbidden tokens, required theorems
  lean         `.raven/raven lean prove` with its axiom audit, then the audited olean and
               `lean --run Eval.lean` on every trace
  quint        typecheck, `quint test --backend rust --out-itf` (directed runs with their own
               postconditions) and two seeded `quint run` random sets of the safe invariant
  replay       Lean, Quint (ITF) and the production decisions (window/resident_driver.odin through
               the fake backend, built with the test hooks) agree on every column of every row,
               in debug and in speed
  consumer     the native consumer (real status item, window and scene_paint) in separate fresh
               processes: milestones in order, frames before and after close, menu updates while
               closed, clean exit, Metal API validation on, memory tracking, each selected mode
  controls     each negative control first passes its baseline, then the mutated copy must fail
               with the specific diagnostic

Evidence: a unique `.raven/resident-window.XXXXXXXX` directory (logs, traces, binaries, manifest).
`summary.log` there is published atomically as `.raven/resident-window-check.log` on every outcome.
Scratch space is a private run directory under the `scripts/odin_paths.py` build root (itself
inside the evidence directory); only that run is removed. Every child runs in the foreground in its
own process group with a timeout, and is reaped before the next one starts.
"""

import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import check_modes  # noqa: E402
TESTDIR = REPO / "tests" / "resident_window"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
NATIVE_TIMEOUT = 30
HELD_TIMEOUT = 1800  # the held-window control runs to the consumer's turn budget
INTERACTIVE = "--interactive" in sys.argv[1:]
HIDDEN_DEFINE = "-define:WINDOW_HIDDEN_PRESENTATION=true"
OTHER_TIMEOUT = 900  # the Lean proof elaborates ~25 case-split preservation lemmas
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")
RANDOM_SEEDS = [20261216, 20261217]
RANDOM_TRACES = 40
RANDOM_STEPS = 60
DIRECTED_TESTS = [
    "unsolicitedEventsTest", "incompleteStartupTest",
    "openCloseReopenQuitTest", "idleQuitTest", "overrideRefusedTest", "beginRefusedTest",
    "acquireFailureTest", "initRejectedTest", "outstandingBlocksRetireTest", "staleNativeIgnoredTest",
    "callbackDepthBlocksTest", "liveWaitAndQuitDominanceTest", "serialBoundaryTest", "stoppedNeverLiveTest",
    "startupDrainFrontFailTest", "startupDrainRequestedTest", "startupOutcomesTest", "startupDrainQuitMidDrainTest",
    "quitInStoppingLatchesTest", "endedAfterQuitIgnoresRepliesTest", "endedReplyPayloadsTest",
    "maxSerialWaitCloseQuitTest", "liveOpenKeepsSessionTest", "drainingIgnoresTurnsTest",
    "requestedThenNativeCloseTest", "asyncGpuFailureLiveTest", "gpuFailureAfterCloseTest",
]
# Every operation of the model: the random corpus must contain all of them.
ALL_OPS = ["turn_wait", "turn_open", "turn_close", "turn_quit", "begin", "acquire", "init_enter", "go_live",
           "req_close", "native_close", "submit", "finish", "detach", "drain_timeout", "retire", "cleanup",
           "ended_reply", "enter_cb", "leave_cb"]
# Phase transitions the random corpus must exercise (phase codes of lifecycle.qnt).
REQUIRED_PHASE_PAIRS = [(0, 1), (1, 2), (1, 3), (2, 3), (3, 4), (4, 5), (5, 6), (6, 0), (0, 7)]
SCENARIOS = {  # milestones after `attached`, in order
    "reopen": ["open_requested", "frames_before_close", "closed_idle", "closed_event_sent",
               "menu_updated_while_closed", "frames_after_reopen", "quit_requested_live"],
    "menu_close": ["open_requested", "frames_before_close", "closed_idle", "closed_event_sent",
                   "menu_updated_while_closed", "quit_requested_idle"],
    "idle_quit": ["quit_requested_idle"],
    "rejected": ["open_requested_rejecting", "rejected_ended", "frames_after_retry", "quit_requested_live"],
    "cycles": ["cycle_1_frames", "cycle_2_frames", "cycle_3_frames", "quit_requested_idle"],
    "ordinary": ["ordinary_started", "ordinary_returned", "ordinary_guard_released"],  # no status item: no `attached`
}
# Scenarios that never draw: Metal validation banners are not required there.
NO_RENDER = {"idle_quit"}
WITNESS_KINDS = ["Window", "View", "Window_Delegate", "View_Delegate", "Menu"]
BANNER = re.compile(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ [\w.-]+\[\d+:\d+\] Metal (API|GPU) Validation Enabled")
PROTOCOL = ("MILESTONE ", "ATTEMPT ", "WITNESS ", "CONSUMER ")
COLS = ["ph", "ehi", "elo", "quit", "xf", "starts", "retires", "begun", "initE", "up", "acq", "rel", "stopped",
        "reason", "err", "ncl", "det", "out", "depth", "timed", "hc", "nc", "ended", "upd", "endR", "endE", "fx",
        "pph", "pquit", "preason", "perr", "pstarts", "pretires", "pended", "pupd", "pehi", "pelo"]
PREV = {"pph": "ph", "pquit": "quit", "preason": "reason", "perr": "err", "pstarts": "starts",
        "pretires": "retires", "pended": "ended", "pupd": "upd", "pehi": "ehi", "pelo": "elo"}
REQUIRED_THEOREMS = [
    "early_init_has_no_effect", "unsolicited_finish_has_no_effect",
    "zero_inv", "boundary_inv", "inv_step1", "inv_rowStep", "reach_inv", "open_reserves",
    "open_refused_by_backend", "open_at_max_exhausts", "quit_dominates_open", "quit_from_idle_is_done",
    "quit_from_live_stops_once", "live_wait_keeps_session", "live_close_requests_stop",
    "begin_refusal_retires", "acquire_failure_stops", "stopped_start_is_never_live", "stop_reason_is_fixed",
    "stale_event_ignored", "native_after_detach_ignored", "second_native_close_ignored",
    "submission_frozen_by_stop", "detach_only_when_stopping", "detach_refused_in_callback",
    "retire_blocked_by_outstanding", "retire_needs_detach", "timeout_never_releases", "cleanup_needs_claim",
    "cleanup_refused_in_callback", "cleanup_releases_everything", "cleanup_closes_host_iff_init",
    "no_second_native_close", "ended_delivered_once", "ended_reply_payload_ignored", "ended_quit_is_terminal",
    "done_is_absorbing", "progress_without_work", "drained_session_retires", "path_rejected_open_ends_without_live",
    "path_native_close_then_reopen", "path_terminal_quit_from_live", "path_serial_boundary",
    "ended_at_most_once", "outstanding_needs_session", "depth_needs_session",
    "quit_in_stopping_latches", "stopping_ignores_nonquit_turns", "path_quit_in_stopping",
]


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def itf_val(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


class Harness:
    def __init__(self):
        self.started = time.time()
        os.chdir(REPO)
        self.prior = None
        for name in ("resident-window-check.log", "resident-window-workflow.log"):
            old = REPO / ".raven" / name
            if old.is_file():
                # Retry discipline: read the previous outcome before replacing it.
                text = old.read_text(errors="replace")
                print(f"previous .raven/{name} (tail):", flush=True)
                print("".join(text.splitlines(True)[-12:]), flush=True)
        Path(".raven").mkdir(exist_ok=True)
        self.run_dir = Path(tempfile.mkdtemp(prefix="resident-window.", dir=".raven")).resolve()
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{lean_root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        for tool in ("odin", "quint", "lean", "otool", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        self.build_root = self.run_dir / "build-root"
        self.build_root.mkdir()
        path_env = dict(os.environ, ODIN_BUILD_ROOT=str(self.build_root))
        scratch_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True,
                                      text=True, check=True, env=path_env).stdout.strip()
        if not scratch_root or not Path(scratch_root).resolve().is_relative_to(self.run_dir):
            raise Gate(f"build root {scratch_root!r} is not inside the run directory {self.run_dir}")
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.scratch = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.scratch), TMP=str(self.scratch), TEMP=str(self.scratch),
                        ODIN_BUILD_ROOT=str(self.build_root))
        for sub in ("logs", "bin", "lean", "quint", "traces", "controls", "neg"):
            (self.run_dir / sub).mkdir()
        self.commands, self.coverage, self.notes = [], {}, {}
        self.counter = 0
        self.odin_root = None
        self.summary = open(self.run_dir / "summary.log", "w")
        self.say(f"resident window check run directory: {self.run_dir}")
        self.say(f"scratch: {self.scratch}")

    def say(self, line):
        self.summary.write(line + "\n")
        self.summary.flush()
        print(line, flush=True)

    def run(self, name, argv, timeout=OTHER_TIMEOUT, expect_fail=False, env=None, seed=None, mode=None,
            stdout_to=None, cwd=None):
        """One foreground child in its own process group; on timeout the group is killed and reaped."""
        self.counter += 1
        log = self.run_dir / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        t0 = time.time()
        timed_out = False
        proc = subprocess.Popen(argv, cwd=cwd or REPO, env=env or self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, preexec_fn=os.setpgrp)
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            out, err = proc.communicate()
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        rc = proc.returncode
        out_s, err_s = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + "\n--- STDOUT ---\n")
            f.write(out_s if stdout_to is None else f"(written to {stdout_to})\n")
            f.write("--- STDERR ---\n" + err_s)
            f.write(f"\n--- EXIT {'TIMEOUT' if timed_out else rc} after {time.time() - t0:.1f}s ---\n")
        if stdout_to is not None:
            Path(stdout_to).write_text(out_s)
        status = "timeout" if timed_out else ("signal" if rc is not None and rc < 0 else str(rc))
        self.commands.append({"name": name, "argv": argv, "seed": seed, "mode": mode, "exit": rc, "status": status,
                              "log": str(log), "expected_failure": expect_fail, "seconds": round(time.time() - t0, 2)})
        self.say(f"[{self.counter:03d}] {name}: exit={status} seed={seed} log={log}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout}s, partial log {log}")
        if rc is not None and rc < 0 and expect_fail is False:
            raise Gate(f"{name}: killed by signal {-rc}, log {log}")
        if expect_fail is not None and (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        return out_s, err_s

    def finish(self, ok, error):
        try:
            shutil.rmtree(self.scratch)
        except FileNotFoundError:
            pass
        except OSError as e:
            ok = False
            error = f"{error + '; ' if error else ''}cleanup of {self.scratch} failed: {e}"
        self.say("")
        self.say("commands:")
        for c in self.commands:
            self.say(f"  {c['name']}: argv={' '.join(c['argv'])}")
            self.say(f"    seed={c['seed']} mode={c['mode']} exit={c['status']} seconds={c['seconds']} log={c['log']}")
        self.say("coverage: " + json.dumps(self.coverage, sort_keys=True))
        self.say("notes: " + json.dumps(self.notes, sort_keys=True))
        self.say(f"RESULT {'PASS' if ok else 'FAIL'}: {error or ''}")
        self.say(f"FINAL EXIT STATUS {0 if ok else 1}")
        self.summary.close()
        manifest = {"overall_exit": 0 if ok else 1, "error": error, "commands": self.commands,
                    "coverage": self.coverage, "notes": self.notes, "evidence": str(self.run_dir)}
        (self.run_dir / "manifest.json").write_text(json.dumps(manifest, indent=1))
        tmp = REPO / ".raven" / f"resident-window-check.log.{os.getpid()}"
        shutil.copyfile(self.run_dir / "summary.log", tmp)
        os.replace(tmp, REPO / ".raven" / "resident-window-check.log")
        return ok, error


# ---- odin helpers --------------------------------------------------------------------------------------

def consumer_scenarios():
    return [s for s in SCENARIOS if INTERACTIVE or s != "ordinary"]


def consumer_extra():
    return () if INTERACTIVE else (HIDDEN_DEFINE,)


def odin_root(h):
    if h.odin_root is None:
        out, _ = h.run("odin-root", ["odin", "root"])
        h.odin_root = Path(os.path.realpath(out.strip()))
    return h.odin_root


def odin_build(pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", "build", str(pkg), "-vet", *MODES[mode], *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def fresh(path):
    path = Path(path)
    for stale in (path, Path(str(path) + ".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


def closure_dirs(h, depfile, base):
    if not Path(depfile).is_file():
        raise Gate(f"no dependency export {depfile}")
    base = Path(os.path.realpath(base))
    odin = odin_root(h)
    dirs = set()
    for src in json.loads(Path(depfile).read_text())["source_files"]:
        real = Path(os.path.realpath(src))
        if real.is_relative_to(base):
            rel = real.relative_to(base)
            if str(rel).startswith(".raven/"):
                raise Gate(f"evidence source {rel} in a build closure")
            dirs.add(str(rel.parent))
        elif not real.is_relative_to(odin):
            raise Gate(f"unexpected external source {real}")
    return dirs


def check_otool(h, binary, label):
    out, _ = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")


# ---- tools and hygiene ------------------------------------------------------------------------------------

def strip_lean_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    out, _ = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in out:
        raise Gate(f"Odin dev-2026-12 required, got {out.strip()!r}")
    raven = REPO / ".raven" / "raven"
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing .raven/raven: the coordinator must run `mise run build:raven` first")
    q, _ = h.run("quint-version", ["quint", "--version"])
    lean_v, _ = h.run("lean-version", ["lean", "--version"])
    if not q.strip().startswith("0.35"):
        raise Gate(f"Quint 0.35.x required, got {q.strip()!r}")
    h.notes["versions"] = {"odin": out.strip(), "quint": q.strip(), "lean": lean_v.strip(),
                           "python": platform.python_version(), "machine": platform.platform()}


def frame_fields():
    """The field names of window.Frame, read from the library so the check follows the type."""
    text = (REPO / "window/types.odin").read_text()
    m = re.search(r"\bFrame\s*::\s*struct\s*\{(.*?)\n\}", text, re.S)
    if not m:
        raise Gate("window.Frame not found in window/types.odin")
    fields = re.findall(r"^\s*([a-z_][a-z_0-9]*)\s*:", m.group(1), re.M)
    if not {"metrics", "command_buffer", "pass", "renderer", "sequence"} <= set(fields):
        raise Gate(f"window.Frame fields {fields} changed; update the hygiene check")
    return fields


def frame_access(sources):
    """Frame field accesses in consumer sources: the draw hook parameter is only forwarded."""
    fields = "|".join(frame_fields())
    hits = []
    for name, text in sources.items():
        code = re.sub(r"//[^\n]*", "", text)
        for m in re.finditer(rf"\b(?:f|frame|fr)\.(?:{fields})\b", code):
            hits.append(f"{name}: {m.group(0)}")
    return hits


def consumer_sources():
    return {p.name: p.read_text() for p in sorted((TESTDIR / "consumer").glob("*.odin"))
            if not p.name.endswith("_test.odin")}


def check_frame_hygiene():
    hits = frame_access(consumer_sources())
    if hits:
        raise Gate(f"consumer reads window.Frame internals: {hits}")


def control_frame_hygiene(h):
    """Negative control: the pristine consumer passes; the same text with a Frame field read fails."""
    srcs = consumer_sources()
    if frame_access(srcs):
        raise Gate("control frame hygiene: the pristine consumer already reads Frame internals")
    old = "m, ok := window.current_metrics(w)"
    if srcs["main.odin"].count(old) != 1:
        raise Gate("control frame hygiene: mutation anchor not unique")
    mutated = dict(srcs, **{"main.odin": srcs["main.odin"].replace(old, "m, ok := f.metrics, true")})
    hits = frame_access(mutated)
    if hits != ["main.odin: f.metrics"]:
        raise Gate(f"control frame hygiene: expected exactly `f.metrics`, got {hits}")
    h.coverage["control_frame_hygiene"] = "f.metrics read rejected"


def check_hygiene(h):
    check_frame_hygiene()
    public = re.sub(r"//[^\n]*", "", (REPO / "window/resident.odin").read_text())
    if re.search(r"\b(AK|MTL|MTK|CA)\.|\bgm\.|NS\.(Window|View|Application|Menu)\b|NS\.Object", public):
        raise Gate("window/resident.odin exposes a native or Metal type")
    for rel in ("window/resident.odin", "window/resident_driver.odin"):
        text = re.sub(r"//[^\n]*", "", (REPO / rel).read_text())
        if re.search(r'"run"|"runModalForWindow:"|"stop:"|runUntilDate|CFRunLoopRun', text):
            raise Gate(f"{rel} enters or stops a nested native loop")
        if re.search(r"pump_once|status_item", text):
            raise Gate(f"{rel}: the driver must never pump or know the application's event source")
    backend = (REPO / "window/backend.odin").read_text()
    if re.search(r"sharedApplication", backend[backend.index("existing_app"):][:600]):
        raise Gate("existing_app must not create the application")
    lean = strip_lean_comments((TESTDIR / "Contract.lean").read_text())
    for token in ("sorry", "axiom", "partial", "unsafe", "native_decide", "extern", "implemented_by", "csimp", "admit",
                  "opaque"):
        if re.search(rf"\b{token}\b", lean):
            raise Gate(f"Contract.lean uses forbidden `{token}`")
    if re.search(r"\bIO\b|\bdef main\b", lean):
        raise Gate("Contract.lean must stay pure")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"\btheorem {thm}\b", lean):
            raise Gate(f"Contract.lean lacks theorem {thm}")
    if "import tests.resident_window.Contract" not in (TESTDIR / "Eval.lean").read_text():
        raise Gate("Eval.lean must import tests.resident_window.Contract")
    for rel in ("lifecycle.qnt", "replay/replay_test.odin", "consumer/main.odin", "consumer/driver.odin",
                "implementation.md"):
        if not (TESTDIR / rel).is_file():
            raise Gate(f"missing tests/resident_window/{rel}")
    h.coverage["theorems_required"] = len(REQUIRED_THEOREMS)


def gate_packages(h):
    wrap = h.scratch / "wrap"
    wrap.mkdir()
    real = shutil.which("odin")
    wrapper = wrap / "odin"
    wrapper.write_text(f'#!{sys.executable}\nimport os, sys\nos.execv({real!r}, [{real!r}] + sys.argv[1:] + ["-vet"])\n')
    wrapper.chmod(0o755)
    wenv = dict(h.env, PATH=f"{wrap}{os.pathsep}{h.env.get('PATH', '')}")
    out, _ = h.run("deps-window", [sys.executable, "-B", DEPS, "window", "--require", "metal",
                                   "--forbid-tests-under", ".", "--forbid",
                                   "vendor/raven", "--forbid", "tests/resident_window", "--forbid", "status_item",
                                   "--forbid", "scene_paint"], env=wenv)
    h.notes["window_closure"] = sorted(line.strip() for line in out.splitlines() if line.strip())
    for mode in MODES:
        obj = fresh(h.run_dir / "bin" / f"window-{mode}.o")
        dep = Path(str(obj) + ".deps.json")
        h.run(f"package-window-{mode}", odin_build("window", mode, obj, dep, ["-build-mode:obj", "-no-entry-point"]),
              mode=mode)
        dirs = closure_dirs(h, dep, REPO)
        if any(d.startswith(("tests", "status_item", "scene_paint", "vendor/raven")) for d in dirs):
            raise Gate(f"window-{mode}: the shipping closure reaches {sorted(dirs)}")
        h.notes.setdefault("closures", {})[f"window-{mode}"] = sorted(dirs)


# ---- traces ------------------------------------------------------------------------------------------------

def load_itf(path):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states:
        raise Gate(f"{path}: empty trace")
    return states


def fixture_of(state):
    st = {k: itf_val(v) for k, v in state["st"].items()}
    if st["ph"] == 0 and st["ehi"] == 0 and st["elo"] == 0 and st["starts"] == 0:
        return 0
    if st["ph"] == 0 and st["ehi"] == 4294967295 and st["elo"] == 4294967294:
        return 1
    raise Gate(f"unknown initial state {st}")


def expected_rows(states):
    """The Quint side of a trace: (fixture, [(op, arg, {column: value})]). Stutter states do not step
    production, so they are not rows."""
    fix = fixture_of(states[0])
    rows = []
    for s in states[1:]:
        op = itf_val(s["op"])
        if op == "stutter":
            continue
        st = {k: itf_val(v) for k, v in s["st"].items()}
        pv = {k: itf_val(v) for k, v in s["pv"].items()}
        vals = {c: st[c] for c in COLS[:26]}
        vals["fx"] = itf_val(s["fx"])
        for p, base in PREV.items():
            vals[p] = pv[base]
        rows.append((op, int(itf_val(s["arg"])), vals))
    return fix, rows


def trace_text(traces):
    lines = []
    for name, fix, rows in traces:
        lines.append(f"T {name} {fix}")
        for op, arg, _ in rows:
            lines.append(f"R {op} {arg}")
    return "\n".join(lines) + "\n"


def parse_rows(text):
    out = []
    for line in text.splitlines():
        parts = line.split(" ")
        if len(parts) != 4 + len(COLS) or not parts[1].isdigit():
            continue
        out.append((parts[0], int(parts[1]), parts[2], int(parts[3]), dict(zip(COLS, (int(x) for x in parts[4:])))))
    return out


def compare_rows(label, got, traces, want_label):
    flat = []
    for name, fix, rows in traces:
        for i, (op, arg, vals) in enumerate(rows):
            flat.append((name, i + 1, op, arg, vals))
    if len(got) != len(flat):
        raise Gate(f"{label}: {len(got)} rows, {want_label} has {len(flat)}")
    for g, w in zip(got, flat):
        if g[:4] != w[:4]:
            raise Gate(f"{label}: row keys differ: {g[:4]} vs {w[:4]} ({want_label})")
        for col in COLS:
            if g[4][col] != w[4][col]:
                raise Gate(f"{label}: first divergent field {col} at trace {g[0]} row {g[1]} op {g[2]} arg {g[3]}: "
                           f"got {g[4][col]}, {want_label} {w[4][col]}")


# ---- lean --------------------------------------------------------------------------------------------------

def gate_lean(h):
    source, evalsrc = TESTDIR / "Contract.lean", TESTDIR / "Eval.lean"
    digests = {p: sha256(p) for p in (source, evalsrc)}
    prove_olean = h.run_dir / "lean" / "prove-olean"
    prove_olean.mkdir()
    # Raven must not see an inherited LEAN_PATH; only the final `lean --run` gets the audited olean directory.
    clean = {k: v for k, v in h.env.items() if k != "LEAN_PATH"}
    env = dict(clean, RAVEN_LEAN_OLEAN=str(prove_olean))
    out, err = h.run("lean-prove", [".raven/raven", "lean", "prove", "tests/resident_window/Contract.lean"], env=env)
    text = out + err
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", text)
    if not m or int(m.group(2)) < len(REQUIRED_THEOREMS):
        raise Gate("Lean axiom audit evidence missing or too few theorems")
    if re.search(r"(?i)\bwarning\b", text):
        raise Gate("Lean proof compiled with warnings")
    h.coverage["lean_theorems"] = int(m.group(2))
    olean = h.run_dir / "lean" / "olean"
    olean.mkdir()
    oenv = dict(clean, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".")
    h.run("lean-olean", [".raven/raven", "lean", "olean", "tests/resident_window/Contract.lean"], env=oenv)
    lenv = dict(oenv, LEAN_PATH=str(olean))
    if not (olean / "tests" / "resident_window" / "Contract.olean").is_file():
        raise Gate("the audited Contract.olean was not published")
    h.lean_env = lenv
    h.lean_digests = digests


def lean_rows(h, name, text_path):
    raw = h.run_dir / "lean" / f"{name}.raw.txt"
    h.run(f"lean-eval-{name}", ["lean", "-DwarningAsError=true", "--run", "tests/resident_window/Eval.lean", text_path],
          env=h.lean_env, stdout_to=raw)
    for path, digest in h.lean_digests.items():
        if sha256(path) != digest:
            raise Gate(f"{path.name} changed during proof")
    return parse_rows(raw.read_text())


# ---- quint -------------------------------------------------------------------------------------------------

QNT = "tests/resident_window/lifecycle.qnt"


def check_random_coverage(h, random):
    """The random corpus must visit the interesting states and transitions, not only the first few
    phases: every phase code 0-7 (Live and Retiring included), every operation, the key phase
    transitions, outstanding work that finishes and a reopen after a delivered Ended."""
    phases, pairs, ops, nonempty = set(), set(), set(), 0
    submits = finishes = reopens = 0
    for name, fix, rows in random:
        itf = [{k: itf_val(v) for k, v in s["st"].items()} for s in load_itf(h.itf_paths[name])]
        phases.update(st["ph"] for st in itf)
        pairs.update((a["ph"], b["ph"]) for a, b in zip(itf, itf[1:]) if a != b)
        if max(st["starts"] for st in itf) >= 2:
            reopens += 1
        for op, _, vals in rows:
            ops.add(op)
        nonempty += 1 if len(rows) >= 10 else 0
        for a, b in zip(itf, itf[1:]):
            if b["out"] > a["out"]:
                submits += 1
            if b["out"] < a["out"]:
                finishes += 1
    missing_ph = sorted(set(range(8)) - phases)
    missing_pairs = [p for p in REQUIRED_PHASE_PAIRS if p not in pairs]
    missing_ops = sorted(set(ALL_OPS) - ops)
    if missing_ph or missing_pairs or missing_ops or not (submits and finishes and reopens and nonempty):
        raise Gate(f"random corpus coverage: missing phases {missing_ph}, phase transitions {missing_pairs}, "
                   f"operations {missing_ops}; submissions {submits}, completions {finishes}, "
                   f"traces with a reopen {reopens}, traces of >=10 rows {nonempty}")
    h.coverage["random_traces"] = len(random)
    h.coverage["random_ops"] = len(ops)
    h.coverage["random_phases"] = sorted(phases)
    h.coverage["random_phase_transitions"] = sorted(f"{a}->{b}" for a, b in pairs)
    h.coverage["random_submissions"] = submits
    h.coverage["random_completions"] = finishes
    h.coverage["random_traces_with_reopen"] = reopens


def gate_quint(h):
    h.run("quint-typecheck", ["quint", "typecheck", QNT])
    qdir = h.run_dir / "quint"
    tdir = qdir / "directed"
    tdir.mkdir()
    h.run("quint-test-directed", ["quint", "test", QNT, "--main", "lifecycle", "--backend", "rust",
                                  "--out-itf", f"{tdir}/{{test}}.itf.json", "--max-samples", "1"])
    traces = []
    files = sorted(tdir.glob("*.itf.json"))
    h.itf_paths = {}
    for name in DIRECTED_TESTS:
        match = [f for f in files if f.name == f"{name}.itf.json"]
        if len(match) != 1:
            raise Gate(f"quint test: expected one trace for {name}, got {[f.name for f in files if name in f.name]}")
        fix, rows = expected_rows(load_itf(match[0]))
        if len(rows) < 2:
            raise Gate(f"quint test: trace of {name} has {len(rows)} rows")
        traces.append((name, fix, rows))
        h.itf_paths[name] = match[0]
    h.coverage["directed_traces"] = len(traces)
    random = []
    for seed in RANDOM_SEEDS:
        d = qdir / f"random-{seed}"
        d.mkdir()
        h.run(f"quint-random-{seed}", ["quint", "run", QNT, "--main", "lifecycle", "--backend", "rust",
                                       "--invariant", "safe", "--init", "init", "--step", "step",
                                       "--max-samples", "100", "--n-traces", str(RANDOM_TRACES),
                                       "--max-steps", str(RANDOM_STEPS), "--seed", str(seed),
                                       "--out-itf", f"{d}/{{seq}}.itf.json"], seed=seed)
        found = sorted(d.glob("*.itf.json"))
        if len(found) < RANDOM_TRACES:
            raise Gate(f"random seed {seed}: {len(found)} traces, {RANDOM_TRACES} required")
        for f in found:
            fix, rows = expected_rows(load_itf(f))
            rname = f"r{seed}x{f.stem.split('.')[0]}"
            random.append((rname, fix, rows))
            h.itf_paths[rname] = f
    check_random_coverage(h, random)
    h.notes["random_seeds"] = RANDOM_SEEDS
    return traces + random


# ---- replay ------------------------------------------------------------------------------------------------

def replay_exe(h, mode, root=None, tag="replay"):
    root = Path(root or REPO)
    exe = fresh(h.run_dir / "bin" / f"{tag}-{mode}")
    dep = Path(str(exe) + ".deps.json")
    cmd = ["odin", "build", str(root / "tests/resident_window/replay"), "-build-mode:test", "-vet", *MODES[mode],
           "-define:WINDOW_RESIDENT_TEST_HOOKS=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
           "-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_INLINE=true",
           f"-out:{exe}", "-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    h.run(f"{tag}-build-{mode}", cmd, mode=mode, cwd=root)
    return exe, dep


def run_replay(h, exe, name, paths, mode, expect_fail=False):
    """The replay runner takes the original ITF files as positional arguments (no environment manifest)."""
    return h.run(name, [exe, *paths], mode=mode, expect_fail=expect_fail, timeout=NATIVE_TIMEOUT * 4)


def check_replay_source(h):
    text = re.sub(r"//[^\n]*", "", (TESTDIR / "replay" / "replay_test.odin").read_text())
    if not text.startswith("#+test"):
        raise Gate("replay_test.odin must carry #+test")
    for needle in ('"../../../vendor/raven/quint-odin"', "q.Model(Sut)", "q.integer(", "q.replay(model", "os.args"):
        if needle not in text:
            raise Gate(f"replay_test.odin must use {needle}")
    for forbidden in ("RESIDENT_REPLAY_TRACES", "get_env", "lookup_env", "RESIDENT_REPLAY"):
        if forbidden in text:
            raise Gate(f"replay_test.odin must not read a manifest from the environment ({forbidden})")


def replay_inputs(h, traces):
    """Byte-identical copies of the original ITF files under unique names (the trace name is the file
    name up to the first dot), in corpus order."""
    d = h.run_dir / "traces" / "itf"
    d.mkdir(exist_ok=True)
    paths = []
    for name, _, _ in traces:
        src, dst = Path(h.itf_paths[name]), d / f"{name}.itf.json"
        shutil.copyfile(src, dst)
        if sha256(src) != sha256(dst):
            raise Gate(f"copy of {src} differs from the original")
        paths.append(dst)
    return paths


def mutated_itf(h, src, tag, edit=None, raw=None):
    """A malformed copy of an ITF trace under .raven: `edit` changes the parsed document, `raw` the text."""
    d = h.run_dir / "traces" / "neg"
    d.mkdir(exist_ok=True)
    dst = d / f"neg_{tag}.itf.json"
    if raw is not None:
        dst.write_text(raw(Path(src).read_text()))
    else:
        data = json.loads(Path(src).read_text())
        edit(data)
        dst.write_text(json.dumps(data))
    return dst


def big(n):
    return {"#bigint": str(n)}


def replay_negatives(h, exe, mode):
    """Malformed ITF input and bad usage must be rejected by the replay runner with the specific
    diagnostic of each defect, never by a crash or a generic failure."""
    src = h.itf_paths["openCloseReopenQuitTest"]  # no stutter rows: state index == row number

    def flip_fx(d):
        d["states"][3]["fx"] = big(int(d["states"][3]["fx"]["#bigint"]) ^ 1)

    def wrong_ph(d):
        d["states"][4]["st"]["ph"] = big(5)

    def drop_field(d):
        del d["states"][2]["st"]["upd"]

    def extra_field(d):
        d["states"][2]["st"]["bogus"] = big(0)

    def bad_bigint(d):
        d["states"][2]["st"]["ph"] = big("1x")

    def unknown_op(d):
        d["states"][3]["op"] = "bogus"

    def no_states(d):
        d["states"] = []

    def first_not_init(d):
        d["states"][0]["op"] = "stutter"

    def bad_arg(d):
        d["states"][3]["arg"] = big(-1)

    def bad_init(d):
        d["states"][0]["st"]["ehi"] = big(7)

    cases = [
        ("flip_fx", dict(edit=flip_fx), ["MISMATCH trace=neg_flip_fx row=3 op=acquire arg=0 field=fx expected=1 actual=0"]),
        ("wrong_ph", dict(edit=wrong_ph), ["MISMATCH trace=neg_wrong_ph row=4 op=acquire arg=0 field=ph expected=5 actual=1"]),
        ("drop_field", dict(edit=drop_field), ["SCHEMA row 2 of neg_drop_field: st has 25 fields"]),
        ("extra_field", dict(edit=extra_field), ["SCHEMA row 2 of neg_extra_field: st has 27 fields"]),
        ("bad_bigint", dict(edit=bad_bigint),
         ["SCHEMA row 2 of neg_bad_bigint: st.ph is missing or not an exact integer"]),
        ("unknown_op", dict(edit=unknown_op), ["action bogus"]),
        ("no_states", dict(edit=no_states), ["missing states"]),
        ("first_not_init", dict(edit=first_not_init), ["invalid row selector 0"]),
        ("bad_arg", dict(edit=bad_arg), ["SCHEMA row 3: bad op or argument"]),
        ("bad_init", dict(edit=bad_init), ["SCHEMA unknown initial state"]),
        ("truncated", dict(raw=lambda t: t[:len(t) // 2]), ["REPLAY FAILED"]),
    ]
    for tag, how, wanted in cases:
        path = mutated_itf(h, src, f"{tag}", **how)
        out, err = h.run(f"replay-neg-{tag}-{mode}", [exe, path], mode=mode, expect_fail=True, timeout=NATIVE_TIMEOUT)
        rc = h.commands[-1]["exit"]
        blob = out + err
        if rc is None or rc <= 0 or "REPLAYED traces=" in out:
            raise Gate(f"replay negative {tag}: exit {rc}, the malformed trace was not rejected")
        for needle in wanted:
            if needle not in blob:
                raise Gate(f"replay negative {tag}: missing the specific diagnostic {needle!r}; got {blob[-600:]!r}")
    for tag, argv, wanted in (("no_input", [], ["usage:", "TRACE.itf.json"]),
                              ("unknown_option", ["-help"], ["unknown option -help", "usage:"])):
        out, err = h.run(f"replay-neg-{tag}-{mode}", [exe, *argv], mode=mode, expect_fail=True, timeout=NATIVE_TIMEOUT)
        rc = h.commands[-1]["exit"]
        blob = out + err
        if rc is None or rc <= 0 or "REPLAYED traces=" in out or any(n not in blob for n in wanted):
            raise Gate(f"replay negative {tag}: exit {rc}, wanted {wanted}, got {blob[-400:]!r}")
    h.coverage[f"replay_negatives_{mode}"] = len(cases) + 2


def gate_replay(h, traces):
    text_path = h.run_dir / "traces" / "all.txt"
    text_path.write_text(trace_text(traces))
    lean = lean_rows(h, "all", text_path)
    compare_rows("lean vs quint", lean, traces, "Quint")
    h.coverage["rows_compared_lean_quint"] = len(lean)
    check_replay_source(h)
    itf_paths = replay_inputs(h, traces)
    h.replay_paths = itf_paths
    h.notes["replay_inputs"] = {p.name: sha256(p) for p in itf_paths}
    for mode in MODES:
        exe, dep = replay_exe(h, mode)
        dirs = closure_dirs(h, dep, REPO)
        if not {"window", "metal", "vendor/raven/quint-odin", "tests/resident_window/replay"} <= dirs or any(
                d.startswith(("status_item", "scene_paint")) or (d.startswith("vendor/raven")
                                                                  and d != "vendor/raven/quint-odin")
                for d in dirs):
            raise Gate(f"replay-{mode}: unexpected closure {sorted(dirs)}")
        out, err = run_replay(h, exe, f"replay-run-{mode}", itf_paths, mode)
        blob = out + err
        if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp|\bFAILED\b|MISMATCH|SCHEMA", blob):
            raise Gate(f"replay-run-{mode}: memory, skip or failure diagnostics in the log")
        m = re.search(r"REPLAYED traces=(\d+) rows=(\d+)", out)
        if not m or int(m.group(1)) != len(traces) or int(m.group(2)) != len(lean):
            raise Gate(f"replay-run-{mode}: {m.group(0) if m else 'no REPLAYED line'}, wanted {len(traces)} traces")
        got = parse_rows(out)
        compare_rows(f"production vs lean ({mode})", got, leanify(lean), "Lean")
        h.coverage[f"rows_compared_production_{mode}"] = len(got)
        replay_negatives(h, exe, mode)
    h.replay_text = text_path


def leanify(rows):
    """Groups parsed Lean rows back into the traces shape compare_rows expects."""
    out, cur, name = [], None, None
    for tr, n, op, arg, vals in rows:
        if tr != name:
            cur, name = [], tr
            out.append((tr, 0, cur))
        cur.append((op, arg, vals))
    return out


# ---- native consumer ---------------------------------------------------------------------------------------

def check_witnesses(out, scenario, admitted):
    """The native deallocation witnesses: every attached target was deallocated, with the exact
    per-open cardinality for the four window targets and positive coverage for the menu."""
    got = {}
    for ln in out.splitlines():
        m = re.fullmatch(r"WITNESS (\w+) attached=(\d+) deallocated=(\d+)", ln)
        if m:
            if m.group(1) in got:
                raise Gate(f"consumer {scenario}: duplicate witness line {ln!r}")
            got[m.group(1)] = (int(m.group(2)), int(m.group(3)))
    if sorted(got) != sorted(WITNESS_KINDS):
        raise Gate(f"consumer {scenario}: witness kinds {sorted(got)} differ from {sorted(WITNESS_KINDS)}")
    for kind, (attached, freed) in got.items():
        if attached != freed:
            raise Gate(f"consumer {scenario}: witness {kind} deallocated {freed} of {attached} attached")
        if kind == "Menu":
            if scenario != "ordinary" and attached < 1:
                raise Gate(f"consumer {scenario}: witness Menu has no positive coverage")
        elif attached != admitted:
            raise Gate(f"consumer {scenario}: witness {kind} attached {attached}, expected {admitted}")


def check_milestones(out, scenario):
    got = [ln.split(" ")[2] for ln in out.splitlines() if ln.startswith("MILESTONE ")]
    nums = [int(ln.split(" ")[1]) for ln in out.splitlines() if ln.startswith("MILESTONE ")]
    want = ([] if scenario == "ordinary" else ["attached"]) + SCENARIOS[scenario]
    if got != want or nums != list(range(1, len(want) + 1)):
        raise Gate(f"consumer {scenario}: milestones {got} differ from {want}")


def check_consumer_output(out, err, scenario):
    check_milestones(out, scenario)
    summaries = [ln for ln in out.splitlines() if ln.startswith("CONSUMER ")]
    if len(summaries) != 1 or not re.fullmatch(
            rf"CONSUMER scenario={scenario.title()} ok=true .*checks_failed=0", summaries[0]):
        raise Gate(f"consumer {scenario}: no unique passing CONSUMER line: {out[-400:]!r}")
    # The two precise startup banners are informational. Never drop a line
    # that includes an additional diagnostic or an unexpected prefix.
    diagnostics = "\n".join(line for stream in (out, err) for line in stream.splitlines()
                            if not BANNER.fullmatch(line))
    if re.search(r"(?i)memory error|leak|bad free|validation|MTL.*(error|assert)|failed assertion", diagnostics):
        raise Gate(f"consumer {scenario}: memory or Metal validation diagnostics: {diagnostics[-400:]!r}")
    # Positive evidence: a rendering process must report that Metal API validation is enabled.
    banners = [ln for stream in (out, err) for ln in stream.splitlines() if BANNER.fullmatch(ln)]
    if scenario not in NO_RENDER and not any("Metal API Validation Enabled" in ln for ln in banners):
        raise Gate(f"consumer {scenario}: missing Metal API Validation Enabled evidence")
    # Nothing else may appear on stderr; stdout carries only the protocol lines.
    stray_err = [ln for ln in err.splitlines() if ln.strip() and not BANNER.fullmatch(ln)]
    if stray_err:
        raise Gate(f"consumer {scenario}: unexpected stderr: {stray_err[:3]!r}")
    stray_out = [ln for ln in out.splitlines() if ln.strip() and not ln.startswith(PROTOCOL) and not BANNER.fullmatch(ln)]
    if stray_out:
        raise Gate(f"consumer {scenario}: unexpected stdout: {stray_out[:3]!r}")
    expected = {
        "idle_quit": [], "reopen": ["Native_Closed", "Requested"],
        "menu_close": ["Requested"], "rejected": ["Failure", "Requested"],
        "cycles": ["Native_Closed"] * 3, "ordinary": ["Native_Closed"],
    }[scenario]
    check_witnesses(out, scenario, len(expected))
    attempts = [ln for ln in out.splitlines() if ln.startswith("ATTEMPT ")]
    if len(attempts) != len(expected):
        raise Gate(f"consumer {scenario}: wrong attempt count {len(attempts)}")
    for i, (line, reason) in enumerate(zip(attempts, expected), 1):
        failed = reason == "Failure"
        failure = "Init_Rejected" if failed else "None"
        status = "false" if failed else "true"
        match = re.fullmatch(
            rf"ATTEMPT {i} failure={failure} reason={reason} submitted=(\d+) finished=(\d+) "
            rf"completed=(\d+) failed=0 settled=true ok={status} draws=(\d+)", line)
        if not match:
            raise Gate(f"consumer {scenario}: wrong lifecycle evidence: {line!r}")
        submitted, finished, completed, draws = map(int, match.groups())
        if not (submitted == finished == completed and (submitted == 0) == failed and (draws == 0) == failed):
            raise Gate(f"consumer {scenario}: unsettled GPU evidence in {line!r}")
    return len(attempts)


def gate_consumer(h):
    native_env = dict(h.env, MTL_DEBUG_LAYER="1", METAL_DEVICE_WRAPPER_TYPE="1", MTL_SHADER_VALIDATION="1")
    for mode in MODES:
        exe = fresh(h.run_dir / "bin" / f"consumer-{mode}")
        dep = Path(str(exe) + ".deps.json")
        h.run(f"consumer-build-{mode}",
              odin_build("tests/resident_window/consumer", mode, exe, dep, consumer_extra()), mode=mode)
        dirs = closure_dirs(h, dep, REPO)
        if not {"window", "status_item", "scene_paint"} <= dirs or "tests/resident_window/consumer" not in dirs:
            raise Gate(f"consumer-{mode}: closure {sorted(dirs)} lacks a public package under test")
        check_otool(h, exe, f"consumer-{mode}")
        h.consumer_exe = exe if mode == "debug" else getattr(h, "consumer_exe", exe)
        t = fresh(h.run_dir / "bin" / f"consumer-test-{mode}")
        h.run(f"consumer-test-{mode}", ["odin", "test", "tests/resident_window/consumer", "-vet", *MODES[mode],
                                         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{t}"], mode=mode)
        for scenario in consumer_scenarios():
            out, err = h.run(f"consumer-{scenario}-{mode}", [exe, "--scenario", scenario], env=native_env, mode=mode,
                             timeout=NATIVE_TIMEOUT)
            n = check_consumer_output(out, err, scenario)
            h.coverage[f"consumer_{scenario}_{mode}"] = n
            if scenario == "reopen":
                h.consumer_sample, h.consumer_sample_err = out, err
        h.coverage["consumer_presentation"] = "interactive" if INTERACTIVE else "hidden"


# ---- controls ---------------------------------------------------------------------------------------------

STAGE_SKIP = {".git", ".raven", "_apalache-out", "vendor", "node_modules"}


def stage_copy(h, name):
    dest = h.run_dir / "controls" / name
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    for child in REPO.iterdir():
        if child.name in STAGE_SKIP:
            continue
        target = dest / child.name
        if child.is_dir():
            shutil.copytree(child, target, symlinks=True, ignore=shutil.ignore_patterns("*.o", "bin"))
        elif child.is_file():
            shutil.copy2(child, target)
    (dest / "vendor").symlink_to(REPO / "vendor")
    (dest / ".raven").mkdir()
    (dest / ".raven" / "raven").symlink_to(REPO / ".raven" / "raven")
    return dest


def mutate(root, rel, old, new):
    p = Path(root) / rel
    text = p.read_text()
    if text.count(old) != 1:
        raise Gate(f"control: expected exactly one occurrence of the mutation anchor in {rel}: {old[:60]!r}")
    p.write_text(text.replace(old, new))


# Window backdrop tests also compile the IME adapter and its text and path dependencies.
REPLAY_PACKAGES = ("window", "metal", "ime", "text", "paths")


def stage_replay(h, case):
    """A fresh controls/<case> tree holding copies of the replay and its test dependencies at
    their original relative positions; vendor/ is a read-only reference to the pinned directory."""
    dest = h.run_dir / "controls" / case
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    for rel in (*REPLAY_PACKAGES, "tests/resident_window/replay"):
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        skip = ("*.o", "bin", "replay") if rel == "window" else ("*.o", "bin")
        shutil.copytree(REPO / rel, dest / rel, symlinks=True, ignore=shutil.ignore_patterns(*skip))
    (dest / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    return dest


def staged_closure(h, dep, root, label):
    """The compiled sources of a staged build, resolved canonically: the staged replay, the staged
    window/resident.odin and the staged metal package, never the checkout's window, metal or replay."""
    odin = odin_root(h)
    root_real, repo_real = Path(os.path.realpath(root)), Path(os.path.realpath(REPO))
    sources = [Path(os.path.realpath(s)) for s in json.loads(Path(dep).read_text())["source_files"]]
    for want in ("tests/resident_window/replay/replay_test.odin", "window/resident.odin", "window/resident_driver.odin"):
        if root_real / want not in sources:
            raise Gate(f"{label}: the staged {want} is not in the compiled sources")
    if not any(s.is_relative_to(root_real / "metal") for s in sources):
        raise Gate(f"{label}: the staged metal package is not in the compiled sources")
    for s in sources:
        if s.is_relative_to(root_real):
            continue
        if s.is_relative_to(odin) or s.is_relative_to(repo_real / "vendor" / "raven" / "quint-odin"):
            continue
        raise Gate(f"{label}: compiled source outside the staged tree: {s}")
    h.notes.setdefault("staged_sources", {})[label] = sorted(str(s.relative_to(root_real)) for s in sources
                                                              if s.is_relative_to(root_real))


def first_mismatch(blob):
    m = re.search(r"MISMATCH trace=(\S+) row=(\d+) op=(\S+) arg=(\d+) field=(\w+) expected=(-?\d+) actual=(-?\d+)", blob)
    return m.groups() if m else None


def control_production(h, case, rel, old, new, trace, row, field):
    """Baseline: the staged unmutated copy passes the identical directed trace. Then one unique edit of a real
    production decision is built from a fresh staged tree and replayed against the same trace: the first
    divergent field must be `field` at step `row` of `trace`."""
    root = stage_replay(h, case)
    itf = [Path(h.itf_paths[trace])]
    base_exe, base_dep = replay_exe(h, "debug", root, f"control-{case}-base")
    staged_closure(h, base_dep, root, f"{case}-baseline")
    baseline, _ = run_replay(h, base_exe, f"control-{case}-baseline", itf, "debug")
    if parse_rows(baseline) != parse_from(h.lean_all, trace) or not parse_rows(baseline):
        raise Gate(f"control {case}: the staged baseline does not reproduce the complete Lean trace {trace}")
    target = root / rel
    before = sha256(target)
    mutate(root, rel, old, new)
    after = sha256(target)
    if before == after:
        raise Gate(f"control {case}: the mutation did not change {rel}")
    exe, dep = replay_exe(h, "debug", root, f"control-{case}")
    staged_closure(h, dep, root, f"{case}-mutant")
    if sha256(exe) == sha256(base_exe):
        raise Gate(f"control {case}: the mutant executable equals the baseline")
    out, err = run_replay(h, exe, f"control-{case}-mutated", itf, "debug", expect_fail=True)
    rc = h.commands[-1]["exit"]
    if rc is None or rc <= 0:
        raise Gate(f"control {case}: the mutated replay did not fail normally (exit {rc})")
    got = first_mismatch(out + err)
    if got is None:
        raise Gate(f"control {case}: no comparator mismatch in the mutated replay: {(out + err)[-400:]!r}")
    g_trace, g_row, g_op, g_arg, g_field, g_exp, g_act = got
    if (g_trace, int(g_row), g_field) != (trace, row, field):
        raise Gate(f"control {case}: first divergence at trace {g_trace} row {g_row} field {g_field}, "
                   f"expected trace {trace} row {row} field {field}")
    h.coverage[f"control_{case}"] = f"{trace} row {row} op {g_op} field {field}: expected {g_exp}, actual {g_act}"
    h.notes.setdefault("control_mutations", {})[case] = {"file": rel, "sha256_before": before, "sha256_after": after,
                                                          "trace": trace, "row": row, "field": field}


def control_itf(h, traces):
    """A corrupted expected effect in the Quint expectation must be rejected by the comparison."""
    name, fix, rows = traces[0]
    bad = [(op, arg, dict(vals)) for op, arg, vals in rows]
    bad[2][2]["fx"] ^= 1
    compare_rows("control itf baseline", parse_from(h.lean_all, name), [(name, fix, rows)], "Quint")
    try:
        compare_rows("control itf", parse_from(h.lean_all, name), [(name, fix, bad)], "corrupted Quint")
    except Gate as e:
        if "first divergent field fx" not in str(e):
            raise Gate(f"control itf: wrong diagnostic: {e}")
        h.coverage["control_itf"] = "fx"
        return
    raise Gate("control itf: the corrupted expected effect was accepted")


def parse_from(rows, name):
    return [r for r in rows if r[0] == name]


def control_lean(h):
    root = stage_copy(h, "lean-false")
    env = dict({k: v for k, v in h.env.items() if k != "LEAN_PATH"},
               RAVEN_BUILD_ROOT=str(h.run_dir / "control-raven-builds"),
               MISE_TRUSTED_CONFIG_PATHS=os.pathsep.join(filter(None, [
                   os.environ.get("MISE_TRUSTED_CONFIG_PATHS", ""), str(root)])),
               RAVEN_LEAN_OLEAN=str(h.run_dir / "controls" / "lean-false-olean-base"))
    # The staged directory is a checkout in its own right; prepare its Raven output
    # under this run instead of using stage_copy's local executable directory.
    (root / ".raven" / "raven").unlink()
    (root / ".raven").rmdir()
    h.run("control-lean-prepare", [REPO / ".raven" / "raven", "builds", "prepare"], env=env, cwd=root)
    (root / ".raven" / "raven").symlink_to(REPO / ".raven" / "raven")
    Path(env["RAVEN_LEAN_OLEAN"]).mkdir()
    h.run("control-lean-baseline", [".raven/raven", "lean", "prove", "tests/resident_window/Contract.lean"],
          env=env, cwd=root)
    # Falsify the conclusion of an EXISTING named theorem of Contract.lean: the terminal quit path ends with
    # three delivered Ended notifications, not four.
    theorem = "path_terminal_quit_from_live"
    old, new = "(runPrims zero pathAll).ended = 3", "(runPrims zero pathAll).ended = 4"
    lean = root / "tests/resident_window/Contract.lean"
    text = lean.read_text()
    if text.count(old) != 1 or text.count(f"theorem {theorem} ") != 1:
        raise Gate("control lean: the mutation anchor is not unique in Contract.lean")
    lines = text.splitlines()
    start = next(i for i, ln in enumerate(lines) if ln.startswith(f"theorem {theorem} "))
    end = start
    while end + 1 < len(lines) and lines[end + 1].strip():
        end += 1  # the theorem is a contiguous block up to the next blank line
    first, last = start + 1, end + 1  # 1-based
    before = sha256(lean)
    lean.write_text(text.replace(old, new))
    after = sha256(lean)
    if before == after:
        raise Gate("control lean: the edit did not change Contract.lean")
    env2 = dict(env, RAVEN_LEAN_OLEAN=str(h.run_dir / "controls" / "lean-false-olean-bad"))
    Path(env2["RAVEN_LEAN_OLEAN"]).mkdir()
    out, err = h.run("control-lean-false", [".raven/raven", "lean", "prove", "tests/resident_window/Contract.lean"],
                     env=env2, cwd=root, expect_fail=True)
    diagnostic = out + err
    errors = re.findall(r"Contract\.lean:(\d+):\d+: error:", diagnostic)
    if (h.commands[-1]["exit"] != 1 or len(errors) != 1 or diagnostic.count("error:") != 1
            or not first <= int(errors[0]) <= last or not re.search(r"(?i)decide", diagnostic)):
        raise Gate(f"control lean: expected exactly one error inside theorem {theorem} (lines {first}-{last}), "
                   f"got {errors} in {diagnostic[-500:]!r}")
    h.coverage["control_lean"] = f"{theorem} rejected at line {errors[0]} (lines {first}-{last})"
    h.notes["control_lean"] = {"theorem": theorem, "sha256_before": before, "sha256_after": after}


def control_milestones(h):
    out, base_err = h.consumer_sample, h.consumer_sample_err
    check_consumer_output(out, base_err, "reopen")  # the identical passing baseline first
    banner_free = "\n".join(ln for ln in base_err.splitlines() if not BANNER.fullmatch(ln))
    witness_line = next(ln for ln in out.splitlines() if ln.startswith("WITNESS Menu "))
    # Each altered copy of the passing evidence must be rejected for its own, specific reason.
    controls = (
        ("missing attempt", "\n".join(ln for ln in out.splitlines() if not ln.startswith("ATTEMPT 1 ")), base_err,
         "wrong attempt count"),
        ("wrong close", out.replace("reason=Native_Closed", "reason=Requested"), base_err, "wrong lifecycle evidence"),
        ("GPU validation", out, base_err + "\nMetal GPU Validation Enabled: error", "memory or Metal validation diagnostics"),
        ("memory evidence", out, base_err + "\nCONSUMER memory error: 1 leaked allocations, 0 bad frees",
         "memory or Metal validation diagnostics"),
        ("missing banner", "\n".join(ln for ln in out.splitlines() if not BANNER.fullmatch(ln)), banner_free,
         "missing Metal API Validation Enabled evidence"),
        ("stray stderr", out, base_err + "\nunrelated runtime noise", "unexpected stderr"),
        ("undeallocated witness", out.replace(witness_line, re.sub(r"deallocated=\d+", "deallocated=0", witness_line)),
         base_err, "witness Menu deallocated 0 of"),
    )
    for label, altered, err, expected in controls:
        try:
            check_consumer_output(altered, err, "reopen")
        except Gate as e:
            if expected not in str(e):
                raise Gate(f"control {label}: rejected for the wrong reason (wanted {expected!r}): {e}")
            continue
        raise Gate(f"consumer accepted {label}")
    h.coverage["control_attempts"] = [c[0] for c in controls]
    lines = out.splitlines()
    idx = [i for i, ln in enumerate(lines) if ln.startswith("MILESTONE ")]
    swapped = list(lines)
    a, b = idx[2], idx[3]
    names = [lines[a].split(" ", 2)[2], lines[b].split(" ", 2)[2]]
    swapped[a] = f"MILESTONE 3 {names[1]}"
    swapped[b] = f"MILESTONE 4 {names[0]}"
    removed = [ln for i, ln in enumerate(lines) if i != idx[3]]
    for label, text in (("reordered", "\n".join(swapped)), ("removed", "\n".join(removed))):
        try:
            check_milestones(text, "reopen")
        except Gate:
            continue
        raise Gate(f"control milestones: a {label} milestone was accepted")
    h.coverage["control_milestones"] = "reorder and removal rejected"


def control_held_window(h):
    """Negative control: one retained NSWindow must keep the reopen script from passing."""
    root = stage_copy(h, "held-window")
    mutate(root, "tests/resident_window/consumer/main.odin",
           '	check(a, witness_attach(nw, .Window), "witness NSWindow")\n',
           '	check(a, witness_attach(nw, .Window), "witness NSWindow")\n	hold_object(nw)\n')
    bad = fresh(h.run_dir / "bin" / "control-held-window")
    h.run("control-held-window-build", ["odin", "build", "tests/resident_window/consumer", "-vet", "-debug", "-o:none",
                                        HIDDEN_DEFINE, f"-out:{bad}"], cwd=root)
    env = dict(h.env, MTL_DEBUG_LAYER="1", METAL_DEVICE_WRAPPER_TYPE="1", MTL_SHADER_VALIDATION="1")
    out, err = h.run("control-held-window", [bad, "--scenario", "reopen"], env=env, timeout=HELD_TIMEOUT,
                     expect_fail=True)
    for want, where in (("WITNESS Window attached=1 deallocated=0", out),
                        ("CONSUMER check failed: no window remains", err)):
        if want not in where:
            raise Gate(f"control held window: missing {want!r}")
    h.coverage["control_held_window"] = "no window remains"


def control_consumer_memory(h):
    root = stage_copy(h, "consumer-leak")
    exe = fresh(h.run_dir / "bin" / "control-consumer-base")
    h.run("control-consumer-leak-baseline-build", ["odin", "build", "tests/resident_window/consumer", "-vet", "-debug",
                                                    "-o:none", f"-out:{exe}"], cwd=root)
    env = dict(h.env, MTL_DEBUG_LAYER="1")
    out, err = h.run("control-consumer-leak-baseline", [exe, "--scenario", "idle_quit"], env=env, timeout=NATIVE_TIMEOUT)
    check_consumer_output(out, err, "idle_quit")
    mutate(root, "tests/resident_window/consumer/main.odin", "	ok := scenario_run(s)\n",
           "	ok := scenario_run(s)\n	_ = new(int)\n")
    bad = fresh(h.run_dir / "bin" / "control-consumer-leak")
    h.run("control-consumer-leak-build", ["odin", "build", "tests/resident_window/consumer", "-vet", "-debug", "-o:none",
                                          f"-out:{bad}"], cwd=root)
    out, err = h.run("control-consumer-leak", [bad, "--scenario", "idle_quit"], env=env, timeout=NATIVE_TIMEOUT,
                     expect_fail=True)
    if "memory error" not in out + err:
        raise Gate("control consumer leak: the injected leak was not reported as a memory error")
    h.coverage["control_consumer_leak"] = "memory error"


def control_visibility(h):
    neg = h.run_dir / "neg"
    common = ["-vet", "-o:none", f"-collection:gekko={REPO}"]
    ok = neg / "baseline"
    ok.mkdir()
    (ok / "main.odin").write_text('package main\n\nimport win "gekko:window"\n\nmain :: proc() {\n\t_ = win.run_resident\n'
                                  '\t_ = win.Resident_Action.Open\n}\n')
    h.run("negative-baseline", ["odin", "build", ok, *common, f"-out:{ok}/bin"])
    probes = {"res_step": "_ = win.res_step", "Driver": "d: win.Driver\n\t_ = d",
              "resident_backend": "_ = &win.resident_backend",
              "appkit_backend": "_ = &win.appkit_backend",
              "existing_app": "_ = win.existing_app",
              "ak_resident_preflight": "_ = win.ak_resident_preflight",
              "ak_resident_detach": "_ = win.ak_resident_detach",
              "ak_update": "_ = win.ak_update",
              "ak_frame_commit": "_ = win.ak_frame_commit",
              "gpu_completed": "_ = win.gpu_completed",
              "resident_test_step": "_ = win.resident_test_step", "g_run_active": "_ = &win.g_run_active",
              # The test adapter is gated: absent without the define, in production and test builds alike.
              "Resident_Harness": "x: win.Resident_Harness\n\t_ = x",
              "Resident_Observation": "x: win.Resident_Observation\n\t_ = x",
              "resident_test_reset": "_ = win.resident_test_reset",
              "resident_test_destroy": "_ = win.resident_test_destroy",
              "resident_test_observe": "_ = win.resident_test_observe",
              "WINDOW_RESIDENT_TEST_HOOKS": "_ = win.WINDOW_RESIDENT_TEST_HOOKS",
              # The hidden presentation of the consumer gate is private.
              "WINDOW_HIDDEN_PRESENTATION": "_ = win.WINDOW_HIDDEN_PRESENTATION",
              "ak_front_hidden": "_ = win.ak_front_hidden", "ak_hidden_draw": "_ = win.ak_hidden_draw"}

    def reject(label, symbol, argv):
        out, err = h.run(label, argv, expect_fail=True)
        diag = [ln for ln in (out + err).splitlines() if "rror" in ln]
        if not any(symbol in ln for ln in diag):
            raise Gate(f"{label}: no diagnostic naming {symbol}: {diag[:3]}")
        if not any(re.search(r"export|private|undeclared|not declared", ln) for ln in diag):
            raise Gate(f"{label}: not a visibility rejection: {diag[:3]}")

    # Downstream `odin test` mode (no WINDOW_RESIDENT_TEST_HOOKS define): the valid public use
    # compiles and runs first, then every gated or private symbol is rejected separately.
    tok = neg / "test-baseline"
    tok.mkdir()
    (tok / "use_test.odin").write_text('#+test\npackage main\n\nimport "core:testing"\nimport win "gekko:window"\n\n'
                                       '@(test)\nuse_public :: proc(t: ^testing.T) {\n\t_ = win.run_resident\n'
                                       '\t_ = win.Resident_Action.Open\n\ttesting.expect(t, true)\n}\n')
    h.run("negative-test-baseline", ["odin", "test", tok, *common, "-define:ODIN_TEST_THREADS=1", f"-out:{tok}/bin"])
    for symbol, body in probes.items():
        d = neg / symbol
        d.mkdir()
        (d / "main.odin").write_text(f'package main\n\nimport win "gekko:window"\n\nmain :: proc() {{\n\t{body}\n}}\n')
        reject(f"negative-{symbol}", symbol, ["odin", "build", d, *common, f"-out:{d}/bin"])
        t = neg / f"test-{symbol}"
        t.mkdir()
        body_t = body
        (t / "probe_test.odin").write_text(f'#+test\npackage main\n\nimport "core:testing"\nimport win "gekko:window"\n\n'
                                           f'@(test)\nprobe :: proc(t: ^testing.T) {{\n\t{body_t}\n\ttesting.expect(t, true)\n}}\n')
        reject(f"negative-test-{symbol}", symbol, ["odin", "test", t, *common, "-define:ODIN_TEST_THREADS=1",
                                                   f"-out:{t}/bin"])
    h.coverage["visibility_probes"] = sorted(probes)
    h.coverage["visibility_modes"] = ["build", "test"]


def gate_controls(h, traces):
    control_lean(h)
    control_itf(h, traces)
    control_production(h, "outstanding-retire", "window/resident_driver.odin",
                       "s.depth == 0 && s.ph == .Draining && s.det && s.out == 0 {",
                       "s.depth == 0 && s.ph == .Draining && s.det {", "outstandingBlocksRetireTest", 13, "ph")
    # Quit dominance: a latched quit ends in Done after Ended, whatever the reply says. The real guard
    # `if s.quit` of the Ended reply is turned off.
    control_production(h, "quit-dominance", "window/resident_driver.odin",
                       "			if s.quit {\n				s.ph = .Done\n				fx |= FX_EXIT\n			} else {\n				s.ph = .Idle",
                       "			if false {\n				s.ph = .Done\n				fx |= FX_EXIT\n			} else {\n				s.ph = .Idle",
                       "endedAfterQuitIgnoresRepliesTest", 14, "ph")
    # The Quit of a turn that observed a stop (native close during the pump) must still latch.
    control_production(h, "quit-in-stopping", "window/resident_driver.odin",
                       " || (op == .Turn_Quit && s.ph == .Stopping)", "",
                       "quitInStoppingLatchesTest", 12, "quit")
    control_production(h, "stale-native", "window/resident_driver.odin",
                       "		if a == 1 || !res_in_session(&s) || s.ncl || s.det {",
                       "		if !res_in_session(&s) || s.ncl || s.det {", "staleNativeIgnoredTest", 10, "ph")
    control_production(h, "override-refusal", "window/resident_driver.odin",
                       "				if a == 1 {\n					s.ph = .Ended\n					s.end_r = .None",
                       "				if a == 99 {\n					s.ph = .Ended\n					s.end_r = .None",
                       "overrideRefusedTest", 1, "ph")
    control_frame_hygiene(h)
    control_milestones(h)
    control_consumer_memory(h)
    control_held_window(h)
    control_visibility(h)


# ---- main --------------------------------------------------------------------------------------------------

def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        pinned = {str(p.relative_to(REPO)): sha256(p) for d in (*REPLAY_PACKAGES, "tests/resident_window", "status_item")
                  for p in (REPO / d).rglob("*") if p.is_file() and p.suffix in (".odin", ".lean", ".qnt", ".py", ".md")}
        h.notes["source_inventory_before"] = dict(pinned)
        gate_tools(h)
        check_hygiene(h)
        gate_packages(h)
        gate_lean(h)
        traces = gate_quint(h)
        gate_replay(h, traces)
        h.lean_all = lean_rows(h, "controls-base", h.replay_text)
        gate_consumer(h)
        gate_controls(h, traces)
        for rel, digest in pinned.items():
            p = REPO / rel
            if not p.is_file() or sha256(p) != digest:
                raise Gate(f"{rel} changed while the gate ran (controls must stay in private copies)")
        h.coverage["pinned_sources"] = len(pinned)
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on anything unexpected
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            ok, error = h.finish(ok, error)
            if error:
                print(f"FAIL: {error}", file=sys.stderr)
            print(f"evidence: {h.run_dir}")
            print(f"summary: {REPO / '.raven' / 'resident-window-check.log'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
