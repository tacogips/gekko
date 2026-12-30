#!/usr/bin/env python3
"""Fail-closed acceptance gate of window.run_resident_unattended
(impl-plans/gekko-quiet-resident/design.md).

Run from the repository root, in the foreground, through mise so the pinned tools are on PATH:

    mise run --jobs 1 verify:resident-unattended

Gates, in order (missing evidence is a failure, never a skip):

  tools      odin dev-2026-12, quint, lean and the local .raven/raven
  hygiene    forbidden desktop calls and polling timers absent from the new window sources, consumer
             imports and compiler closure, required Lean theorems, no machine-specific path
  unit       the windowless resident-unattended tests of the window package (each selected mode, with
             allocator leak and invalid-free checks): scope exhaustion in Idle and Live at both bounds,
             refusals, quarantine, late clean close, recovery
  lean       `.raven/raven lean prove` with its axiom audit
  quint      typecheck, directed witnesses with independent expectations, seeded random traces
  replay     Quint ITF rows replayed through the SHIPPED driver on the fake backend, every column compared
  native     the public consumer in fresh processes, each selected mode, MTL_DEBUG_LAYER=1: never-visible
             two-window Metal sequences, init failure then recovery, refusals, singleton, stall; the
             ordered boundary witnesses are validated independently
  controls   adversarial changes to the passing witness output (delete, swap, duplicate, corrupt) must
             each be rejected with their specific code; staged admission, progress and retirement
             mutations: pristine passes, the mutant fails at the expected row and field, the restored
             copy passes again; a false Lean theorem and a flipped ITF column must fail; test-only
             symbols are unreachable from a consumer

Every child is a direct, supervised child with a timeout; the whole task has a limit. Evidence (argv,
exit status, timeout, complete log) lives in a unique `.raven/resident-unattended.XXXXXXXX` directory;
its `summary.log` is published as `.raven/resident-unattended-check.log` on every outcome. Scratch is
under the supplied TMPDIR (else the scripts/odin_paths.py build root). Nothing is deleted here.
"""

import json
import os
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
import gate_verdicts  # noqa: E402
TESTS = REPO / "tests" / "resident_unattended"
MODES = dict(check_modes.select(("checked", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
MEM = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
NATIVE_TIMEOUT = 60
OTHER_TIMEOUT = 300
TASK_LIMIT = 1500
QUINT_SEED = 20261221
QUINT_TRACES = 60
QUINT_STEPS = 30


def J(*parts):
    return "".join(parts)


UNIT_TESTS = [
    "rdu_decide_exhaustion_is_never_clean", "rdu_decide_violation_and_quarantine_latch",
    "rdu_close_gate_stall_dominates", "rdu_scope_bound_edges", "rdu_config_refusals",
    "rdu_entry_rejections_hold_no_claim", "rdu_idle_exhaustion_returns_failed_without_native_effects",
    "rdu_live_exhaustion_drains_and_ends_once_failed", "rdu_turn_bound_exhausts_live_scope",
    "rdu_refused_config_ends_once_with_bad_config", "rdu_quarantine_retains_everything_and_ends_failed",
    "rdu_late_clean_close_after_stall_fails_stalled", "rdu_reopen_after_init_rejection_is_clean",
    "rdu_refused_facts_reach_the_result",
    # The resident decision against the real acquisition order, stop codes and replies.
    "resident_decision_follows_the_acquisition_order", "resident_stop_reason_codes_are_stable",
    "resident_ended_replies_on_both_paths",
    # The replay adapter's reply decoding, which needs the replay hooks define.
    "resident_ended_reply_decodes_by_code",
    "rdu_reopen_refusal_retires_each_admitted_attempt",
]
REQUIRED_THEOREMS = [
    "exhaust_never_clean", "violate_never_clean", "quarantine_never_clean", "first_failure_kept",
    "exhaust_sets_stalled", "quit_absorbing", "latch_ops_quit", "idle_returns_failed",
    "live_stops_with_failure", "draining_ended_keep_quit", "close_accept_sound", "close_stall_dominates",
    "close_latched_refused", "final_prefers_attempt", "final_uses_latch", "final_never_clean_when_latched",
    "expired_at_ns_limit", "expired_at_turn_limit", "not_expired_below", "retire_needs_no_debt",
    "quarantine_needs_timeout_and_debt", "retire_quarantine_exclusive", "debt_without_timeout_waits",
    "ended_once", "ended_requires_ended_phase",
]
# Calls that order, front, activate, key, show menus, pump input, touch the clipboard or arm a timer.
FORBIDDEN_CALLS = [
    J("make", "KeyAndOrder", "Front"), J("order", "Front"), J("order", "FrontRegardless"), J("make", "KeyWindow"),
    J("make", "MainWindow"), J("make", "FirstResponder"), J("activate", "IgnoringOtherApps"), "activate(",
    '"activate"', "unhide", "deminiaturize", "setNeedsDisplay", "postEvent", J("other", "EventWithType"),
    "finishLaunching", "sendEvent", "nextEventMatchingMask", "->run()", "NSTimer", "scheduledTimer",
    "setMenu", "popUpMenu", "NSPasteboard", "generalPasteboard", "NSTask", "NSWorkspace", "posix_spawn", "popen",
    "system(", "status_item", "scene_paint",
]
CONSUMER_FORBIDDEN = [
    "Terminal.", "Ghost", '.command"', J("osa", "script"), "AXIsProcessTrusted", "NSWorkspace", "NSTask",
    "posix_spawn", "popen", "system(", "core:os/os2", "launchctl", "defaults write", "tccutil", "CGEventPost",
    J("activate", "IgnoringOtherApps"), J("make", "KeyAndOrder", "Front"), J("order", "Front"), "status_item",
    "scene_paint", "NSPasteboard",
]
CONSUMER_IMPORTS = {
    "base:intrinsics", "core:fmt", "core:mem", "core:os", "core:thread", "core:time", "../../../metal",
    "../../../window", "vendor:darwin/AppKit", "vendor:darwin/Metal", "core:sys/darwin/Foundation",
}
CLOSURE_FORBIDDEN_DIRS = {"status_item", "scene_paint", "dialogs", "ui", "layout"}

DIRECTED = {  # name: script length (also the step budget)
    "sequence": 14, "recover": 8, "refuse": 7, "idleExhaust": 1, "liveExhaust": 4, "drainExhaust": 8,
    "endedExhaust": 5, "violation": 5, "lateClose": 5, "quarantine": 6, "lateFinish": 7,
}
# Independent expectations of the final row of each directed trace (columns of the ITF state).
EXPECT_FINAL = {
    "sequence": {"ph": 7, "epoch": 2, "starts": 2, "ended": 2, "lq": 0, "res": 0},
    "recover": {"ph": 7, "epoch": 2, "starts": 2, "ended": 2, "rf": 0, "res": 0},
    "refuse": {"ph": 7, "epoch": 2, "starts": 1, "ended": 2, "res": 0},
    "idleExhaust": {"ph": 7, "lf": 1, "res": 1, "ended": 0},
    "liveExhaust": {"ph": 7, "lf": 1, "wf": 1, "rf": 1, "res": 1, "ended": 1, "hc": 1, "rel": 5},
    "drainExhaust": {"ph": 7, "lf": 1, "wf": 1, "rf": 1, "res": 1, "quit": 1, "ended": 1},
    "endedExhaust": {"ph": 7, "lf": 1, "wf": 0, "rf": 1, "res": 1, "ended": 1},
    "violation": {"ph": 7, "lf": 2, "wf": 1, "rf": 1, "res": 1},
    "lateClose": {"ph": 7, "rf": 1, "wf": 1, "res": 0},
    "quarantine": {"ph": 7, "quar": 1, "hc": 0, "rel": 0, "rf": 3, "res": 3, "lf": 3, "out": 1, "ended": 1},
    "lateFinish": {"ph": 0, "quar": 0, "timed": 0, "hc": 1, "rel": 5, "rf": 0},
}
ALL_OPS = ["open", "open_reject", "open_bad", "submit", "complete", "close", "close_late", "stall", "quit", "step",
           "ended", "ended_quit", "exhaust", "violate", "timeout", "stale"]
COLUMNS = ["ph", "epoch", "quit", "lq", "lf", "wf", "ef", "out", "timed", "starts", "ended", "hc", "rel", "quar", "rf",
           "res"]


class Gate(Exception):
    pass


def rel_to_repo(path):
    path = Path(path)
    if not path.is_absolute():
        return path
    for base, prefix in ((REPO, Path()), ((REPO / ".raven").resolve(), Path(".raven"))):
        try:
            return prefix / path.relative_to(base)
        except ValueError:
            continue
    raise Gate(f"path outside the checkout and .raven: {path.name}")


def itf_int(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        Path(".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="resident-unattended.", dir=".raven")).resolve()
        self.logs = self.evidence / "logs"
        self.bin = self.evidence / "bin"
        self.logs.mkdir()
        self.bin.mkdir()
        self.summary = []
        self.notes = {}
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            root = where.stdout.strip()
            if where.returncode == 0 and root and (Path(root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        for tool in ("odin", "quint", "lean", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        if not (REPO / ".raven" / "raven").is_file():
            raise Gate("missing .raven/raven (run mise run build:raven)")
        base = os.environ.get("TMPDIR")
        if not base or not Path(base).is_dir():
            base = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True,
                                  check=True).stdout.strip()
            Path(base).mkdir(parents=True, exist_ok=True)
        self.scratch = Path(tempfile.mkdtemp(prefix="resident-unattended.", dir=base)).resolve()
        self.home = self.scratch / "home"
        self.tmp = self.scratch / "tmp"
        self.home.mkdir()
        self.tmp.mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))
        self.native_env = dict(self.env, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), MTL_DEBUG_LAYER="1")
        self.count = 0
        self.last_exit = None

    def note(self, line):
        self.summary.append(line)
        print(line, flush=True)

    def run(self, name, argv, env=None, timeout=OTHER_TIMEOUT, expect_fail=False, cwd=None):
        remaining = TASK_LIMIT - (time.time() - self.started)
        if remaining <= 0:
            raise Gate(f"{name}: the {TASK_LIMIT}s task limit is exhausted")
        timeout = min(timeout, remaining)
        self.count += 1
        log = self.logs / f"{self.count:03d}-{name}.log"
        start = time.time()
        argv = [str(a) for a in argv]
        proc = subprocess.Popen(argv, cwd=cwd or REPO, env=env or self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, start_new_session=True)
        try:
            so, se = proc.communicate(timeout=timeout)
            status, timed_out = proc.returncode, False
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            so, se = proc.communicate()
            status, timed_out = -9, True
        self.last_exit = status
        with open(log, "wb") as out:
            out.write(f"argv: {argv}\nexit: {status}\ntimeout: {timeout:.0f} timed_out: {timed_out}\n".encode())
            out.write(b"--- stdout ---\n" + so + b"\n--- stderr ---\n" + se)
        rel = rel_to_repo(log)
        self.note(f"{'ok  ' if (status == 0) != expect_fail else 'FAIL'} {name} exit={status} "
                  f"{time.time() - start:.1f}s log={rel}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout:.0f}s (log {rel})")
        if (status == 0) == expect_fail:
            raise Gate(f"{name}: {'unexpected success' if expect_fail else 'failed'} (exit {status}, log {rel})")
        return so.decode(errors="replace"), se.decode(errors="replace")

    def build(self, name, pkg, out, mode, extra=(), cwd=None):
        return self.run(f"build-{name}-{mode}", ["odin", "build", pkg, "-vet", *MODES[mode], *extra, f"-out:{out}"],
                        cwd=cwd)


# ---- gates -------------------------------------------------------------------------------------

def gate_tools(h):
    out, _ = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in out:
        raise Gate(f"odin version is not dev-2026-12: {out.strip()}")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def strip_comments(text):
    return re.sub(r"//[^\n]*", "", text)


def gate_hygiene(h):
    for name in ("resident_unattended.odin",):
        text = strip_comments((REPO / "window" / name).read_text())
        for token in FORBIDDEN_CALLS:
            if token in text:
                raise Gate(f"window/{name}: forbidden call {token!r}")
        if re.search(r"/(?:tmp|private|Users|Volumes)/", text):
            raise Gate(f"window/{name}: machine-specific absolute path")
        if re.search(r'import\s+\w*\s*"(?:\.\./)?(?:metal|gpu|status_item|scene_paint)', text):
            raise Gate(f"window/{name}: imports a renderer or toolkit package")
    entry = (REPO / "window" / "resident_unattended.odin").read_text()
    for needle in ("run_resident_unattended ::", "run_claim()", "ak_unattended_start()",
                   "unattended_process_facts()",
                   "ak_unattended_turn(w,", "rdu_decide ::", "rdu_scope_expired ::"):
        if needle not in entry:
            raise Gate(f"window/resident_unattended.odin: missing {needle!r}")
    driver = (REPO / "window" / "resident_driver.odin").read_text()
    if "unattended_refused(req.config) || req.config.backend != nil" not in driver:
        raise Gate("the ordinary resident refusal of Config.unattended was changed")
    resident = (REPO / "window" / "resident.odin").read_text()
    if "ak_resident_preflight(&resident_backend)" not in resident:
        raise Gate("run_resident no longer uses its own preflight")
    imports = set()
    for path in sorted((TESTS / "consumer").rglob("*.odin")):
        text = path.read_text()
        for token in CONSUMER_FORBIDDEN:
            if token in text:
                raise Gate(f"{path.relative_to(REPO)}: forbidden token {token!r}")
        for m in re.finditer(r'^import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            imports.add(m.group(1))
    extra = imports - CONSUMER_IMPORTS
    if extra:
        raise Gate(f"consumer imports outside the allowed set: {sorted(extra)}")
    for path in sorted(TESTS.rglob("*")):
        if path.suffix in (".odin", ".py", ".sh", ".lean", ".qnt") and path != Path(__file__).resolve():
            if re.search(r"/(?:tmp|private|Users|Volumes)/", path.read_text()):
                raise Gate(f"{path.relative_to(REPO)}: machine-specific absolute path")
    for name in ("Contract.lean", "lifecycle.qnt", "replay/replay_test.odin", "consumer/main.odin"):
        if not (TESTS / name).is_file():
            raise Gate(f"missing {name}")
    lean = (TESTS / "Contract.lean").read_text()
    code = re.sub(r"--[^\n]*", "", re.sub(r"/-.*?-/", "", lean, flags=re.S))
    for banned in ("sorry", "axiom", "native_decide", "unsafe", "implemented_by"):
        if re.search(rf"\b{banned}\b", code):
            raise Gate(f"Contract.lean uses {banned!r}")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"^theorem {thm}\b", lean, re.M):
            raise Gate(f"required theorem missing: {thm}")
    h.note("ok   hygiene")


def gate_unit(h):
    names = ",".join(f"window.{n}" for n in UNIT_TESTS)
    for mode in MODES:
        o, e = h.run(f"unit-{mode}", ["odin", "test", "window", "-vet", *MODES[mode], *MEM,
                                      "-define:ODIN_TEST_INLINE=true", "-define:ODIN_TEST_THREADS=1",
                                      "-define:WINDOW_RESIDENT_TEST_HOOKS=true",
                                      f"-define:ODIN_TEST_NAMES={names}", f"-out:{h.bin}/unit-{mode}"])
        m = re.search(r"Finished (\d+) tests?", o + e)
        if not m or int(m.group(1)) != len(UNIT_TESTS):
            raise Gate(f"unit ({mode}): expected {len(UNIT_TESTS)} tests, saw {m.group(1) if m else 'none'}")
        if "All tests were successful" not in o + e:
            raise Gate(f"unit ({mode}): not all tests were successful")


def gate_lean(h):
    source = TESTS / "Contract.lean"
    before = source.read_bytes()
    out, err = h.run("lean-prove", [".raven/raven", "lean", "prove", "tests/resident_unattended/Contract.lean"])
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out + err)
    n_thm = len(re.findall(r"^theorem ", source.read_text(), re.M))
    if not m or int(m.group(2)) < n_thm:
        raise Gate("Lean axiom audit evidence missing or too few theorems")
    if source.read_bytes() != before:
        raise Gate("Contract.lean changed during proof")
    h.notes["lean_theorems"] = int(m.group(2))


def load_trace(path):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    return states


def quint_run(h, name, extra, outdir, seed):
    outdir.mkdir(parents=True, exist_ok=True)
    argv = ["quint", "run", "tests/resident_unattended/lifecycle.qnt", "--backend", "rust", "--invariant", "safe",
            "--init", "init", *extra, "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"]
    return h.run(name, argv)


def gate_quint(h):
    h.run("quint-typecheck", ["quint", "typecheck", "tests/resident_unattended/lifecycle.qnt"])
    qdir = h.evidence / "quint"
    files = {}
    for name, budget in DIRECTED.items():
        d = qdir / "directed" / name
        quint_run(h, f"quint-directed-{name}", ["--step", name, "--max-samples", "1", "--n-traces", "1",
                                                 "--max-steps", str(budget), "--observation", f"{name}Done"],
                  d, QUINT_SEED)
        got = sorted(d.glob("*.itf.json"))
        if len(got) != 1:
            raise Gate(f"directed {name}: expected one trace, got {len(got)}")
        states = load_trace(got[0])
        if len(states) != budget + 1:
            raise Gate(f"directed {name}: {len(states) - 1} steps, the script has {budget}")
        last = states[-1]
        for col, want in EXPECT_FINAL[name].items():
            if itf_int(last[col]) != want:
                raise Gate(f"directed {name}: final {col}={itf_int(last[col])}, the independent expectation is {want}")
        files[name] = got[0]
    d = qdir / "random"
    quint_run(h, "quint-random", ["--step", "step_any", "--max-samples", str(QUINT_TRACES), "--n-traces",
                                   str(QUINT_TRACES), "--max-steps", str(QUINT_STEPS)], d, QUINT_SEED)
    rand = sorted(d.glob("*.itf.json"))
    if len(rand) < QUINT_TRACES:
        raise Gate(f"random traces: {len(rand)} < {QUINT_TRACES}")
    ops = set()
    rows = 0
    for f in list(files.values()) + rand:
        st = load_trace(f)
        rows += len(st) - 1
        ops.update(s["op"] for s in st[1:])
    missing = [op for op in ALL_OPS if op not in ops]
    if missing:
        raise Gate(f"scenario coverage: operations never exercised by the traces: {missing}")
    h.notes.update(quint_seed=QUINT_SEED, quint_random_traces=len(rand), quint_max_steps=QUINT_STEPS,
                   quint_bounds="2 attempts, 2 debts", quint_rows=rows)
    return files, rand


def copy_traces(h, files, rand):
    d = h.evidence / "traces"
    d.mkdir(exist_ok=True)
    named = {}
    for name, src in files.items():
        dst = d / f"{name}.itf.json"
        shutil.copyfile(src, dst)
        named[name] = dst
    for i, src in enumerate(rand):
        dst = d / f"rnd{i:03d}.itf.json"
        shutil.copyfile(src, dst)
        named[f"rnd{i:03d}"] = dst
    return named


def replay_build(h, mode, root, tag):
    exe = h.bin / f"{tag}-{mode}"
    dep = Path(str(exe) + ".deps.json")
    cmd = ["odin", "build", "tests/resident_unattended/replay", "-build-mode:test", "-vet", *MODES[mode],
           "-define:WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS=true", *MEM, "-define:ODIN_TEST_INLINE=true",
           f"-out:{exe}", "-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    h.run(f"{tag}-build-{mode}", cmd, cwd=root)
    return exe


def replay_run(h, exe, name, paths, expect_fail=False):
    return h.run(name, [exe, *paths], timeout=NATIVE_TIMEOUT * 3, expect_fail=expect_fail)


def gate_replay(h, named):
    paths = list(named.values())
    exes = {}
    for mode in MODES:
        exes[mode] = replay_build(h, mode, REPO, "replay")
        out, err = replay_run(h, exes[mode], f"replay-itf-{mode}", paths)
        m = re.search(r"REPLAYED traces=(\d+) rows=(\d+)", out + err)
        if not m or int(m.group(1)) != len(paths) or int(m.group(2)) < len(paths):
            raise Gate(f"replay ({mode}): empty or incomplete coverage: {(out + err)[-200:]!r}")
        ops = dict(re.findall(r"(\w+)=(\d+)", next((ln for ln in (out + err).splitlines() if ln.startswith("OPS ")), "")))
        for op in ALL_OPS:
            if int(ops.get(op, 0)) < 1:
                raise Gate(f"replay ({mode}): operation {op} never replayed")
        h.notes[f"replay_rows_{mode}"] = int(m.group(2))
        h.notes[f"replay_traces_{mode}"] = int(m.group(1))
    return exes


# ---- native consumer and witnesses -----------------------------------------------------------------------

WIT = re.compile(r"^WIT (.*)$")
KV = re.compile(r"(\w+)=(\S+)")
SCENARIOS = ["sequence", "recover", "invalid", "singleton", "stall"]
# per scenario and run: (label, failure, frames) of each attempt in order; frames = draws expected
EXPECT_ATTEMPTS = {
    "sequence": [[("library-1", "None", 2), ("reader-1", "None", 1)], [("library-2", "None", 2), ("reader-2", "None", 1)]],
    "recover": [[("rejected", "Init_Rejected", 0), ("recovered", "None", 1)], [("again", "None", 1)]],
    "invalid": [[(n, "Bad_Config", 0) for n in ("not-unattended", "activate", "nonactivating", "panel", "capture",
                                                 "appearance", "backend", "service-hook", "invalid-size")]
                + [("clean", "None", 1)]],
    "singleton": [[("reuse", "None", 1)]],
    "stall": [[("stalled", "Stalled", 1), ("after-stall", "None", 1)]],
}
SESSION_KINDS = ("init", "draw", "disposition", "quiesce", "close")


def parse_witnesses(text):
    wit, ended, scope = [], [], []
    for line in text.splitlines():
        if line.startswith("WIT "):
            wit.append({k: v for k, v in KV.findall(line)})
        elif line.startswith("ENDED "):
            ended.append({k: v for k, v in KV.findall(line)})
        elif line.startswith("SCOPE "):
            scope.append({k: v for k, v in KV.findall(line)})
    return wit, ended, scope


def bad(code, msg):
    raise Gate(f"{code}: {msg}")


def validate(text, scenario):
    """Independent validation of the ordered boundary witnesses; raises Gate('<CODE>: ...')."""
    wit, ended, scope = parse_witnesses(text)
    plan = EXPECT_ATTEMPTS[scenario]
    if len(scope) != len(plan):
        bad("SCOPE_COUNT", f"{len(scope)} scopes, wanted {len(plan)}")
    runs = {}
    for w in wit:
        runs.setdefault(int(w["run"]), []).append(w)
    if sorted(runs) != [int(s["run"]) for s in scope]:
        bad("RUN_SET", f"witness runs {sorted(runs)} differ from scopes")
    for sc, attempts in zip(scope, plan):
        run = int(sc["run"])
        ws = runs[run]
        seqs = [int(w["seq"]) for w in ws]
        for i, s in enumerate(seqs):
            if i and s == seqs[i - 1]:
                bad("SEQ_DUP", f"run {run}: duplicate sequence {s}")
        if seqs != sorted(seqs):
            bad("SEQ_ORDER", f"run {run}: sequences are not increasing")
        if seqs != list(range(1, len(seqs) + 1)):
            bad("SEQ_GAP", f"run {run}: sequence gap")
        for w in ws:
            if w["exists"] != "1" or w["inert"] != "1":
                bad("PROBE_NOT_INERT", f"run {run} seq {w['seq']} {w['kind']}")
            if w["forb"] != "0":
                bad("PROBE_FORBIDDEN", f"run {run} seq {w['seq']} {w['kind']}")
            if w["key"] != "0" or w["main"] != "0" or w["vis"] != "0":
                bad("PROBE_VISIBLE", f"run {run} seq {w['seq']} {w['kind']}")
            if w["failed"] != "0":
                bad("GPU_FAILED", f"run {run} seq {w['seq']}")
            if w["kind"] in SESSION_KINDS + ("turn-live",) and w["win"] != "1":
                bad("WINDOW_MISSING", f"run {run} seq {w['seq']} {w['kind']}")
            if w["kind"] in ("turn-idle", "turn-ended", "turn-drain") and w["win"] != "0":
                bad("WINDOW_PRESENT", f"run {run} seq {w['seq']} {w['kind']}")
            if w["kind"] == "turn-live" and w["depth"] != "0":
                bad("TURN_DEPTH", f"run {run} seq {w['seq']}")
            if w["kind"] in SESSION_KINDS and int(w["depth"]) < 1:
                bad("HOOK_DEPTH", f"run {run} seq {w['seq']} {w['kind']}")
            if w["kind"] == "draw":
                if not (int(w["ddepth"]) >= 1 and w["indraw"] == "1" and int(w["depth"]) >= 1):
                    bad("DRAW_DEPTH", f"run {run} seq {w['seq']}")
                if w["path"] not in ("drawable", "offscreen"):
                    bad("DRAW_PATH", f"run {run} seq {w['seq']} path {w['path']}")
        e_run = [e for e in ended if int(e["run"]) == run]
        if len(e_run) != len(attempts) or int(sc["ended"]) != len(attempts):
            bad("ENDED_COUNT", f"run {run}: {len(e_run)} Ended lines for {len(attempts)} attempts")
        owners = set()
        for idx, (label, failure, frames) in enumerate(attempts):
            e = e_run[idx]
            if e["label"] != label or e["failure"] != failure:
                bad("ENDED_RESULT", f"run {run} attempt {idx}: {e['label']}/{e['failure']}, wanted {label}/{failure}")
            attempt = int(e["attempt"])
            owner = int(e["owner"])
            if owner in owners or owner <= 0:
                bad("OWNER_DUP", f"run {run}: owner {owner} reused or zero")
            owners.add(owner)
            group = [w for w in ws if int(w["attempt"]) == attempt and w["kind"] != "turn-idle"]
            for w in group:
                if int(w["owner"]) != owner:
                    bad("OWNER_MISMATCH", f"run {run} seq {w['seq']} {w['kind']} owner {w['owner']} != {owner}")
            kinds = [w["kind"] for w in group if w["kind"] in SESSION_KINDS]
            if failure == "Bad_Config":
                if kinds:
                    bad("ORDER_PATTERN", f"run {run} {label}: refused attempt ran {kinds}")
            elif failure == "Init_Rejected":
                if kinds != ["init", "quiesce", "close"]:
                    bad("ORDER_PATTERN", f"run {run} {label}: {kinds}")
            else:
                pattern = ["init"] + ["draw", "disposition"] * frames + ["quiesce", "close"]
                if kinds != pattern:
                    bad("ORDER_PATTERN", f"run {run} {label}: {kinds} != {pattern}")
            if group:
                ended_w = [w for w in group if w["kind"] == "turn-ended"]
                close_w = [w for w in group if w["kind"] == "close"]
                if len(ended_w) != 1:
                    bad("ENDED_COUNT", f"run {run} {label}: {len(ended_w)} Ended turns")
                if close_w and int(close_w[0]["seq"]) > int(ended_w[0]["seq"]):
                    bad("ORDER_ENDED", f"run {run} {label}: Ended before close")
                for w in group:
                    if w["kind"] == "turn-live" and int(w["seq"]) < int(group[0]["seq"]):
                        bad("ORDER_PATTERN", f"run {run} {label}: turn before init")
            elif failure == "Bad_Config":
                pass
            subs = []
            disp = 0
            for w in group:
                if w["kind"] == "disposition":
                    disp += 1
                    if int(w["sub"]) < disp:
                        bad("NO_SUBMIT", f"run {run} {label}: disposition {disp} with submitted {w['sub']}")
                if w["kind"] == "close" and w["sub"] != w["fin"]:
                    bad("DEBT_AT_CLOSE", f"run {run} {label}: {w['sub']} submitted, {w['fin']} finished")
                if w["kind"] in ("draw", "disposition", "turn-live", "quiesce", "close"):
                    t = (int(w["sub"]), int(w["fin"]), int(w["comp"]))
                    if subs and (t[0] < subs[-1][0] or t[1] < subs[-1][1]):
                        bad("COUNTER_REGRESS", f"run {run} {label} seq {w['seq']}")
                    subs.append(t)
            gpu = [int(x) for x in e["gpu"].split("/")]
            draws = int(e["draws"])
            if int(e["closes"]) != int(e["inits"]):
                bad("ENDED_ACCOUNTING", f"run {run} {label}: closes {e['closes']} != inits {e['inits']}")
            if gpu[0] != gpu[1] or gpu[3] != 0:
                bad("ENDED_ACCOUNTING", f"run {run} {label}: gpu {gpu}")
            if failure == "None":
                if not (gpu[0] == gpu[1] == gpu[2] == int(e["committed"]) == frames and gpu[0] > 0 and gpu[3] == 0):
                    bad("ENDED_ACCOUNTING", f"run {run} {label}: submitted/finished/completed {gpu} for {frames} frames")
                if draws != frames or disp != draws:
                    bad("TOTALS", f"run {run} {label}: draws {draws}, dispositions {disp}, frames {frames}")
                if e["path"] not in ("drawable", "offscreen"):
                    bad("DRAW_PATH", f"run {run} {label}: path {e['path']}")
            n_draw = sum(1 for w in group if w["kind"] == "draw")
            if n_draw != draws:
                bad("TOTALS", f"run {run} {label}: {n_draw} draw witnesses for {draws} draws")
        if sc["failure"] != "None":
            bad("SCOPE_RESULT", f"run {run}: {sc['failure']}")
    return len(wit)


def mutate_lines(text, fn):
    lines = text.splitlines()
    fn(lines)
    return "\n".join(lines) + "\n"


def witness_controls(h, text, scenario):
    """Independent changes to the passing output: each must be rejected with its specific code."""
    lines = text.splitlines()
    idx = {k: [i for i, ln in enumerate(lines) if ln.startswith(k)] for k in ("WIT", "ENDED", "SCOPE")}

    def find(kind, nth=0, owner=None):
        hits = [i for i in idx["WIT"] if f" kind={kind} " in lines[i] and (owner is None or f" owner={owner} " in lines[i])]
        return hits[nth]

    def sub(i, old, new):
        if old not in lines[i]:
            raise Gate(f"control anchor {old!r} missing in {lines[i][:60]!r}")
        lines[i] = lines[i].replace(old, new, 1)

    controls = []

    def ctl(code, fn):
        controls.append((code, fn))

    def delete_hiding_gap(kind):
        # the adversary also renumbers the later sequence values so only the pattern can expose it
        def fn(ls):
            victim = find(kind)
            run = re.search(r" run=(\d+) ", ls[victim]).group(1)
            gone = int(re.search(r" seq=(\d+) ", ls[victim]).group(1))
            ls.pop(victim)
            for i, ln in enumerate(ls):
                if ln.startswith("WIT ") and f" run={run} " in ln:
                    n = int(re.search(r" seq=(\d+) ", ln).group(1))
                    if n > gone:
                        ls[i] = ln.replace(f" seq={n} ", f" seq={n - 1} ", 1)
        return fn

    ctl("ORDER_PATTERN", delete_hiding_gap("draw"))  # a deleted draw witness
    ctl("ORDER_PATTERN", delete_hiding_gap("init"))  # a deleted init witness
    ctl("ORDER_PATTERN", delete_hiding_gap("quiesce"))
    ctl("SEQ_GAP", lambda ls: ls.pop(find("draw")))  # a plain deletion leaves a sequence gap
    ctl("SEQ_DUP", lambda ls: ls.insert(find("close") + 1, ls[find("close")]))
    ctl("SEQ_ORDER", lambda ls: ls.__setitem__(slice(find("draw"), find("draw") + 2),
                                                [ls[find("draw") + 1], ls[find("draw")]]))
    ctl("SEQ_GAP", lambda ls: ls.pop(find("turn-live")))
    ctl("PROBE_NOT_INERT", lambda ls: ls.__setitem__(find("draw"), ls[find("draw")].replace(" inert=1", " inert=0", 1)))
    ctl("PROBE_FORBIDDEN", lambda ls: ls.__setitem__(find("init"), ls[find("init")].replace(" forb=0", " forb=1", 1)))
    ctl("PROBE_VISIBLE", lambda ls: ls.__setitem__(find("disposition"), ls[find("disposition")].replace(" vis=0", " vis=1", 1)))
    ctl("PROBE_VISIBLE", lambda ls: ls.__setitem__(find("turn-live"), ls[find("turn-live")].replace(" key=0", " key=1", 1)))
    ctl("OWNER_MISMATCH", lambda ls: ls.__setitem__(find("close"), re.sub(r" owner=\d+ ", " owner=99 ", ls[find("close")], 1)))
    ctl("DEBT_AT_CLOSE", lambda ls: ls.__setitem__(find("close"), re.sub(r" fin=\d+ ", " fin=0 ", ls[find("close")], 1)))
    ctl("DRAW_DEPTH", lambda ls: ls.__setitem__(find("draw"), ls[find("draw")].replace(" indraw=1", " indraw=0", 1)))
    ctl("DRAW_PATH", lambda ls: ls.__setitem__(find("draw"), re.sub(r" path=\w+ ", " path=unselected ", ls[find("draw")], 1)))
    ctl("TURN_DEPTH", lambda ls: ls.__setitem__(find("turn-live"), re.sub(r" depth=\d+ ", " depth=1 ", ls[find("turn-live")], 1)))
    ctl("ENDED_COUNT", lambda ls: ls.pop(idx["ENDED"][0]))
    ctl("ENDED_ACCOUNTING", lambda ls: ls.__setitem__(idx["ENDED"][0], re.sub(r" gpu=(\d+)/(\d+)/\d+/", r" gpu=\1/\2/0/", ls[idx["ENDED"][0]], 1)))
    ctl("ENDED_RESULT", lambda ls: ls.__setitem__(idx["ENDED"][0], re.sub(r" failure=\w+ ", " failure=Gpu ", ls[idx["ENDED"][0]], 1)))
    ctl("TOTALS", lambda ls: ls.__setitem__(idx["ENDED"][0], re.sub(r" draws=\d+ ", " draws=7 ", ls[idx["ENDED"][0]], 1)))
    done = 0
    for code, fn in controls:
        try:
            mutated = mutate_lines(text, fn)
        except (IndexError, Gate):
            continue  # the scenario has no such witness (for example refusals have no draw)
        if mutated == text:
            continue  # the anchor value was already what the control writes
        try:
            validate(mutated, scenario)
        except Gate as e:
            if not str(e).startswith(code):
                raise Gate(f"witness control {code}: rejected with the wrong code: {e}")
            done += 1
            continue
        raise Gate(f"witness control {code}: the mutated output was accepted")
    return done


CONSUMER = re.compile(r"^CONSUMER scenario=([\w-]+) ok=(\w+) checks=(\d+) failed=(\d+)$", re.M)


def gate_native(h):
    outputs = {}
    for mode in MODES:
        binary = h.bin / f"consumer-{mode}"
        dep = Path(str(binary) + ".deps.json")
        h.build("consumer", "tests/resident_unattended/consumer", binary, mode,
                extra=["-export-dependencies:json", f"-export-dependencies-file:{dep}"])
        check_closure(h, dep)
        for sc in SCENARIOS:
            o, _ = h.run(f"native-{sc}-{mode}", [str(binary), "--scenario", sc], env=h.native_env, timeout=NATIVE_TIMEOUT)
            m = CONSUMER.search(o)
            if not m or m.group(1) != sc or m.group(2) != "true" or int(m.group(4)) != 0 or int(m.group(3)) < 10:
                raise Gate(f"native {sc} ({mode}): no passing CONSUMER line with checks")
            n = validate(o, sc)
            h.notes[f"witnesses_{sc}_{mode}"] = n
            if sc == "sequence":
                path = re.search(r"^PATH (\w+)$", o, re.M)
                if not path or path.group(1) not in ("drawable", "offscreen"):
                    raise Gate(f"native sequence ({mode}): no selected presentation path")
                h.notes[f"path_{mode}"] = path.group(1)
            if sc == "stall":
                st = re.search(r"^STALL seconds=([\d.]+)$", o, re.M)
                if not st or not 4.5 <= float(st.group(1)) < 20:
                    raise Gate(f"native stall ({mode}): bound not observed")
            outputs[(sc, mode)] = o
    return outputs


def check_closure(h, dep):
    sources = [Path(s) for s in json.loads(Path(dep).read_text())["source_files"]]
    repo = Path(os.path.realpath(REPO))
    for s in sources:
        real = Path(os.path.realpath(s))
        if not real.is_relative_to(repo):
            continue
        rel = real.relative_to(repo)
        if rel.parts[0] in CLOSURE_FORBIDDEN_DIRS:
            raise Gate(f"consumer closure includes {rel}")
        if rel.parts[0] == "tests" and rel.parts[1:3] != ("resident_unattended", "consumer"):
            raise Gate(f"consumer closure includes {rel}")
        if rel.name.endswith("_test.odin"):
            raise Gate(f"consumer closure includes the test file {rel}")
    if not any(Path(os.path.realpath(s)).name == "resident_unattended.odin" for s in sources):
        raise Gate("the consumer closure does not contain the shipped entry")


# ---- controls --------------------------------------------------------------------------------------------

STAGE_PACKAGES = ("window", "metal", "ime", "text", "paths")


def stage_replay(h, case):
    dest = h.evidence / "controls" / case
    if dest.exists():
        raise Gate(f"stage {case} already exists")
    dest.mkdir(parents=True)
    for rel in (*STAGE_PACKAGES, "tests/resident_unattended/replay"):
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(REPO / rel, dest / rel, symlinks=True, ignore=shutil.ignore_patterns("*.o", "bin"))
    (dest / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    return dest


MISMATCH = re.compile(r"MISMATCH trace=(\S+) row=(\d+) op=(\S+) field=(\w+) expected=(-?\d+) actual=(-?\d+)")


def control_mutation(h, case, rel, old, new, trace, row, field, named):
    root = stage_replay(h, case)
    itf = [named[trace]]
    exe = replay_build(h, "checked", root, f"ctl-{case}-pristine")
    replay_run(h, exe, f"ctl-{case}-pristine-run", itf)
    target = root / rel
    original = target.read_text()
    if original.count(old) != 1:
        raise Gate(f"control {case}: expected exactly one anchor in {rel}: {old[:60]!r}")
    target.write_text(original.replace(old, new))
    mexe = replay_build(h, "checked", root, f"ctl-{case}-mutant")
    out, err = replay_run(h, mexe, f"ctl-{case}-mutant-run", itf, expect_fail=True)
    m = MISMATCH.search(out + err)
    if not m:
        raise Gate(f"control {case}: no comparator mismatch from the mutant: {(out + err)[-300:]!r}")
    if (m.group(1), int(m.group(2)), m.group(4)) != (trace, row, field):
        raise Gate(f"control {case}: first mismatch {m.groups()} instead of {(trace, row, field)}")
    target.write_text(original)
    rexe = replay_build(h, "checked", root, f"ctl-{case}-restored")
    replay_run(h, rexe, f"ctl-{case}-restored-run", itf)
    h.note(f"ok   control-{case}: pristine pass, mutant mismatch at {trace} row {row} field {field}, restored pass")


def gate_controls(h, files, named, outputs):
    # adversarial witness changes on the passing native output
    total = 0
    for sc in ("sequence", "recover"):
        total += witness_controls(h, outputs[(sc, "checked")], sc)
    if total < 20:
        raise Gate(f"witness controls: only {total} adversarial changes were exercised")
    h.notes["witness_controls"] = total
    h.note(f"ok   witness-controls {total} adversarial changes rejected with their specific codes")
    # false Lean theorem
    ctl = h.evidence / "controls" / "lean"
    ctl.mkdir(parents=True)
    badlean = ctl / "Contract.lean"
    mutated_lean = gate_verdicts.mutate_conclusion((TESTS / "Contract.lean").read_text(), "expired_at_ns_limit",
                                                 "expired 30000000000 turns = true",
                                                 "expired 30000000000 turns = false")
    badlean.write_text(mutated_lean)
    out, err = h.run("control-lean-false-conclusion", [".raven/raven", "lean", "prove", str(rel_to_repo(badlean))],
                     expect_fail=True)
    gate_verdicts.lean_rejection(h.last_exit, out + err, rel_to_repo(badlean), mutated_lean, "expired_at_ns_limit")
    # one flipped ITF column must fail at its row and field
    exe = h.bin / "replay-checked"
    src = files["lateFinish"]
    replay_run(h, exe, "control-baseline-trace", [named["lateFinish"]])
    data = json.loads(Path(src).read_text())
    row = 5
    if itf_int(data["states"][row]["hc"]) != 0:
        raise Gate("control: the host-close column is not zero before retirement")
    data["states"][row]["hc"] = 1
    flipped = ctl / "flipped.itf.json"
    flipped.write_text(json.dumps(data))
    _, err = replay_run(h, exe, "control-flipped-column", [flipped], expect_fail=True)
    m = MISMATCH.search(err)
    if not m or (int(m.group(2)), m.group(4)) != (row, "hc"):
        raise Gate(f"control: the flipped column was not rejected at row {row} field hc: {err[-300:]!r}")
    h.note(f"ok   control-flipped-column failed at row {row} field hc")
    # staged production mutations: admission, progress, retirement
    control_mutation(h, "admission", "window/resident_unattended.odin",
                     "return !req.config.unattended || unattended_config_failure(req.config, false) != .None",
                     "return unattended_config_failure(req.config, false) != .None",
                     "refuse", 1, "ph", named)
    control_mutation(h, "progress", "window/resident_driver.odin",
                     "rdu_decide(d.u.latch, .Close_Gate, .Live, rdu_stalled(d), .None)",
                     "rdu_decide(d.u.latch, .Close_Gate, .Live, false, .None)",
                     "lateClose", 2, "wf", named)
    control_mutation(h, "retirement", "window/resident_driver.odin",
                     "if s.depth == 0 && s.ph == .Draining && s.det && s.out == 0 {",
                     "if s.depth == 0 && s.ph == .Draining && s.det && s.out >= 0 {",
                     "quarantine", 4, "ph", named)
    # the test-only symbols are unreachable from a consumer
    probe = h.evidence / "controls" / "private"
    probe.mkdir(parents=True)
    (probe / "main.odin").write_text(
        'package main\nimport window "../../../../window"\nmain :: proc() {\n\t_ = window.rdu_decide\n}\n')
    h.run("control-private-symbol", ["odin", "check", str(rel_to_repo(probe)), "-no-entry-point"],
          expect_fail=True)


def finish(h, status, error=None):
    h.summary.append(f"RESULT {status}" + (f": {error}" if error else ""))
    h.summary.append(f"notes {json.dumps(h.notes, sort_keys=True)}")
    text = "\n".join(h.summary) + "\n"
    (h.evidence / "summary.log").write_text(text)
    tmp = REPO / ".raven" / "resident-unattended-check.log.tmp"
    tmp.write_text(text)
    os.replace(tmp, REPO / ".raven" / "resident-unattended-check.log")
    print(("PASS" if status == "PASS" else "FAIL") + f" evidence=.raven/{h.evidence.name} log=.raven/resident-unattended-check.log")


def main():
    h = Harness()
    try:
        gate_tools(h)
        gate_hygiene(h)
        gate_unit(h)
        gate_lean(h)
        files, rand = gate_quint(h)
        named = copy_traces(h, files, rand)
        gate_replay(h, named)
        outputs = gate_native(h)
        gate_controls(h, files, named, outputs)
    except (Gate, gate_verdicts.Reject, subprocess.CalledProcessError, OSError, KeyError, ValueError) as e:
        finish(h, "FAIL", str(e))
        return 1
    finish(h, "PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
