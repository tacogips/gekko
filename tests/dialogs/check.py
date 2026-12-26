#!/usr/bin/env python3
"""Fail-closed acceptance gate for the Gekko dialogs package (impl-plans/gekko-dialogs/design.md).

Run from the repository root, in the foreground, through mise so the pinned tools are on PATH:

    mise run --jobs 1 verify:dialogs

`check.py --headless` (run by verify:file-sheet) omits the demo smoke and the AppKit fixtures.

Gates, in order (missing evidence is a failure, never a skip):

  tools         odin dev-2026-12, quint, lean and the local .raven/raven
  hygiene       production dependency closure, forbidden imports and tokens, public surface
  state tests   `odin test tests/dialogs/state`, each selected mode, bad memory fatal
  production    the demo builds without the test define: no fixture symbol in the binary, a consumer
                naming a hook fails to compile without the define and compiles with it
  demo          `--smoke` of the external consumer (no dialog is presented)
  Lean          `.raven/raven lean prove`, the audited olean, `lean --run Eval.lean` on the vectors and
                a seeded random corpus
  replay        the Odin driver of the production transitions prints the same lines as Lean, checked
                and speed, with coverage of every operation and result
  Quint         typecheck, four directed witnesses and 100 seeded random traces of at most 20 steps,
                replayed against the production transitions in each selected mode
  fixtures      the isolated main-thread AppKit scenarios, one process each, each selected mode, with a
                private HOME and TMPDIR (no preferences, no user input)
  controls      one changed Lean conclusion, a mutated production decision and a corrupted ITF trace
                must each fail for the intended reason alone (scripts/gate_verdicts.py)

Evidence (argv, exit status, timeout and complete log of every child) lives in a unique
`.raven/dialogs.XXXXXXXX` directory; `summary.log` there is published as `.raven/dialogs-check.log`
on every outcome. Scratch space is a private run directory under the scripts/odin_paths.py build root,
itself inside the evidence directory. Nothing is deleted here; the coordinator owns cleanup.
"""

import hashlib
import json
import os
import random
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
TESTS = REPO / "tests" / "dialogs"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
HOOKS = "-define:DIALOGS_TEST_HOOKS=true"
MEM = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
SCENARIOS = ["no_app", "validation", "choose_buttons", "open_panel", "allocation", "reentry", "host_modal",
             "prohibited", "focus", "stale"]
FIXTURE_TIMEOUT = 90
OTHER_TIMEOUT = 600
QUINT_SEED = 20261221
QUINT_TRACES = 100
QUINT_STEPS = 20
RANDOM_SEED = 20261222
DIRECTED = {  # name: (budget, expected operation result codes)
    "nested": (7, [1, 3, 0, 2, 2, 1, 1]),
    "duplicate": (7, [0, 1, 0, 0, 0, 1, 0]),
    "cancelAfter": (4, [0, 1, 0, 1]),
    "reuse": (7, [0, 1, 1, 0, 0, 1, 1]),
}
REQUIRED_THEOREMS = [
    "worker_rejected", "nested_rejected", "invalid_rejected", "enter_pending", "finish_not_pending",
    "finish_stale", "finish_live", "second_finish_ignored", "finish_counts_once", "cancellation_has_no_payload",
    "accepted_index_bounded", "choice_accept_bounds", "choice_last_cancels", "choice_bad_count", "take_resets",
    "take_once", "release_resets", "reuse_after_failure", "previous_token_stale", "inv_enter", "inv_finish",
    "inv_take", "inv_release",
]
ALWAYS_FORBIDDEN = [
    "core:os", "core:c/libc", "NSTask", "NSWorkspace", "NSUserDefaults", "NSURLSession", "WKWebView",
    "posix_spawn", "system(", "popen",
]
# Host-affecting calls the production files never make (hooks.odin is compiled out of production).
PRODUCTION_FORBIDDEN_TOKENS = ALWAYS_FORBIDDEN + [
    "setActivationPolicy", "setDelegate", "finishLaunching", "stopModal", "abortModal", "runModalSession",
]
FORBIDDEN_PACKAGES = ["status_item", "window", "ime", "text", "ui", "gpu", "metal", "bridge", "paths"]
HOOK_SYMBOLS = [b"GekkoDialogsFixtureTarget", b"test_arm", b"test_observation", b"Test_Observation",
                b"kCFRunLoopCommonModes", b"timerWithTimeInterval"]


class Gate(Exception):
    pass


def rel_to_repo(path):
    """Checkout-relative path; .raven may be a symlink to an external build directory."""
    path = Path(path)
    if not path.is_absolute():
        return path
    for base, prefix in ((REPO, Path()), ((REPO / ".raven").resolve(), Path(".raven"))):
        try:
            return prefix / path.relative_to(base)
        except ValueError:
            continue
    raise Gate(f"path outside the checkout and .raven: {path.name}")


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def itf_int(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


class Harness:
    def __init__(self):
        os.chdir(REPO)
        Path(".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="dialogs.", dir=".raven")).resolve()
        self.logs = self.evidence / "logs"
        self.logs.mkdir()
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
        build_root = self.evidence / "build-root"
        build_root.mkdir()
        path_env = dict(os.environ, ODIN_BUILD_ROOT=str(build_root))
        scratch_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True,
                                      text=True, check=True, env=path_env).stdout.strip()
        if not scratch_root or not Path(scratch_root).resolve().is_relative_to(self.evidence):
            raise Gate("scratch root is not inside the evidence directory")
        self.scratch = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.home = self.scratch / "home"
        self.tmp = self.scratch / "tmp"
        self.home.mkdir()
        self.tmp.mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))
        self.fixture_env = dict(self.env, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))
        self.count = 0

    def note(self, line):
        self.summary.append(line)
        print(line, flush=True)

    def run(self, name, argv, env=None, timeout=OTHER_TIMEOUT, expect_fail=False, stdout_to=None):
        self.count += 1
        log = self.logs / f"{self.count:03d}-{name}.log"
        start = time.time()
        with open(log, "wb") as out:
            proc = subprocess.Popen(argv, cwd=REPO, env=env or self.env, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, start_new_session=True)
            try:
                so, se = proc.communicate(timeout=timeout)
                status = proc.returncode
                timed_out = False
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                so, se = proc.communicate()
                status, timed_out = -9, True
            out.write(f"argv: {argv}\nexit: {status}\ntimeout: {timeout} timed_out: {timed_out}\n".encode())
            out.write(b"--- stdout ---\n" + so + b"\n--- stderr ---\n" + se)
        if stdout_to is not None:
            Path(stdout_to).write_bytes(so)
        rel = rel_to_repo(log)
        self.last_exit = status
        self.note(f"{'ok  ' if (status == 0) != expect_fail else 'FAIL'} {name} exit={status} "
                  f"{time.time() - start:.1f}s log={rel}")
        if timed_out:
            raise Gate(f"{name}: timeout after {timeout}s (log {rel})")
        if (status == 0) == expect_fail:
            raise Gate(f"{name}: {'unexpected success' if expect_fail else 'failed'} (exit {status}, log {rel})")
        return so.decode(errors="replace"), se.decode(errors="replace")

    def build(self, name, pkg, out, mode, extra=()):
        return self.run(f"build-{name}-{mode}", ["odin", "build", pkg, "-vet", *MODES[mode], *extra,
                                                  f"-out:{out}"])


def source_files(pkg, tests=False):
    return [p for p in sorted(Path(pkg).rglob("*.odin")) if tests or not p.name.endswith("_test.odin")]


def gate_tools(h):
    out, _ = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in out:
        raise Gate(f"odin version is not dev-2026-12: {out.strip()}")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_hygiene(h):
    forbid = [a for p in FORBIDDEN_PACKAGES for a in ("--forbid", p)]
    h.run("deps-dialogs", [sys.executable, "-B", DEPS, "dialogs", "--require", "dialogs/state", *forbid,
                           "--forbid-tests-under", "."])
    h.run("deps-state", [sys.executable, "-B", DEPS, "dialogs/state", *forbid, "--forbid-tests-under", "."])
    h.run("deps-demo", [sys.executable, "-B", DEPS, "tests/dialogs/demo", "--require", "dialogs",
                        "--require", "status_item"])
    h.run("darwin-imports", [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/darwin_imports.py", "."])
    for path in source_files("dialogs"):
        text = path.read_text()
        tokens = ALWAYS_FORBIDDEN if path.name == "hooks.odin" else PRODUCTION_FORBIDDEN_TOKENS
        for token in tokens:
            if token in text:
                raise Gate(f"{path}: forbidden token {token!r}")
        if re.search(r"/(?:tmp|private|Users|Volumes)/", text):
            raise Gate(f"{path}: machine-specific absolute path")
    # The modal observer must stay passive: it may never confer focus on the dialog it tests.
    hooks = (REPO / "dialogs" / "hooks.odin").read_text()
    start = hooks.find("\ttick :: proc(timer: Id)")
    end = hooks.find("\thost_tick :: proc", start)
    if start < 0 or end < start:
        raise Gate("hooks.odin: modal observer tick not found")
    observer = hooks[start:end]
    for call in ("activateIgnoringOtherApps", "activateWithOptions", '"activate"', "makeKeyAndOrderFront",
                 "makeKeyWindow", "orderFront", "setActivationPolicy"):
        if call in observer:
            raise Gate(f"hooks.odin: modal observer must be passive, found {call!r}")
    facade = (REPO / "dialogs" / "dialogs.odin").read_text()
    for sig in (r"choose\s*::\s*proc\(title, message: string, labels: \[\]string\) -> \(index: int, result: Result\)",
                r"open_file\s*::\s*proc\(title, prompt: string, allocator := context\.allocator\) -> \(path: string, result: Result\)",
                r"Result\s*::\s*enum\s*\{\s*Accepted,\s*Cancelled,\s*Invalid,\s*Unavailable,\s*Allocation,\s*\}"):
        if not re.search(sig, facade):
            raise Gate(f"public contract not found: {sig}")
    public, previous = [], ""
    for line in facade.splitlines():
        m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*::", line)
        if m and not previous.startswith("@(private"):
            public.append(m.group(1))
        if line.strip():
            previous = line
    if sorted(public) != ["Result", "choose", "open_file"]:
        raise Gate(f"unexpected public declarations in dialogs.odin: {public}")
    for name in ("Contract.lean", "Eval.lean", "lifecycle.qnt", "vectors.txt"):
        if not (TESTS / name).is_file():
            raise Gate(f"missing {name}")
    lean = (TESTS / "Contract.lean").read_text()
    for banned in ("sorry", "axiom ", "native_decide", "unsafe", "implemented_by"):
        if banned in lean:
            raise Gate(f"Contract.lean uses {banned!r}")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"^theorem {thm}\b", lean, re.M):
            raise Gate(f"required theorem missing: {thm}")


def gate_state_tests(h):
    for mode in MODES:
        h.run(f"state-tests-{mode}", ["odin", "test", "tests/dialogs/state","-vet", *MODES[mode], *MEM,
                                      f"-out:{h.scratch}/state-{mode}"])


def gate_production(h, smoke=True):
    for mode in MODES:
        out = h.scratch / f"demo-{mode}"
        h.build("demo", "tests/dialogs/demo", out, mode)
        data = out.read_bytes()
        for sym in HOOK_SYMBOLS:
            if sym in data:
                raise Gate(f"production demo ({mode}) contains test hook symbol {sym!r}")
        if smoke:
            h.run(f"demo-smoke-{mode}", [str(out), "--smoke"], env=h.fixture_env, timeout=60)
    h.run("hooks-compile-with-define", ["odin", "check", "tests/dialogs/negative", "-vet", HOOKS])
    out, err = h.run("hooks-absent-without-define", ["odin", "check", "tests/dialogs/negative", "-vet"], expect_fail=True)
    gate_verdicts.hooks_absent(h.last_exit, out + err, "tests/dialogs/negative/main.odin", 11, "dlg",
                               ["test_arm"],
                               ["Error: Cannot determine type for implicit selector expression '.None'"])


# ---- corpus ----------------------------------------------------------------------------------

def random_corpus(seed, traces=60, length=32):
    rng = random.Random(seed)
    lines = []
    for t in range(traces):
        lines.append(f"T random_{t}")
        for _ in range(length):
            k = rng.choice(["admit", "admit", "finish", "native", "native", "take", "take", "release"])
            if k == "admit":
                args = (rng.randint(0, 1), rng.randint(0, 1), rng.randint(0, 1), rng.randint(0, 5))
            elif k == "finish":
                args = (rng.choice([0, 0, 0, 1, 2]), rng.randint(0, 4), rng.randint(-1, 3), rng.randint(0, 1))
            elif k == "native":
                args = (rng.choice([0, 0, 0, 1, 2]), rng.randint(-1, 5), 0, 0)
            else:
                args = (rng.choice([0, 0, 0, 1, 2]), 0, 0, 0)
            lines.append(f"{k} " + " ".join(str(a) for a in args))
    return "\n".join(lines) + "\n"


def parse_rows(lines):
    rows = []
    for line in lines:
        m = re.match(r"V (\S+) (\d+) (\w+) (-?\d+) (-?\d+) (-?\d+) (-?\d+) \| (-?\d+) (-?\d+) (-?\d+) (-?\d+) \| "
                     r"(-?\d+) (-?\d+) (-?\d+) (-?\d+) (-?\d+) (-?\d+) (-?\d+)$", line)
        if not m:
            raise Gate(f"malformed vector line: {line!r}")
        rows.append(m.groups())
    return rows


def check_coverage(rows):
    seen = {}
    takes = set()
    for g in rows:
        op, code = g[2], int(g[7])
        seen.setdefault(op, set()).add(code)
        if op == "take" and code == 1:
            takes.add(int(g[8]))
    want = {"admit": {0, 1, 2, 3}, "finish": {0, 1}, "native": {0, 1}, "take": {0, 1}, "release": {0}}
    for op, codes in want.items():
        if not codes <= seen.get(op, set()):
            raise Gate(f"coverage: {op} codes {sorted(seen.get(op, set()))} lack {sorted(codes - seen.get(op, set()))}")
    if not {0, 1, 3, 4} <= takes:
        raise Gate(f"coverage: taken results {sorted(takes)} lack Accepted, Cancelled, Unavailable or Allocation")


def gate_lean_and_replay(h):
    lean_dir = h.evidence / "lean"
    lean_dir.mkdir()
    corpus = lean_dir / "corpus.txt"
    corpus.write_text((TESTS / "vectors.txt").read_text() + random_corpus(RANDOM_SEED))
    source, evalsrc = TESTS / "Contract.lean", TESTS / "Eval.lean"
    digests = {p: sha256(p) for p in (source, evalsrc)}
    out, err = h.run("lean-prove", [".raven/raven", "lean", "prove", "tests/dialogs/Contract.lean"])
    text = out + err
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", text)
    n_thm = len(re.findall(r"^theorem ", source.read_text(), re.M))
    if not m or int(m.group(2)) < n_thm:
        raise Gate("Lean axiom audit evidence missing or too few theorems")
    h.notes["lean_theorems"] = int(m.group(2))
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "tests/dialogs/Contract.lean"], env=env)
    if not (olean / "tests" / "dialogs" / "Contract.olean").is_file():
        raise Gate("the audited tests/dialogs/Contract.olean was not published")
    raw = lean_dir / "lean.txt"
    h.run("lean-eval", ["lean", "--run", "tests/dialogs/Eval.lean", str(corpus)], env=env, stdout_to=raw)
    for path, digest in digests.items():
        if sha256(path) != digest:
            raise Gate(f"{path.name} changed during proof")
    lean_lines = raw.read_text().splitlines()
    rows = parse_rows(lean_lines)
    if len(rows) < 500:
        raise Gate(f"Lean oracle printed only {len(rows)} steps")
    check_coverage(rows)
    h.notes["vector_steps"] = len(rows)
    replay = {}
    for mode in MODES:
        binary = h.scratch / f"replay-{mode}"
        h.build("replay", "tests/dialogs/replay", binary, mode)
        replay[mode] = binary
        o, _ = h.run(f"replay-vectors-{mode}", [str(binary), "vectors", str(corpus)])
        got = [ln for ln in o.splitlines() if ln.startswith("V ")]
        if got != lean_lines:
            at = next((i for i, (a, b) in enumerate(zip(got, lean_lines)) if a != b), min(len(got), len(lean_lines)))
            raise Gate(f"replay ({mode}) differs from Lean at line {at + 1}: odin={got[at:at + 1]} lean={lean_lines[at:at + 1]}")
        if "REPLAY traces=" not in o:
            raise Gate(f"replay ({mode}): no summary")
    return corpus, lean_lines, replay, env


def load_trace(path):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    return states


def quint_run(h, name, extra, outdir, seed):
    outdir.mkdir(parents=True, exist_ok=True)
    argv = ["quint", "run", "tests/dialogs/lifecycle.qnt", "--backend", "rust", "--invariant", "safe",
            "--init", "init", *extra, "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"]
    return h.run(name, argv)


def gate_quint(h, replay):
    h.run("quint-typecheck", ["quint", "typecheck", "tests/dialogs/lifecycle.qnt"])
    qdir = h.evidence / "quint"
    files = []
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
        files.append(got[0])
    d = qdir / "random"
    quint_run(h, "quint-random", ["--step", "step", "--max-samples", str(QUINT_TRACES), "--n-traces",
                                   str(QUINT_TRACES), "--max-steps", str(QUINT_STEPS)], d, QUINT_SEED)
    rand = sorted(d.glob("*.itf.json"))
    if len(rand) < QUINT_TRACES:
        raise Gate(f"random traces: {len(rand)} < {QUINT_TRACES}")
    ops = set()
    for f in rand:
        states = load_trace(f)
        if len(states) > QUINT_STEPS + 1:
            raise Gate(f"{f}: more than {QUINT_STEPS} steps")
        ops.update(s["op"] for s in states[1:])
    if not {"admit", "finish", "native", "take", "release"} <= ops:
        raise Gate(f"random corpus lacks operations: {sorted(ops)}")
    files += rand
    for mode, binary in replay.items():
        o, _ = h.run(f"replay-itf-{mode}", [str(binary), "itf", *map(str, files)])
        gate_verdicts.replay_complete(o, {str(f): len(load_trace(f)) - 1 for f in files})
    return rand[0]


FIXTURE_OK = re.compile(r"^FIXTURE (\w+) OK checks=(\d+)$", re.M)


def gate_fixtures(h):
    for mode in MODES:
        binary = h.scratch / f"fixture-{mode}"
        h.build("fixture", "tests/dialogs/fixture", binary, mode, [HOOKS])
        for sc in SCENARIOS:
            o, _ = h.run(f"fixture-{sc}-{mode}", [str(binary), sc], env=h.fixture_env, timeout=FIXTURE_TIMEOUT)
            m = FIXTURE_OK.search(o)
            if not m or m.group(1) != sc or int(m.group(2)) < 3:
                raise Gate(f"fixture {sc} ({mode}): no success line with checks")


def gate_controls(h, corpus, lean_lines, itf_file):
    ctl = h.evidence / "controls"
    (ctl / "lean").mkdir(parents=True)
    bad = ctl / "lean" / "Contract.lean"
    mutated_lean = gate_verdicts.mutate_conclusion((TESTS / "Contract.lean").read_text(), "nested_rejected",
                                                 "enter m true v k c = (m, 2)",
                                                 "enter m true v k c = (m, 3)")
    bad.write_text(mutated_lean)
    out, err = h.run("control-lean-false-conclusion", [".raven/raven", "lean", "prove", str(rel_to_repo(bad))],
                     expect_fail=True)
    gate_verdicts.lean_rejection(h.last_exit, out + err, rel_to_repo(bad), mutated_lean, "nested_rejected")
    # a mutated production decision: nested entry no longer refused
    mutated = ctl / "odin"
    (mutated / "dialogs" / "state").mkdir(parents=True)
    (mutated / "tests" / "dialogs" / "replay").mkdir(parents=True)
    src = (REPO / "dialogs" / "state" / "state.odin").read_text()
    needle = "if m.phase != .Idle {\n\t\treturn .Busy, 0\n\t}"
    if needle not in src:
        raise Gate("control: the busy decision was not found in dialogs/state")
    (mutated / "dialogs" / "state" / "state.odin").write_text(src.replace(needle, "if false {\n\t\treturn .Busy, 0\n\t}"))
    rdir = mutated / "tests" / "dialogs" / "replay"
    vendor = os.path.relpath(REPO / "vendor" / "raven" / "quint-odin", rdir)
    main = (TESTS / "replay" / "main.odin").read_text()
    main = main.replace('"../../../vendor/raven/quint-odin"', f'"{vendor}"')
    (rdir / "main.odin").write_text(main)
    binary = h.scratch / "replay-control"
    h.run("control-mutated-build", ["odin", "build", str(rdir), "-o:none", f"-out:{binary}"])
    o, _ = h.run("control-mutated-vectors", [str(binary), "vectors", str(corpus)], expect_fail=False)
    got = [ln for ln in o.splitlines() if ln.startswith("V ")]
    gate_verdicts.mutant_vectors(got, lean_lines, parse_rows, "nested_rejection", 4, 2, 0)
    h.note("ok   control-mutated-decision detected by the Lean comparison")
    # a corrupted ITF post-state
    data = json.loads(Path(itf_file).read_text())
    original = itf_int(data["states"][-1]["adm"])
    data["states"][-1]["adm"] = {"#bigint": "99"}
    corrupt = ctl / "corrupt.itf.json"
    corrupt.write_text(json.dumps(data))
    out, err = h.run("control-corrupted-itf", [str(h.scratch / "replay-debug"), "itf", str(corrupt)], expect_fail=True)
    gate_verdicts.corrupt_replay(h.last_exit, out + err, corrupt, len(data["states"]) - 1, "adm", 99, original)


def finish(h, status, error=None, name="dialogs-check"):
    h.summary.append(f"RESULT {status}" + (f": {error}" if error else ""))
    h.summary.append(f"notes {json.dumps(h.notes, sort_keys=True)}")
    text = "\n".join(h.summary) + "\n"
    (h.evidence / "summary.log").write_text(text)
    tmp = REPO / ".raven" / f"{name}.log.tmp"
    tmp.write_text(text)
    os.replace(tmp, REPO / ".raven" / f"{name}.log")
    print(("PASS" if status == "PASS" else "FAIL") + f" evidence=.raven/{h.evidence.name} log=.raven/{name}.log")


def main(argv=()):
    # --headless: everything except the demo smoke and the AppKit fixtures (verify:file-sheet runs it).
    if argv not in ((), ["--headless"]):
        print("usage: check.py [--headless]", file=sys.stderr)
        return 2
    headless = bool(argv)
    name = "dialogs-headless-check" if headless else "dialogs-check"
    h = Harness()
    try:
        gate_tools(h)
        gate_hygiene(h)
        gate_state_tests(h)
        gate_production(h, smoke=not headless)
        corpus, lean_lines, replay, _ = gate_lean_and_replay(h)
        itf_file = gate_quint(h, replay)
        if not headless:
            gate_fixtures(h)
        gate_controls(h, corpus, lean_lines, itf_file)
    except (Gate, gate_verdicts.Reject, subprocess.CalledProcessError, OSError) as e:
        finish(h, "FAIL", str(e), name)
        return 1
    finish(h, "PASS", name=name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:] or ()))
