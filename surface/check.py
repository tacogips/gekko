#!/usr/bin/env python3
"""Fail-closed verification gate for the Gekko surface package.

Run from the repository root:

    mise exec -- python3 -B surface/check.py

Gates, in order (every one must pass, a missing check is a failure):
  tools and source hygiene; Lean proof + audited olean + executable oracle rows;
  Quint typecheck, directed ITF traces, 100 random traces from `raven quint simulate`;
  per optimization mode (-o:none, -o:speed) with -vet, MTL_DEBUG_LAYER=1 and
  ODIN_TEST_FAIL_ON_BAD_MEMORY=true: normal package build, external consumer build and run,
  odin test (oracle + real Metal readback), replay of every directed and random trace;
  dependency closure (deps.py, -export-dependencies, otool -L, reverse edges, private and
  disabled-hook compile failures); a passing unmodified baseline and then the targeted
  negative controls on private copies under Raven home.

Evidence (complete logs, binaries, oracle rows, ITF traces, mutation copies, manifest.json) stays
in a unique `surface-check.<id>` directory under Raven home printed at the start and again at the end,
including on failure. Scratch space lives under `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*` and
only that run directory is removed on exit. Nothing here writes to git or edits sources: every
mutation is applied to a private copy.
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
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import shared_build  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
MODES = check_modes.modes()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG_NAME = "gekko_surface"
HOOKS = "-define:SURFACE_TEST_HOOKS=true"
TEST_DEFINES = [
    HOOKS,
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
RANDOM_TRACES = 100
RANDOM_STEPS = 60
RANDOM_SEED = 12345
ORACLE_COUNTS = {"extent": 144, "resize": 8192, "compose": 46656, "probe": 2689, "raw": 49}
DIRECTED = [
    "successAndReuseTest", "changedExtentAndRollbackTest", "painterRejectionTest",
    "discardAfterAttachmentTest", "postEndAttachFailureTest", "repeatedInvalidTransitionsTest",
    "createFailureTest", "destroyWithSurvivingTargetTest", "teardownAndReinitTest",
    "endsInPaintingTest", "endsInPreparedTest",
]
PUBLIC_API = [
    "init", "destroy", "ensure", "size_of_target", "release", "begin", "end_attach", "discard",
    "commit", "composite", "probe",
]
PRIVATE_HELPERS = ["extent_valid", "resize_decision", "composition_valid", "probe_valid", "raw_extent_ok"]
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")

# Reviewed direct imports per source file.
IMPORTS = {
    "surface/region.odin": {"../gpu", "placement", "core:sys/darwin/Foundation"},
    "surface/placement/placement.odin": {"core:math"},
    "surface/geometry.odin": {"core:sys/darwin/Foundation"},
    "surface/hooks.odin": set(),
    "surface/surface.odin": {"base:intrinsics", "../gpu", "../metal", "core:sys/darwin/Foundation",
                             "vendor:darwin/Metal"},
    "surface/geometry_test.odin": {"core:fmt", "core:os", "core:strings", "core:testing",
                                   "core:sys/darwin/Foundation"},
    "surface/surface_test.odin": {"base:intrinsics", "base:runtime", "core:math", "core:mem", "core:testing",
                                  "core:time", "../gpu", "../metal", "core:sys/darwin/Foundation",
                                  "vendor:darwin/Metal"},
    "surface/consumer/import_test.odin": {"core:testing"},
    "surface/consumer/main.odin": {"base:intrinsics", "base:runtime", "core:fmt", "core:mem", "core:os",
                                   "core:time", "../../gpu", "../../metal", "..",
                                   "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "surface/replay/init_test.odin": {"core:mem", "core:testing", "../../metal",
                                      "../../vendor/raven/quint-odin"},
    "surface/replay/main.odin": {"base:intrinsics", "base:runtime", "core:fmt", "core:mem", "core:os",
                                 "core:time", "../../gpu", "../../metal",
                                 "../../vendor/raven/quint-odin", "..", "core:sys/darwin/Foundation"},
}
FORBIDDEN_IMPORT = re.compile(r"window|bridge|/ui\b|images|emaki|bukko|pdf|AppKit|MetalKit", re.I)
CLOSURES = {
    "surface": {"surface", "surface/placement", "gpu", "metal"},
    "test": {"surface", "surface/placement", "gpu", "metal"},
    "consumer": {"surface/consumer", "surface", "surface/placement", "gpu", "metal"},
    "replay": {"surface/replay", "surface", "surface/placement", "gpu", "metal", "vendor/raven/quint-odin"},
}


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Harness:
    def __init__(self):
        self.started = time.time()
        os.chdir(REPO)
        # Raven resolves Lean through mise; a bare `lean` may be an elan shim without a toolchain.
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                os.environ["PATH"] = raven_output.lean_path(os.environ)["PATH"]
        for tool in ("odin", "quint", "lean", "otool", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        scratch_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not scratch_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        self.evidence = raven_output.fresh("surface-check.")
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(
            os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
            MTL_DEBUG_LAYER="1", ODIN_TEST_FAIL_ON_BAD_MEMORY="true",
        )
        for sub in ("logs", "bin", "lean", "quint", "neg", "mut"):
            (self.evidence / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0
        self.odin_root = None
        self.builds = shared_build.Builds()

    # ---- command runner -------------------------------------------------------------------
    def run(self, name, argv, mode=None, seed=None, expect_fail=False, env=None, timeout=3600, stdout_to=None):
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
                combined = err
            else:
                combined = out + err
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        with open(log, "w") as f:
            f.write("$ " + " ".join(argv) + "\n")
            f.write(combined)
            f.write(f"\n--- EXIT {rc} ---\n")
        record = {"name": name, "argv": argv, "mode": mode, "seed": seed, "log": str(log), "exit": rc,
                  "expected_failure": expect_fail}
        self.commands.append(record)
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        if not log.read_text().rstrip().endswith(f"--- EXIT {rc} ---"):
            raise Gate(f"{name}: incomplete log {log}")
        if rc == 124:
            raise Gate(f"{name}: timeout, log {log}")
        return combined

    def finish(self, ok, error):
        manifest = {
            "overall_exit": 0 if ok else 1, "error": error, "started": self.started,
            "evidence": str(self.evidence), "versions": self.notes.get("versions", {}),
            "seed": RANDOM_SEED, "coverage": self.coverage, "notes": self.notes, "commands": self.commands,
        }
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


# ---- hygiene ------------------------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def check_hygiene(h):
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
        for imp in got:
            if FORBIDDEN_IMPORT.search(imp):
                raise Gate(f"{rel}: forbidden import {imp}")
    tests = sorted((REPO / "surface").glob("*_test.odin"))
    if not tests:
        raise Gate("no surface/*_test.odin files")
    count = 0
    for path in tests:
        text = path.read_text()
        if not re.search(r"^#\+test\s*$", text, re.M):
            raise Gate(f"{path.name}: missing the #+test tag")
        count += len(re.findall(r"^[ \t]*@\(test\)\s*$", text, re.M))
    if count == 0:
        raise Gate("zero tests found")
    h.coverage["test_count"] = count
    h.test_count = count
    prod = (REPO / "surface/surface.odin").read_text()
    for name in PUBLIC_API:
        if not re.search(rf"^{name} ::\s*proc", prod, re.M):
            raise Gate(f"public operation {name} is missing from surface.odin")
        # Every public operation must exist without a private attribute.
        m = re.search(rf"^(.*\n)?{name} ::", prod, re.M)
        if m and "@(private" in (m.group(1) or ""):
            raise Gate(f"{name} must be public")
    geom = (REPO / "surface/geometry.odin").read_text().split("\n")
    for name in PRIVATE_HELPERS:
        idx = [i for i, line in enumerate(geom) if line.startswith(f"{name} ::")]
        if len(idx) != 1 or not geom[idx[0] - 1].strip().startswith("@(private"):
            raise Gate(f"{name} must be one @(private) helper in geometry.odin")
    for rel in ("surface/surface.odin", "surface/geometry.odin"):
        text = (REPO / rel).read_text()
        if "SURFACE_TEST_HOOKS" in text and rel == "surface/surface.odin":
            raise Gate("surface.odin must not branch on the hook switch itself; hooks.odin owns it")
    hooks = (REPO / "surface/hooks.odin").read_text()
    if "#config(SURFACE_TEST_HOOKS, false)" not in hooks:
        raise Gate("the hook switch must default to false")
    h.coverage["hygiene_files"] = len(IMPORTS)


# ---- ITF helpers ---------------------------------------------------------------------------

def itf_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


def load_states(path):
    data = json.loads(Path(path).read_text())
    return data["states"]


def check_directed_set(directory):
    """Fail naming any required directed trace that is absent; verify the Painting/Prepared ends."""
    directory = Path(directory)
    files = {p.name[: -len(".itf.json")]: p for p in directory.glob("*.itf.json")}
    for name in DIRECTED:
        if name not in files:
            raise Gate(f"missing trace {name}")
    if set(files) != set(DIRECTED):
        raise Gate(f"unexpected directed traces: {sorted(set(files) - set(DIRECTED))}")
    total = 0
    for name, path in files.items():
        states = load_states(path)
        if len(states) < 2 or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
            raise Gate(f"{name}: malformed trace")
        total += len(states)
    last = {n: itf_int(load_states(files[n])[-1]["phase"]) for n in ("endsInPaintingTest", "endsInPreparedTest")}
    if last != {"endsInPaintingTest": 1, "endsInPreparedTest": 2}:
        raise Gate(f"directed traces must end in Painting and Prepared: {last}")
    return sorted(str(p) for p in files.values()), total


def check_random_set(files):
    ops, phases, total = set(), set(), 0
    if len(files) != RANDOM_TRACES:
        raise Gate(f"random: {len(files)} traces, required exactly {RANDOM_TRACES}")
    for f in files:
        states = load_states(f)
        if len(states) < 2 or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
            raise Gate(f"{f}: malformed trace")
        total += len(states)
        for s in states:
            ops.add(s["op"])
            phases.add(itf_int(s["phase"]))
    need_ops = {"create", "ensure", "begin", "end_attach", "commit", "discard"}
    if not need_ops <= ops or phases != {0, 1, 2}:
        raise Gate(f"random traces are trivial: ops {sorted(ops)} phases {sorted(phases)}")
    return total


# ---- Odin helpers ----------------------------------------------------------------------------

def odin_root(h):
    if h.odin_root is None:
        h.odin_root = Path(os.path.realpath(h.run("odin-root", ["odin", "root"]).strip()))
    return h.odin_root


ROOT_DIRS = {"surface": "surface", "consumer": "surface/consumer", "test": "surface", "replay": "surface/replay"}


def check_closure(h, depfile, kind, label, test_files_expected=False):
    if not Path(depfile).is_file():
        raise Gate(f"{label}: no dependency export {depfile}")
    sources = json.loads(Path(depfile).read_text())["source_files"]
    repo_real = Path(os.path.realpath(REPO))
    root = odin_root(h)
    dirs, test_files = set(), []
    for src in sources:
        real = Path(os.path.realpath(src))
        if real.is_relative_to(repo_real):
            rel = real.relative_to(repo_real)
            if str(rel).startswith((".raven/", "apps/")):
                raise Gate(f"{label}: unexpected evidence or application source {rel}")
            dirs.add(str(rel.parent))
            # Odin lists the _test.odin files of imported packages (parsed, not compiled), so only
            # the root package's own tests decide whether tests are in the build.
            if rel.name.endswith("_test.odin") and str(rel.parent) == ROOT_DIRS[kind]:
                test_files.append(str(rel))
        elif not real.is_relative_to(root):
            raise Gate(f"{label}: unexpected external source {real}")
    if dirs != CLOSURES[kind]:
        raise Gate(f"{label}: local closure {sorted(dirs)} != {sorted(CLOSURES[kind])}")
    if bool(test_files) != test_files_expected:
        raise Gate(f"{label}: test files in closure: {test_files}")
    h.notes.setdefault("closures", {})[label] = sorted(dirs)
    return sorted(dirs)


def odin_cmd(verb, pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", verb, str(pkg), "-vet", f"-o:{mode}", *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def check_otool(h, binary, label):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if not libs or bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")


def fresh(path):
    path = Path(path)
    for stale in (path, path.with_suffix(".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected or int(m.group(1)) == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    # Metal prints this banner when MTL_DEBUG_LAYER=1 is honoured; it is not a diagnostic.
    scan = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", log)
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation|mtldebug|skipp", scan):
        raise Gate(f"{label}: memory, validation or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed", log):
        raise Gate(f"{label}: failing tests")


# ---- gates -------------------------------------------------------------------------------------

def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = raven_output.RAVEN
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing bin/raven: run `mise run build:raven` first")
    if not (REPO / "vendor/raven/quint-odin/replay.odin").is_file():
        raise Gate("missing pinned vendor/raven sources")
    versions = {"odin": version.strip()}
    versions["quint"] = h.run("quint-version", ["quint", "--version"]).strip()
    versions["lean"] = h.run("lean-version", ["lean", "--version"]).strip()
    h.notes["versions"] = versions


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    olean = lean_dir / "olean"
    olean.mkdir()
    source = REPO / "surface/Geometry.lean"
    digest = sha256(source)
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), LEAN_PATH=str(olean))
    out = h.run("lean-prove", ["bin/raven", "lean", "prove", "surface/Geometry.lean"], env=env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    h.coverage["lean_theorems"] = int(m.group(2))
    h.run("lean-olean", ["bin/raven", "lean", "olean", "surface/Geometry.lean"], env=env)
    if not (olean / "surface" / "Geometry.olean").is_file():
        raise Gate("the audited surface/Geometry.olean was not published")
    oracle = lean_dir / "oracle.txt"
    h.run("lean-driver", ["lean", "-DwarningAsError=true", "--run", "surface/GeometryDriver.lean"],
          env=env, stdout_to=oracle)
    if sha256(source) != digest:
        raise Gate("Geometry.lean changed during proof")
    check_oracle_shape(oracle)
    h.coverage["oracle_rows"] = sum(ORACLE_COUNTS.values())
    return oracle


def check_oracle_shape(oracle):
    """Structure only: no Python reimplementation of any decision."""
    seen, counts = set(), {k: 0 for k in ORACLE_COUNTS}
    text = Path(oracle).read_text()
    if not text.strip():
        raise Gate("empty oracle")
    for line in text.splitlines():
        m = re.fullmatch(r"ROW (\w+) (.+?) \| ((?:\w+=-?\d+ ?)+)", line)
        if not m or m.group(1) not in counts:
            raise Gate(f"malformed oracle row {line!r}")
        key = (m.group(1), m.group(2))
        if key in seen:
            raise Gate(f"duplicate oracle key {key}")
        seen.add(key)
        counts[m.group(1)] += 1
    if counts != ORACLE_COUNTS:
        raise Gate(f"oracle row counts {counts} != {ORACLE_COUNTS}")


def gate_quint(h):
    spec = "surface/producer.qnt"
    h.run("quint-check", ["bin/raven", "quint", "check", spec])
    qdir = h.evidence / "quint"
    # Directed witnesses: one named ITF trace per `run` definition.
    ddir = qdir / "directed"
    ddir.mkdir()
    h.run("quint-test-directed", ["quint", "test", spec, "--backend", "rust", "--out-itf",
                                  f"{ddir}/{{test}}.itf.json"])
    directed_files, directed_states = check_directed_set(ddir)
    # Random traces through Raven's own simulate command (the pinned CLI runs the Rust backend and
    # reports the fresh trace directory). `simulate` does not run a replay package, and Raven
    # cannot pass -define flags to a runner build, so the hook-enabled replay executables below
    # replay the very same files.
    out = h.run("quint-simulate", ["bin/raven", "quint", "simulate", spec, "safe", RANDOM_TRACES,
                                   RANDOM_STEPS, RANDOM_SEED], seed=RANDOM_SEED)
    m = re.search(rf"ITF directory (.+) \(seed {RANDOM_SEED}\)", out)
    if not m:
        raise Gate("simulate did not report its trace directory")
    src = (REPO / m.group(1)).resolve()
    rdir = qdir / "random"
    shutil.copytree(src, rdir)
    random_files = sorted(str(p) for p in rdir.glob("*.itf.json"))
    random_states = check_random_set(random_files)
    h.notes["raven_trace_directory"] = str(src)
    h.coverage.update(directed_traces=len(directed_files), directed_states=directed_states,
                      random_traces=len(random_files), random_states=random_states)
    return {"directed": (directed_files, directed_states), "random": (random_files, random_states)}


def gate_normal_builds(h):
    for mode in MODES:
        obj = fresh(h.evidence / "bin" / f"surface-{mode}.o")
        dep = obj.with_suffix(".deps.json")
        h.run(f"normal-package-{mode}", odin_cmd("build", "surface", mode, obj, dep,
                                                 ["-build-mode:obj", "-no-entry-point"]), mode=mode)
        check_closure(h, dep, "surface", f"surface-{mode}")
        exe = fresh(h.evidence / "bin" / f"consumer-{mode}")
        dep = exe.with_suffix(".deps.json")
        h.run(f"consumer-build-{mode}", odin_cmd("build", "surface/consumer", mode, exe, dep), mode=mode)
        check_closure(h, dep, "consumer", f"consumer-{mode}")
        check_otool(h, exe, f"consumer-{mode}")
        # Odin checks imported test declarations during downstream tests.
        test = fresh(h.evidence / "bin" / f"consumer-test-{mode}")
        log = h.run(f"consumer-test-{mode}", odin_cmd(
            "test", "surface/consumer", mode, test, extra=["-define:ODIN_TEST_INLINE=true",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]), mode=mode)
        check_test_log(log, 1, f"consumer-test-{mode}")
        out = h.run(f"consumer-run-{mode}", [exe], mode=mode)
        m = re.search(r"^CONSUMER ok=(\d) outstanding=(\d+) code=(\d+)$", out, re.M)
        if not m or m.group(1) != "1" or m.group(2) != "0" or m.group(3) != "0":
            raise Gate(f"consumer-{mode}: {m.group(0) if m else 'no CONSUMER line'}")
    for entry, extra in (("surface", []), ("surface/consumer", ["--require", "surface"])):
        h.run("deps-" + entry.replace("/", "-"),
              [sys.executable, "-B", DEPS, entry, "--require", "gpu", "--require", "metal", "--forbid", "window",
               "--forbid", "bridge", "--forbid", "ui", "--forbid", "images", *extra])
    # Reverse edges: neither gpu nor metal may reach surface.
    for pkg in ("gpu", "metal"):
        dep = fresh(h.evidence / "bin" / f"reverse-{pkg}.o").with_suffix(".deps.json")
        h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                 f"-out:{h.evidence}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                 f"-export-dependencies-file:{dep}"])
        sources = json.loads(dep.read_text())["source_files"]
        if any("/surface/" in os.path.realpath(s) for s in sources):
            raise Gate(f"{pkg} reaches surface (reverse edge)")
        h.notes.setdefault("reverse", {})[pkg] = "no surface sources"
    # Visibility negatives: a private helper and a disabled hook must not compile for importers.
    for case, expr, needle in (
        ("private", "_ = s.extent_valid(1, 1)", "extent_valid"),
        ("hook", "s.hooks_arm(.None)", "hooks_arm"),
    ):
        d = h.evidence / "neg" / case
        d.mkdir()
        rel = os.path.relpath(REPO / "surface", d)
        (d / "main.odin").write_text(f'package main\n\nimport s "{rel}"\n\nmain :: proc() {{\n\t{expr}\n}}\n')
        out = h.run(f"negative-{case}", ["odin", "build", d, "-vet", "-o:none", f"-out:{d}/bin"], expect_fail=True)
        errors = [line for line in out.splitlines() if "Error:" in line]
        if not errors or not any(needle in e for e in errors):
            raise Gate(f"negative {case}: no diagnostic naming {needle}")


def run_tests(h, mode, oracle, label, root=REPO, names=None, expect_fail=False):
    """Runs the surface test binary of `root`, all of it or the qualified-by-package `names`.

    Equal sources and flags share one build; returns the run log and that build's deps file."""
    def build():
        exe = fresh(h.evidence / "bin" / label)
        dep = exe.with_suffix(".deps.json")
        h.run(f"{label}-build", odin_cmd("build", root / "surface", mode, exe, dep,
                                         ["-build-mode:test", *TEST_DEFINES]), mode=mode)
        return exe, dep

    exe, dep = h.builds.get(root, "surface", ["test", mode, *TEST_DEFINES], build)
    argv = gate_verdicts.selection_argv(exe, PKG_NAME, names) if names is not None else [exe]
    env = dict(h.env, SURFACE_GEOMETRY_ORACLE=str(oracle))
    log = h.run(label, argv, mode=mode, env=env, expect_fail=expect_fail)
    if names is not None:
        gate_verdicts.tests_ran(log, names)
    return log, dep


def replay_binary(h, root, mode, label):
    """The replay of `root` with hooks; equal sources and flags share one build."""
    def build():
        exe = fresh(h.evidence / "bin" / label)
        dep = exe.with_suffix(".deps.json")
        h.run(f"{label}-build", odin_cmd("build", root / "surface/replay", mode, exe, dep, [HOOKS]), mode=mode)
        return exe, dep

    return h.builds.get(root, "surface/replay", ["build", mode, HOOKS], build)


def gate_tests_and_replay(h, oracle, traces):
    for mode in MODES:
        log, dep = run_tests(h, mode, oracle, f"unit-{mode}")
        check_test_log(log, h.test_count, f"unit-{mode}")
        check_closure(h, dep, "test", f"test-{mode}", test_files_expected=True)
        h.coverage[f"tests_{mode}"] = h.test_count
        exe, dep = replay_binary(h, REPO, mode, f"replay-{mode}")
        check_closure(h, dep, "replay", f"replay-{mode}")
        check_otool(h, exe, f"replay-{mode}")
        startup = fresh(h.evidence / "bin" / f"replay-init-{mode}")
        log = h.run(f"replay-init-{mode}", odin_cmd(
            "test", "surface/replay", mode, startup, extra=TEST_DEFINES), mode=mode)
        check_test_log(log, 1, f"replay-init-{mode}")
        for kind, (files, states) in traces.items():
            out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode,
                        seed=RANDOM_SEED if kind == "random" else None)
            m = re.search(r"^REPLAY traces=(\d+) steps=(\d+)$", out, re.M)
            if not m or int(m.group(1)) != len(files) or int(m.group(2)) != states:
                raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {states} steps, "
                           f"got {m.group(0) if m else None}")
            scan = re.sub(r"(?m)^.*\bMetal API Validation Enabled\s*$\n?", "", out)
            if re.search(r"(?i)failed assertion|validation|mtldebug", scan):
                raise Gate(f"replay-{kind}-{mode}: Metal validation diagnostics")
            h.coverage[f"replayed_{kind}_{mode}"] = states
        replay_negatives(h, exe, traces["directed"][0], mode)
    h.replay_exe = replay_binary(h, REPO, "none", "replay-none")[0]


def replay_negatives(h, exe, directed_files, mode):
    base = next(p for p in directed_files if p.endswith("successAndReuseTest.itf.json"))
    ndir = h.evidence / "quint" / f"negative-{mode}"
    ndir.mkdir(exist_ok=True)

    def variant(name, mutate, expect):
        data = json.loads(Path(base).read_text())
        mutate(data)
        path = ndir / f"{name}.itf.json"
        path.write_text(json.dumps(data))
        out = h.run(f"replay-negative-{name}-{mode}", [exe, path], mode=mode, expect_fail=True)
        if expect not in out:
            raise Gate(f"replay-negative-{name}-{mode}: expected diagnostic {expect!r}")

    variant("unknown-op", lambda d: d["states"][2].__setitem__("op", "bogus"), "action bogus")
    variant("empty", lambda d: d.__setitem__("states", []), "missing states")
    variant("no-init", lambda d: d["states"].pop(0), "invalid row selector 0")
    variant("bad-initial", lambda d: d["states"][0]["e"].__setitem__("allocs", 3), "field e.allocs")
    bad = ndir / "malformed.itf.json"
    bad.write_text('{"states": [')
    h.run(f"replay-negative-malformed-{mode}", [exe, bad], mode=mode, expect_fail=True)


# ---- baseline and targeted negative controls ----------------------------------------------------

def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    root.mkdir(parents=True)
    shutil.copytree(REPO / "surface", root / "surface", ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    for name in ("gpu", "metal", "vendor"):
        (root / name).symlink_to(REPO / name)
    return root


def apply_once(root, rel, old, new):
    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {rel} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


# A guard that also forwards the delivery Metal makes while disposing of an unsubmitted command.
DISPOSAL_LEAK = ("surface/surface.odin", "if submitted_status(status) {",
                 "if submitted_status(status) || status == .NotEnqueued {")


def control(h, case, oracle, test, edits, needles, hooks_run=True):
    """Unchanged copy passes first with the same flags and selection; then one mutation must fail
    that very selection with the named diagnostic (never a build error, crash or timeout)."""
    root = mutation_copy(h, case)
    mode = "none"
    log, _ = run_tests(h, mode, oracle, f"control-{case}-baseline", root=root, names=[test])
    check_test_log(log, 1, f"control-{case}-baseline")
    for rel, old, new in edits:
        apply_once(root, rel, old, new)
    log, _ = run_tests(h, mode, oracle, f"control-{case}-mutant", root=root, names=[test], expect_fail=True)
    if not re.search(r"Finished 1 tests?", log):
        raise Gate(f"control {case}: the mutant did not reach the test summary (build error or crash)")
    for needle in needles:
        if needle not in log:
            raise Gate(f"control {case}: expected diagnostic {needle!r} missing")
    h.coverage.setdefault("controls", []).append(case)


def gate_controls(h, oracle, traces):
    control(h, "probe-bound", oracle, "oracle_probe",
            [("surface/geometry.odin", "x >= 0 && x < w", "x >= 0 && x <= w")],
            ["oracle mismatch", "probe"])
    control(h, "height-equality", oracle, "oracle_compose",
            [("surface/geometry.odin", "\t\twant.y == src.y &&\n", "")],
            ["oracle mismatch", "compose"])
    control(h, "shader-y-flip", oracle, "native_pattern_sizes",
            [("surface/composite.metal", "    return tex.read(min(xy, hi));",
              "    uint2 c = min(xy, hi);\n    c.y = hi.y - c.y;\n    return tex.read(c);")],
            ["destination", "pixel ("])
    control(h, "shader-alpha", oracle, "native_alpha_passthrough",
            [("surface/composite.metal", "    return tex.read(min(xy, hi));",
              "    float4 c = tex.read(min(xy, hi));\n    c.a = 1.0;\n    return c;")],
            ["destination", "differ from"])
    control(h, "skip-handler", oracle, "native_abandonment",
            [("surface/surface.odin", "if hook_fire(.Attach) || !attach_guarded(p.cmd, done) {",
              "if hook_fire(.Attach) {")],
            ["missing producer callback"])
    control(h, "disposal-rejected", oracle, "native_producer_lifecycle", [DISPOSAL_LEAK],
            ["producer callback fired for abandoned work"])
    control(h, "disposal-dropped-frame", oracle, "native_abandonment", [DISPOSAL_LEAK],
            ["presentation callback fired for abandoned work"])

    # The replay must see the same leak, on a trace that ends with an abandoned producer.
    directed = traces["directed"][0]
    abandoned = next(p for p in directed if p.endswith("endsInPreparedTest.itf.json"))
    root = mutation_copy(h, "disposal-replay")
    for stage in ("baseline", "mutant"):
        if stage == "mutant":
            apply_once(root, *DISPOSAL_LEAK)
        exe, _ = replay_binary(h, root, "none", f"control-disposal-replay-{stage}")
        out = h.run(f"control-disposal-replay-{stage}", [exe, abandoned], expect_fail=stage == "mutant")
    if "abandoned work reached the caller" not in out:
        raise Gate("control disposal-replay: the replay did not report the abandoned handler")
    h.coverage["controls"].append("disposal-replay")

    control(h, "shader-x-shift", oracle, "native_hash_oracle",
            [("surface/composite.metal", "    return tex.read(min(xy, hi));",
              "    uint2 c = min(xy, hi);\n    c.x = min(c.x + 1, hi.x);\n    return tex.read(c);")],
            ["destination", "pixel ("])
    control(h, "clear-to-load", oracle, "native_reuse_overwrites",
            [("surface/surface.odin", "att->setLoadAction(.Clear)", "att->setLoadAction(.Load)")],
            ["stale pixels survived"])

    # Corrupt one valid ITF end count in a private copy; the unchanged copy replays first.
    directed = traces["directed"][0]
    base = next(p for p in directed if p.endswith("successAndReuseTest.itf.json"))
    cdir = h.evidence / "mut" / "itf-end-count"
    cdir.mkdir()
    shutil.copy(base, cdir / "unchanged.itf.json")
    h.run("control-itf-baseline", [h.replay_exe, cdir / "unchanged.itf.json"])
    data = json.loads(Path(base).read_text())
    idx = next(i for i, s in enumerate(data["states"]) if s["op"] == "end_attach" and itf_int(s["res"]) == 0)
    data["states"][idx]["e"]["ends"] = itf_int(data["states"][idx]["e"]["ends"]) + 1
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-itf-mutant", [h.replay_exe, cdir / "mutated.itf.json"], expect_fail=True)
    if "field e.ends" not in out or f"step {idx}" not in out:
        raise Gate("control itf-end-count: the replay did not name the step and ends")
    h.coverage["controls"].append("itf-end-count")

    # Remove one required directed trace (in-process check on a private copy).
    tdir = h.evidence / "mut" / "missing-trace"
    shutil.copytree(h.evidence / "quint" / "directed", tdir)
    check_directed_set(tdir)  # unchanged copy passes
    (tdir / "teardownAndReinitTest.itf.json").unlink()
    try:
        check_directed_set(tdir)
    except Gate as e:
        if "missing trace teardownAndReinitTest" not in str(e):
            raise Gate(f"control missing-trace: wrong diagnostic {e}")
    else:
        raise Gate("control missing-trace: the removed trace was not detected")
    h.coverage["controls"].append("missing-trace")

    # Delete one oracle row: the same isolated test fails naming the missing key.
    odir = h.evidence / "mut" / "missing-oracle-row"
    odir.mkdir()
    lines = Path(oracle).read_text().splitlines(keepends=True)
    keep = [ln for ln in lines if not ln.startswith("ROW probe w=3 h=5 x=2 y=4 |")]
    if len(keep) != len(lines) - 1:
        raise Gate("control missing-oracle-row: the row to delete was not found exactly once")
    corrupted = odir / "oracle.txt"
    corrupted.write_text("".join(keep))
    names = ["oracle_probe"]
    log, _ = run_tests(h, "none", oracle, "control-oracle-baseline", names=names)
    check_test_log(log, 1, "control-oracle-baseline")
    log, _ = run_tests(h, "none", corrupted, "control-oracle-mutant", names=names, expect_fail=True)
    if "missing oracle key" not in log or not re.search(r"Finished 1 tests?", log):
        raise Gate("control missing-oracle-row: missing oracle key not reported")
    h.coverage["controls"].append("missing-oracle-row")
    if len(h.coverage["controls"]) != 13:
        raise Gate(f"expected 13 negative controls, ran {h.coverage['controls']}")


def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = {rel: sha256(REPO / rel) for rel in sorted(
            str(p.relative_to(REPO)) for p in (REPO / "surface").rglob("*")
            if p.is_file() and p.suffix in (".odin", ".metal", ".lean", ".qnt", ".py"))}
        gate_tools(h)
        check_hygiene(h)
        gate_normal_builds(h)
        oracle = gate_proof(h)
        traces = gate_quint(h)
        gate_tests_and_replay(h, oracle, traces)  # the unmodified baseline must pass first
        gate_controls(h, oracle, traces)
        for rel, digest in pinned.items():
            if sha256(REPO / rel) != digest:
                raise Gate(f"{rel} changed while the gate ran (controls must stay in private copies)")
        h.coverage["pinned_sources"] = len(pinned)
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            h.finish(ok, error)
            print(f"evidence: {h.evidence}")
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
