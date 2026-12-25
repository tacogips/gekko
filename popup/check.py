#!/usr/bin/env python3
"""Fail-closed verification gate for gekko popup (run: mise run verify:popup).

Gates in order, stopping at the first failure: tools and imports; Lean proofs
and executable placement rows; Quint typecheck, directed and random traces
replayed on the production owner, invariant simulation and reachability; per
optimization mode (-o:none, -o:speed, -vet, bad memory fails, one test thread)
the popup tests plus the public-API consumer; mutation controls on private
copies; unchanged sources.

Evidence (logs, binaries, rows, traces, mutation copies, manifest.json) stays in a
unique .raven/popup-check.* directory. Nothing here writes to git or edits sources.
"""

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
import check_modes  # noqa: E402
import check_runner  # noqa: E402

MODES = check_modes.modes()
DEFINES = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
SPEC = "popup/owner.qnt"
SEED, TRACES, STEPS = 12345, 100, 60
SIM_SEEDS, SIM_SAMPLES = (17, 101, 2026), 3000
REACHABLE = ("noChoice", "noNested", "noKeep", "noPassive")
DIRECTED = ["menuPressRun", "outsideRun", "escapeRun", "chordRun", "replaceRun", "heldPressRun", "blurRun",
            "passiveRun", "passiveKeepRun"]
TEST_COUNT = 20
ROWS = 1440
CONSUMER_IMPORTS = {"core:fmt", "core:os", ".."}
SUFFIXES = (".odin", ".lean", ".qnt", ".py")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def test_count(package):
    return sum(
        len(re.findall(r"^[ \t]*@\(test\)\s*$", p.read_text(), re.M))
        for p in (REPO / package).glob("*_test.odin")
    )


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        if shutil.which("mise"):
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            root = where.stdout.strip()
            if where.returncode == 0 and (Path(root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        Path(".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="popup-check.", dir=".raven")).resolve()
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp))
        for sub in ("logs", "bin", "lean", "quint", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.lock = threading.Lock()
        os.environ.update(TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])

    def number(self, name):
        with self.lock:
            self.counter += 1
            return self.evidence / "logs" / f"{self.counter:03d}-{name}.log"

    def record(self, name, argv, log, rc, text, expect_fail):
        log.write_text("$ " + " ".join(argv) + "\n" + text + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc,
                                  "expected_failure": expect_fail})

    def build(self, name, package, **options):
        """A binary from the shared helper; mutation copies pass scratch."""
        log = self.number(name)
        argv = ["odin_binary", str(package), *(f"{k}={v}" for k, v in options.items())]
        try:
            binary = check_runner.odin_binary(package, **options)
        except (check_runner.CompileError, ValueError) as e:
            self.record(name, argv, log, 1, str(e), False)
            raise Gate(f"{name}: build failed, log {log}")
        text = binary.log.read_text()
        self.record(name, argv, log, 0, text + ("reused\n" if binary.reused else ""), False)
        return binary

    def tests(self, name, binary, names=None, count=None, env=None, expect_fail=False):
        log = self.number(name)
        argv = [str(binary.path), *([] if names is None else ["-tests:" + ",".join(names)])]
        rc = int(expect_fail)
        try:
            out = check_runner.run_tests(binary, names, count=count, env=env or self.env, expect_fail=expect_fail)
        except check_runner.SelectionError as e:
            self.record(name, argv, log, 1, str(e), expect_fail)
            raise Gate(f"{name}: {str(e).splitlines()[0]}, log {log}")
        out = binary.log.read_text() + out
        self.record(name, argv, log, rc, out, expect_fail)
        return out

    def run(self, name, argv, expect_fail=False, env=None, stdout_to=None, timeout=900):
        log = self.number(name)
        argv = [str(a) for a in argv]
        try:
            done = subprocess.run(argv, cwd=REPO, env=env or self.env, capture_output=True, timeout=timeout)
            rc = done.returncode
            out = done.stdout.decode("utf-8", "replace")
            err = done.stderr.decode("utf-8", "replace")
            if stdout_to is not None:
                Path(stdout_to).write_text(out)
                out = ""
            combined = out + err
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        self.record(name, argv, log, rc, combined, expect_fail)
        if rc == 124 or (rc != 0) != expect_fail:
            wanted = "failure" if expect_fail else "success"
            raise Gate(f"{name}: exit {rc} (expected {wanted}), log {log}")
        return combined

    def finish(self, error):
        manifest = {"overall_exit": 0 if error is None else 1, "error": error, "started": self.started,
                    "evidence": str(self.evidence), "coverage": self.coverage, "commands": self.commands}
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    for tool in ("odin", "quint", "lean"):
        if shutil.which(tool) is None:
            raise Gate(f"missing tool: {tool}")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = REPO / ".raven" / "raven"
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing .raven/raven: run `mise run build:raven` first")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_imports(h):
    production = [p for p in sorted((REPO / "popup").glob("*.odin")) if not p.name.endswith("_test.odin")]
    if [p.name for p in production] != ["list.odin", "owner.odin", "place.odin"]:
        raise Gate(f"unexpected production files {[p.name for p in production]}")
    for path in production:
        bad = imports_of(path.read_text()) - {"core:math"}
        if bad:
            raise Gate(f"{path.name}: only core:math is allowed, found {sorted(bad)}")
    seen = set()
    for path in sorted((REPO / "popup/consumer").glob("*.odin")):
        seen |= imports_of(path.read_text())
    if seen != CONSUMER_IMPORTS:
        raise Gate(f"consumer imports {sorted(seen)} != {sorted(CONSUMER_IMPORTS)}")


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    out = h.run("lean-prove", [".raven/raven", "lean", "prove", "popup/Place.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "popup/Place.lean"], env=env)
    rows = lean_dir / "rows.txt"
    h.run("lean-rows", ["lean", "-DwarningAsError=true", "--run", "popup/PlaceDriver.lean"], env=env,
          stdout_to=rows)
    lines = rows.read_text().splitlines()
    if len(lines) != ROWS or not all(line.startswith("ROW ") for line in lines):
        raise Gate(f"expected {ROWS} Lean rows, got {len(lines)}")
    h.coverage["lean_rows"] = len(lines)
    return rows


def replay_count(out, expected, label):
    m = re.search(r"^Replayed (\d+) traces .*leaks=0 bad_frees=0$", out, re.M)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} replayed traces")


def gate_quint(h):
    h.run("quint-check", [".raven/raven", "quint", "check", SPEC])
    directed = h.evidence / "quint" / "directed"
    directed.mkdir()
    h.run("quint-directed", ["quint", "test", SPEC, "--backend", "rust", "--match", "Run$", "--out-itf",
                             f"{directed}/{{test}}.itf.json"])
    found = {p.name[: -len(".itf.json")] for p in directed.glob("*.itf.json")}
    if found != set(DIRECTED):
        raise Gate(f"directed traces {sorted(found)} != {sorted(DIRECTED)}")
    env = dict(h.env, RAVEN_RUNNER="popup/replay")
    out = h.run("quint-random", [".raven/raven", "quint", "test", SPEC, "safe", TRACES, STEPS, SEED], env=env)
    replay_count(out, TRACES, "random")
    exe = h.build("replay-build", "popup/replay", flags=["-vet"]).path
    files = sorted(directed.glob("*.itf.json"))
    replay_count(h.run("replay-directed", [exe, *files]), len(files), "directed")
    h.coverage.update(directed_traces=len(files), random_traces=TRACES, safe_seeds=len(SIM_SEEDS),
                      reachability=len(REACHABLE))
    return exe, directed


def simulate(h, seed, invariant, name, expect_fail=False):
    return h.run(name, ["quint", "run", SPEC, "--backend", "rust", "--max-steps", STEPS, "--max-samples",
                        SIM_SAMPLES, "--seed", seed, "--invariant", invariant], expect_fail=expect_fail)


def reach(h, name):
    if "[violation]" not in simulate(h, SIM_SEEDS[0], name, f"quint-reach-{name}", expect_fail=True):
        raise Gate(f"reachability {name}: failed without a violation")


def gate_checks(h):
    """Proofs with the tests that need their rows, traces, seeds and reachability, side by side."""
    def proof_and_tests():
        rows = gate_proof(h)
        gate_tests(h, rows)
        return rows

    jobs = [("lean-and-tests", proof_and_tests), ("quint-traces", lambda: gate_quint(h))]
    jobs += [(f"quint-safe-{s}", lambda s=s: simulate(h, s, "safe", f"quint-safe-{s}")) for s in SIM_SEEDS]
    jobs += [(f"quint-reach-{n}", lambda n=n: reach(h, n)) for n in REACHABLE]
    results = check_runner.parallel(jobs)
    return results[0], *results[1]


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    success = "The test was successful." if expected == 1 else "All tests were successful."
    if success not in log:
        raise Gate(f"{label}: failing tests")
    scan_diagnostics(log, label)


def scan_diagnostics(log, label):
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp", log):
        raise Gate(f"{label}: memory or skip diagnostics")


def gate_tests(h, rows):
    env = dict(h.env, POPUP_PLACE_ORACLE=str(rows))
    count = test_count("popup")
    if count != TEST_COUNT:
        raise Gate(f"popup: expected {TEST_COUNT} tests, found {count}")
    for mode in MODES:
        label = f"test-popup-{mode}"
        binary = h.build(f"build-{label}", "popup", test=True, mode=mode, defines=DEFINES, flags=["-vet"])
        check_test_log(h.tests(label, binary, count=count, env=env), count, label)
        h.coverage[label] = count
        exe = h.build(f"consumer-build-{mode}", "popup/consumer", mode=mode, flags=["-vet"]).path
        out = h.run(f"consumer-run-{mode}", [exe])
        if not re.search(r"^CONSUMER ok=1 depth=0 focus=7$", out, re.M):
            raise Gate(f"consumer-{mode}: no passing CONSUMER line")


def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    shutil.copytree(REPO / "popup", root / "popup", ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    return root


def apply_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path.name} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def build_copy(h, root, label):
    return h.build(f"{label}-build", root / "popup", test=True, mode="none", defines=DEFINES, flags=["-vet"],
                   scratch=h.evidence / "bin" / label)


def named_test(h, binary, label, name, rows, expect_fail):
    env = dict(h.env, POPUP_PLACE_ORACLE=str(rows))
    return h.tests(label, binary, [f"gekko_popup.{name}"], env=env, expect_fail=expect_fail)


def same_files(a, b):
    def files(root):
        return {str(p.relative_to(root)): sha256(p) for p in root.rglob("*") if p.is_file()}
    return files(a) == files(b)


def baseline_copy(h, case, baseline_root):
    root = mutation_copy(h, case)
    if not same_files(root, baseline_root):
        raise Gate(f"control {case}: the copy differs from the baseline copy")
    return root


def expect_mutant_failure(case, log, test, needle=""):
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    if f"_test.odin" not in log or f"{test}()" not in log or needle not in log:
        raise Gate(f"control {case}: no assertion failure in {test} mentioning {needle!r}")


def control(h, rows, baseline, case, test, rel, old, new):
    root = baseline_copy(h, case, baseline[0])
    log = named_test(h, baseline[1], f"control-{case}-baseline", test, rows, False)
    check_test_log(log, 1, f"control-{case}-baseline")
    apply_once(root / rel, old, new)
    log = named_test(h, build_copy(h, root, f"control-{case}-mutant"), f"control-{case}-mutant", test, rows, True)
    expect_mutant_failure(case, log, test)
    return case


def missing_row(h, rows, baseline):
    # Delete one Lean row from a copy: the same test fails naming the key.
    key = "main a0=40 a1=50 lo=8 hi=100 want=20 gap=4 after=1 flip=0"
    root = baseline_copy(h, "missing-row", baseline[0])
    check_test_log(named_test(h, baseline[1], "control-row-baseline", "place_rows_match_lean", rows, False), 1,
                   "control-row-baseline")
    lines = Path(rows).read_text().splitlines(keepends=True)
    kept = [line for line in lines if not line.startswith(f"ROW {key} |")]
    if len(kept) != len(lines) - 1:
        raise Gate("control missing-row: the row was not found exactly once")
    cut = root / "rows.txt"
    cut.write_text("".join(kept))
    log = named_test(h, baseline[1], "control-row-mutant", "place_rows_match_lean", cut, True)
    expect_mutant_failure("missing-row", log, "place_rows_match_lean", f'missing place key "{key}"')
    return "missing-row"


def corrupt_trace(h, replay, directed):
    # Change one press state in a copied trace: replay names the step and field.
    cdir = h.evidence / "mut" / "corrupt-trace"
    cdir.mkdir()
    base = directed / "menuPressRun.itf.json"
    shutil.copy(base, cdir / "unchanged.itf.json")
    replay_count(h.run("control-trace-baseline", [replay, cdir / "unchanged.itf.json"]), 1, "control-trace")
    data = json.loads(base.read_text())
    step = next(i for i, s in enumerate(data["states"]) if s["s"]["press"] == {"#bigint": "2"})
    data["states"][step]["s"]["press"] = {"#bigint": "1"}
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-trace-mutant", [replay, cdir / "mutated.itf.json"], expect_fail=True)
    if not re.search(rf"step {step}\b", out) or "field press" not in out:
        raise Gate("control corrupt-trace: the replay did not name the step and field")
    return "corrupt-trace"


def gate_controls(h, rows, replay, directed):
    place, owner = "popup/place.odin", "popup/owner.odin"
    root = mutation_copy(h, "baseline")
    baseline = root, build_copy(h, root, "control-baseline")
    cases = [
        ("one-bound", "place_hand_values", place,
            "return lo <= at && at + size <= hi}", "return lo <= at}"),
        ("flip-ignored", "place_hand_values", place,
            "return into(other, lo, hi, size), !after, .Clamped}", "return into(want, lo, hi, size), after, .Clamped}"),
        ("unsnapped-safe", "place_hand_values", place,
            "hi := [2]f64{dn(safe.x + safe.w - p.inset, s), dn(safe.y + safe.h - p.inset, s)}",
            "hi := [2]f64{(safe.x + safe.w - p.inset) * k, (safe.y + safe.h - p.inset) * k}"),
        ("leaked-release", "choice_runs_once", owner,
            "{o.press, o.press_token, o.press_part = .Swallow, {}, 0}",
            "{o.press, o.press_token, o.press_part = .None, {}, 0}"),
        ("lost-draft", "outside_press_follows_policy", owner,
            "\t\t\tcase .Keep:\n\t\t\t\tkept = i\n\t\t\t\tbreak walk\n\t\t\tcase .Consume:",
            "\t\t\tcase .Keep, .Consume:"),
        ("passive-closes", "passive_layer_passes", owner,
            "\t\t\tcase .Pass_Keep:\n", "\t\t\tcase .Pass_Keep:\n\t\t\t\tlow = i\n"),
        ("passive-swallows", "passive_layer_passes", owner,
            "\t\t\tcase .Pass_Keep:\n", "\t\t\tcase .Pass_Keep:\n\t\t\t\tpass = false\n"),
        ("leaked-repeat", "keys_keep_their_owner", owner,
            "o.held[code / 64] |= 1 << (code % 64)", "o.held[code / 64] |= 0"),
        ("top-focus", "choice_runs_once", owner,
            "c.reason, c.focus, c.restore = reason, l.focus, reason != .Ended",
            "c.reason, c.focus, c.restore = reason, (l.focus if c.count == 1 else c.focus), reason != .Ended"),
        ("unpainted-choice", "choice_runs_once", owner,
            "return l.painted || !l.policy.needs_paint}", "return true}"),
    ]
    jobs = [(c[0], lambda c=c: control(h, rows, baseline, *c)) for c in cases]
    jobs += [("missing-row", lambda: missing_row(h, rows, baseline)),
             ("corrupt-trace", lambda: corrupt_trace(h, replay, directed))]
    h.coverage["controls"] = check_runner.parallel(jobs)
    if len(h.coverage["controls"]) != 12:
        raise Gate(f"expected 12 controls, ran {h.coverage['controls']}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    files += [p for p in (REPO / "popup").rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(files)}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        gate_tools(h)
        gate_imports(h)
        rows, replay, directed = gate_checks(h)
        gate_controls(h, rows, replay, directed)
        if pinned_sources() != pinned:
            raise Gate("tracked sources changed while the gate ran")
        h.coverage["pinned_sources"] = len(pinned)
    except Gate as e:
        error = str(e)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
    finally:
        if h is not None:
            h.finish(error)
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("POPUP CHECK PASS" if error is None else f"POPUP CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
