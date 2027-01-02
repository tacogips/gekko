#!/usr/bin/env python3
"""Fail-closed acceptance gate of Config.unattended (impl-plans/gekko-background/design.md).

Run from the repository root, in the foreground, through mise so the pinned tools are on PATH:

    mise run --jobs 1 verify:unattended-window

Gates, in order (missing evidence is a failure, never a skip):

  tools        odin dev-2026-12, quint, lean and the local bin/raven
  hygiene      forbidden desktop-affecting calls absent from the unattended sources, consumer free of
               launchers and permission helpers, required Lean theorems, no machine-specific path
  unit         the windowless unattended tests of the window package, each selected mode
  lean         source theorem inventory and handoff to verify:formal
  quint        directed witnesses with their own postconditions and seeded random traces
  replay       Quint ITF rows replayed through the PRODUCTION decisions of window/unattended.odin by a
               separate consumer, every column compared per row, each selected mode
  native       the importing native consumer in fresh processes, each selected mode, with
               MTL_DEBUG_LAYER=1 and validation: sequences, invalid configurations, singleton, injected
               failure with clean reuse, the five-second stall bound, one refused reading that prints
               its facts and one accepted reading with the policy set to Prohibited,
               and two concurrent five-second load sessions without a refusal
  controls     a false Lean theorem and an ITF trace with one flipped front expectation must fail,
               the latter at its row and field, after the unflipped trace passed; ten source mutations of
               the process-facts reading and decisions must each fail exactly the named tests (two workers)

Every child is a direct, supervised child with a timeout (60 s per native process, ten minutes for
the whole task). Evidence (argv, exit status, timeout, complete log) lives in a unique
`unattended-window.XXXXXXXX` directory under Raven home; its `summary.log` is published as
`unattended-window-check.log` in Raven home on every outcome. Scratch space is under the supplied TMPDIR
(otherwise the scripts/odin_paths.py build root). Nothing is deleted here; the coordinator owns
cleanup. No terminal emulator, launcher, activation helper, accessibility permission or settings
change is involved.
"""

import json
import os
import re
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "scripts"))
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[2]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import fault_controls
import check_runner
import raven_output
TESTS = REPO / "tests" / "unattended_window"
MODES = dict(check_modes.select(("checked", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
MEM = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
NATIVE_TIMEOUT = 60
OTHER_TIMEOUT = shared_build.CHILD_SECONDS
TASK_LIMIT = 4 * shared_build.CHILD_SECONDS
QUINT_SEED = 20261221
QUINT_TRACES = 60
QUINT_STEPS = 24

UNIT_TESTS = [
    "unattended_model_matches_fake_session",
    "unattended_invalid_combinations_are_bad_config", "unattended_run_rejects_caller_backend_before_appkit",
    "unattended_text_client_keeps_ordinary_validation", "unattended_singleton_decisions",
    "unattended_turn_decisions", "unattended_stall_bound", "unattended_release_barrier",
    "unattended_path_selection_is_final", "unattended_fake_session_never_fronts",
    "retained_independent_late_worker_start_ok", "retained_independent_late_worker_start_gpu_error",
    "resident_quit_mid_drain_reuses_the_clock", "resident_quit_watchdog_is_reported",
    "resident_quit_refused_completer_settles_once",
    "unattended_model_stop_with_debt_blocks_cleanup", "unattended_model_stall_fails_never_closes_cleanly",
    "unattended_service_eligibility_exclusions", "unattended_service_model_polls_make_no_progress",
    "unattended_service_polling_then_stall",
    "geometry_startup_replay",
    "retained_independent_concurrent_worker_last_access",
    "retained_independent_concurrent_worker_gpu_error_discharge",
    "unattended_facts_created_truth_table",
    "unattended_facts_truth_table", "unattended_facts_singleton_stays_strict",
    "unattended_facts_come_from_one_reading",
]
REQUIRED_THEOREMS = [
    "draw_sound", "waiting_never_draws", "reentry_never_draws", "stopped_exits", "stall_beats_draw",
    "clean_request_dropped", "single_reuse_is_inert", "single_fresh_creates", "single_running_is_nested",
    "debt_blocks_release", "active_blocks_release", "release_needs_draining", "inv_init", "inv_request",
    "inv_complete", "inv_close", "inv_unwind", "inv_cleanup", "inv_stall", "inv_turn", "stop_absorbing",
    "stall_stops_without_close", "debt_refuses_cleanup", "cleanup_once", "stop_in_draw_abandons",
    "commit_counts_once", "deferral_waits",
    "service_iff", "service_ready_delivers", "service_no_recursion", "service_suppressed", "inv_service",
    "service_poll_is_noop", "service_stopped_noop", "service_no_progress", "service_request_wakes",
    "service_close_blocks_draw",
]
# Calls that order, front, activate, focus, run the application loop or inject events. None may appear
# in the code the unattended mode owns. `unattended_darwin.odin` is the backend of the mode.
FORBIDDEN_CALLS = [
    "makeKeyAndOrderFront", "orderFront", "orderFrontRegardless", "makeKeyWindow", "makeMainWindow",
    "makeFirstResponder", "activateIgnoringOtherApps", "activate(", '"activate"', "unhide", "deminiaturize",
    "setNeedsDisplay", "postEvent", "otherEventWithType", "finishLaunching", "sendEvent", "stop(nil)",
    "->run()", "setActivationPolicy(.Regular", "NSTask", "NSWorkspace", "posix_spawn", "popen", "system(",
]
CONSUMER_FORBIDDEN = [
    "Terminal", "Ghostty", '.command"', "osascript", "AXIsProcessTrusted", "NSWorkspace", "NSTask",
    "posix_spawn", "popen", "system(", "core:os/os2", "launchctl", "defaults write", "tccutil",
    "CGEventPost", "activateIgnoringOtherApps", "makeKeyAndOrderFront", "orderFront", "setActivationPolicy:\", NS.Integer(0",
]


class Gate(Exception):
    pass


rel_to_repo = raven_output.within


def itf_int(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        self.evidence = raven_output.fresh("unattended-window.")
        self.logs = self.evidence / "logs"
        self.bin = self.evidence / "bin"
        self.logs.mkdir()
        self.bin.mkdir()
        self.summary = []
        self.notes = {}
        self.builds = shared_build.Builds()
        check_tools.use_pinned_lean(REPO, os.environ)
        for tool in ("odin", "quint", "lean", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        if not (raven_output.RAVEN).is_file():
            raise Gate("missing bin/raven (run mise run build:raven)")
        base = os.environ.get("TMPDIR")
        if not base or not Path(base).is_dir():
            base = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True,
                                  check=True).stdout.strip()
            Path(base).mkdir(parents=True, exist_ok=True)
        self.scratch = Path(tempfile.mkdtemp(prefix="unattended.", dir=base)).resolve()
        self.home = self.scratch / "home"
        self.tmp = self.scratch / "tmp"
        self.home.mkdir()
        self.tmp.mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))
        self.native_env = dict(self.env, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), MTL_DEBUG_LAYER="1")
        self.count = 0
        self.lock = threading.Lock()

    def note(self, line):
        self.summary.append(line)
        print(line, flush=True)

    def run(self, name, argv, env=None, timeout=OTHER_TIMEOUT, expect_fail=False, stdout_to=None, cwd=None):
        if not expect_fail:
            argv = odin_build.shared(argv, cwd or REPO)
        remaining = TASK_LIMIT - (time.time() - self.started)
        if remaining <= 0:
            raise Gate(f"{name}: the {TASK_LIMIT}s task limit is exhausted")
        timeout = min(timeout, remaining)
        with self.lock:
            self.count += 1
            number = self.count
        log = self.logs / f"{number:03d}-{name}.log"
        start = time.time()
        proc = subprocess.Popen(argv, cwd=cwd or REPO, env=env or self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, start_new_session=True)
        try:
            so, se = proc.communicate(timeout=timeout)
            status, timed_out = proc.returncode, False
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            so, se = proc.communicate()
            status, timed_out = -9, True
        with open(log, "wb") as out:
            out.write(f"argv: {argv}\nexit: {status}\ntimeout: {timeout:.0f} timed_out: {timed_out}\n".encode())
            out.write(b"--- stdout ---\n" + so + b"\n--- stderr ---\n" + se)
        if stdout_to is not None:
            Path(stdout_to).write_bytes(so)
        rel = rel_to_repo(log)
        self.last_exit = status
        self.note(f"{'ok  ' if (status == 0) != expect_fail else 'FAIL'} {name} exit={status} "
                  f"{time.time() - start:.1f}s log={rel}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout:.0f}s (log {rel})")
        if (status == 0) == expect_fail:
            raise Gate(f"{name}: {'unexpected success' if expect_fail else 'failed'} (exit {status}, log {rel})")
        return so.decode(errors="replace"), se.decode(errors="replace")

    def build(self, name, pkg, out, mode, extra=()):
        return self.run(f"build-{name}-{mode}", ["odin", "build", pkg, "-vet", *MODES[mode], *extra,
                                                  f"-out:{out}"])


def gate_tools(h):
    out, _ = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in out:
        raise Gate(f"odin version is not dev-2026-12: {out.strip()}")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_hygiene(h):
    for name in ("unattended.odin", "unattended_darwin.odin", "unattended_observe.odin", "unattended_facts.odin"):
        text = (REPO / "window" / name).read_text()
        for token in FORBIDDEN_CALLS:
            if token in text:
                raise Gate(f"window/{name}: forbidden call {token!r}")
        if re.search(r"/(?:tmp|private|Users|Volumes)/", text):
            raise Gate(f"window/{name}: machine-specific absolute path")
    if (REPO / "window" / "unattended_observe.odin").read_text().count('"activationPolicy"') != 1:
        raise Gate("the observation must ask for the activation policy once")
    backend = (REPO / "window" / "unattended_darwin.odin").read_text()
    if backend.count("unattended_forbidden_hit()") < 1 or "ak_unattended_front" not in backend:
        raise Gate("the forbidden front entry is not instrumented")
    if "unattended_service_eligible(si)" not in backend or "ak_unattended_deliver(w)" not in backend:
        raise Gate("the unattended loop does not deliver the service hook through the eligibility decision")
    if "unattended_service" not in (REPO / "window" / "types.odin").read_text():
        raise Gate("Hooks.unattended_service is missing")
    session = (REPO / "window" / "session.odin").read_text()
    if "!w.config.unattended && !w.b.front(" not in session:
        raise Gate("window_go_live does not skip the front call in the unattended mode")
    for path in sorted((TESTS / "consumer").rglob("*.odin")):
        text = path.read_text()
        for token in CONSUMER_FORBIDDEN:
            if token in text:
                raise Gate(f"{path.relative_to(REPO)}: forbidden token {token!r}")
    for name in ("Contract.lean", "lifecycle.qnt", "replay/main.odin", "consumer/main.odin"):
        if not (TESTS / name).is_file():
            raise Gate(f"missing {name}")
    lean = (TESTS / "Contract.lean").read_text()
    for banned in ("sorry", "axiom ", "native_decide", "unsafe", "implemented_by"):
        if banned in lean:
            raise Gate(f"Contract.lean uses {banned!r}")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"^theorem {thm}\b", lean, re.M):
            raise Gate(f"required theorem missing: {thm}")
    gate_verdicts.publication_audit((REPO / "window" / "frame.odin").read_text(),
                                    (REPO / "window" / "retained_independent_test.odin").read_text(),
                                    gate_verdicts.RETAINED_WORKERS)
    h.note("ok   hygiene")


def window_test_binary(h, root, mode, label):
    """The window test binary of `root`; equal sources and flags share one build."""
    flags = ["-vet", *MODES[mode], *MEM, "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1"]

    def build():
        binary = f"{h.bin}/{label}"
        package = "window" if root == REPO else root / "window"
        h.run(f"build-{label}", ["odin", "build", package, "-build-mode:test", *flags, f"-out:{binary}"])
        return binary

    return h.builds.get(root, "window", flags, build)


def gate_unit(h):
    for mode in MODES:
        binary = window_test_binary(h, REPO, mode, f"unit-{mode}")
        o, e = h.run(f"unit-{mode}", gate_verdicts.selection_argv(binary, "window", UNIT_TESTS))
        gate_verdicts.tests_ran(o + e, UNIT_TESTS)
        if "All tests were successful" not in o + e:
            raise Gate(f"unit ({mode}): not all tests were successful")


def gate_lean(h):
    source = TESTS / "Contract.lean"
    print("proofs of tests/unattended_window/Contract.lean: verify:formal", flush=True)
    h.notes["lean_theorems"] = gate_verdicts.theorem_count(source)


def load_trace(path):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    return states


def quint_run(h, name, extra, outdir, seed):
    outdir.mkdir(parents=True, exist_ok=True)
    argv = ["quint", "run", "tests/unattended_window/lifecycle.qnt", "--backend", "rust", "--invariant", "safe",
            "--init", "init", *extra, "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"]
    return h.run(name, argv)


DIRECTED = {  # name: (steps, expected result codes)
    "startup": (4, [1, 1, 1, 0]),
    "rerequest": (7, [1, 1, 0, 1, 1, 1, 1]),
    "stopDebt": (9, [1, 1, 1, 0, 1, 0, 1, 1, 0]),
    "stopDraw": (4, [1, 1, 1, 1]),
    "stall": (6, [1, 1, 1, 0, 1, 1]),
    "pathSelect": (4, [1, 1, 1, 0]),
    # service opportunity witnesses
    "svcIdle": (6, [1, 1, 1, 1, 1, 1]),
    "svcSettled": (6, [1, 1, 1, 1, 1, 1]),
    "svcDeferWake": (7, [1, 1, 1, 0, 1, 1, 1]),
    "svcClose": (7, [1, 1, 1, 1, 0, 1, 1]),
    "svcStopped": (6, [1, 1, 0, 1, 0, 1]),
    "svcGpu": (7, [1, 1, 1, 0, 0, 1, 1]),
    "svcStall": (9, [1, 1, 1, 1, 1, 1, 0, 1, 1]),
}


def gate_quint(h):
    qdir = h.evidence / "quint"
    files = {}
    for name, (budget, codes) in DIRECTED.items():
        d = qdir / "directed" / name
        quint_run(h, f"quint-directed-{name}", ["--step", name, "--max-samples", "1", "--n-traces", "1",
                                                 "--max-steps", str(budget), "--observation", f"{name}Done"],
                  d, QUINT_SEED)
        got = sorted(d.glob("*.itf.json"))
        if len(got) != 1:
            raise Gate(f"directed {name}: expected one trace, got {len(got)}")
        states = load_trace(got[0])
        seq = [itf_int(s["code"]) for s in states[1:]]
        if seq != codes:
            raise Gate(f"directed {name}: result codes {seq} differ from the independent expectation {codes}")
        files[name] = got[0]
    d = qdir / "random"
    quint_run(h, "quint-random", ["--step", "step", "--max-samples", str(QUINT_TRACES), "--n-traces",
                                   str(QUINT_TRACES), "--max-steps", str(QUINT_STEPS)], d, QUINT_SEED)
    rand = sorted(d.glob("*.itf.json"))
    if len(rand) < QUINT_TRACES:
        raise Gate(f"random traces: {len(rand)} < {QUINT_TRACES}")
    ops = set()
    for f in rand:
        ops.update(s["op"] for s in load_trace(f)[1:])
    h.notes["random_ops"] = sorted(ops)
    return files, rand


def gate_replay(h, files, rand):
    everything = [str(p) for p in files.values()] + [str(p) for p in rand]
    binaries = {}
    for mode in MODES:
        binary = h.bin / f"replay-{mode}"
        h.build("replay", "tests/unattended_window/replay", binary, mode, ["-define:WINDOW_UNATTENDED_MODEL=true"])
        binaries[mode] = binary
        o, _ = h.run(f"replay-itf-{mode}", [str(binary), "itf", *everything])
        m = re.search(r"REPLAY traces=(\d+) steps=(\d+)", o)
        if not m or int(m.group(1)) != len(everything) or int(m.group(2)) < len(everything):
            raise Gate(f"replay ({mode}): empty or incomplete coverage: {o[-200:]!r}")
        ops = dict(re.findall(r"(\w+)=(\d+)", next((ln for ln in o.splitlines() if ln.startswith("OPS ")), "")))
        for op in ("Request", "Turn", "Complete", "Idle_Stall", "Close", "Unwind", "Cleanup", "Probe", "Service",
                   "Gpu_Fail"):
            if int(ops.get(op, 0)) < 1:
                raise Gate(f"replay ({mode}): operation {op} never replayed")
        h.notes[f"replay_steps_{mode}"] = int(m.group(2))
    return binaries


SESSION = re.compile(r"^SESSION (\S+) frames=(\d+) committed=(\d+) .* path=(\w+) gpu=(\d+)/(\d+)/(\d+) failure=(\w+) closes=(\d+)$",
                     re.M)
CONSUMER = re.compile(r"^CONSUMER scenario=([\w-]+) ok=(\w+) checks=(\d+) failed=(\d+)$", re.M)
SCENARIOS = ["sequence", "invalid", "singleton", "failure", "stall", "service", "service-dropped", "refusal", "scripted-key"]
REFUSED = re.compile(r"^REFUSED exists=true policy=0 active=false running=false key=false windows=\d+ visible=0 "
                     r"classes=\[\]$", re.M)
REFUSAL = re.compile(r"^REFUSAL exists=true policy=2 active=false running=false key=false windows=\d+ visible=0 "
                     r"classes=\[\]$", re.M)
LOAD = re.compile(r"^LOAD samples=(\d+) refused=(\d+)$", re.M)


def consumer_ok(o, scenario):
    m = CONSUMER.search(o)
    return bool(m) and m.group(1) == scenario and m.group(2) == "true" and int(m.group(4)) == 0 and int(m.group(3)) >= 10


def native_load(h, mode, binary):
    """Two concurrent hidden sessions; any refused reading fails and its facts are in the log."""
    def one(n):
        o, _ = h.run(f"native-load{n}-{mode}", [str(binary), "--scenario", "load"], env=h.native_env,
                     timeout=NATIVE_TIMEOUT)
        return o
    outputs = check_runner.parallel([(f"load-{n}", lambda n=n: one(n)) for n in (1, 2)])
    for n, o in enumerate(outputs, 1):
        m = LOAD.search(o)
        if not consumer_ok(o, "load") or not m or int(m.group(1)) < 1000 or int(m.group(2)) != 0:
            raise Gate(f"native load {n} ({mode}): {m.group(0) if m else 'no LOAD line'}")
        h.notes[f"load{n}_{mode}"] = int(m.group(1))


def native_bundle(h, mode, binary):
    """An LSUIElement bundle is Accessory before the first policy write, which AppKit may then refuse."""
    app = h.bin / f"accessory-{mode}.app" / "Contents"
    (app / "MacOS").mkdir(parents=True, exist_ok=True)
    with open(app / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "dev.gekko.test.accessory", "CFBundleName": "Gekko accessory",
                       "CFBundleExecutable": "consumer", "CFBundlePackageType": "APPL", "LSUIElement": True}, f)
    shutil.copy2(binary, app / "MacOS" / "consumer")
    o, _ = h.run(f"native-bundle-{mode}", [str(app / "MacOS" / "consumer"), "--scenario", "sequence"],
                 env=h.native_env, timeout=NATIVE_TIMEOUT)
    if not consumer_ok(o, "sequence"):
        raise Gate(f"native bundle ({mode}): an app that starts as Accessory cannot run unattended")


def gate_native(h):
    for mode in MODES:
        binary = h.bin / f"consumer-{mode}"
        h.build("consumer", "tests/unattended_window/consumer", binary, mode)
        for sc in SCENARIOS:
            o, _ = h.run(f"native-{sc}-{mode}", [str(binary), "--scenario", sc], env=h.native_env,
                         timeout=NATIVE_TIMEOUT)
            if not consumer_ok(o, sc):
                raise Gate(f"native {sc} ({mode}): no passing CONSUMER line with checks")
            sessions = SESSION.findall(o)
            if sc == "sequence":
                if len(sessions) != 6:
                    raise Gate(f"native sequence ({mode}): {len(sessions)} sessions, wanted 6")
                if [int(s[2]) for s in sessions] != [1, 2, 1, 1, 2, 1]:
                    raise Gate(f"native sequence ({mode}): commit counts {[s[2] for s in sessions]}")
                for s in sessions:
                    if not (int(s[4]) == int(s[5]) == int(s[2]) and int(s[6]) == 0 and s[7] == "None" and int(s[8]) == 1):
                        raise Gate(f"native sequence ({mode}): session {s[0]} accounting {s}")
                path = re.search(r"^PATH (\w+)$", o, re.M)
                if not path or path.group(1) not in ("drawable", "offscreen"):
                    raise Gate(f"native sequence ({mode}): no selected presentation path")
                h.notes[f"path_{mode}"] = path.group(1)
            if sc == "service":
                # advanced only by service after GPU completions: three milestones, three draws,
                # two commits and completions, one abandoned deferral, nothing after close
                sv = re.search(r"^SERVICE milestones=3 calls=(\d+) draws=3 committed=2 abandoned=1 completions=2 "
                               r"late=0 closes=1$", o, re.M)
                if not sv or int(sv.group(1)) < 5:
                    raise Gate(f"native service ({mode}): milestones or accounting missing")
            if sc == "service-dropped":
                # negative control: with delivery dropped the same client must stall, never advance
                dr = re.search(r"^DROPPED failure=Stalled committed=1 draws=1 calls=0 seconds=([\d.]+)$", o, re.M)
                if not dr or not 4.5 <= float(dr.group(1)) < 20:
                    raise Gate(f"native service-dropped ({mode}): the dropped-delivery control did not stall")
            if sc == "stall":
                st = re.search(r"^STALL seconds=([\d.]+)$", o, re.M)
                if not st or not 4.5 <= float(st.group(1)) < 20:
                    raise Gate(f"native stall ({mode}): bound not observed")
            if sc == "refusal" and not (REFUSAL.search(o) and REFUSED.search(o)):
                raise Gate(f"native refusal ({mode}): the refused facts were not reported")
        native_load(h, mode, binary)
        native_bundle(h, mode, binary)


LEAN_ANCHOR = 'allowed draining active true = false'


def gate_controls(h, files, binaries):
    ctl = h.evidence / "controls"
    (ctl / "lean").mkdir(parents=True)
    bad = ctl / "lean" / "Contract.lean"
    mutated_lean = gate_verdicts.mutate_conclusion((TESTS / "Contract.lean").read_text(), "debt_blocks_release",
                                                 LEAN_ANCHOR,
                                                 "allowed draining active true = true")
    bad.write_text(mutated_lean)
    out, err = h.run("control-lean-false-conclusion", ["bin/raven", "lean", "prove", str(rel_to_repo(bad))],
                     expect_fail=True)
    gate_verdicts.lean_rejection(h.last_exit, out + err, rel_to_repo(bad), mutated_lean, "debt_blocks_release")


def input_tests(h, files, binaries):
    ctl = h.evidence / "controls" / "input"
    ctl.mkdir(parents=True)
    replay = str(binaries["checked"])
    src = files["stopDebt"]
    h.run("control-baseline-trace", [replay, "itf", str(src)])
    data = json.loads(Path(src).read_text())
    row = 6  # the cleanup refused for outstanding debt: a front expectation of 1 is false in production
    if data["states"][row]["fr"] not in (0, {"#bigint": "0"}):
        raise Gate("control: the front column is not zero in the baseline trace")
    data["states"][row]["fr"] = 1
    flipped = ctl / "flipped-front.itf.json"
    flipped.write_text(json.dumps(data))
    _, err = h.run("control-flipped-front", [replay, "itf", str(flipped)], expect_fail=True)
    if f"step {row} " not in err or "field fr: model 1, production 0" not in err:
        raise Gate(f"control: the flipped front expectation was not rejected at row {row} field fr: {err[-300:]!r}")
    h.note(f"ok   control-flipped-front failed at step {row} field fr")


# Mutation controls of the process facts: (name, file, anchor, replacement, tests that must fail).
CREATED, TABLE, STRICT, ONCE = FACT_TESTS = UNIT_TESTS[-4:]
FACTS, OBSERVE = "unattended_facts.odin", "unattended_observe.odin"
READ_ACTIVE = "\tf.active = intrinsics.objc_send"
MUTATIONS = [
    ("pristine", FACTS, None, None, []),
    ("exists", FACTS, "return f.exists && unattended_policy_inert(f.policy)", "return unattended_policy_inert(f.policy)", [TABLE]),
    ("policy", FACTS, "return policy == UNATTENDED_POLICY_ACCESSORY ||", "return true ||", [TABLE, CREATED]),
    ("regular", FACTS, "return policy == UNATTENDED_POLICY_ACCESSORY ||",
     "return policy == 0 || policy == UNATTENDED_POLICY_ACCESSORY ||", [TABLE, CREATED]),
    ("unknown", FACTS, "return policy == UNATTENDED_POLICY_ACCESSORY ||",
     "return policy == -1 || policy == UNATTENDED_POLICY_ACCESSORY ||", [TABLE, CREATED]),
    ("active", FACTS, " && !f.active", "", [TABLE, CREATED]),
    ("running", FACTS, " && !f.running", "", [TABLE, CREATED]),
    ("key", FACTS, " && !f.key_window", "", [TABLE, CREATED]),
    ("visible", FACTS, " && f.visible_windows == 0", "", [TABLE, ONCE, CREATED]),
    ("created-regular", FACTS, "return set_ok && unattended_facts_inert(f)",
     "return set_ok && (unattended_facts_inert(f) || f.policy == 0)", [CREATED]),
    ("created-set-failed", FACTS, "return set_ok && unattended_facts_inert(f)",
     "return unattended_facts_inert(f)", [CREATED]),
    ("singleton", FACTS, "accessory      = f.policy == UNATTENDED_POLICY_ACCESSORY",
     "accessory      = f.policy >= UNATTENDED_POLICY_ACCESSORY", [STRICT]),
    ("reread", OBSERVE, READ_ACTIVE,
     '\tf.policy = int(intrinsics.objc_send(NS.Integer, app, "activationPolicy"))\n' + READ_ACTIVE, [ONCE]),
]
STAGE_PACKAGES = ("window", "metal", "ime", "text", "text_index", "paths")


def mutation_control(h, mutation):
    name, rel, old, new, failing = mutation
    root = h.evidence / "controls" / f"facts-{name}"
    root.mkdir(parents=True)
    for package in STAGE_PACKAGES:
        shutil.copytree(REPO / package, root / package, symlinks=True, ignore=shutil.ignore_patterns("*.o", "bin"))
    (root / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    if old is not None:
        target = root / "window" / rel
        source = target.read_text()
        if source.count(old) != 1:
            raise Gate(f"control {name}: expected exactly one anchor in {rel}: {old!r}")
        target.write_text(source.replace(old, new))
    binary = window_test_binary(h, root, "checked", f"facts-{name}")
    o, e = h.run(f"control-facts-{name}", gate_verdicts.selection_argv(binary, "window", FACT_TESTS),
                 cwd=root, expect_fail=bool(failing))
    text = re.sub(r"\x1b\[[0-9;]*m", "", o + e)
    m = re.search(r"Finished (\d+) tests?", text)
    if not m or int(m.group(1)) != len(FACT_TESTS):  # a compile error is a failed control
        raise Gate(f"control {name}: the facts tests did not run: {text[-300:]!r}")
    seen = sorted(set(re.findall(r"window\.(unattended_facts_\w+)", text[m.end():])))
    if seen != sorted(failing):
        raise Gate(f"control {name}: failing tests {seen}, expected {sorted(failing)}")


def gate_fact_controls(h):
    check_runner.parallel([(case[0], lambda case=case: mutation_control(h, case)) for case in MUTATIONS])
    h.note(f"ok   fact-controls: pristine passes, {len(MUTATIONS) - 1} mutations fail their named tests")


def finish(h, status, error=None):
    h.summary.append(f"RESULT {status}" + (f": {error}" if error else ""))
    h.summary.append(f"notes {json.dumps(h.notes, sort_keys=True)}")
    text = "\n".join(h.summary) + "\n"
    (h.evidence / "summary.log").write_text(text)
    tmp = raven_output.home() / "unattended-window-check.log.tmp"
    tmp.write_text(text)
    os.replace(tmp, raven_output.home() / "unattended-window-check.log")
    print(("PASS" if status == "PASS" else "FAIL") + f" evidence={h.evidence} log={raven_output.home() / 'unattended-window-check.log'}")


def main():
    h = Harness()
    try:
        gate_tools(h)
        gate_hygiene(h)
        gate_unit(h)
        gate_lean(h)
        files, rand = gate_quint(h)
        binaries = gate_replay(h, files, rand)
        gate_native(h)
        input_tests(h, files, binaries)

        def controls():
            gate_controls(h, files, binaries)
            gate_fact_controls(h)

        fault_controls.gate("verify:unattended-window", len(files), [
            fault_controls.Anchor("lean_anchor", "tests/unattended_window/Contract.lean", LEAN_ANCHOR, 1),
            *[fault_controls.Anchor(label, "window/" + rel, old)
              for label, rel, old, _, _ in MUTATIONS if old is not None],
        ], controls, root=REPO)
    except (Gate, fault_controls.AnchorError, gate_verdicts.Reject, subprocess.CalledProcessError, OSError, KeyError, ValueError) as e:
        finish(h, "FAIL", str(e))
        return 1
    finish(h, "PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
