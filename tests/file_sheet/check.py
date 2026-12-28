#!/usr/bin/env python3
"""Fail-closed acceptance gate for dialogs/file_sheet (impl-plans/gekko-sheets/design.md).

Run from the repository root, in the foreground, through mise so the pinned tools are on PATH:

    mise run --jobs 1 verify:file-sheet

Gates, in order (missing evidence is a failure, never a skip):

  tools         odin dev-2026-12, quint, lean, otool and the local .raven/raven
  hygiene       production closure, acyclic imports, state without Apple bindings, public surface,
                forbidden tokens, no machine-specific paths, README guidance
  state tests   `odin test tests/file_sheet/state`, each selected mode, bad memory fatal
  production    package and isolated consumer build without the test define (each selected mode): no
                hook symbol in the binary, only system libraries linked, `--smoke` of the consumer;
                a consumer naming a private hook fails to compile without the define
  Lean          `.raven/raven lean prove`, the audited olean, `lean --run Eval.lean` on the vectors and
                a seeded random corpus, with independent payload/identity/phase checks of every row
  replay        the Odin driver of the production state procedures prints the same lines as Lean,
                each selected mode, with coverage of every operation and result
  Quint         typecheck, six directed witnesses (two owners, reuse, duplicate, rollback, stale
                completion, close) and 100 seeded random traces of at most 20 steps, replayed against
                the production state procedures in each selected mode
  fixtures      the production host on the main thread against a controlled presenter, real block ABI,
                one process each, each selected mode, with a private HOME and TMPDIR
  controls      one changed Lean conclusion, an extra observer release in the Lean poll, a mutated production decision seen by the Lean comparison,
                a changed expected decision and a corrupted ITF trace must each fail for their reason
  shared        scripts/test_gate_verdicts.py, test_limits.py (every child limit at least 1,800 s) and
                the headless dialogs driver, with its own result

Not automated (disclosed boundary): the real NSOpenPanel sheet presentation, visual filtering by
extension and the timing of a system dismissal. Nothing here shows a window, starts an
application, activates anything, opens a picker, touches user files or captures the screen.

Evidence (argv, exit status, timeout and complete log of every child) lives in a unique
`.raven/file-sheet.XXXXXXXX` directory; `summary.log` there is published as
`.raven/file-sheet-check.log` on every outcome. Scratch space is a private run directory under the
scripts/odin_paths.py build root, itself inside the evidence directory. Nothing is deleted here;
the coordinator owns cleanup.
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
TESTS = REPO / "tests" / "file_sheet"
PKG = "dialogs/file_sheet"
STATE = "dialogs/file_sheet/state"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODES = dict(check_modes.select(("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"])))
HOOKS = "-define:FILE_SHEET_TEST_HOOKS=true"
MEM = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
SCENARIOS = ["validation", "worker", "lifecycle", "responses", "owners", "setup_failures", "inline",
             "duplicates", "cancel_reentry", "parent_close", "urls", "exhaustion", "real_urls",
             "real_observer", "prewarm"]
# Process limits for child commands; behaviour deadlines live inside the fixtures.
FIXTURE_TIMEOUT = 1800
CONSUMER_TIMEOUT = 1800
OTHER_TIMEOUT = 1800
QUINT_SEED = 20261221
QUINT_TRACES = 100
QUINT_STEPS = 20
RANDOM_SEED = 20261222
DIRECTED = {  # name: (budget, expected result codes of every step)
    "twoOwners": (8, [0, 0, 3, 4, 1, 1, 1, 4]),
    "reuse": (5, [0, 1, 0, 0, 1]),
    "duplicate": (5, [0, 1, 0, 4, 0]),
    "rollback": (5, [0, 0, 0, 1, 0]),
    "stale": (7, [0, 1, 0, 0, 3, 0, 0]),
    "closeUnread": (4, [0, 1, 0, 1]),
}
# The completion split in three. Per step: code, aux, ph0, pins0, cl0, id0, st0, ln0, relS, relO.
_REVOKED = [(0, 1, 2, 0, 0, 1, 0, 0, 0, 0), (1, 0, 2, 1, 1, 1, 0, 0, 0, 0), (1, 1, 4, 1, 1, 1, 0, 0, 0, 0),
            (3, 0, 4, 1, 1, 1, 0, 0, 0, 0), (0, 0, 4, 1, 1, 1, 0, 0, 0, 0), (1, 0, 0, 0, 0, 0, 0, 0, 1, 1),
            (0, 1, 2, 0, 0, 2, 0, 0, 1, 1)]
SPLIT = {
    "revokeCancel": _REVOKED,
    "revokeClose": _REVOKED,
    "splitSuccess": [(0, 1, 2, 0, 0, 1, 0, 0, 0, 0), (1, 0, 2, 1, 1, 1, 0, 0, 0, 0),
                     (1, 0, 3, 1, 1, 1, 3, 5, 0, 0), (1, 0, 3, 0, 1, 1, 3, 5, 1, 0),
                     (4, 5, 0, 0, 0, 0, 0, 0, 1, 1)],
}
SPLIT_COLUMNS = ("code", "aux", "ph0", "pins0", "cl0", "id0", "st0", "ln0", "relS", "relO")
REQUIRED_THEOREMS = [
    "worker_rejected", "invalid_rejected", "zero_owner_rejected", "busy_rejected", "full_rejected", "admitted",
    "begin_rejected_unchanged", "begin_ids_increase", "find_zero", "complete_stale", "poll_stale",
    "cancel_stale", "close_unknown_owner", "chosen_empty_fails", "chosen_4096_fails", "chosen_4095_kept",
    "cancel_carries_no_bytes", "unexpected_status_fails", "trace_two_owners", "trace_two_owners_balanced",
    "trace_other_slot_untouched", "trace_busy_same_owner", "trace_full_table", "trace_reuse", "trace_duplicate",
    "trace_complete_state", "trace_rollback", "trace_close_during_setup", "trace_stale_completion",
    "trace_inline", "trace_close_unread", "trace_close_pending_ends_sheet", "trace_short_poll",
    "trace_exact_poll", "trace_pending_poll_unchanged", "trace_single_delivery", "trace_balanced_after_poll",
    "wf_balanced", "wf_init", "begin_preserves", "complete_preserves", "poll_preserves", "cancel_preserves",
    "close_preserves", "apply_preserves", "reachable_wf", "consumed_stays_stale", "short_poll_fails",
    "duplicate_complete_refused",
]
ALWAYS_FORBIDDEN = [
    "core:os", "core:c/libc", "NSTask", "NSWorkspace", "NSUserDefaults", "NSURLSession", "WKWebView",
    "posix_spawn", "system(", "popen",
]
# Calls that would activate, show or run a loop; no production or hook file makes any of them.
PRODUCTION_FORBIDDEN_TOKENS = ALWAYS_FORBIDDEN + [
    "runModal", "runModalForWindow", "beginModalSession", "activateIgnoringOtherApps", "activateWithOptions",
    "makeKeyAndOrderFront", "orderFront", "setActivationPolicy", "setDelegate", "finishLaunching",
    "stopModal", "abortModal", "runModalSession", "NSApplicationMain(", "runUntilDate", "nextEventMatchingMask",
]
FORBIDDEN_PACKAGES = ["window", "gpu", "metal", "ui", "bridge", "text", "ime", "paths", "status_item",
                      "scene_paint", "pasteboard", "surface", "atlas", "quad_store", "gputest", "layout"]
HOOK_SYMBOLS = [b"test_install", b"test_close_block", b"Test_Counts", b"test_set_last_id", b"test_native_clear",
                b"test_production", b"test_restore", b"FILE_SHEET_TEST_HOOKS"]
PUBLIC_DECLS = ["MAX_EXTENSIONS", "MAX_PATH", "Options", "Reason", "Request", "Status", "begin", "cancel", "discard_prewarmed", "poll", "prewarm"]
# Binary names every public type or signature must avoid.
LEAKS = ["rawptr", "^NS.", "NS.", "AK.", "MTL.", "cstring", "objc", "Id", "^", "context"]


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
        self.evidence = Path(tempfile.mkdtemp(prefix="file-sheet.", dir=".raven")).resolve()
        self.logs = self.evidence / "logs"
        self.logs.mkdir()
        self.summary = []
        self.notes = {}
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            root = where.stdout.strip()
            if where.returncode == 0 and root and (Path(root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        for tool in ("odin", "quint", "lean", "python3", "otool"):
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


def public_names(text):
    names, previous = [], ""
    for line in text.splitlines():
        m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*::", line)
        if m and not previous.startswith("@(private"):
            names.append(m.group(1))
        if line.strip():
            previous = line
    return names


def gate_hygiene(h):
    forbid = [a for p in FORBIDDEN_PACKAGES for a in ("--forbid", p)]
    h.run("deps-file-sheet", [sys.executable, "-B", DEPS, PKG, "--require", STATE, *forbid,
                              "--forbid-tests-under", "."])
    h.run("deps-state", [sys.executable, "-B", DEPS, STATE, *forbid, "--forbid-tests-under", "."])
    h.run("deps-consumer", [sys.executable, "-B", DEPS, "tests/file_sheet/consumer", "--require", PKG,
                            "--require", "window"])
    h.run("darwin-imports", [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/darwin_imports.py", "."])
    # acyclic and one-directional: window and the sheet never import each other
    for path in source_files("window"):
        if "file_sheet" in path.read_text():
            raise Gate(f"{path}: window must not import the file sheet")
    for path in source_files(PKG):
        text = path.read_text()
        tokens = ALWAYS_FORBIDDEN if path.name == "hooks.odin" else PRODUCTION_FORBIDDEN_TOKENS
        for token in tokens:
            if token in text:
                raise Gate(f"{path}: forbidden token {token!r}")
        if re.search(r"/(?:tmp|private|Users|Volumes)/", text):
            raise Gate(f"{path}: machine-specific absolute path")
        if re.search(r'import\s+\w*\s*"[^"]*window', text):
            raise Gate(f"{path}: imports window")
    # the pure state child has no Apple binding and no foreign code
    for path in source_files(STATE):
        text = path.read_text()
        for token in ("vendor:darwin", "core:sys/darwin", "foreign ", "objc_", "NS.", "pthread"):
            if token in text:
                raise Gate(f"{path}: the pure state package mentions {token!r}")
    for name in ("native.odin", "hooks.odin"):
        text = (REPO / PKG / name).read_text()
        if name == "native.odin" and "#+private" not in text:
            raise Gate("native.odin must be package private (#+private)")
        if name == "hooks.odin":
            # every non-private declaration of hooks.odin lives inside `when TEST_HOOKS`
            outside = text.split("when TEST_HOOKS", 1)[0]
            if public_names(outside):
                raise Gate(f"hooks.odin declares public names outside the test define: {public_names(outside)}")
    facade = (REPO / PKG / "file_sheet.odin").read_text()
    if sorted(public_names(facade)) != PUBLIC_DECLS:
        raise Gate(f"unexpected public declarations in file_sheet.odin: {public_names(facade)}")
    for sig in (r"begin\s*::\s*proc\(owner: int, options: Options\) -> \(request: Request, reason: Reason, ok: bool\)",
                r"poll\s*::\s*proc\(request: Request, out: \[\]u8\) -> \(status: Status, n: int\)",
                r"cancel\s*::\s*proc\(request: Request\)",
                r"Request\s*::\s*distinct u64"):
        if not re.search(sig, facade):
            raise Gate(f"public contract not found: {sig}")
    # no native type, raw pointer or context in any public declaration (before the private section)
    public_part = facade.split("// The package state; touched only on the main thread.", 1)[0]
    body = re.sub(r"//[^\n]*", "", public_part)
    for leak in ("rawptr", "NS.", "AK.", "cstring", "^", "objc"):
        decl = body.split("import", 1)[-1]
        decl = decl.split('"core:sys/darwin/Foundation"', 1)[-1]
        if leak in decl:
            raise Gate(f"file_sheet.odin: public surface mentions {leak!r}")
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
    readme = (REPO / "README.md").read_text()
    for needle in ("file_sheet", "native_window_number", "cancel", "poll", "verify:file-sheet"):
        if needle not in readme:
            raise Gate(f"README.md lacks file sheet guidance: {needle}")


def gate_state_tests(h):
    for mode in MODES:
        h.run(f"state-tests-{mode}", ["odin", "test", "tests/file_sheet/state", "-vet", *MODES[mode], *MEM,
                                      f"-out:{h.scratch}/state-{mode}"])


def linked_libraries(binary):
    out = subprocess.run(["otool", "-L", str(binary)], capture_output=True, text=True, check=True).stdout
    return [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.strip()]


def gate_production(h):
    h.run("check-package", ["odin", "check", PKG, "-vet", "-no-entry-point"])
    h.run("check-package-hooks", ["odin", "check", PKG, "-vet", "-no-entry-point", HOOKS])
    for mode in MODES:
        out = h.scratch / f"consumer-{mode}"
        h.build("consumer", "tests/file_sheet/consumer", out, mode)
        data = out.read_bytes()
        for sym in HOOK_SYMBOLS:
            if sym in data:
                raise Gate(f"production consumer ({mode}) contains test hook symbol {sym!r}")
        for lib in linked_libraries(out):
            if not (lib.startswith("/usr/lib/") or lib.startswith("/System/Library/")):
                raise Gate(f"production consumer ({mode}) links a non-system library: {lib}")
        h.run(f"consumer-smoke-{mode}", [str(out), "--smoke"], env=h.fixture_env, timeout=CONSUMER_TIMEOUT)
    h.run("hooks-compile-with-define", ["odin", "check", "tests/file_sheet/negative", "-vet", HOOKS])
    out, err = h.run("hooks-absent-without-define", ["odin", "check", "tests/file_sheet/negative", "-vet"], expect_fail=True)
    gate_verdicts.hooks_absent(h.last_exit, out + err, "tests/file_sheet/negative/main.odin", 11, "fs",
                               ["test_install", "test_production"])


# ---- corpus ----------------------------------------------------------------------------------

def random_corpus(seed, traces=60, length=40):
    rng = random.Random(seed)
    lines = []
    for t in range(traces):
        lines.append(f"T random_{t}")
        for _ in range(length):
            k = rng.choice(["begin", "begin", "begin", "complete", "complete", "poll", "poll", "cancel", "close"])
            if k == "begin":
                good = rng.random() < 0.7
                args = (rng.randint(1, 3) if good else rng.randint(0, 3), 1 if good else rng.randint(0, 1),
                        1 if good else rng.randint(0, 1), rng.randint(0, 3))
            elif k == "complete":
                args = (rng.choice([0, 0, 1, 1, 2, 3, 4]), rng.randint(1, 3), rng.choice([0, 1, 5, 4095, 4096]), 0)
            elif k == "poll":
                args = (rng.choice([0, 0, 1, 1, 2, 3, 4]), rng.choice([0, 3, 5, 4095, 4096]), 0, 0)
            elif k == "cancel":
                args = (rng.choice([0, 0, 1, 1, 2, 3, 4]), 0, 0, 0)
            else:
                args = (rng.randint(0, 3), 0, 0, 0)
            lines.append(f"{k} " + " ".join(str(a) for a in args))
    return "\n".join(lines) + "\n"


ROW = re.compile(r"V (\S+) (\d+) (\w+) (-?\d+) (-?\d+) (-?\d+) (-?\d+) \| (-?\d+) (-?\d+) (-?\d+) \| "
                 r"((?:-?\d+ ){21}-?\d+)$")


def parse_rows(lines):
    rows = []
    for line in lines:
        m = ROW.match(line)
        if not m:
            raise Gate(f"malformed vector line: {line!r}")
        rows.append(m.groups())
    return rows


def check_state(cols, where):
    """Independent validity of one settled state: phase, payload, identity, resource balance."""
    n = [int(x) for x in cols]
    slots = [n[0:7], n[7:14]]
    last, acc_s, rel_s, acc_o, rel_o = n[14:19]
    live_s = sum(s[4] for s in slots)
    live_o = sum(s[3] for s in slots)
    for ph, st, ln, ob, sh, ident, ow in slots:
        if ph not in (0, 2, 3):
            raise Gate(f"{where}: phase {ph} is not settled")
        if ph == 0 and (st, ln, ob, sh, ident, ow) != (0, 0, 0, 0, 0, 0):
            raise Gate(f"{where}: a free slot is not empty")
        if ph == 2 and (ob, sh, st, ln) != (1, 1, 0, 0):
            raise Gate(f"{where}: invalid pending slot")
        if ph == 3 and (ob, sh) != (1, 0):
            raise Gate(f"{where}: invalid done slot")
        if ph != 0 and not (0 < ident <= last and 1 <= ow <= 3):
            raise Gate(f"{where}: invalid identity")
        if st == 3 and not (0 < ln < 4096):
            raise Gate(f"{where}: chosen payload length {ln}")
        if st != 3 and ln != 0:
            raise Gate(f"{where}: payload bytes without a chosen result")
    if slots[0][0] and slots[1][0] and (slots[0][6] == slots[1][6] or slots[0][5] == slots[1][5]):
        raise Gate(f"{where}: one owner or id twice")
    if acc_s != rel_s + live_s or acc_o != rel_o + live_o:
        raise Gate(f"{where}: resources do not balance")


def check_coverage(rows):
    seen = {}
    for g in rows:
        op, code = g[2], int(g[7])
        seen.setdefault(op, set()).add(code)
        check_state(g[10].split(), f"row {g[0]}#{g[1]}")
    want = {"begin": {0, 1, 2, 3, 4}, "complete": {0, 1}, "poll": {0, 1, 2, 3, 4}, "cancel": {0, 1}, "close": {0, 1}}
    for op, codes in want.items():
        if not codes <= seen.get(op, set()):
            raise Gate(f"coverage: {op} codes {sorted(seen.get(op, set()))} lack {sorted(codes - seen.get(op, set()))}")
    auxes = {g[8] for g in rows if g[2] == "begin" and g[7] == "0"}
    if not {"0", "1", "2", "3"} <= auxes:
        raise Gate(f"coverage: begin modes {sorted(auxes)} lack a start outcome")


def gate_lean_and_replay(h):
    lean_dir = h.evidence / "lean"
    lean_dir.mkdir()
    corpus = lean_dir / "corpus.txt"
    corpus.write_text((TESTS / "vectors.txt").read_text() + random_corpus(RANDOM_SEED))
    source, evalsrc = TESTS / "Contract.lean", TESTS / "Eval.lean"
    digests = {p: sha256(p) for p in (source, evalsrc)}
    out, err = h.run("lean-prove", [".raven/raven", "lean", "prove", "tests/file_sheet/Contract.lean"])
    text = out + err
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", text)
    n_thm = len(re.findall(r"^theorem ", source.read_text(), re.M))
    if not m or int(m.group(2)) < n_thm:
        raise Gate("Lean axiom audit evidence missing or too few theorems")
    h.notes["lean_theorems"] = int(m.group(2))
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "tests/file_sheet/Contract.lean"], env=env)
    if not (olean / "tests" / "file_sheet" / "Contract.olean").is_file():
        raise Gate("the audited tests/file_sheet/Contract.olean was not published")
    raw = lean_dir / "lean.txt"
    h.run("lean-eval", ["lean", "--run", "tests/file_sheet/Eval.lean", str(corpus)], env=env, stdout_to=raw)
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
        h.build("replay", "tests/file_sheet/replay", binary, mode)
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


def state_cols(s):
    keys = []
    for slot in "01":
        keys += [f"{k}{slot}" for k in ("ph", "st", "ln", "ob", "sh", "id", "ow")]
    keys += ["last", "accS", "relS", "accO", "relO", "h1", "h2", "h3"]
    return [str(itf_int(s[k])) for k in keys]


def check_expected_codes(name, seq, want):
    if seq != want:
        raise Gate(f"directed {name}: result codes {seq} differ from the independent expectation {want}")


def quint_run(h, name, extra, outdir, seed):
    outdir.mkdir(parents=True, exist_ok=True)
    argv = ["quint", "run", "tests/file_sheet/lifecycle.qnt", "--backend", "rust", "--invariant", "safe",
            "--init", "init", *extra, "--seed", str(seed), "--out-itf", f"{outdir}/{{seq}}.itf.json"]
    return h.run(name, argv)


def gate_quint(h, replay):
    h.run("quint-typecheck", ["quint", "typecheck", "tests/file_sheet/lifecycle.qnt"])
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
        check_expected_codes(name, [itf_int(s["code"]) for s in states[1:]], codes)
        for i, s in enumerate(states):
            check_state(state_cols(s), f"directed {name} step {i}")
        files.append(got[0])
    split = {}
    for name, want in SPLIT.items():
        d = qdir / "split" / name
        quint_run(h, f"quint-split-{name}", ["--step", name, "--max-samples", "1", "--n-traces", "1",
                                             "--max-steps", str(len(want)), "--observation", f"{name}Done"],
                  d, QUINT_SEED)
        got = sorted(d.glob("*.itf.json"))
        if len(got) != 1:
            raise Gate(f"split {name}: expected one trace, got {len(got)}")
        states = load_trace(got[0])
        seen = [tuple(itf_int(s[k]) for k in SPLIT_COLUMNS) for s in states[1:]]
        if seen != want:
            raise Gate(f"split {name}: model steps {seen} differ from the independent expectation {want}")
        split[name] = got[0]
        files.append(got[0])
    d = qdir / "random"
    quint_run(h, "quint-random", ["--step", "step", "--max-samples", str(QUINT_TRACES), "--n-traces",
                                   str(QUINT_TRACES), "--max-steps", str(QUINT_STEPS)], d, QUINT_SEED)
    rand = sorted(d.glob("*.itf.json"))
    if len(rand) < QUINT_TRACES:
        raise Gate(f"random traces: {len(rand)} < {QUINT_TRACES}")
    ops, pairs = set(), set()
    for f in rand:
        states = load_trace(f)
        if len(states) > QUINT_STEPS + 1:
            raise Gate(f"{f}: more than {QUINT_STEPS} steps")
        for i, s in enumerate(states):
            check_state(state_cols(s), f"{f.name} step {i}")
            if i:
                ops.add(s["op"])
                pairs.add((s["op"], itf_int(s["code"])))
    if not {"begin", "complete", "poll", "cancel", "close"} <= ops:
        raise Gate(f"random corpus lacks operations: {sorted(ops)}")
    files += rand
    for mode, binary in replay.items():
        o, _ = h.run(f"replay-itf-{mode}", [str(binary), "itf", *map(str, files)])
        gate_verdicts.replay_complete(o, {str(f): len(load_trace(f)) - 1 for f in files})
    return rand[0], split


FIXTURE_OK = re.compile(r"^FIXTURE (\w+) OK checks=(\d+)$", re.M)


def gate_fixtures(h):
    for mode in MODES:
        binary = h.scratch / f"fixture-{mode}"
        h.build("fixture", "tests/file_sheet/fixture", binary, mode, [HOOKS])
        for sc in SCENARIOS:
            o, _ = h.run(f"fixture-{sc}-{mode}", [str(binary), sc], env=h.fixture_env, timeout=FIXTURE_TIMEOUT)
            m = FIXTURE_OK.search(o)
            if not m or m.group(1) != sc or int(m.group(2)) < 5:
                raise Gate(f"fixture {sc} ({mode}): no success line with checks")


def mutant_replay(h, ctl, name, needle, replacement):
    """A replay binary built over a copy of the state package with one decision changed."""
    root = ctl / name
    (root / STATE).mkdir(parents=True)
    rdir = root / "tests" / "file_sheet" / "replay"
    rdir.mkdir(parents=True)
    src = (REPO / STATE / "state.odin").read_text()
    if src.count(needle) != 1:
        raise Gate(f"control {name}: the production decision was not found in the state package")
    (root / STATE / "state.odin").write_text(src.replace(needle, replacement))
    vendor = os.path.relpath(REPO / "vendor" / "raven" / "quint-odin", rdir)
    main = (TESTS / "replay" / "main.odin").read_text()
    (rdir / "main.odin").write_text(main.replace('"../../../vendor/raven/quint-odin"', f'"{vendor}"'))
    binary = h.scratch / f"replay-{name}"
    h.run(f"control-{name}-build", ["odin", "build", str(rdir), "-o:none", f"-out:{binary}"])
    return binary


def gate_controls(h, corpus, lean_lines, itf_file, split):
    ctl = h.evidence / "controls"
    (ctl / "lean").mkdir(parents=True)
    # 1. a false theorem must be rejected by the prover
    bad = ctl / "lean" / "Contract.lean"
    mutated_lean = gate_verdicts.mutate_conclusion((TESTS / "Contract.lean").read_text(), "busy_rejected",
                                                 "admit t true true o = 3",
                                                 "admit t true true o = 4")
    bad.write_text(mutated_lean)
    out, err = h.run("control-lean-false-conclusion", [".raven/raven", "lean", "prove", str(rel_to_repo(bad))],
                     expect_fail=True)
    gate_verdicts.lean_rejection(h.last_exit, out + err, rel_to_repo(bad), mutated_lean, "busy_rejected")
    # 1b. an extra observer release on a short chosen poll of the second slot breaks poll preservation
    (ctl / "lean-poll").mkdir()
    poll_bad = ctl / "lean-poll" / "Contract.lean"
    lean_text = (TESTS / "Contract.lean").read_text()
    release = "      let t' := { setR t k R0 with relO := t.relO + 1 }\n"
    if lean_text.count(release) != 1:
        raise Gate("control: the poll release was not found in the contract")
    extra = release.replace("t.relO + 1 }",
                            "t.relO + 1 + (if k = 2 \u2227 r.st = 3 \u2227 cap < r.ln then 1 else 0) }")
    mutated_poll = lean_text.replace(release, extra)
    poll_bad.write_text(mutated_poll)
    out, err = h.run("control-lean-short-poll-release",
                     [".raven/raven", "lean", "prove", str(rel_to_repo(poll_bad))], expect_fail=True)
    gate_verdicts.lean_rejection(h.last_exit, out + err, rel_to_repo(poll_bad), mutated_poll, "poll_preserves")
    # 2. a mutated production decision (the parent reservation is ignored)
    binary = mutant_replay(h, ctl, "admission", "} else if r.owner == owner {", "} else if false {")
    o, _ = h.run("control-mutated-vectors", [str(binary), "vectors", str(corpus)])
    got = [ln for ln in o.splitlines() if ln.startswith("V ")]
    gate_verdicts.mutant_vectors(got, lean_lines, parse_rows, "admission_order", 5, 3, 0)
    h.note("ok   control-mutated-decision detected by the Lean comparison")
    # 2b. a publication that accepts a revoked record: the atomic vectors cannot see it, the split
    # replay refuses it at the publish step
    binary = mutant_replay(h, ctl, "publish-dying",
                           "(rec.phase != .Setup && rec.phase != .Pending) {\n\t\treturn false",
                           "(rec.phase != .Setup && rec.phase != .Pending && rec.phase != .Dying) {\n\t\treturn false")
    o, _ = h.run("control-publish-dying-vectors", [str(binary), "vectors", str(corpus)])
    if [ln for ln in o.splitlines() if ln.startswith("V ")] != lean_lines:
        raise Gate("control publish-dying: the settled vectors were expected to miss this fault")
    for name in ("revokeCancel", "revokeClose"):
        trace = split[name]
        out, err = h.run(f"control-publish-dying-{name}", [str(binary), "itf", str(trace)], expect_fail=True)
        text = out + err
        rows = re.findall(r"^(.*) step (\d+) action (\w+) expected ", text, re.M)
        if h.last_exit != 1 or rows != [(str(trace), "5", "publish")] \
                or "  field code: model 0, production 1" not in text.splitlines():
            raise Gate(f"control publish-dying {name}: not the refused publication: {rows} {text[-300:]!r}")
    # 3. a changed expected decision in an independent expectation
    name, (budget, codes) = next(iter(DIRECTED.items()))
    wrong = list(codes)
    wrong[2] = 0  # the same-parent request would be admitted
    try:
        check_expected_codes(name, codes, wrong)
    except Gate:
        h.note("ok   control-changed-expectation detected")
    else:
        raise Gate("control: a changed expected decision was not detected")
    # 4. a corrupted ITF post-state
    data = json.loads(Path(itf_file).read_text())
    original = itf_int(data["states"][-1]["accS"])
    data["states"][-1]["accS"] = {"#bigint": "99"}
    corrupt = ctl / "corrupt.itf.json"
    corrupt.write_text(json.dumps(data))
    out, err = h.run("control-corrupted-itf", [str(h.scratch / "replay-debug"), "itf", str(corrupt)], expect_fail=True)
    gate_verdicts.corrupt_replay(h.last_exit, out + err, corrupt, len(data["states"]) - 1, "accS", 99, original)


def gate_shared(h):
    """The shared verdicts refuse their faults, and the dialogs contract, replay and controls pass
    headless. The dialogs driver keeps its own evidence and result."""
    h.run("gate-verdicts", [sys.executable, "-B", "scripts/test_gate_verdicts.py"])
    h.run("child-limits", [sys.executable, "-B", "tests/file_sheet/test_limits.py"])
    out, _ = h.run("dialogs-headless", [sys.executable, "-B", "tests/dialogs/check.py", "--headless"],
                   timeout=1800)
    if not re.search(r"^PASS evidence=\S+ log=\.raven/dialogs-headless-check\.log$", out, re.M):
        raise Gate("the headless dialogs driver reported no PASS result")


def finish(h, status, error=None):
    h.summary.append(f"RESULT {status}" + (f": {error}" if error else ""))
    h.summary.append(f"notes {json.dumps(h.notes, sort_keys=True)}")
    text = "\n".join(h.summary) + "\n"
    (h.evidence / "summary.log").write_text(text)
    tmp = REPO / ".raven" / "file-sheet-check.log.tmp"
    tmp.write_text(text)
    os.replace(tmp, REPO / ".raven" / "file-sheet-check.log")
    print(("PASS" if status == "PASS" else "FAIL") + f" evidence=.raven/{h.evidence.name} log=.raven/file-sheet-check.log")


def main():
    h = Harness()
    try:
        gate_tools(h)
        gate_hygiene(h)
        gate_state_tests(h)
        gate_production(h)
        corpus, lean_lines, replay, _ = gate_lean_and_replay(h)
        itf_file, split = gate_quint(h, replay)
        gate_fixtures(h)
        gate_controls(h, corpus, lean_lines, itf_file, split)
        gate_shared(h)
    except (Gate, gate_verdicts.Reject, subprocess.CalledProcessError, OSError) as e:
        finish(h, "FAIL", str(e))
        return 1
    finish(h, "PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
