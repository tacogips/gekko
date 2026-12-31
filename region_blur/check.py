#!/usr/bin/env python3
"""Fail-closed verification gate for gekko region_blur (run: mise run verify:region-blur).

Gates in order, stopping at the first failure: tools and source hygiene; Lean proofs
and executable plan rows; Quint typecheck, directed and random traces replayed on the
production ledger; per optimization mode (-o:none, -o:speed, -vet, MTL_DEBUG_LAYER=1,
bad memory fails, one test thread) the gpu, region_blur and device tests plus the
public-API consumer; mutation controls on private copies; unchanged sources.

Evidence (logs, binaries, rows, traces, mutation copies, manifest.json) stays in a
unique `region-blur-check.*` directory under Raven home. Nothing here writes to git or edits sources.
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
sys.path.append(str(REPO / "scripts"))
import formal_part
import odin_build
import check_modes  # noqa: E402
import check_tools  # noqa: E402
import check_runner
import fault_controls
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODES = check_modes.modes()
HOOKS = "-define:REGION_BLUR_TEST_HOOKS=true"
DEFINES = [
    HOOKS,
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
TEST_PACKAGES = ("gpu", "region_blur", "tests/region_blur", "region_blur/consumer")
CONSUMER_IMPORTS = {
    "core:fmt", "core:os", "core:testing", "core:time", "../../gpu", "../../gputest", "../../region_blur", "../../surface",
}
SEED, STEPS = 12345, 60
DIRECTED = ["fillAndRetireTest", "exhaustionTest", "reinitTest", "encodingTest"]
MUTATION_TREE = ("region_blur", "surface", "gpu", "metal", "gputest", "tests/region_blur")
PINNED_DIRS = MUTATION_TREE
SUFFIXES = (".odin", ".metal", ".lean", ".qnt", ".py")


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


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
        check_tools.use_pinned_lean(REPO, os.environ)
        build_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not build_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("region-blur-check.")
        Path(build_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
        self.env = dict(
            os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
            MTL_DEBUG_LAYER="1",
        )
        for sub in ("logs", "bin", "lean", "quint", "mut"):
            (self.evidence / sub).mkdir()
        self.commands, self.coverage, self.counter = [], {}, 0
        self.builds = shared_build.Builds()

    def run(self, name, argv, expect_fail=False, env=None, stdout_to=None, timeout=shared_build.CHILD_SECONDS):
        if not expect_fail:
            argv = odin_build.shared(argv, REPO)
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
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")
    h.run("quint-version", ["quint", "--version"])
    h.run("lean-version", ["lean", "--version"])


def gate_hygiene(h):
    pure = [REPO / "region_blur/plan.odin", *sorted((REPO / "region_blur/lifetime").glob("*.odin"))]
    for path in pure:
        bad = [i for i in imports_of(path.read_text()) if re.search(r"darwin|vendor:|\.\./", i)]
        if bad:
            raise Gate(f"{path.relative_to(REPO)}: platform imports {bad}")
    consumers = sorted((REPO / "region_blur/consumer").glob("*.odin"))
    seen = set()
    for path in consumers:
        text = path.read_text()
        seen |= imports_of(text)
        if "vendor:" in text or "core:sys/darwin" in text:
            raise Gate(f"{path.name}: the consumer must not reach Metal or Darwin")
    if seen != CONSUMER_IMPORTS:
        raise Gate(f"consumer imports {sorted(seen)} != {sorted(CONSUMER_IMPORTS)}")
    if "#config(REGION_BLUR_TEST_HOOKS, false)" not in (REPO / "region_blur/hooks.odin").read_text():
        raise Gate("the hook switch must default to false")


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    olean.mkdir()
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    print(f"proofs of region_blur/Plan.lean: verify:formal", flush=True)
    h.coverage["lean_theorems"] = gate_verdicts.theorem_count(REPO / "region_blur/Plan.lean")
    h.run("lean-olean", ["bin/raven", "lean", "olean", "region_blur/Plan.lean"], env=env)
    rows = lean_dir / "rows.txt"
    h.run("lean-rows", ["lean", "-DwarningAsError=true", "--run", "region_blur/PlanDriver.lean"],
          env=env, stdout_to=rows)
    lines = rows.read_text().splitlines()
    if not lines or not all(line.startswith("ROW ") for line in lines):
        raise Gate("empty or malformed Lean rows")
    h.coverage["lean_rows"] = len(lines)
    return rows


def replay_count(out, expected, label):
    m = re.search(r"^Replayed (\d+) traces .*leaks=0 bad_frees=0$", out, re.M)
    if not m or int(m.group(1)) != expected:
        raise Gate(f"{label}: expected {expected} replayed traces")


def gate_quint(h):
    spec = "region_blur/lifetime.qnt"
    print(f"proofs of {spec}: verify:formal", flush=True)
    directed = h.evidence / "quint" / "directed"
    directed.mkdir()
    h.run("quint-directed", ["quint", "test", spec, "--backend", "rust", "--out-itf",
                             f"{directed}/{{test}}.itf.json"])
    found = {p.name[: -len(".itf.json")] for p in directed.glob("*.itf.json")}
    if found != set(DIRECTED):
        raise Gate(f"directed traces {sorted(found)} != {sorted(DIRECTED)}")
    try:
        formal_part.replayed(spec, "region_blur/replay", samples=1000, steps=STEPS, traces=1000, seed=SEED)
    except formal_part.Missing as error:
        raise Gate(str(error)) from error
    exe = h.evidence / "bin" / "replay"
    h.run("replay-build", ["odin", "build", "region_blur/replay", "-vet", f"-out:{exe}"])
    files = sorted(directed.glob("*.itf.json"))
    replay_count(h.run("replay-directed", [exe, *files]), len(files), "directed")
    h.coverage.update(directed_traces=len(files))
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
    # Metal prints this banner when MTL_DEBUG_LAYER=1 is honoured; it is not a diagnostic.
    scan = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", log)
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation|mtldebug|skipp", scan):
        raise Gate(f"{label}: memory, validation or skip diagnostics")


def test_binary(h, root, package, mode, label, extra=()):
    """The test binary of one package; equal sources and flags share one build."""
    flags = ["-vet", f"-o:{mode}", *DEFINES, *extra]

    def build():
        exe = h.evidence / "bin" / label
        h.run(f"{label}-build", ["odin", "build", root / package, "-build-mode:test", *flags, f"-out:{exe}"])
        return exe

    return h.builds.get(root, package, flags, build)


def gate_tests(h, rows):
    env = dict(h.env, REGION_BLUR_PLAN_ORACLE=str(rows))
    for mode in MODES:
        for package in TEST_PACKAGES:
            label = f"test-{package.replace('/', '-')}-{mode}"
            log = h.run(label, [test_binary(h, REPO, package, mode, label)], env=env)
            count = test_count(package)
            check_test_log(log, count, label)
            h.coverage[label] = count
        exe = h.evidence / "bin" / f"consumer-{mode}"
        h.run(f"consumer-build-{mode}", ["odin", "build", "region_blur/consumer", "-vet", f"-o:{mode}",
                                         f"-out:{exe}"])
        out = h.run(f"consumer-run-{mode}", [exe], env=dict(h.env, GEKKO_DRAIN_FAULT=""))
        if not re.search(r"^CONSUMER ok=1 outstanding=0 code=0$", out, re.M):
            raise Gate(f"consumer-{mode}: no passing CONSUMER line")
        scan_diagnostics(out, f"consumer-{mode}")
        drain_fault_controls(h, exe, mode)


def drain_fault_controls(h, exe, mode):
    """A failed renderer teardown fence keeps the consumer's fixture, also on retry."""
    for fault in ("no_fence", "failed_fence"):
        label = f"consumer-{fault}-{mode}"
        out = h.run(label, [exe], env=dict(h.env, GEKKO_DRAIN_FAULT=fault), expect_fail=True)
        kept = (f"DRAIN fault={fault} frames=true first=Pending retry=Pending recovered=false "
                "live=true borrow_refused=true made=1 released=0 early=0")
        lines = out.splitlines()
        if h.commands[-1]["exit"] != 1 or kept not in lines or "CONSUMER ok=0 outstanding=0 code=1" not in lines:
            raise Gate(f"{label}: the fixture was not retained as expected")
        scan_diagnostics(out, label)


def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    for name in MUTATION_TREE:
        shutil.copytree(REPO / name, root / name, ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    return root


def apply_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {path.name} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def named_test(h, root, label, test, rows, expect_fail):
    env = dict(h.env, REGION_BLUR_PLAN_ORACLE=str(rows))
    package, name = test
    prefix = "gekko_region_blur" if package == "region_blur" else "region_blur_tests"
    binary = test_binary(h, root, package, "none", label)
    argv = gate_verdicts.selection_argv(binary, prefix, [name])
    log = h.run(label, argv, env=env, expect_fail=expect_fail)
    gate_verdicts.tests_ran(log, [name])
    return log


def expect_mutant_failure(case, log, needle):
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    if needle not in log:
        raise Gate(f"control {case}: expected diagnostic {needle!r} missing")


def control(h, rows, case, test, edits, needle):
    root = mutation_copy(h, case)
    log = named_test(h, root, f"control-{case}-baseline", test, rows, False)
    check_test_log(log, 1, f"control-{case}-baseline")
    for rel, old, new in edits:
        apply_once(root / rel, old, new)
    log = named_test(h, root, f"control-{case}-mutant", test, rows, True)
    expect_mutant_failure(case, log, needle)
    h.coverage.setdefault("controls", []).append(case)


def device(name):
    return ("tests/region_blur", name)


BLUR_SHADER = "region_blur/region_blur.metal"
BLUR_SOURCE = "region_blur/region_blur.odin"
MUTANTS = (
    ("wrapped-reads", device("edge_clamp"), [(
        BLUR_SHADER,
        "    return tex.read(uint2(clamp(p, int2(0), c.source.xy - 1)));",
        "    return tex.read(uint2(((p % c.source.xy) + c.source.xy) % c.source.xy));",
    )], "oracle mismatch edge clamp"),
    ("source-over-blend", device("radius_zero_exact"), [
        (BLUR_SOURCE, "att->setDestinationRGBBlendFactor(.OneMinusSource1Color)",
         "att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)"),
        (BLUR_SOURCE, "att->setDestinationAlphaBlendFactor(.OneMinusSource1Alpha)",
         "att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)"),
    ], "radius zero changed"),
    ("shifted-upsample", device("oracle_factor_edges"), [(
        BLUR_SHADER,
        "    float2 u = in.position.xy / float(c.source.z) - 0.5;",
        "    float2 u = in.position.xy / float(c.source.z);",
    )], "oracle mismatch factor edge"),
    ("straight-tint", device("tint_opacity"), [(
        BLUR_SOURCE,
        "c.tint = {r.tint.r * a, r.tint.g * a, r.tint.b * a, a}",
        "c.tint = {r.tint.r, r.tint.g, r.tint.b, a}",
    )], "tint radius"),
    ("ignored-tickets", device("in_flight_growth"), [(
        BLUR_SOURCE,
        "\tif lifetime.close(&b.ledger) == .Busy {\n\t\treturn .Busy\n\t}\n",
        "",
    )], "Busy"),
    ("ignored-serial", device("stale_and_foreign"), [(
        "surface/source.odin", " || t.serial != s.serial", "",
    )], "resized: got None"),
)

def gate_controls(h, rows):
    for case in MUTANTS:
        control(h, rows, *case)
    if len(h.coverage["controls"]) != 6:
        raise Gate(f"expected 6 source controls, ran {h.coverage['controls']}")


def input_tests(h, rows, replay, directed):
    # Delete one Lean row from a copy: the same test fails naming the key.
    key = "axis e=64 f=4 h=13 x0=0 x1=1"
    root = h.evidence / "mut" / "missing-lean-row"
    root.mkdir()
    plan = ("region_blur", "plan_rows")
    check_test_log(named_test(h, REPO, "control-row-baseline", plan, rows, False), 1, "control-row-baseline")
    lines = Path(rows).read_text().splitlines(keepends=True)
    kept = [line for line in lines if not line.startswith(f"ROW {key} |")]
    if len(kept) != len(lines) - 1:
        raise Gate("control missing-lean-row: the row was not found exactly once")
    cut = root / "rows.txt"
    cut.write_text("".join(kept))
    log = named_test(h, REPO, "control-row-mutant", plan, cut, True)
    expect_mutant_failure("missing-lean-row", log, f'missing plan key "{key}"')
    h.coverage.setdefault("input_tests", []).append("missing-lean-row")

    # Change one outstanding set in a copied trace: replay names the step and field.
    cdir = h.evidence / "mut" / "corrupt-trace"
    cdir.mkdir()
    base = directed / "fillAndRetireTest.itf.json"
    shutil.copy(base, cdir / "unchanged.itf.json")
    replay_count(h.run("control-trace-baseline", [replay, cdir / "unchanged.itf.json"]), 1, "control-trace")
    data = json.loads(base.read_text())
    step = next(i for i, s in enumerate(data["states"]) if len(s["held"]["#set"]) == 3)
    data["states"][step]["held"]["#set"].pop()
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-trace-mutant", [replay, cdir / "mutated.itf.json"], expect_fail=True)
    if f"step {step} " not in out or "field outstanding" not in out:
        raise Gate("control corrupt-trace: the replay did not name the step and field")
    h.coverage.setdefault("input_tests", []).append("corrupt-trace")
    if len(h.coverage["input_tests"]) != 2:
        raise Gate(f"expected 2 input tests, ran {h.coverage['input_tests']}")


def pinned_sources():
    files = [REPO / "mise.toml"]
    for name in PINNED_DIRS:
        files += [p for p in (REPO / name).rglob("*") if p.is_file() and p.suffix in SUFFIXES]
    return {str(p.relative_to(REPO)): sha256(p) for p in sorted(files)}


def main():
    h, error = None, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = pinned_sources()
        gate_tools(h)
        gate_hygiene(h)
        rows = gate_proof(h)
        replay, directed = gate_quint(h)
        gate_tests(h, rows)
        input_tests(h, rows, replay, directed)
        fault_controls.gate("verify:region-blur", h.coverage["test-region_blur-" + MODES[0]],
                            [fault_controls.Anchor(name, rel, old) for name, _, edits, _ in MUTANTS
                             for rel, old, _ in edits],
                            lambda: gate_controls(h, rows), root=REPO)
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
    print("REGION BLUR CHECK PASS" if error is None else f"REGION BLUR CHECK FAIL: {error}")
    return 0 if error is None else 1


if __name__ == "__main__":
    sys.exit(main())
