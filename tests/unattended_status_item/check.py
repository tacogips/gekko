#!/usr/bin/env python3
"""Fail-closed acceptance gate of status_item.attach_unattended
(impl-plans/gekko-detached-status/design.md).

Run from the repository root, in the foreground, through mise so the pinned tools are on PATH:

    mise run --jobs 1 verify:unattended-status-item

Nothing here publishes a status item, shows a menu, orders a window or activates an application:
every native child is a finite private LSUIElement accessory process that only builds detached
native objects. Gates, in order (missing evidence is a failure, never a skip):

  tools     odin dev-2026-12, quint, lean and the local bin/raven
  hygiene   every status selector site is reachable only from registered-only procedures; the
            detached procedures, the facade entry and the non-test consumer contain no desktop,
            process, environment or private-API call; required Lean theorems; no absolute paths
  lean      source theorem inventory and handoff to verify:formal
  quint     directed traces with independent final-state expectations, seeded random
            traces with the `safe` invariant
  builds    the package tests, the replay and the non-test consumer in each selected mode (debug; speed only in the release check),
            with memory tracking and fail-on-bad-memory, clipboard disabled; every other
            status_item test and live control is compiled with -build-mode:test and NOT run
  native    detached lifecycle, fault enumeration and worker rejection, per mode, inside a
            bundled accessory app; exact test counts and the explicit DETACHED_MARKER evidence
  replay    every ITF row through the real facade in a fresh process, each selected mode
  consumer  the public non-test consumer, each selected mode
  controls  a truncated trace and a corrupted post-state must each fail the replay

Every child is a direct supervised child with a timeout (30 s native, 1800 s build or check); the
task has a limit. Evidence (argv, exit, complete logs) lives in a unique `unattended-status-item.*`
directory under Raven home; the summary is published as `unattended-status-item-check.log` in Raven home on every outcome.
Scratch is under the supplied TMPDIR. Nothing is deleted here.
"""

import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib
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
import raven_output
TESTS = REPO / "tests" / "unattended_status_item"
PKG = REPO / "status_item"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
MEM = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
       "-define:ODIN_TEST_CLIPBOARD=false"]
NATIVE_TIMEOUT = 30
OTHER_TIMEOUT = shared_build.CHILD_SECONDS
TASK_LIMIT = 4 * shared_build.CHILD_SECONDS
QUINT_SEED = 20261221
RANDOM_TRACES = 8
RANDOM_STEPS = 30
DIRECTED = {"lifecycle": 20, "overflow": 42}
DETACHED_SCENARIOS = (("detached_lifecycle", 0), ("detached_faults", 10), ("detached_capacity", 0))
POPOVER_SCENARIOS = (("popover_views", 0), ("popover_lifecycle", 0),
                     ("popover_faults", 10), ("popover_plain_unchanged", 0))
REQUIRED_THEOREMS = [
    "attach_detached_requests_nothing", "attach_registered_requests_one", "attach_host",
    "update_preserves_host", "update_preserves_regs", "update_preserves_life",
    "update_abort_preserves_committed_state", "update_commit_advances_revision", "update_commit_clears_queue",
    "detach_invalidates_authority", "detach_keeps_serial", "detach_requests_nothing", "reuse_cannot_revive",
    "attach_advances_serial", "stepD_regs", "detached_run_never_registers",
]
# Procedures allowed to contain a system status bar selector or class lookup.
REGISTERED_ONLY = {"acquire_registered", "graph_remove_item"}
STATUS_SELECTORS = ["NSStatusBar", "systemStatusBar", "statusItemWithLength", "removeStatusItem", "statusBar",
                    "NSStatusItem"]
DESKTOP_CALLS = [
    "activate(", '"activate"', "activateIgnoringOtherApps", "orderFront", "makeKeyAndOrderFront", "makeKeyWindow",
    "popUpMenu", "popUpContextMenu", "NSWorkspace", "NSTask", "posix_spawn", "popen", "system(", "unhide",
    "NSStatusBar", "systemStatusBar", "statusItemWithLength", "removeStatusItem", "setActivationPolicy",
    "NSRunningApplication", "terminate", "hide", "get_env", "lookup_env", "args", "getenv",
]
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
BOUND_MARKER = re.compile(r"^DETACHED_MARKER name=(?P<name>\w+) a=(?P<a>\d+) b=(?P<b>\d+) balanced=(?P<balanced>\w+) "
                          r"button_acquired=(?P<button_acquired>\d+) button_dealloc=(?P<button_dealloc>\d+) "
                          r"lookups=(?P<lookups>\d+) attempts=(?P<attempts>\d+) registered=(?P<registered>\d+) "
                          r"removed=(?P<removed>\d+) peak=(?P<peak>\d+)$", re.M)
COLUMNS = ["live0", "live1", "host0", "host1", "rev0", "rev1", "ser0", "ser1", "qn0", "qn1", "ovf0", "ovf1",
           "regs", "peak", "res", "pc", "cap"]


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
        self.evidence = raven_output.fresh("unattended-status-item.")
        self.logs = self.evidence / "logs"
        self.bin = self.evidence / "bin"
        self.logs.mkdir()
        self.bin.mkdir()
        self.summary = []
        self.coverage = {}
        self.builds = shared_build.Builds()
        lean_key = next(k for k in tomllib.loads((REPO / "mise.toml").read_text())["tools"] if k.endswith("/lean4"))
        # The pinned mise install must win over any PATH shim (an elan shim without a default
        # toolchain resolves on PATH yet cannot run), so mise is always consulted first.
        check_tools.use_pinned_lean(REPO, os.environ)
        for tool in ("odin", "quint", "lean", "python3", "codesign"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        if not (raven_output.RAVEN).is_file():
            raise Gate("missing bin/raven (run mise run build:raven)")
        base = os.environ.get("TMPDIR")
        if not base or not Path(base).is_dir():
            base = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True,
                                  check=True).stdout.strip()
            Path(base).mkdir(parents=True, exist_ok=True)
        self.scratch = Path(tempfile.mkdtemp(prefix="unattended-status-item.", dir=base)).resolve()
        self.home = self.scratch / "home"
        self.tmp = self.scratch / "tmp"
        self.home.mkdir()
        self.tmp.mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))
        self.native_env = dict(self.env, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))
        # Never inherit switches that change the library under test.
        for key in [k for k in self.native_env if k.startswith("GEKKO") or k.startswith("ODIN_TEST")]:
            del self.native_env[key]
        self.count = 0
        self.last_exit = None

    def note(self, line):
        self.summary.append(line)
        print(line, flush=True)

    def run(self, name, argv, env=None, timeout=OTHER_TIMEOUT, expect_fail=False):
        if not expect_fail:
            argv = odin_build.shared(argv, REPO)
        remaining = TASK_LIMIT - (time.time() - self.started)
        if remaining <= 0:
            raise Gate(f"{name}: the {TASK_LIMIT}s task limit is exhausted")
        timeout = min(timeout, remaining)
        self.count += 1
        log = self.logs / f"{self.count:03d}-{name}.log"
        start = time.time()
        argv = [str(a) for a in argv]
        proc = subprocess.Popen(argv, cwd=REPO, env=env or self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, start_new_session=True)
        try:
            so, se = proc.communicate(timeout=timeout)
            status, timed_out = proc.returncode, False
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            so, se = proc.communicate()
            status, timed_out = -int(signal.SIGKILL), True
        self.last_exit = status
        with open(log, "wb") as out:
            out.write(f"argv: {argv}\nexit: {status}\ntimeout: {timeout:.0f} timed_out: {timed_out}\n".encode())
            out.write(b"--- stdout ---\n" + so + b"\n--- stderr ---\n" + se)
        rel = rel_to_repo(log)
        self.note(f"{'ok  ' if (status == 0) != expect_fail else 'FAIL'} {name} exit={status} "
                  f"{time.time() - start:.1f}s log={rel}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout:.0f}s (log {rel})")
        if status < 0:
            raise Gate(f"{name}: terminated by signal {-status} (log {rel})")
        if (status == 0) == expect_fail:
            raise Gate(f"{name}: {'unexpected success' if expect_fail else 'failed'} (exit {status}, log {rel})")
        return so.decode(errors="replace"), se.decode(errors="replace")

    def finish(self, ok, error):
        self.note(f"{'PASS' if ok else 'FAIL'} unattended-status-item {time.time() - self.started:.0f}s "
                  f"coverage={json.dumps(self.coverage, sort_keys=True)}")
        text = "\n".join(self.summary) + (f"\nerror: {error}" if error else "") + "\n"
        (self.evidence / "summary.log").write_text(text)
        (raven_output.home() / "unattended-status-item-check.log").write_text(text)


def strip_comments(text):
    return re.sub(r"//[^\n]*", "", text)


def procedures(text):
    """(name, body) of every top-level procedure of an Odin file, comments removed."""
    code = strip_comments(text)
    starts = [(m.start(), m.group(1)) for m in re.finditer(r"^(\w+) :: proc", code, re.M)]
    out = []
    for i, (pos, name) in enumerate(starts):
        end = starts[i + 1][0] if i + 1 < len(starts) else len(code)
        out.append((name, code[pos:end]))
    return out


# ---- gates -------------------------------------------------------------------------------------

def gate_tools(h):
    out, _ = h.run("odin-version", ["odin", "version"])
    want = tomllib.loads((REPO / "mise.toml").read_text())["tools"]["odin"]
    if want not in out:
        raise Gate(f"odin version is not {want}: {out.strip()}")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_hygiene(h):
    native = (PKG / "native.odin").read_text()
    facade = (PKG / "status_item.odin").read_text()
    popover = (PKG / "popover.odin").read_text()
    # 1. every selector site is inside a registered-only procedure
    sites = 0
    for name, body in procedures(native) + procedures(facade) + procedures(popover):
        for token in STATUS_SELECTORS:
            if token in body:
                sites += 1
                if name not in REGISTERED_ONLY:
                    raise Gate(f"status selector {token!r} reachable from {name}, allowed only in {sorted(REGISTERED_ONLY)}")
    if sites < 4:
        raise Gate(f"expected the registered selector sites, found {sites}")
    code = strip_comments(facade)
    if any(t in code for t in STATUS_SELECTORS):
        raise Gate("the facade names a status bar selector; it must go through acquire_registered")
    procs = dict(procedures(native))
    for need in ("acquire_registered", "acquire_detached", "graph_remove_button", "graph_destroy", "menu_owner"):
        if need not in procs:
            raise Gate(f"native.odin lacks {need}")
    for name in ("acquire_detached", "graph_remove_button", "menu_owner", "install_graph"):
        for token in DESKTOP_CALLS:
            if token in procs[name]:
                raise Gate(f"{name} contains {token!r}")
    if "NSButton" not in procs["acquire_detached"] or "initWithFrame" not in procs["acquire_detached"]:
        raise Gate("acquire_detached must build an actual NSButton with a frame")
    if "attach_unattended :: proc(spec: Spec) -> (Handle, Result)" not in facade:
        raise Gate("the public attach_unattended signature changed")
    attach_body = dict(procedures(facade)).get("attach_unattended", "")
    if not attach_body or re.search(r"\bODIN_TEST\b", attach_body):
        raise Gate("attach_unattended must be available outside tests")
    # 2. the whole production facade stays free of process, environment and desktop switches
    for path in (PKG / "status_item.odin", PKG / "native.odin"):
        text = strip_comments(path.read_text())
        for token in ("core:os", "os.args", "get_env", "lookup_env", "getenv", "NSWorkspace", "NSTask",
                      "orderFront", "activateIgnoringOtherApps", "popUpMenu", "NSRunningApplication"):
            if token in text:
                raise Gate(f"{path.name}: forbidden {token!r}")
        if re.search(r"^import\s+(?:\w+\s+)?\"[^\"]*(window|metal|ui|gpu|bridge|text)\b", text, re.M):
            raise Gate(f"{path.name}: imports a window, Metal or UI package")
    # Popover presentation selectors must follow the early return for detached hosts.
    popover_procs = dict(procedures(popover))
    for selector, entry in (("makeKeyAndOrderFront:", "popover_show"), ("activateIgnoringOtherApps:", "popover_show"),
                            ("performClick:", "menu_show")):
        literal = f'"{selector}"'
        body = popover_procs.get(entry, "")
        guard = re.search(r"if g\.host != \.Registered[^\n]*\{ return(?: true)? \}", body)
        if strip_comments(popover).count(literal) != 1 or guard is None or body.find(literal) < guard.end():
            raise Gate(f"popover.odin: {selector} must follow the registered host guard in {entry}")
    popover_code = strip_comments(popover)
    for token in ("core:os", "os.args", "get_env", "lookup_env", "getenv", "NSWorkspace", "NSTask",
                  "orderFront", "popUpMenu", "addObserver:", "addLocalMonitor", "addGlobalMonitor"):
        if token in popover_code:
            raise Gate(f"popover.odin: forbidden {token!r}")
    # 3. the consumer: public import only, never the registered entry
    cons = (PKG / "unattended_consumer" / "main.odin").read_text()
    if re.search(r"\bsi\.attach\(", cons):
        raise Gate("the unattended consumer calls the registered attach")
    imports = set(re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', cons, re.M))
    if imports - {"core:fmt", "core:mem", "core:os", "core:thread", "../"}:
        raise Gate(f"consumer imports outside the allowed set: {sorted(imports)}")
    # 4. no machine specific paths in anything new
    for path in [*TESTS.rglob("*"), PKG / "detached_test.odin", PKG / "detached_replay_test.odin", PKG / "popover_test.odin",
                 PKG / "unattended_consumer" / "main.odin"]:
        if path.is_file() and path.suffix in (".odin", ".py", ".lean", ".qnt", ".md") and path != Path(__file__).resolve():
            if re.search(r"/(?:tmp|private|Users|Volumes)/", path.read_text()):
                raise Gate(f"{rel_to_repo(path)}: machine-specific absolute path")
    lean = (TESTS / "Contract.lean").read_text()
    lean_code = re.sub(r"--[^\n]*", "", re.sub(r"/-.*?-/", "", lean, flags=re.S))
    for banned in ("sorry", "axiom", "native_decide", "unsafe", "implemented_by", "partial"):
        if re.search(rf"\b{banned}\b", lean_code):
            raise Gate(f"Contract.lean uses {banned!r}")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"^theorem {thm}\b", lean, re.M):
            raise Gate(f"required theorem missing: {thm}")
    h.coverage["selector_sites"] = sites
    h.note("ok   hygiene")


def gate_lean(h):
    source = TESTS / "Contract.lean"
    h.coverage["lean_theorems"] = gate_verdicts.theorem_count(source)
    print("proofs of tests/unattended_status_item/Contract.lean: verify:formal", flush=True)


def load_trace(path):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    return states


def trace_rows(states):
    rows = []
    for n, s in enumerate(states):
        cols = [itf_int(s["live"][0]), itf_int(s["live"][1]), itf_int(s["host"][0]), itf_int(s["host"][1]),
                itf_int(s["rev"][0]), itf_int(s["rev"][1]), itf_int(s["ser"][0]), itf_int(s["ser"][1]),
                itf_int(s["qn"][0]), itf_int(s["qn"][1]), itf_int(s["ovf"][0]), itf_int(s["ovf"][1]),
                itf_int(s["regs"]), itf_int(s["peak"]), itf_int(s["res"]), itf_int(s["pc"]),
                itf_int(s["cap"][0]) + 2 * itf_int(s["cap"][1])]
        rows.append((n, s["op"], itf_int(s["a"]), cols))
    return rows


def rows_text(rows):
    return "".join(f"ROW {n} {op} {a} | " + " ".join(str(c) for c in cols) + "\n" for n, op, a, cols in rows)


def quint_run(h, name, step, steps, samples, seed, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    h.run(name, ["quint", "run", "tests/unattended_status_item/host.qnt", "--backend", "rust", "--init", "init",
                 "--step", step, "--max-steps", str(steps), "--max-samples", str(samples), "--invariant", "safe",
                 "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"])
    files = sorted(outdir.glob("*.itf.json"))
    if not files:
        raise Gate(f"{name}: no ITF traces")
    return files


def gate_quint(h):
    traces = {}
    for name, length in DIRECTED.items():
        files = quint_run(h, f"quint-{name}", name, length, 1, QUINT_SEED, h.evidence / "quint" / name)
        states = load_trace(files[0])
        require_length(states, length + 1)
        last = states[-1]
        regs = itf_int(last["regs"]), itf_int(last["peak"])
        if regs != (0, 0):
            raise Gate(f"directed trace {name}: registrations {regs}")
        live = [itf_int(v) for v in last["live"]]
        ser = [itf_int(v) for v in last["ser"]]
        want = {"lifecycle": ([0, 0], [3, 1]), "overflow": ([0, 0], [2, 0])}[name]
        if (live, ser) != want:
            raise Gate(f"directed trace {name}: final live/serial {(live, ser)} != {want}")
        results = [itf_int(s["res"]) for s in states[1:]]
        for code in ((1, 5, 8) if name == "lifecycle" else (5, 7)):
            if code not in results:
                raise Gate(f"directed trace {name}: result code {code} never occurs")
        traces[name] = files[0]
    files = quint_run(h, "quint-random", "step", RANDOM_STEPS, RANDOM_TRACES, QUINT_SEED, h.evidence / "quint" / "random")
    for i, f in enumerate(files[:RANDOM_TRACES]):
        load_trace(f)
        traces[f"random{i}"] = f
    h.coverage["traces"] = len(traces)
    return traces


def build_bundle(h, exe, label):
    """The test executable as a private LSUIElement accessory bundle: no Dock icon, never active."""
    app = h.bin / f"{label}.app"
    binary = app / "Contents/MacOS/Accessory"
    binary.parent.mkdir(parents=True)
    shutil.copy2(exe, binary)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": binary.name, "CFBundleIdentifier": "org.gekko.tests.detachedstatus",
        "CFBundlePackageType": "APPL", "LSUIElement": True,
    }))
    h.run(f"sign-{label}", ["codesign", "--force", "--sign", "-", app])
    return binary


def odin_test_exe(pkg, mode, out, inline=True):
    return ["odin", "build", pkg, "-build-mode:test", "-vet", *MODES[mode], *MEM,
            f"-define:ODIN_TEST_INLINE={'true' if inline else 'false'}", f"-out:{out}"]


def test_binary(h, mode, label, inline=True):
    """The status_item test binary of one configuration, built once and selected at run time."""
    def build():
        exe = h.bin / label
        h.run(f"build-{label}", odin_test_exe("status_item", mode, exe, inline))
        return exe

    return h.builds.get(REPO, "status_item", ["test", *MODES[mode], *MEM, inline], build)


def run_selected(h, label, binary, name, args=(), expect_fail=False):
    """Runs exactly the one test `name`; `args` are the positional arguments it takes."""
    argv = gate_verdicts.selection_argv(binary, "status_item", [name])
    out, err = h.run(label, [*argv, *args], env=h.native_env, timeout=NATIVE_TIMEOUT, expect_fail=expect_fail)
    gate_verdicts.tests_ran(out + err, [name])
    return out, err


def check_test_log(text, expected, label):
    m = re.search(r"Finished (\d+) tests?", text)
    if not m or int(m.group(1)) != expected or expected == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    # Odin prints the singular form when exactly one test ran.
    if not re.search(r"(All tests were successful|The test was successful)\.", text):
        raise Gate(f"{label}: not all tests were successful")
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp|leaked|\bFAILED\b", text):
        raise Gate(f"{label}: memory, skip or failure diagnostics in the log")


def markers(text, label):
    return {m["name"]: m for m in BOUND_MARKER.finditer(text)}


def require_length(rows, want):
    if len(rows) != want:
        raise Gate(f"truncated or padded trace: {len(rows)} rows, want {want}")


def zero_registration(m, label, need_button=True):
    lookups, attempts, registered, removed, peak = (int(m[k]) for k in ("lookups", "attempts", "registered", "removed", "peak"))
    if (lookups, attempts, registered, removed, peak) != (0, 0, 0, 0, 0):
        raise Gate(f"{label}: system registration evidence nonzero {(lookups, attempts, registered, removed, peak)}")
    if m["balanced"] != "true":
        raise Gate(f"{label}: per-kind release balance is not exact")
    if (need_button and int(m["button_acquired"]) <= 0) or m["button_acquired"] != m["button_dealloc"]:
        raise Gate(f"{label}: button acquisitions {m['button_acquired']} and deallocation witnesses {m['button_dealloc']} differ")


def gate_native(h):
    for mode in MODES:
        # the worker rejection runs on a non-main thread and has no application
        exe = test_binary(h, mode, f"worker-{mode}", inline=False)
        out, err = run_selected(h, f"test-worker-{mode}", exe, "detached_worker_rejection")
        check_test_log(out + err, 1, f"worker-{mode}")
        for scenario, floor in (*DETACHED_SCENARIOS, *POPOVER_SCENARIOS):
            exe = test_binary(h, mode, f"inline-{mode}")
            binary = build_bundle(h, exe, f"{scenario}-{mode}")
            out, err = run_selected(h, f"test-{scenario}-{mode}", binary, scenario)
            check_test_log(out + err, 1, f"{scenario}-{mode}")
            ms = markers(out + err, scenario)
            key = scenario.split("_", 1)[1]
            if key not in ms:
                raise Gate(f"{scenario}-{mode}: DETACHED_MARKER for {key} missing")
            zero_registration(ms[key], f"{scenario}-{mode}")
            if floor > 0 and min(int(ms[key]["a"]), int(ms[key]["b"])) < floor:
                raise Gate(f"{scenario}-{mode}: too few fault ordinals ({ms[key]['a']}, {ms[key]['b']})")
            h.note(f"mark {scenario}-{mode} {ms[key].group(0)}")
        h.coverage[f"native_{mode}"] = 1 + len(DETACHED_SCENARIOS) + len(POPOVER_SCENARIOS)


def gate_replay(h, traces, controls=True):
    exes = {}
    for mode in MODES:
        exes[mode] = build_bundle(h, test_binary(h, mode, f"inline-{mode}"), f"replay-{mode}")
    rows_dir = h.evidence / "rows"
    rows_dir.mkdir()
    total = 0
    for name, path in sorted(traces.items()):
        rows = trace_rows(load_trace(path))
        file = rows_dir / f"{name}.rows"
        file.write_text(rows_text(rows))
        for mode, binary in exes.items():
            out, err = run_selected(h, f"replay-{name}-{mode}", binary, "detached_replay", [file])
            check_test_log(out + err, 1, f"replay-{name}-{mode}")
            m = re.search(r"^DETACHED_REPLAY rows=(\d+) mismatches=(\d+)$", out, re.M)
            if not m or int(m.group(1)) != len(rows) or int(m.group(2)) != 0:
                raise Gate(f"replay-{name}-{mode}: marker {m.group(0) if m else None}, want rows={len(rows)} mismatches=0")
            if len(re.findall(r"^STEP ", out, re.M)) != len(rows):
                raise Gate(f"replay-{name}-{mode}: step lines do not match the trace")
            ms = markers(out + err, name)
            if "replay" not in ms:
                raise Gate(f"replay-{name}-{mode}: DETACHED_MARKER missing")
            attached = any(op == "attachD" for _, op, _, _ in rows)
            zero_registration(ms["replay"], f"replay-{name}-{mode}", need_button=attached)
            total += len(rows)
    h.coverage["replay_rows"] = total
    if not controls:
        return
    # negative controls: a truncated trace and a corrupted post-state must fail, in each selected mode
    lc = trace_rows(load_trace(traces["lifecycle"]))
    try:
        require_length(lc[: len(lc) // 2], DIRECTED["lifecycle"] + 1)
    except Gate:
        pass
    else:
        raise Gate("control: a truncated trace was accepted")
    corrupt_rows = [(n, op, a, list(cols)) for n, op, a, cols in lc]
    n, op, a, cols = corrupt_rows[8]
    cols[COLUMNS.index("qn0")] += 1
    corrupted = rows_dir / "corrupted.rows"
    corrupted.write_text(rows_text(corrupt_rows))
    for mode, binary in exes.items():
        out, err = run_selected(h, f"control-corrupt-{mode}", binary, "detached_replay", [corrupted],
                                expect_fail=True)
        if not re.search(r"^MISMATCH row=\d+ op=\w+ field=\w+ expected=\d+ actual=\d+$", out, re.M):
            raise Gate(f"control-corrupt-{mode}: no explicit MISMATCH line")
    h.coverage["controls"] = ["corrupted post-state", "truncated trace"]


def gate_consumer(h):
    for mode in MODES:
        exe = h.bin / f"consumer-{mode}"
        h.run(f"build-consumer-{mode}", ["odin", "build", "status_item/unattended_consumer", "-vet", *MODES[mode],
                                         f"-out:{exe}"])
        out, _ = h.run(f"otool-consumer-{mode}", ["otool", "-L", exe])
        libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
        if any(not lib.startswith(SYSTEM_PREFIXES) for lib in libs) or not any("AppKit" in lib for lib in libs):
            raise Gate(f"consumer-{mode}: unexpected dependencies {libs}")
        binary = build_bundle(h, exe, f"consumer-{mode}")
        out, err = h.run(f"run-consumer-{mode}", [binary], env=h.native_env, timeout=NATIVE_TIMEOUT)
        m = re.search(r"^UNATTENDED_CONSUMER ok=1 checks=(\d+) failures=0$", out, re.M)
        if not m or int(m.group(1)) < 20 or re.search(r"FAIL|leak:", err):
            raise Gate(f"consumer-{mode}: marker {m.group(0) if m else None}, stderr {err.strip()[:200]!r}")
        h.coverage[f"consumer_{mode}"] = int(m.group(1))


REP_ANCHOR = "img := make_pair_image(f.images, g.space)"
RETIRE_BUTTON_ANCHOR = '\t\t\tintrinsics.objc_send(nil, btn, "setAction:", NS.SEL(nil))\n' \
                       '\t\t\tintrinsics.objc_send(nil, btn, "setTarget:", Id(nil))\n'


def control_popover_buttons(h):
    case = "popover-retired-row"
    root = h.evidence / "staged" / case
    staged = root / "status_item"
    shutil.copytree(PKG / "state", staged / "state", ignore=shutil.ignore_patterns("__pycache__"))
    for name in ("status_item.odin", "native.odin", "popover.odin", "native_test.odin", "detached_test.odin",
                 "popover_test.odin"):
        shutil.copyfile(PKG / name, staged / name)
    source = staged / "popover.odin"
    original = source.read_text()
    if original.count(RETIRE_BUTTON_ANCHOR) != 1 or original != (PKG / "popover.odin").read_text():
        raise Gate(f"{case}: staged source or mutation anchor differs from the checkout")

    def run(label, expect_fail=False):
        exe = h.bin / f"{case}-{label}"
        h.run(f"compile-{case}-{label}", odin_test_exe(staged, "debug", exe))
        binary = build_bundle(h, exe, f"{case}-{label}")
        out, err = run_selected(h, f"{case}-{label}", binary, "popover_lifecycle", expect_fail=expect_fail)
        result = h.last_exit
        if not expect_fail:
            check_test_log(out + err, 1, label)
        elif result != 1 or "retired row must have nil target" not in out + err:
            raise Gate(f"{case}: retained old row did not fail the target assertion")
        ms = markers(out + err, label)
        if "lifecycle" not in ms:
            raise Gate(f"{case}: missing lifecycle marker")
        zero_registration(ms["lifecycle"], label)

    run("pristine")
    source.write_text(original.replace(RETIRE_BUTTON_ANCHOR, ""))
    run("mutant", expect_fail=True)
    h.coverage.setdefault("controls", []).append(case)


def gate_compile_only(h):
    """Compile, never run: the whole package test binary (ordinary live status-item controls included),
    the example, and the staged-source compatibility of status_item/check.py."""
    for mode in MODES:
        out = h.bin / f"all-tests-{mode}"
        h.run(f"compile-package-tests-{mode}", ["odin", "build", "status_item", "-build-mode:test", "-vet",
                                                *MODES[mode], *MEM, f"-out:{out}"])
        ex = h.bin / f"example-{mode}"
        h.run(f"compile-example-{mode}", ["odin", "build", "status_item/example", "-vet", *MODES[mode], f"-out:{ex}"])
        ct = h.bin / f"consumer-test-{mode}"
        h.run(f"compile-consumer-test-{mode}", ["odin", "build", "status_item/consumer_test", "-build-mode:test",
                                                "-vet", *MODES[mode], *MEM, f"-out:{ct}"])
    # The staged native sources of status_item/check.py (state, native, native_test, facade) must
    # still compile with the host change, pristine and with its unique second-representation anchor
    # mutated. Compile only: the live controls are never run by this gate.
    native = (PKG / "native.odin").read_text()

    def compile_staged(case, text):
        root = h.evidence / "staged" / case
        shutil.copytree(PKG / "state", root / "status_item" / "state", ignore=shutil.ignore_patterns("__pycache__"))
        for name in ("native_test.odin", "status_item.odin", "popover.odin"):
            shutil.copyfile(PKG / name, root / "status_item" / name)
        (root / "status_item" / "native.odin").write_text(text)
        h.run(f"compile-staged-{case}", ["odin", "build", root / "status_item", "-build-mode:test", "-vet",
                                         *MODES["debug"], *MEM, f"-out:{h.bin}/staged-{case}"])

    compile_staged("pristine", native)
    def controls():
        compile_staged("mutant", native.replace(REP_ANCHOR, "img := make_image(f.images.one, g.space)"))
        control_popover_buttons(h)

    fault_controls.gate("verify:unattended-status-item", h.coverage["consumer_debug"], [
        fault_controls.Anchor("second representation", "status_item/native.odin", REP_ANCHOR),
        fault_controls.Anchor("popover-retired-row", "status_item/popover.odin", RETIRE_BUTTON_ANCHOR),
    ], controls, root=REPO)


def main():
    h, ok, error = None, False, None
    try:
        h = Harness()
        pinned = {str(p.relative_to(REPO)): p.read_bytes() for p in list(TESTS.rglob("*")) + list(PKG.rglob("*"))
                  if p.is_file() and p.suffix in (".odin", ".lean", ".qnt", ".py")}
        gate_tools(h)
        gate_hygiene(h)
        gate_lean(h)
        traces = gate_quint(h)
        gate_native(h)
        gate_replay(h, traces)
        gate_consumer(h)
        gate_compile_only(h)
        for rel, data in pinned.items():
            if not (REPO / rel).is_file() or (REPO / rel).read_bytes() != data:
                raise Gate(f"{rel} changed while the gate ran")
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on anything unexpected
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            h.finish(ok, error)
            print(f"evidence: {rel_to_repo(h.evidence)}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
