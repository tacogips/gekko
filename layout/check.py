#!/usr/bin/env python3
"""Fail-closed verification gate for the Gekko layout package.

Run from the repository root (foreground, no background processes):

    python3 -B layout/check.py

Gates, in order (every one must pass; a missing piece of evidence is a failure):
  tools and reviewed source hygiene; the ordered Lean manifest; Lean proof (axiom audit, warnings
  fatal), the published audited olean and the executable Lean oracle (strict JSON Lines, published
  as LAYOUT_ORACLE only after validation) compared with the independent Python reference; package
  builds and dependency closures (layout alone, and the external consumer layout/scene which must
  close over exactly {layout, layout/scene, ui}); `odin test layout -vet` in each selected mode (-o:none; -o:speed only in the release check)
  with ODIN_TEST_FAIL_ON_BAD_MEMORY=true and the counters on, with a strict comparison of the
  Odin actual rows against the Lean oracle; the scene consumer comparing Generic, Emaki and Bukko
  geometry with the independent Python reference (malformed trees and numerical limits included)
  and the live ui scene run; Quint typecheck, a directed trace and random simulation replayed
  against the public API (plus negative ITF variants); the benchmark with allocation evidence;
  finally a passing unmodified baseline and then targeted mutations on private copies.

Evidence (complete logs, binaries, manifest, oracle, actuals, traces, mutation copies and
manifest.json) is kept in a unique `.raven/layout.<id>/` directory printed at the start and at the
end. `.raven/layout-check.log` receives the aggregate log, published atomically on every outcome.
Scratch space lives under `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*`; only that run is removed.
Nothing here writes to git or edits sources: every mutation is applied to a private copy.
"""

import hashlib
import importlib.util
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
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
TEST_DEFINES = [
    "-define:LAYOUT_COUNTERS=true",
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
RANDOM_TRACES = 12
RANDOM_STEPS = 30
RANDOM_SEED = 42
GENERIC_CASES = 3000
GENERIC_SEED = 20261215
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")
REQUIRED_THEOREMS = [
    "fit_inclusive", "break_only_when_occupied", "break_iff", "earlyFits_iff", "prefixShares_sum",
    "snap_is_floor_div", "snap_mono_1", "snap_mono_2", "span_nonneg_1", "span_nonneg_2",
    "adjacent_share_edge", "halfopen_disjoint", "alignOff_bounds", "alignCase_contained",
    # inner span, cursor and containment
    "innerSpan_nonneg", "placeX_adjacent", "placeX_ordered", "lineEnds_le", "line_contained",
    # water-filling on the production terms/fits/search/assign/shares definitions
    "fits_iff", "terms_sum_mono", "fits_mono", "search_max", "search_greatest", "search_bracket",
    "breakpoints_separated", "isSat_iff", "isSat_tie", "isSat_false_of_lt", "assign_fixed_zero",
    "assign_sat_cap", "assign_length", "assign_sum", "assign_total", "assign_total_zero",
    "shares_total", "shares_length",
    # clamp bounds on the production clamp_t
    "clampT_ge_min", "clampT_le_max",
    # exact water level on the production levelOf/shares/growLine (design.md "Proof and replay")
    "terms_sum_split", "terms_sum_lower", "restW_zero_total", "level_arith", "level_core",
    "level_exact", "levelAt_ok", "levelOf_ok", "level_equation", "shares_total_ok",
    "div_step", "assign_capped", "shares_capped",
    "growLine_length", "growLine_total", "growLine_no_deficit", "growLine_reservation",
    "growLine_shortage", "growLine_slack", "growLine_capped",
]
# Source provenance only. The executable comparison lives in oracle.py.
# emaki 2d90464347a1ea699246e84a24d2b3bc50956b0b
# bukko de74547bd2a2e38bcb9f0675da826093aece0eec
REFERENCE_FILES = {
    ".raven/layout-reference/emaki/odin/drawing_window/layout.odin":
        "9c4afd0da02cd25f626dd9283e78ebcbb919d0cba8cf3dd6eb4e02cf3c9cd354",
    ".raven/layout-reference/bukko/odin/library_window/controller/layout.odin":
        "99a54f3f7d192b648c1f96402155460d30e8be4c3c2030fe9e440ad091bff43c",
}

# Reviewed direct imports per source file.
IMPORTS = {
    "layout/layout.odin": set(),
    "layout/layout_test.odin": {"core:math", "core:testing"},
    "layout/oracle_test.odin": {"core:fmt", "core:os", "core:strconv", "core:strings", "core:testing"},
    "layout/support_test.odin": {"core:mem", "core:testing", "core:thread"},
    "layout/independent_test.odin": {"core:testing"},
    "layout/scene/clients.odin": {"..", "core:math"},
    "layout/scene/compare.odin": {"..", "core:encoding/json", "core:fmt", "core:math", "core:os", "core:strings"},
    "layout/scene/main.odin": {"..", "core:fmt", "core:math", "core:os", "../../ui"},
    "layout/replay/main.odin": {"core:fmt", "core:mem", "core:os", "..", "../../vendor/raven/quint-odin"},
    "layout/bench/main.odin": {"..", "core:fmt", "core:mem", "core:slice", "core:time"},
}
FORBIDDEN_IMPORT = re.compile(r"/ui\b|metal|bridge|gpu|window|text|ime|AppKit|vendor:|sys/darwin", re.I)
PRODUCTION_FORBIDDEN = re.compile(r"\bcore:(os|fmt|thread|net|time|sync)\b|vendor/raven")
# Independent tests that must exist by name (deleting one must fail the gate, not shrink it).
REQUIRED_INDEPENDENT_TESTS = [
    "ind_emaki_geometry_exact", "ind_toolbar_growing_entry", "ind_header_body_footer",
    "ind_wrapped_line_alignment", "ind_growth_shares_exact_and_proportional",
    "ind_hits_partition_and_match_paint", "ind_resize_round_trip_and_failed_resize", "ind_wrap_axis_and_primary",
]
PUBLIC_API = ["publication_make", "view", "builder_make", "builder_reset", "builder_append", "builder_finish", "update"]
PRIVATE_NAMES = ["ticks", "snap_edge", "scalar_code", "validate_request", "validate_nodes", "measure_axis",
                 "place_axis", "level_fits", "distribute", "snap_all"]
CLOSURES = {
    "layout": {"layout"},
    "test": {"layout"},
    "scene": {"layout", "layout/scene", "ui"},
    "replay": {"layout", "layout/replay", "vendor/raven/quint-odin"},
    "bench": {"layout", "layout/bench"},
}


class Gate(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def reference_hashes(root, required):
    if not required and not (root / ".raven/layout-reference").exists():
        return {}
    observed = {}
    for rel, expected in REFERENCE_FILES.items():
        if not (root / rel).is_file() or sha256(root / rel) != expected:
            raise Gate(f"missing or modified layout reference: {rel}")
        observed[rel] = expected
    return observed


def load_oracle():
    spec = importlib.util.spec_from_file_location("layout_oracle", REPO / "layout" / "oracle.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Harness:
    def __init__(self):
        self.started = time.time()
        os.chdir(REPO)
        if shutil.which("mise") is not None:
            where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True)
            lean_root = where.stdout.strip()
            if where.returncode == 0 and lean_root and (Path(lean_root) / "bin" / "lean").is_file():
                os.environ["PATH"] = f"{lean_root}/bin{os.pathsep}{os.environ.get('PATH', '')}"
        for tool in ("odin", "quint", "lean", "otool", "python3"):
            if shutil.which(tool) is None:
                raise Gate(f"missing tool: {tool}")
        scratch_root = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"], capture_output=True, text=True, check=True
        ).stdout.strip()
        if not scratch_root:
            raise Gate("scripts/odin_paths.py printed no build root")
        Path(".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="layout.", dir=".raven")).resolve()
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
                        ODIN_TEST_FAIL_ON_BAD_MEMORY="true")
        for sub in ("logs", "bin", "lean", "quint", "neg", "mut", "actuals", "compare"):
            (self.evidence / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0
        self.lock = threading.Lock()
        os.environ.update(TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])
        self.odin_root = None
        self.test_count = 0

    def number(self, name):
        with self.lock:
            self.counter += 1
            return self.evidence / "logs" / f"{self.counter:03d}-{name}.log"

    def record(self, name, argv, log, rc, text, mode=None, seed=None, expect_fail=False):
        log.write_text("$ " + " ".join(argv) + "\n" + text + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            entry = {"name": name, "argv": argv, "mode": mode, "seed": seed, "log": str(log),
                     "exit": rc, "expected_failure": expect_fail}
            self.commands.append(entry)
        return entry

    def build(self, name, package, **options):
        """A test binary from the shared helper; mutation copies pass scratch."""
        log = self.number(name)
        argv = ["odin_binary", str(package), *(f"{k}={v}" for k, v in options.items())]
        try:
            binary = check_runner.odin_binary(package, **options)
        except (check_runner.CompileError, ValueError) as e:
            self.record(name, argv, log, 1, str(e))
            raise Gate(f"{name}: build failed, log {log}")
        self.record(name, argv, log, 0, binary.log.read_text() + ("reused\n" if binary.reused else ""))
        return binary

    def tests(self, name, binary, names=None, count=None, env=None, expect_fail=False):
        log = self.number(name)
        argv = [str(binary.path), *([] if names is None else ["-tests:" + ",".join(names)])]
        try:
            out = check_runner.run_tests(binary, names, count=count, env=env or self.env, timeout=3600,
                                         expect_fail=expect_fail)
        except check_runner.SelectionError as e:
            self.record(name, argv, log, 1, str(e), mode="none", expect_fail=expect_fail)
            raise Gate(f"{name}: {str(e).splitlines()[0]}, log {log}")
        out = binary.log.read_text() + out
        self.record(name, argv, log, int(expect_fail), out, expect_fail=expect_fail)
        return out

    def run(self, name, argv, mode=None, seed=None, expect_fail=False, env=None, timeout=3600, stdout_to=None):
        log = self.number(name)
        argv = [str(a) for a in argv]
        try:
            done = subprocess.run(argv, cwd=REPO, env=env or self.env, capture_output=True, timeout=timeout)
            rc = done.returncode
            out = done.stdout.decode("utf-8", "replace")
            err = done.stderr.decode("utf-8", "replace")
            if stdout_to is not None:
                Path(stdout_to).write_text(out)
                combined = err if rc == 0 else out[:20000] + err
            else:
                combined = out + err
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        entry = self.record(name, argv, log, rc, combined, mode, seed, expect_fail)
        if rc == 124:
            raise Gate(f"{name}: timeout, log {log}")
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        if name.startswith("replay-negative-") and expect_fail and entry["exit"] != 1:
            raise Gate(f"{name}: expected replay failure, not a crash or usage error")
        return combined

    def finish(self, ok, error):
        """Remove only this run's private temp directory (a failure to do so fails the gate),
        then close and atomically publish the aggregate log. Returns the final (ok, error)."""
        try:
            shutil.rmtree(self.run_tmp)
        except FileNotFoundError:
            pass
        except OSError as e:
            ok = False
            error = f"{error + '; ' if error else ''}cleanup of {self.run_tmp} failed: {e}"
        manifest = {
            "overall_exit": 0 if ok else 1, "error": error, "started": self.started,
            "evidence": str(self.evidence), "versions": self.notes.get("versions", {}),
            "seed": RANDOM_SEED, "coverage": self.coverage, "notes": self.notes, "commands": self.commands,
        }
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        # Aggregate log: every command log in order, then the verdict. Published atomically.
        parts = [f"layout check evidence: {self.evidence}\n"]
        for cmd in self.commands:
            try:
                parts.append(f"===== {cmd['name']} =====\n" + Path(cmd["log"]).read_text())
            except OSError:
                parts.append(f"===== {cmd['name']} ===== (log missing)\n")
        parts.append(f"\nRESULT {'PASS' if ok else 'FAIL'}: {error or ''}\n")
        tmp = REPO / ".raven" / f"layout-check.log.{os.getpid()}"
        tmp.write_text("".join(parts))
        os.replace(tmp, REPO / ".raven" / "layout-check.log")
        return ok, error


# ---- hygiene ------------------------------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def strip_lean_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def check_hygiene(h):
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
        if rel.endswith("layout.odin") or rel.endswith("layout_test.odin"):
            for imp in got:
                if FORBIDDEN_IMPORT.search(imp):
                    raise Gate(f"{rel}: forbidden import {imp}")
    prod = (REPO / "layout/layout.odin").read_text()
    if PRODUCTION_FORBIDDEN.search(prod):
        raise Gate("layout/layout.odin must not import os/fmt/thread/time/sync or Raven")
    if not re.search(r"^package layout\b", prod, re.M):
        raise Gate("layout/layout.odin: package must be layout")
    for name in PUBLIC_API:
        m = re.search(rf"^((?:@\([^\n]*\)\n)?){name} ::\s*proc", prod, re.M)
        if not m:
            raise Gate(f"public operation {name} is missing from layout.odin")
        if "@(private" in m.group(1):
            raise Gate(f"{name} must be public")
    lines = prod.split("\n")
    for name in PRIVATE_NAMES:
        idx = [i for i, line in enumerate(lines) if re.match(rf"{re.escape(name)} ::", line)]
        if len(idx) != 1 or not lines[idx[0] - 1].strip().startswith("@(private"):
            raise Gate(f"{name} must be one @(private) declaration in layout.odin")
    if "#config(LAYOUT_COUNTERS, false)" not in prod:
        raise Gate("LAYOUT_COUNTERS must default to false")
    count = 0
    for path in sorted((REPO / "layout").glob("*_test.odin")):
        count += len(re.findall(r"^[ \t]*@\(test\)\s*$", path.read_text(), re.M))
    if count == 0:
        raise Gate("zero tests found")
    independent = (REPO / "layout/independent_test.odin").read_text()
    for name in REQUIRED_INDEPENDENT_TESTS:
        if not re.search(rf"^@\(test\)\s*\n{name} :: proc\(tt: \^testing\.T\)", independent, re.M):
            raise Gate(f"layout/independent_test.odin lacks the required test {name}")
    h.test_count = count
    h.coverage["test_count"] = count
    lean = strip_lean_comments((REPO / "layout/Layout.lean").read_text())
    for token in ("sorry", "axiom", "partial", "unsafe", "native_decide", "extern", "implemented_by", "csimp"):
        if re.search(rf"\b{token}\b", lean):
            raise Gate(f"layout/Layout.lean uses forbidden `{token}`")
    if re.search(r"\bdef main\b|IO\b", lean):
        raise Gate("layout/Layout.lean must stay pure (no main or IO)")
    for thm in REQUIRED_THEOREMS:
        if not re.search(rf"\btheorem {thm}\b", lean):
            raise Gate(f"layout/Layout.lean lacks theorem {thm}")
    if "import layout.Layout" not in (REPO / "layout/LayoutDriver.lean").read_text():
        raise Gate("the driver must import layout.Layout")
    h.coverage["hygiene_files"] = len(IMPORTS)


def gate_tools(h):
    if platform.system() != "Darwin":
        raise Gate("macOS is required")
    version = h.run("odin-version", ["odin", "version"])
    if "dev-2026-12" not in version:
        raise Gate(f"Odin dev-2026-12 required, got {version.strip()!r}")
    raven = REPO / ".raven" / "raven"
    if not raven.is_file() or not os.access(raven, os.X_OK):
        raise Gate("missing .raven/raven: run `mise run build:raven` first")
    if not (REPO / "vendor/raven/quint-odin/replay.odin").is_file():
        raise Gate("missing pinned vendor/raven sources")
    versions = {"odin": version.strip(), "quint": h.run("quint-version", ["quint", "--version"]).strip(),
                "lean": h.run("lean-version", ["lean", "--version"]).strip(),
                "python": platform.python_version(), "machine": platform.platform()}
    if not versions["quint"].startswith("0.35"):
        raise Gate(f"Quint 0.35.x required, got {versions['quint']}")
    h.notes["versions"] = versions


# ---- manifest, proof, oracle --------------------------------------------------------------------

def no_duplicate_keys(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate key {k}")
        out[k] = v
    return out


def is_int(v):
    return type(v) is int


def validate_oracle(raw, rows, expected):
    """Strict versioned JSON Lines in manifest order, byte-identical to the independent Python
    reference, with a terminal row and exact EOF. Returns the lines."""
    text = Path(raw).read_text()
    if not text.endswith("\n") or text.endswith("\n\n"):
        raise Gate("oracle: must end with exactly one newline")
    lines = text.split("\n")[:-1]
    if len(lines) != len(rows) + 1:
        raise Gate(f"oracle: {len(lines)} lines for {len(rows)} cases")
    for i, line in enumerate(lines[:-1]):
        try:
            row = json.loads(line, object_pairs_hook=no_duplicate_keys)
        except ValueError as e:
            raise Gate(f"oracle row {i}: {e}")
        if row.get("v") != 1 or row.get("id") != i or row.get("kind") != rows[i][0] or not is_int(row["id"]):
            raise Gate(f"oracle row {i}: bad header {line[:120]}")
        if line != expected[i]:
            raise Gate(f"oracle row {i} ({rows[i][0]} {rows[i][1]}): Lean {line[:200]} != reference {expected[i][:200]}")
    last = json.loads(lines[-1], object_pairs_hook=no_duplicate_keys)
    if last != {"v": 1, "end": True, "count": len(rows)} or len(rows) == 0:
        raise Gate(f"oracle: bad terminal row {lines[-1]}")
    return lines


def gate_proof(h, orc):
    lean_dir = h.evidence / "lean"
    manifest = lean_dir / "cases.txt"
    rows = orc.lean_cases()
    manifest.write_text(orc.manifest_text(rows))
    expected, classes = [], {}
    for i, (kind, ints) in enumerate(rows):
        line, cls = orc.lean_expected(i, kind, ints)
        expected.append(line)
        if cls is not None:
            classes[cls] = classes.get(cls, 0) + 1
    kinds = {}
    for kind, _ in rows:
        kinds[kind] = kinds.get(kind, 0) + 1
    for need in ("fit", "grow", "snap", "align"):
        if kinds.get(need, 0) == 0:
            raise Gate(f"manifest has no {need} cases")
    for need in ("partial", "partial-sat", "partial-tie"):
        if classes.get(need, 0) == 0:
            raise Gate(f"manifest has no water-filling branch class {need}: {classes}")
    h.coverage["manifest_cases"] = len(rows)
    h.coverage["manifest_kinds"] = kinds
    h.coverage["waterfill_classes"] = classes
    olean = lean_dir / "olean"
    olean.mkdir()
    disposable = lean_dir / "prove-olean"
    disposable.mkdir()
    source = REPO / "layout/Layout.lean"
    driver_src = REPO / "layout/LayoutDriver.lean"
    digests = {p: sha256(p) for p in (source, driver_src)}
    prove_env = dict(h.env, RAVEN_LEAN_OLEAN=str(disposable))
    out = h.run("lean-prove", [".raven/raven", "lean", "prove", "layout/Layout.lean"], env=prove_env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    if re.search(r"(?i)\bwarning\b", out):
        raise Gate("Lean proof compiled with warnings")
    h.coverage["lean_theorems"] = int(m.group(2))
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "layout/Layout.lean"], env=env)
    if not (olean / "layout" / "Layout.olean").is_file():
        raise Gate("the audited layout/Layout.olean was not published")
    raw = lean_dir / "oracle.raw.jsonl"
    run_env = dict(env, LAYOUT_CASES=str(manifest))
    h.run("lean-driver", ["lean", "-DwarningAsError=true", "--run", "layout/LayoutDriver.lean"], env=run_env,
          stdout_to=raw)
    for path, digest in digests.items():
        if sha256(path) != digest:
            raise Gate(f"{path.name} changed during proof")
    lines = validate_oracle(raw, rows, expected)
    oracle = lean_dir / "oracle.jsonl"
    shutil.copy(raw, oracle)  # published only after validation
    h.coverage["oracle_rows"] = len(rows)
    return manifest, oracle, lines


def compare_actuals(h, actuals_dir, oracle_lines, label):
    path = Path(actuals_dir) / "oracle.jsonl"
    if not path.is_file():
        raise Gate(f"{label}: the oracle test wrote no oracle.jsonl")
    text = path.read_text()
    if not text.endswith("\n"):
        raise Gate(f"{label}: oracle.jsonl is truncated")
    got = text.split("\n")[:-1]
    want = oracle_lines[:-1]
    if len(got) != len(want):
        raise Gate(f"{label}: {len(got)} actual rows for {len(want)} cases")
    for i, (a, b) in enumerate(zip(got, want)):
        if a != b:
            raise Gate(f"{label}: id {i} diverges: actual {a[:200]} oracle {b[:200]}")
    h.coverage[f"actual_rows_{label}"] = len(got)


# ---- odin helpers -------------------------------------------------------------------------------

def odin_root(h):
    if h.odin_root is None:
        h.odin_root = Path(os.path.realpath(h.run("odin-root", ["odin", "root"]).strip()))
    return h.odin_root


def check_closure(h, depfile, kind, label, test_files_expected=False, root=None):
    if not Path(depfile).is_file():
        raise Gate(f"{label}: no dependency export {depfile}")
    sources = json.loads(Path(depfile).read_text())["source_files"]
    base = Path(os.path.realpath(root or REPO))
    odin = odin_root(h)
    dirs, test_files = set(), []
    for src in sources:
        real = Path(os.path.realpath(src))
        if real.is_relative_to(base):
            rel = real.relative_to(base)
            if str(rel).startswith((".raven/", "apps/")):
                raise Gate(f"{label}: unexpected evidence or application source {rel}")
            dirs.add(str(rel.parent))
            if rel.name.endswith("_test.odin"):
                test_files.append(str(rel))
        elif not real.is_relative_to(odin):
            if root is not None and real.is_relative_to(Path(os.path.realpath(REPO))):
                dirs.add(str(real.relative_to(Path(os.path.realpath(REPO))).parent))
            else:
                raise Gate(f"{label}: unexpected external source {real}")
    if dirs != CLOSURES[kind]:
        raise Gate(f"{label}: local closure {sorted(dirs)} != {sorted(CLOSURES[kind])}")
    if test_files_expected:
        if not test_files:
            raise Gate(f"{label}: no test files in the test closure")
    else:
        # `odin build` lists a package's *_test.odin files without compiling them into the object,
        # so constrain the non-test production sources of the layout package instead.
        prod = sorted(
            str(Path(os.path.realpath(s)).relative_to(base)) for s in sources
            if Path(os.path.realpath(s)).is_relative_to(base)
            and Path(os.path.realpath(s)).parent == base / "layout"
            and not s.endswith("_test.odin"))
        if kind == "layout" and prod != ["layout/layout.odin"]:
            raise Gate(f"{label}: layout production sources {prod} != ['layout/layout.odin']")
    h.notes.setdefault("closures", {})[label] = sorted(dirs)


def odin_cmd(verb, pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", verb, str(pkg), "-vet", f"-o:{mode}", *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def check_otool(h, binary, label):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    if any(re.search(r"AppKit|CoreText|Metal", lib) for lib in libs):
        raise Gate(f"{label}: links a UI or GPU framework: {libs}")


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
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|skipp", log):
        raise Gate(f"{label}: memory or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed", log):
        raise Gate(f"{label}: failing tests")


def gate_builds(h):
    for mode in MODES:
        obj = fresh(h.evidence / "bin" / f"layout-{mode}.o")
        dep = obj.with_suffix(".deps.json")
        h.run(f"package-{mode}", odin_cmd("build", "layout", mode, obj, dep, ["-build-mode:obj", "-no-entry-point"]),
              mode=mode)
        check_closure(h, dep, "layout", f"layout-{mode}")
    forbid = []
    for pkg in ("ui", "metal", "bridge", "gpu", "window", "text", "ime", "vendor/raven"):
        forbid += ["--forbid", pkg]
    out = h.run("deps-layout", [sys.executable, "-B", DEPS, "layout", *forbid])
    if {line.strip() for line in out.splitlines() if line.strip()} != {"layout"}:
        raise Gate(f"deps layout: printed {out!r}")
    out = h.run("deps-scene", [sys.executable, "-B", DEPS, "layout/scene", "--require", "layout", "--require", "ui",
                               "--forbid", "metal", "--forbid", "bridge", "--forbid", "gpu", "--forbid", "window",
                               "--forbid", "text", "--forbid", "ime", "--forbid", "vendor/raven"])
    printed = {line.strip() for line in out.splitlines() if line.strip()}
    if printed != CLOSURES["scene"]:
        raise Gate(f"deps scene: printed {sorted(printed)} != {sorted(CLOSURES['scene'])}")
    for pkg in ("ui",):
        dep = fresh(h.evidence / "bin" / f"reverse-{pkg}.o").with_suffix(".deps.json")
        h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                 f"-out:{h.evidence}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                 f"-export-dependencies-file:{dep}"])
        if any("/layout/" in os.path.realpath(s) for s in json.loads(dep.read_text())["source_files"]):
            raise Gate(f"{pkg} reaches layout (reverse edge)")
    # Visibility negatives: private names must not compile from an external package.
    for case, expr, needle in (
        ("ticks", "_ = a.ticks(1.0)", "ticks"),
        ("snap-edge", "_ = a.snap_edge(1, 0)", "snap_edge"),
        ("distribute", "_ = a.distribute", "distribute"),
    ):
        d = h.evidence / "neg" / case
        d.mkdir()
        rel = os.path.relpath(REPO / "layout", d)
        (d / "main.odin").write_text(f'package main\n\nimport a "{rel}"\n\nmain :: proc() {{\n\t{expr}\n}}\n')
        out = h.run(f"negative-{case}", ["odin", "build", d, "-vet", "-o:none", f"-out:{d}/bin"], expect_fail=True)
        errors = [line for line in out.splitlines() if "Error:" in line]
        if not errors or not any(needle in e for e in errors):
            raise Gate(f"negative {case}: no diagnostic naming {needle}")


def build_tests(h, label, pkg="layout", scratch=None):
    return h.build(label, pkg, test=True, mode=label.rsplit("-", 1)[1] if scratch is None else "none",
                   defines=TEST_DEFINES, flags=["-vet"], scratch=scratch)


def test_mode(h, mode, manifest, oracle, oracle_lines):
    actuals = h.evidence / "actuals" / mode
    actuals.mkdir()
    env = dict(h.env, LAYOUT_CASES=str(manifest), LAYOUT_ORACLE=str(oracle), LAYOUT_ACTUALS=str(actuals))
    binary = build_tests(h, f"build-unit-{mode}")
    log = h.tests(f"unit-{mode}", binary, count=h.test_count, env=env)
    check_test_log(log, h.test_count, f"unit-{mode}")
    check_closure(h, binary.deps, "test", f"test-{mode}", test_files_expected=True)
    compare_actuals(h, actuals, oracle_lines, mode)
    h.coverage[f"tests_{mode}"] = h.test_count


# ---- scene consumer: independent geometry comparison --------------------------------------------

def scene_cases(orc):
    rng = orc.Rng(GENERIC_SEED)
    generic = [orc.gen_generic(rng, i) for i in range(GENERIC_CASES)]
    return generic, orc.emaki_cases(), orc.bukko_cases()


def run_compare(h, exe, name, rows, mode):
    path = h.evidence / "compare" / f"{name}-{mode}.cases.jsonl"
    path.write_text("".join(json.dumps(r, separators=(",", ":")) + "\n" for r in rows))
    out = h.run(f"compare-{name}-{mode}", [exe, "compare", path], mode=mode)
    got = [json.loads(line, object_pairs_hook=no_duplicate_keys) for line in out.splitlines()
           if line.startswith("{")]
    if f"COMPARE cases={len(rows)}" not in out:
        raise Gate(f"compare-{name}-{mode}: missing COMPARE cases={len(rows)}")
    if len(got) != len(rows):
        raise Gate(f"compare-{name}-{mode}: {len(got)} rows for {len(rows)} cases")
    return got


def scene_mode(h, mode, cases):
    exe = fresh(h.evidence / "bin" / f"scene-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"scene-build-{mode}", odin_cmd("build", "layout/scene", mode, exe, dep), mode=mode)
    check_closure(h, dep, "scene", f"scene-{mode}")
    check_otool(h, exe, f"scene-{mode}")
    for name, rows, exp in cases:
        got = run_compare(h, exe, name, rows, mode)
        bad = [i for i, (g, e) in enumerate(zip(got, exp)) if g != e]
        if bad:
            i = bad[0]
            raise Gate(f"compare-{name}-{mode}: {len(bad)} divergent cases; first id {i}: "
                       f"actual {json.dumps(got[i])[:300]} reference {json.dumps(exp[i])[:300]}")
    h.coverage[f"compare_{mode}"] = {name: len(rows) for name, rows, _ in cases}
    out = h.run(f"scene-run-{mode}", [exe], mode=mode)
    m = re.search(r"^SCENE ok=(\d) frames=(\d+) points=(\d+) rects=(\d+) clips=(\d+) failed_resizes=(\d+) "
                  r"extra_frames=(\d+) touching=(\d+) disjoint=(\d+) flex3=(\d+) mismatches=(\d+)$", out, re.M)
    if not m or m.group(1) != "1" or m.group(11) != "0" or int(m.group(2)) == 0 or int(m.group(3)) == 0 \
            or int(m.group(5)) == 0 or int(m.group(6)) == 0 or int(m.group(7)) < 4 or int(m.group(8)) < 4 \
            or int(m.group(9)) < 2 or int(m.group(10)) < 2:
        raise Gate(f"scene-run-{mode}: {m.group(0) if m else 'no SCENE line'}")
    h.coverage[f"scene_{mode}"] = m.group(0)


def gate_scene(h, orc):
    generic, emaki, bukko = scene_cases(orc)
    gj = [orc.generic_json(c) for c in generic]
    exp_generic = []
    for c in generic:
        ref = orc.ref_generic(c)
        exp_generic.append({"id": c["id"], "k": "generic", "err": 0, "res": ref})
    exp_emaki = [orc.emaki_expected(c) for c in emaki]
    exp_bukko = [orc.bukko_expected(c) for c in bukko]
    cases = (("generic", gj, exp_generic), ("emaki", emaki, exp_emaki), ("bukko", bukko, exp_bukko))
    check_runner.parallel([(f"scene-{m}", lambda m=m: scene_mode(h, m, cases)) for m in MODES])
    # Coverage sanity of the reference inputs themselves.
    errs = {}
    for e in exp_emaki + exp_bukko:
        errs[e["err"]] = errs.get(e["err"], 0) + 1
    if not {-1, 0, 19} <= set(errs):
        raise Gate(f"client cases lack raw rejection, success or precision failure: {errs}")
    # Raw f64 reference versus the explicitly quantized one: rows, toolbar height, canvas height,
    # canvas validity and every cell's visibility. Divergences are reported, never tolerated.
    raw_div, first_div, off_grid_div, divergent_fields = 0, [], 0, set()
    for c in emaki:
        if not orc.emaki_raw_valid(c["w"], c["h"]):
            continue
        raw = orc.emaki_raw_float_ref(c["w"], c["h"])
        quant = orc.emaki_quantized_summary(c["w"], c["h"])
        fields = sorted(k for k in raw if raw[k] != quant[k])
        if fields:
            raw_div += 1
            divergent_fields.update(fields)
            if (c["w"] * orc.TICK) % 1 or (c["h"] * orc.TICK) % 1:
                off_grid_div += 1
            if len(first_div) < 5:
                first_div.append({"id": c["id"], "w": c["w"], "h": c["h"], "scale": c["scale"], "fields": fields,
                                  "raw": {k: raw[k] for k in fields}, "quantized": {k: quant[k] for k in fields}})
    if raw_div == 0 or off_grid_div == 0:
        raise Gate(f"emaki raw-vs-quantized divergences missing (total {raw_div}, off-grid {off_grid_div})")
    if not any(c["w"] == 1.0e-6 and c["h"] == 720.0 for c in emaki):
        raise Gate("the 1e-6 x 720 divergence witness is not among the cases")
    witness_raw = orc.emaki_raw_float_ref(1.0e-6, 720.0)
    witness_q = orc.emaki_quantized_summary(1.0e-6, 720.0)
    if witness_raw["canvas_valid"] != 1 or witness_q["canvas_valid"] != 0:
        raise Gate(f"1e-6 x 720: raw canvas_valid {witness_raw['canvas_valid']} quantized {witness_q['canvas_valid']}, "
                   "expected 1 and 0")
    h.notes["emaki_raw_vs_quantized_divergent_cases"] = raw_div
    h.notes["emaki_off_grid_divergent_cases"] = off_grid_div
    h.notes["emaki_divergent_fields"] = sorted(divergent_fields)
    h.notes["emaki_first_divergences"] = first_div
    h.notes["emaki_1e-6_x_720"] = {"raw": witness_raw, "quantized": witness_q}
    h.coverage["client_error_classes"] = errs


# ---- quint -----------------------------------------------------------------------------------------

def itf_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


def parse_script():
    text = (REPO / "layout/directed.qnt").read_text()
    m = re.search(r"pure val script: List\[int\] = \[(.*?)\]", text, re.S)
    if not m:
        raise Gate("script not found in directed.qnt")
    items = [int(x) for x in re.findall(r"^\s*(\d+)\s*,", m.group(1) + ",", re.M)]
    if len(items) < 15:
        raise Gate(f"directed script has only {len(items)} steps")
    return items


def check_trace(path, length=None):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    if length is not None:
        if len(states) != length + 1:
            raise Gate(f"{path}: {len(states)} states for a script of {length}")
        if itf_int(states[-1]["pc"]) != length:
            raise Gate(f"{path}: terminal pc is not {length}")
    return states


def gate_quint(h):
    script = parse_script()
    h.run("quint-check-directed", [".raven/raven", "quint", "check", "layout/directed.qnt"])
    h.run("quint-check-random", [".raven/raven", "quint", "check", "layout/random.qnt"])
    qdir = h.evidence / "quint"
    ddir = qdir / "directed"
    ddir.mkdir()
    n = len(script)
    dout = h.run("quint-simulate-directed", [".raven/raven", "quint", "simulate", "layout/directed.qnt", "safe", "1",
                                             str(n), "42"], seed=42)
    dm = re.search(r"ITF directory (\S+) \(seed 42\)", dout)
    if not dm:
        raise Gate("directed simulate did not report its trace directory")
    shutil.copytree((REPO / dm.group(1)).resolve(), ddir, dirs_exist_ok=True)
    h.notes["raven_directed_trace_directory"] = dm.group(1)
    files = sorted(ddir.glob("*.itf.json"))
    if len(files) != 1:
        raise Gate(f"directed: expected exactly one trace, got {len(files)}")
    states = check_trace(files[0], n)
    codes, growth, shrink, prev = set(), 0, 0, 0
    for s in states[1:]:
        codes.add(itf_int(s["err"]))
        used = itf_int(s["n"])
        if itf_int(s["err"]) == 0:
            growth += used > prev
            shrink += used < prev
        prev = used
    if not {0, 5, 10, 11, 16, 19} <= codes:
        raise Gate(f"directed trace covers error codes {sorted(codes)}")
    if growth == 0 or shrink == 0:
        raise Gate(f"directed trace lacks growth ({growth}) or shrinkage ({shrink})")
    out = h.run("quint-simulate", [".raven/raven", "quint", "simulate", "layout/random.qnt", "safe", RANDOM_TRACES,
                                   RANDOM_STEPS, RANDOM_SEED], seed=RANDOM_SEED)
    m = re.search(rf"ITF directory (\S+) \(seed {RANDOM_SEED}\)", out)
    if not m:
        raise Gate("simulate did not report its trace directory")
    src = (REPO / m.group(1)).resolve()
    rdir = qdir / "random"
    shutil.copytree(src, rdir)
    random_files = sorted(str(p) for p in rdir.glob("*.itf.json"))
    if len(random_files) < 10:
        raise Gate(f"random: {len(random_files)} traces, at least 10 required")
    rnd_states, rnd_codes = 0, set()
    for f in random_files:
        st = check_trace(f)
        if len(st) < RANDOM_STEPS // 2:
            raise Gate(f"random trace {f} is too short ({len(st)} states)")
        rnd_states += len(st)
        rnd_codes |= {itf_int(s["err"]) for s in st[1:]}
    if len(rnd_codes) < 3:
        raise Gate(f"random traces are trivial: codes {sorted(rnd_codes)}")
    h.notes["raven_trace_directory"] = str(src)
    h.coverage.update(directed_states=len(states), directed_codes=sorted(codes), directed_growth=growth,
                      directed_shrink=shrink, random_traces=len(random_files), random_states=rnd_states,
                      random_codes=sorted(rnd_codes))
    return {"directed": ([str(files[0])], len(states)), "random": (random_files, rnd_states)}


def replay_mode(h, mode, traces):
    exe = fresh(h.evidence / "bin" / f"replay-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"replay-build-{mode}", odin_cmd("build", "layout/replay", mode, exe, dep), mode=mode)
    check_closure(h, dep, "replay", f"replay-{mode}")
    check_otool(h, exe, f"replay-{mode}")
    for kind, (files, states) in traces.items():
        out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode,
                    seed=RANDOM_SEED if kind == "random" else None)
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+) updates=(\d+) growth=(\d+) shrink=(\d+) codes=", out,
                      re.M)
        if not m or int(m.group(1)) != len(files) or int(m.group(2)) != states or int(m.group(3)) != states - len(files):
            raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {states} states, "
                       f"got {m.group(0) if m else None}")
        if int(m.group(3)) == 0:
            raise Gate(f"replay-{kind}-{mode}: no update was replayed")
        h.coverage[f"replayed_{kind}_{mode}"] = m.group(0)


def gate_replay(h, traces):
    check_runner.parallel([(f"replay-{m}", lambda m=m: replay_mode(h, m, traces)) for m in MODES])
    h.replay_exe = h.evidence / "bin" / "replay-none"
    replay_negatives(h, h.replay_exe, traces["directed"][0][0])


def replay_negatives(h, exe, base):
    ndir = h.evidence / "quint" / "negative"
    ndir.mkdir(exist_ok=True)
    text = Path(base).read_text()
    data = json.loads(text)

    def variant(name, mutate, needle=None, raw=None):
        d = json.loads(text)
        if raw is None:
            mutate(d)
        path = ndir / f"{name}.itf.json"
        path.write_text(raw if raw is not None else json.dumps(d))
        out = h.run(f"replay-negative-{name}", [exe, path], expect_fail=True)
        if needle is not None and needle not in out:
            raise Gate(f"replay-negative-{name}: expected diagnostic {needle!r}")

    h.run("replay-negative-baseline", [exe, base])
    variant("unknown-op", lambda d: d["states"][2].__setitem__("op", "bogus"), "op/unknown operation")
    variant("missing-column", lambda d: d["states"][2].pop("pv"), needle="Missing_Field: pv")
    variant("extra-column", lambda d: d["states"][2].__setitem__("extra", 1), needle="Unexpected_Field: extra")
    # The driver prints `field <name>: expected <e> actual <a>` for every diverging column.
    variant("wrong-err", lambda d: d["states"][3].__setitem__("err", 99), "field err: expected 99")
    variant("wrong-count", lambda d: d["states"][3].__setitem__("n", 99), "field n: expected 99")
    variant("wrong-pub-length", lambda d: d["states"][3].__setitem__("pub", []), "field pub")
    variant("empty", lambda d: d.__setitem__("states", []), needle="missing states")
    variant("no-init", lambda d: d["states"].pop(0), needle="implementation rejected an action")
    variant("truncated", None, raw=text[: len(text) // 2], needle="Syntax:")
    variant("trailing-data", None, raw=text + "\n{}", needle="Trailing_Data:")
    dup = re.sub(r'"op"\s*:', '"op": "x", "op":', text, count=1)
    variant("duplicate-key", None, raw=dup, needle="Duplicate_Key: op")
    if len(data["states"]) < 5:
        raise Gate("directed trace unexpectedly short for negative variants")


# ---- benchmark -----------------------------------------------------------------------------------

def gate_bench(h):
    exe = fresh(h.evidence / "bin" / "bench")
    dep = exe.with_suffix(".deps.json")
    h.run("bench-build", odin_cmd("build", "layout/bench", "speed", exe, dep), mode="speed")
    check_closure(h, dep, "bench", "bench")
    out = h.run("bench-run", [exe], mode="speed")
    rows = re.findall(r"^BENCH name=(\S+) nodes=(\d+) iters=(\d+) batches=(\d+) median_ns=(\d+) p95_ns=(\d+) "
                      r"ns_per_node=([\d.]+) bytes_per_slot=(\d+) checksum=(\d+)$", out, re.M)
    names = {r[0] for r in rows}
    for need in ("emaki-1100x720", "emaki-360x240", "bukko-800x600", "wide-65535", "wrap-65535", "capped-65535",
                 "deep-65535"):
        if need not in names:
            raise Gate(f"bench: workload {need} missing from the output")
    if re.search(r"allocation calls in the hot path|failed:", out):
        raise Gate("bench: allocations in the hot path or a failed workload")
    builds = re.findall(r"^BUILD name=(\S+) nodes=(\d+) iters=(\d+) batches=(\d+) median_ns=(\d+) p95_ns=(\d+) "
                        r"ns_per_node=([\d.]+) bytes_per_slot=(\d+) total=(\d+)$", out, re.M)
    build_names = {r[0] for r in builds}
    if build_names != names:
        raise Gate(f"bench: builder-reuse rows differ from update rows: {sorted(build_names ^ names)}")
    for need in ("emaki-1100x720", "bukko-800x600", "bukko-300x200", "wide-65535", "wrap-65535", "capped-65535",
                 "deep-65535"):
        if need not in build_names:
            raise Gate(f"bench: builder-reuse workload {need} missing from the output")
    bukko_nodes = {int(r[1]) for r in rows if r[0].startswith("bukko-")}
    if bukko_nodes != {12}:
        raise Gate(f"bench: Bukko fixture must have 12 nodes including the preview, got {sorted(bukko_nodes)}")
    # Measured (not hardcoded) allocation counters: success covers update and builder batches.
    m = re.search(r"^ALLOC success_calls=(\d+) failure_calls=(\d+) control_calls=(\d+)$", out, re.M)
    if not m or m.group(1) != "0" or m.group(2) != "0" or int(m.group(3)) < 1:
        raise Gate(f"bench: allocation evidence {m.group(0) if m else None}")
    h.coverage["bench_build"] = [{"name": r[0], "nodes": int(r[1]), "median_ns": int(r[4]), "p95_ns": int(r[5]),
                                  "ns_per_node": float(r[6])} for r in builds]
    h.coverage["bench"] = [{"name": r[0], "nodes": int(r[1]), "median_ns": int(r[4]), "p95_ns": int(r[5]),
                            "ns_per_node": float(r[6]), "checksum": r[8]} for r in rows]
    h.notes["bench_environment"] = [line for line in out.splitlines() if line.startswith("MACHINE")]


# ---- baseline and targeted mutation controls ----------------------------------------------------------

def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    root.mkdir(parents=True)
    shutil.copytree(REPO / "layout", root / "layout", ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    for name in ("ui", "vendor"):
        (root / name).symlink_to(REPO / name)
    return root


def apply_once(root, rel, old, new):
    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise Gate(f"mutation anchor in {rel} occurs {text.count(old)} times, required exactly once")
    path.write_text(text.replace(old, new))


def assert_copy_selected(dep, root):
    sources = json.loads(Path(dep).read_text())["source_files"]
    own = [Path(os.path.realpath(s)) for s in sources if "/layout/" in os.path.realpath(s)]
    want = Path(os.path.realpath(root)) / "layout"
    if not own or not all(p.is_relative_to(want) for p in own):
        raise Gate(f"compiler sources do not select the mutation copy under {root}")


# (case, kind, target, edits, expected diagnostic substrings)
MUTANTS = [
    ("fit-equality-breaks", "test", "inclusive_exact_fit_and_strict_break",
     [("layout/layout.odin", "used + gap + base > inner", "used + gap + base >= inner")], ["inclusive_exact_fit"]),
    ("snap-offset", "test", "snapping_edges_and_scales",
     [("layout/layout.odin", "n := i64(scale) * t + 128", "n := i64(scale) * t + 127")], ["snapping_edges"]),
    ("quantize-tie", "test", "quantization_rules",
     [("layout/layout.odin", "if x - f64(t) >= 0.5 {", "if x - f64(t) > 0.5 {")], ["quantization_rules"]),
    ("failed-update-corrupts", "test", "failed_updates_preserve_publication",
     [("layout/layout.odin", "if d := validate_request(req, work, pub); d.code != .None {\n\t\treturn d",
       "if d := validate_request(req, work, pub); d.code != .None {\n\t\tpub.used = 0\n\t\treturn d")],
     ["failed_updates_preserve"]),
    # Byte-level preservation: a failure that rewrites one published box (and nothing else).
    ("failed-update-corrupts-box", "test", "failed_updates_preserve_publication",
     [("layout/layout.odin", "if d := validate_request(req, work, pub); d.code != .None {\n\t\treturn d",
       "if d := validate_request(req, work, pub); d.code != .None {\n\t\tif pub != nil && len(pub.backing) > 0 {\n"
       "\t\t\tpub.backing[0].logical.width += 1\n\t\t}\n\t\treturn d")],
     ["changed result 0"]),
    # Independent tests: each mutant is judged by a test whose expectations come from arithmetic
    # written in layout/independent_test.odin, not from production decisions.
    ("stretch-ignores-line", "test", "ind_wrapped_line_alignment",
     [("layout/layout.odin", "avail = line_h", "avail = inner")], ["wrapped-line alignment"]),
    ("share-rounding", "test", "ind_growth_shares_exact_and_proportional",
     [("layout/layout.odin", "wk.share = residual * after / rest_weight - residual * before / rest_weight",
       "wk.share = residual * wk.weight / rest_weight")], ["growth sum"]),
    ("independent-span-rounding", "test", "ind_hits_partition_and_match_paint",
     [("layout/layout.odin", "s1 := snap_edge(scale, wk.pos[a] + wk.size[a])",
       "s1 := s0 + snap_edge(scale, wk.size[a])")], ["partition frame"]),
    ("client-visibility", "compare", "emaki",
     [("layout/scene/clients.odin", "v.visible[i] = c.left + c.width <= w", "v.visible[i] = c.left + c.width < w")],
     ["divergent cases"]),
    ("client-clip", "compare", "bukko",
     [("layout/scene/clients.odin", "x1, y1 := min(r.x + r.w, w), min(r.y + r.h, h)",
       "x1, y1 := r.x + r.w, r.y + r.h")], ["divergent cases"]),
    ("omit-ancestor-clip", "scene", "scene",
     [("layout/scene/main.odin", "for k in 0 ..< it.nclips {\n\t\t\tif e := ui.push_clip",
       "for k in 1 ..< it.nclips {\n\t\t\tif e := ui.push_clip"),
      ("layout/scene/main.odin", "for _ in 0 ..< it.nclips {", "for _ in 1 ..< it.nclips {")],
     ["mismatch"]),
]


def copy_files(root):
    return {str(p.relative_to(root)): sha256(p) for p in (root / "layout").rglob("*") if p.is_file()}


def build_baselines(h):
    """One unmodified copy, one test binary and one scene binary for every control."""
    root = mutation_copy(h, "baseline")
    tests = build_tests(h, "control-baseline-build", root / "layout", h.evidence / "bin" / "control-baseline")
    assert_copy_selected(tests.deps, root)
    scene = fresh(h.evidence / "bin" / "control-baseline-scene")
    dep = scene.with_suffix(".deps.json")
    h.run("control-build-scene-baseline", odin_cmd("build", root / "layout" / "scene", "none", scene, dep))
    assert_copy_selected(dep, root)
    return root, tests, scene


def control(h, case, kind, target, edits, needles, env_extra, orc_rows, baseline):
    """The unchanged copy passes first with the same selection; then the mutation must fail that
    very selection with the named diagnostic (never a build error or crash)."""
    base_root, base_tests, base_scene = baseline
    root = mutation_copy(h, case)
    if copy_files(root) != copy_files(base_root):
        raise Gate(f"control {case}: the copy differs from the baseline copy")
    pkg = root / "layout"
    env = dict(h.env, **env_extra, LAYOUT_ACTUALS=str(h.evidence / "actuals" / f"control-{case}"))
    Path(env["LAYOUT_ACTUALS"]).mkdir()
    if kind == "test":
        names = [f"layout.{target}"]
        check_test_log(h.tests(f"control-{case}-baseline", base_tests, names, env=env), 1,
                       f"control-{case}-baseline")
        for rel, old, new in edits:
            apply_once(root, rel, old, new)
        mutant = build_tests(h, f"control-{case}-build-mutant", pkg, h.evidence / "bin" / f"control-{case}")
        assert_copy_selected(mutant.deps, root)
        log = h.tests(f"control-{case}-mutant", mutant, names, env=env, expect_fail=True)
    else:
        if kind == "compare":
            rows = orc_rows[target]
            cases = h.evidence / "mut" / case / "cases.jsonl"
            cases.write_text("".join(json.dumps(r, separators=(",", ":")) + "\n" for r in rows[0]))
            base_out = h.run(f"control-{case}-baseline", [base_scene, "compare", cases])
            got = [json.loads(line) for line in base_out.splitlines() if line.startswith("{")]
            if got != rows[1]:
                raise Gate(f"control {case}: the unmodified copy already diverges from the reference")
        else:
            out = h.run(f"control-{case}-baseline", [base_scene])
            if not re.search(r"^SCENE ok=1 .* mismatches=0$", out, re.M):
                raise Gate(f"control {case}: the unmodified scene is not clean")
        for rel, old, new in edits:
            apply_once(root, rel, old, new)
        exe = fresh(h.evidence / "bin" / f"control-{case}")
        dep = exe.with_suffix(".deps.json")
        h.run(f"control-{case}-build-mutant", odin_cmd("build", pkg / "scene", "none", exe, dep))
        assert_copy_selected(dep, root)
        if kind == "compare":
            out = h.run(f"control-{case}-mutant", [exe, "compare", cases])
            got = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
            if got == rows[1]:
                raise Gate(f"control {case}: the mutant still matches the reference")
            log = f"divergent cases: {sum(1 for a, b in zip(got, rows[1]) if a != b)}"
        else:
            log = h.run(f"control-{case}-mutant", [exe], expect_fail=True)
            if re.search(r"^SCENE ok=1 .* mismatches=0$", log, re.M):
                raise Gate(f"control {case}: the mutant still passes the scene")
    for needle in needles:
        if needle not in log:
            raise Gate(f"control {case}: expected diagnostic {needle!r} missing")
    return case


def gate_controls(h, manifest, oracle, orc):
    env_extra = {"LAYOUT_CASES": str(manifest), "LAYOUT_ORACLE": str(oracle)}
    # a trimmed, fixed subset keeps each control fast: every 7th client case plus all rejections
    _, emaki, bukko = scene_cases(orc)

    def subset(cases, expected):
        pick = [(c, e) for i, (c, e) in enumerate(zip(cases, expected)) if i % 7 == 0 or e["err"] != 0]
        return [c for c, _ in pick], [e for _, e in pick]

    rows = {"emaki": subset(emaki, [orc.emaki_expected(c) for c in emaki]),
            "bukko": subset(bukko, [orc.bukko_expected(c) for c in bukko])}
    baseline = build_baselines(h)
    h.coverage["controls"] = check_runner.parallel(
        [(m[0], lambda m=m: control(h, *m, env_extra, rows, baseline)) for m in MUTANTS])
    if len(h.coverage["controls"]) != len(MUTANTS):
        raise Gate(f"expected {len(MUTANTS)} negative controls, ran {h.coverage['controls']}")
    base = h.evidence / "quint" / "directed"
    trace = next(base.glob("*.itf.json"))
    cdir = h.evidence / "mut" / "itf-result"
    cdir.mkdir()
    data = json.loads(trace.read_text())
    idx = next(i for i, s in enumerate(data["states"]) if i > 0 and itf_int(s["err"]) == 0)
    wrong = itf_int(data["states"][idx]["n"]) + 1
    data["states"][idx]["n"] = wrong
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-itf-mutant", [h.replay_exe, cdir / "mutated.itf.json"], expect_fail=True)
    if f"field n: expected {wrong}" not in out:
        raise Gate("control itf: the replay did not name field n with the corrupted expected value")
    h.coverage["controls"].append("itf-count")


def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = {rel: sha256(REPO / rel) for rel in sorted(
            str(p.relative_to(REPO)) for p in (REPO / "layout").rglob("*")
            if p.is_file() and p.suffix in (".odin", ".lean", ".qnt", ".py", ".md"))}
        required = os.environ.get("GEKKO_REQUIRE_LAYOUT_REFERENCES") == "1"
        refs = reference_hashes(REPO, required)
        orc = load_oracle()
        gate_tools(h)
        check_hygiene(h)
        odin_root(h)
        (manifest, oracle, oracle_lines), _, traces = check_runner.parallel(
            [("proof", lambda: gate_proof(h, orc)), ("builds", lambda: gate_builds(h)),
             ("quint", lambda: gate_quint(h))])
        check_runner.parallel(
            [(f"tests-{m}", lambda m=m: test_mode(h, m, manifest, oracle, oracle_lines)) for m in MODES]
            + [("scene", lambda: gate_scene(h, orc)), ("replay", lambda: gate_replay(h, traces))])
        gate_controls(h, manifest, oracle, orc)  # every baseline passed above and again per control
        if check_modes.release():
            gate_bench(h)  # alone: it measures time
        else:
            print("layout bench: timing runs only with ODIN_CHECK_RELEASE=1", flush=True)
        for rel, digest in pinned.items():
            if sha256(REPO / rel) != digest:
                raise Gate(f"{rel} changed while the gate ran (controls must stay in private copies)")
        h.coverage["pinned_sources"] = len(pinned)
        h.notes["source_hashes"] = pinned
        if reference_hashes(REPO, required) != refs:
            raise Gate("layout reference set changed during verification")
        h.notes["reference_hashes"] = refs
        h.notes["reference_pins"] = REFERENCE_FILES
        ok = True
    except Gate as e:
        error = str(e)
        print(f"FAIL: {error}", file=sys.stderr)
    except Exception as e:  # fail closed on any unexpected error
        error = f"{type(e).__name__}: {e}"
        print(f"FAIL: {error}", file=sys.stderr)
    finally:
        if h is not None:
            ok, error = h.finish(ok, error)
            if error:
                print(f"FAIL: {error}", file=sys.stderr)
            print(f"evidence: {h.evidence}")
            print(f"manifest: {h.evidence / 'manifest.json'}")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
