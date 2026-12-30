#!/usr/bin/env python3
"""Fail-closed verification gate for gekko text_field (run: mise run verify:text-field).

Tools and source hygiene; then, at the same time and at most four processes: the Raven
lane (Lean, Quint check, directed traces, native replay, random replay), the ime and
text_field tests for each selected mode (-o:none; -o:speed only in the release check), and the external consumer for each; then the
mutation controls on private copies; unchanged sources. A failing lane does not hide
the others.

Evidence (logs, binaries, traces, mutation copies, manifest.json) stays in a unique
`text-field-check.*` directory under Raven home. Nothing here writes to git or edits sources, and
no test touches the system pasteboard.
"""

import concurrent.futures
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
sys.path.append(str(REPO / "scripts"))
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODES = check_modes.modes()
SEED, TRACES, STEPS = 12345, 100, 60
SPEC = "text_field/slot.qnt"
DIRECTED = ["deferredSwapTest", "commitOnSwapTest", "cancelOnBlurTest", "latestSwapWinsTest",
            "acceptedDeferredCommitTest", "vetoedDeferredCommitTest"]
TEST_FLAGS = [
    "-vet",
    "-define:ODIN_TEST_THREADS=1",
    "-define:ODIN_TEST_INLINE=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:TEXT_FIELD_COUNT_WORK=true",
]
TEST_PACKAGES = ("ime", "tests/text_field")
CONSUMER_IMPORTS = {"core:fmt", "core:mem", "core:os", "../../gpu", "../../window", ".."}
PURE = ("ime/selectors.odin", "ime/ranges.odin", "text_field/history.odin")
MUTATION_TREE = ("ime", "metal", "pasteboard", "text", "text_field", "tests/text_field")
PINNED_DIRS = ("ime", "text_field", "tests/text_field", "text", "pasteboard")
SUFFIXES = (".odin", ".lean", ".qnt", ".py", ".metal")


class Gate(Exception):
    pass


def imports_of(text):
    return set(re.findall(r'^\s*(?:@\(require\)\s+)?import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def test_count(package):
    count = sum(
        len(re.findall(r"^[ \t]*@\(test\)\s*$", p.read_text(), re.M))
        for p in (REPO / package).glob("*_test.odin")
    )
    if count == 0:
        raise Gate(f"{package}: zero tests")
    return count


class Harness:
    def __init__(self):
        os.chdir(REPO)
        self.started = time.time()
        if shutil.which("mise"):
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            root = where.stdout.strip()
            if where.returncode == 0 and (Path(root) / "bin" / "lean").is_file():
                os.environ["PATH"] = raven_output.lean_path(os.environ)["PATH"]
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("text-field-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp))
        for sub in ("logs", "bin", "lean", "quint", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.builds = shared_build.Builds()
        self.lock = threading.Lock()

    def run(self, name, argv, expect_fail=False, env=None, timeout=shared_build.CHILD_SECONDS):
        with self.lock:
            self.counter += 1
            log = self.evidence / "logs" / f"{self.counter:03d}-{name}.log"
        argv = [str(a) for a in argv]
        try:
            with shared_build.SLOTS:
                done = subprocess.run(argv, cwd=REPO, env=env or self.env, capture_output=True, timeout=timeout)
            rc = done.returncode
            combined = done.stdout.decode("utf-8", "replace") + done.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        log.write_text("$ " + " ".join(argv) + "\n" + combined + f"\n--- EXIT {rc} ---\n")
        with self.lock:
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
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")


def gate_hygiene(h):
    for rel in PURE:
        bad = [i for i in imports_of((REPO / rel).read_text()) if re.search(r"darwin|vendor:", i)]
        if bad:
            raise Gate(f"{rel}: platform imports {bad}")
    seen = set()
    for path in sorted((REPO / "text_field/consumer").glob("*.odin")):
        seen |= imports_of(path.read_text())
    if seen != CONSUMER_IMPORTS:
        raise Gate(f"consumer imports {sorted(seen)} != {sorted(CONSUMER_IMPORTS)}")
    for path in [*(REPO / "tests/text_field").glob("*.odin"), *(REPO / "ime").glob("*_test.odin")]:
        if "system_clipboard" in path.read_text():
            raise Gate(f"{path.relative_to(REPO)}: tests must not use the system pasteboard")


def replay_count(out, expected, label):
    m = re.search(r"^Replayed (\d+) traces leaks=0 bad_frees=0$", out, re.M)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} replayed traces without leaks")


def lane_raven(h):
    lean_dir = h.evidence / "lean" / "olean"
    lean_dir.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(lean_dir), LEAN_PATH=str(lean_dir))
    out = h.run("lean-prove", ["bin/raven", "lean", "prove", "text_field/History.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.run("quint-check", ["bin/raven", "quint", "check", SPEC])
    directed = h.evidence / "quint" / "directed"
    directed.mkdir()
    h.run("quint-directed", ["quint", "test", SPEC, "--backend", "rust", "--out-itf",
                             f"{directed}/{{test}}.itf.json"])
    found = {p.name[: -len(".itf.json")] for p in directed.glob("*.itf.json")}
    if found != set(DIRECTED):
        raise Gate(f"directed traces {sorted(found)} != {sorted(DIRECTED)}")
    exe = h.evidence / "bin" / "replay"
    h.run("replay-build", ["odin", "build", "text_field/replay", "-vet", f"-out:{exe}"])
    files = sorted(directed.glob("*.itf.json"))
    replay_count(h.run("replay-directed", [exe, *files]), len(files), "directed")
    env = dict(h.env, RAVEN_RUNNER="text_field/replay")
    out = h.run("quint-random", ["bin/raven", "quint", "test", SPEC, "safe", TRACES, STEPS, SEED], env=env)
    replay_count(out, TRACES, "random")
    h.coverage.update(directed_traces=len(files), random_traces=TRACES)
    return exe, directed


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    success = "The test was successful." if expected == 1 else "All tests were successful."
    if success not in log:
        raise Gate(f"{label}: failing tests")
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp", log):
        raise Gate(f"{label}: memory or skip diagnostics")


def test_binary(h, root, package, mode, label, extra=()):
    """The test binary of one package; equal sources and flags share one build."""
    flags = [*TEST_FLAGS, f"-o:{mode}", *extra]

    def build():
        exe = h.evidence / "bin" / label
        h.run(f"{label}-build", ["odin", "build", root / package, "-build-mode:test", *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, package, flags, build)


def lane_tests(h, package):
    count = test_count(package)
    for mode in MODES:
        label = f"test-{package.replace('/', '-')}-{mode}"
        log = h.run(label, [test_binary(h, REPO, package, mode, label)])
        check_test_log(log, count, label)
        h.coverage[label] = count


def lane_consumer(h):
    for mode in MODES:
        exe = h.evidence / "bin" / f"consumer-{mode}"
        h.run(f"consumer-build-{mode}", ["odin", "build", "text_field/consumer", "-vet", f"-o:{mode}", f"-out:{exe}"])
        out = h.run(f"consumer-run-{mode}", [exe])
        if not re.search(r"^CONSUMER ok=1 frames=1 code=0$", out, re.M):
            raise Gate(f"consumer-{mode}: no passing CONSUMER line")
        h.coverage[f"consumer-{mode}"] = 1


def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    for name in MUTATION_TREE:
        # A test build parses the tests of imported packages too; only ours are wanted.
        skip = ["__pycache__", "*.olean"] + ([] if name.startswith("tests/") else ["*_test.odin"])
        shutil.copytree(REPO / name, root / name, ignore=shutil.ignore_patterns(*skip))
    return root


def apply_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path.name} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def control(h, case, test, rel, old, new, needle):
    root = mutation_copy(h, case)

    def named(label, expect_fail):
        binary = test_binary(h, root, "tests/text_field", "none", label)
        argv = gate_verdicts.selection_argv(binary, "text_field_tests", [test])
        return h.run(label, argv, expect_fail=expect_fail)

    log = named(f"control-{case}-baseline", False)
    gate_verdicts.tests_ran(log, [test])
    check_test_log(log, 1, f"control-{case}-baseline")
    apply_once(root / rel, old, new)
    log = named(f"control-{case}-mutant", True)
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    if needle not in log:
        raise Gate(f"control {case}: expected diagnostic {needle!r} missing")
    return case


def control_trace(h, replay, directed):
    cdir = h.evidence / "mut" / "corrupt-trace"
    cdir.mkdir()
    base = directed / "deferredSwapTest.itf.json"
    shutil.copy(base, cdir / "unchanged.itf.json")
    replay_count(h.run("control-trace-baseline", [replay, cdir / "unchanged.itf.json"]), 1, "control-trace")
    data = json.loads(base.read_text())
    step = next(i for i, s in enumerate(data["states"]) if s["holds"]["#bigint"] != "0")
    data["states"][step]["holds"]["#bigint"] = "6"
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-trace-mutant", [replay, cdir / "mutated.itf.json"], expect_fail=True)
    if f"step {step} " not in out or "field holds" not in out:
        raise Gate("control corrupt-trace: the replay did not name the step and column")
    return "corrupt-trace"


CONTROLS = [
    ("kept-composition", "swap_resolves_once", "text_field/slot.odin",
     "\t\tif was_composing {\n", "\t\tif was_composing && false {\n", "discard count"),
    ("open-client", "blur_policy", "text_field/field.odin",
     "\t\tf.refusing = true\n", "", "late insert after blur"),
    ("scalar-stops", "emoji_moves_and_deletes_whole", "text_field/motion.odin",
     "if k < len(units) && units[k] == unit {", "if true {", "emoji caret"),
    ("unsealed-typing", "undo_steps", "text_field/field.odin",
     "\thistory_seal(&f.history)\n\tf.has_column = false\n", "\tf.has_column = false\n",
     "undo after a selection change"),
    ("stale-rows", "candidate_rect_before_paint", "text_field/layout.odin",
     "if f.view.built && f.view.built_rev == f.text_rev {", "if f.view.built {", "candidate width"),
    ("open-shortcuts", "key_equivalents_obey_permit", "text_field/field.odin",
     "\tif !route_permit(user, .Command) {\n", "\tif false && !route_permit(user, .Command) {\n",
     "a denied shortcut changed the field"),
    ("lost-veto-refusal", "validator_cannot_move_the_slot", "text_field/field.odin",
     "\t\t\t\tf.refusal = .Rejected\n\t\t\t\treturn false\n", "\t\t\t\treturn false\n",
     "veto refusal lost or changed"),
]


def gate_controls(h, replay, directed, errors):
    with concurrent.futures.ThreadPoolExecutor(max_workers=shared_build.WIDTH) as pool:
        jobs = {pool.submit(control, h, *case): case[0] for case in CONTROLS}
        jobs[pool.submit(control_trace, h, replay, directed)] = "corrupt-trace"
        done = []
        for job in concurrent.futures.as_completed(jobs):
            try:
                done.append(job.result())
            except Exception as e:
                errors.append(f"{jobs[job]}: {e}")
    h.coverage["controls"] = sorted(done)
    if len(done) != len(CONTROLS) + 1 and not errors:
        errors.append(f"expected {len(CONTROLS) + 1} controls, ran {done}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in PINNED_DIRS:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(files)}


def gate_lanes(h, errors):
    with concurrent.futures.ThreadPoolExecutor(max_workers=shared_build.WIDTH) as pool:
        jobs = {pool.submit(lane_raven, h): "raven", pool.submit(lane_consumer, h): "consumer"}
        for package in TEST_PACKAGES:
            jobs[pool.submit(lane_tests, h, package)] = package
        results = {}
        for job in concurrent.futures.as_completed(jobs):
            try:
                results[jobs[job]] = job.result()
            except Exception as e:
                errors.append(f"{jobs[job]}: {e}")
    return results


def main():
    h, errors = None, []
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        gate_tools(h)
        gate_hygiene(h)
        results = gate_lanes(h, errors)
        if not errors:
            replay, directed = results["raven"]
            gate_controls(h, replay, directed, errors)
        if pinned_sources() != pinned:
            errors.append("tracked sources changed while the gate ran")
        h.coverage["pinned_sources"] = len(pinned)
    except Gate as e:
        errors.append(str(e))
    except Exception as e:  # fail closed on any unexpected error
        errors.append(f"{type(e).__name__}: {e}")
    error = "; ".join(errors) if errors else None
    if h is not None:
        h.finish(error)
        print(f"manifest: {h.evidence / 'manifest.json'}")
    print("TEXT FIELD CHECK PASS" if error is None else f"TEXT FIELD CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
