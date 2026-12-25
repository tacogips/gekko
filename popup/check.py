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
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MODES = ("none", "speed")
DEFINES = [
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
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

    def run(self, name, argv, expect_fail=False, env=None, stdout_to=None, timeout=900):
        self.counter += 1
        log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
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
        log.write_text("$ " + " ".join(argv) + "\n" + combined + f"\n--- EXIT {rc} ---\n")
        self.commands.append({"name": name, "argv": argv, "log": str(log), "exit": rc,
                              "expected_failure": expect_fail})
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
    spec = "popup/owner.qnt"
    h.run("quint-check", [".raven/raven", "quint", "check", spec])
    directed = h.evidence / "quint" / "directed"
    directed.mkdir()
    h.run("quint-directed", ["quint", "test", spec, "--backend", "rust", "--match", "Run$", "--out-itf",
                             f"{directed}/{{test}}.itf.json"])
    found = {p.name[: -len(".itf.json")] for p in directed.glob("*.itf.json")}
    if found != set(DIRECTED):
        raise Gate(f"directed traces {sorted(found)} != {sorted(DIRECTED)}")
    env = dict(h.env, RAVEN_RUNNER="popup/replay")
    out = h.run("quint-random", [".raven/raven", "quint", "test", spec, "safe", TRACES, STEPS, SEED], env=env)
    replay_count(out, TRACES, "random")
    exe = h.evidence / "bin" / "replay"
    h.run("replay-build", ["odin", "build", "popup/replay", "-vet", f"-out:{exe}"])
    files = sorted(directed.glob("*.itf.json"))
    replay_count(h.run("replay-directed", [exe, *files]), len(files), "directed")
    simulate = ["quint", "run", spec, "--backend", "rust", "--max-steps", STEPS, "--max-samples", SIM_SAMPLES]
    for seed in SIM_SEEDS:
        h.run(f"quint-safe-{seed}", [*simulate, "--seed", seed, "--invariant", "safe"])
    for name in REACHABLE:
        out = h.run(f"quint-reach-{name}", [*simulate, "--seed", SIM_SEEDS[0], "--invariant", name],
                    expect_fail=True)
        if "[violation]" not in out:
            raise Gate(f"reachability {name}: failed without a violation")
    h.coverage.update(directed_traces=len(files), random_traces=TRACES, safe_seeds=len(SIM_SEEDS),
                      reachability=len(REACHABLE))
    return exe, directed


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


def test_command(package, mode, exe, extra=()):
    return ["odin", "test", package, "-vet", f"-o:{mode}", *DEFINES, *extra, f"-out:{exe}"]


def gate_tests(h, rows):
    env = dict(h.env, POPUP_PLACE_ORACLE=str(rows))
    count = test_count("popup")
    if count != TEST_COUNT:
        raise Gate(f"popup: expected {TEST_COUNT} tests, found {count}")
    for mode in MODES:
        label = f"test-popup-{mode}"
        log = h.run(label, test_command("popup", mode, h.evidence / "bin" / label), env=env)
        check_test_log(log, count, label)
        h.coverage[label] = count
        exe = h.evidence / "bin" / f"consumer-{mode}"
        h.run(f"consumer-build-{mode}", ["odin", "build", "popup/consumer", "-vet", f"-o:{mode}", f"-out:{exe}"])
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


def named_test(h, root, label, name, rows, expect_fail):
    env = dict(h.env, POPUP_PLACE_ORACLE=str(rows))
    return h.run(label, test_command(root / "popup", "none", h.evidence / "bin" / label,
                                     [f"-define:ODIN_TEST_NAMES=gekko_popup.{name}"]),
                 env=env, expect_fail=expect_fail)


def expect_mutant_failure(case, log, test, needle=""):
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    if f"_test.odin" not in log or f"{test}()" not in log or needle not in log:
        raise Gate(f"control {case}: no assertion failure in {test} mentioning {needle!r}")


def control(h, rows, case, test, rel, old, new):
    root = mutation_copy(h, case)
    log = named_test(h, root, f"control-{case}-baseline", test, rows, False)
    check_test_log(log, 1, f"control-{case}-baseline")
    apply_once(root / rel, old, new)
    log = named_test(h, root, f"control-{case}-mutant", test, rows, True)
    expect_mutant_failure(case, log, test)
    h.coverage.setdefault("controls", []).append(case)


def gate_controls(h, rows, replay, directed):
    place, owner = "popup/place.odin", "popup/owner.odin"
    control(h, rows, "one-bound", "place_hand_values", place,
            "return lo <= at && at + size <= hi}", "return lo <= at}")
    control(h, rows, "flip-ignored", "place_hand_values", place,
            "return into(other, lo, hi, size), !after, .Clamped}", "return into(want, lo, hi, size), after, .Clamped}")
    control(h, rows, "unsnapped-safe", "place_hand_values", place,
            "hi := [2]f64{dn(safe.x + safe.w - p.inset, s), dn(safe.y + safe.h - p.inset, s)}",
            "hi := [2]f64{(safe.x + safe.w - p.inset) * k, (safe.y + safe.h - p.inset) * k}")
    control(h, rows, "leaked-release", "choice_runs_once", owner,
            "{o.press, o.press_token, o.press_part = .Swallow, {}, 0}",
            "{o.press, o.press_token, o.press_part = .None, {}, 0}")
    control(h, rows, "lost-draft", "outside_press_follows_policy", owner,
            "\t\t\tcase .Keep:\n\t\t\t\tkept = i\n\t\t\t\tbreak walk\n\t\t\tcase .Consume:",
            "\t\t\tcase .Keep, .Consume:")
    control(h, rows, "passive-closes", "passive_layer_passes", owner,
            "\t\t\tcase .Pass_Keep:\n", "\t\t\tcase .Pass_Keep:\n\t\t\t\tlow = i\n")
    control(h, rows, "passive-swallows", "passive_layer_passes", owner,
            "\t\t\tcase .Pass_Keep:\n", "\t\t\tcase .Pass_Keep:\n\t\t\t\tpass = false\n")
    control(h, rows, "leaked-repeat", "keys_keep_their_owner", owner,
            "o.held[code / 64] |= 1 << (code % 64)", "o.held[code / 64] |= 0")
    control(h, rows, "top-focus", "choice_runs_once", owner,
            "c.reason, c.focus, c.restore = reason, l.focus, reason != .Ended",
            "c.reason, c.focus, c.restore = reason, (l.focus if c.count == 1 else c.focus), reason != .Ended")
    control(h, rows, "unpainted-choice", "choice_runs_once", owner,
            "return l.painted || !l.policy.needs_paint}", "return true}")

    # Delete one Lean row from a copy: the same test fails naming the key.
    key = "main a0=40 a1=50 lo=8 hi=100 want=20 gap=4 after=1 flip=0"
    root = mutation_copy(h, "missing-row")
    check_test_log(named_test(h, root, "control-row-baseline", "place_rows_match_lean", rows, False), 1,
                   "control-row-baseline")
    lines = Path(rows).read_text().splitlines(keepends=True)
    kept = [line for line in lines if not line.startswith(f"ROW {key} |")]
    if len(kept) != len(lines) - 1:
        raise Gate("control missing-row: the row was not found exactly once")
    cut = root / "rows.txt"
    cut.write_text("".join(kept))
    log = named_test(h, root, "control-row-mutant", "place_rows_match_lean", cut, True)
    expect_mutant_failure("missing-row", log, "place_rows_match_lean", f'missing place key "{key}"')
    h.coverage["controls"].append("missing-row")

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
    h.coverage["controls"].append("corrupt-trace")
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
        rows = gate_proof(h)
        replay, directed = gate_quint(h)
        gate_tests(h, rows)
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
