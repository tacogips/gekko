#!/usr/bin/env python3
"""Fail-closed verification gate for the Gekko quad_store package.

Run from the repository root:

    mise exec -- python3 -B quad_store/check.py

Gates, in order (every one must pass, a missing check is a failure):
  tools and source hygiene (reviewed imports per file, public and private surface, exact public
  signatures and error ordinals, hooks default off, no new shader, native-free external client);
  the ordered input manifest (QUAD_STORE_CASES); Lean proof of quad_store/Bounds.lean with the
  axiom audit, the published audited olean and the executable oracle (strict JSON Lines, published
  as QUAD_STORE_ORACLE only after validation); Quint typecheck, directed ITF traces (one
  `quint run --backend rust --step` per scenario) and random traces from `raven quint simulate`;
  per optimization mode (-o:none, -o:speed) with -vet, MTL_DEBUG_LAYER=1 and
  ODIN_TEST_FAIL_ON_BAD_MEMORY=true: normal package build, the independent external client
  (library build, then the runner that owns Metal, submission, waits and readback, hooks off),
  `odin test` (oracle correspondence, real Metal readbacks at 1x and 2x, counted encoder calls,
  error precedence, failure injection) with a strict comparison of the actual rows against the
  oracle, and replay of every directed and random trace through the production operations;
  dependency closure (deps.py, -export-dependencies, otool -L, reverse edges, negative consumer
  compiles); a passing unmodified baseline, then the targeted semantic controls on private copies.

Evidence (complete logs, binaries, manifest, oracle, actuals, ITF traces, control copies and
manifest.json) stays in a unique `.raven/quad_store.<id>/` directory printed at the start and again
at the end, including on failure. Scratch space lives under `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*`
and only that run directory is removed on exit. Nothing here writes to git or edits sources: every
control is applied to a private copy.
"""

import hashlib
import itertools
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
PKG_NAME = "gekko_quad_store"
HOOKS = "-define:QUAD_STORE_TEST_HOOKS=true"
TEST_DEFINES = [
    HOOKS,
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
# The offscreen fixture's own setup tests; the fixture is a program, so it is built without hooks.
SETUP_TESTS = ["main.partial_setup_releases_the_renderer_once", "main.complete_setup_releases_the_renderer_once"]
SETUP_DEFINES = ["-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
RANDOM_TRACES = 32
RANDOM_STEPS = 40
RANDOM_SEED = 42
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")

# scenario action -> the script value in lifecycle.qnt that drives it (parsed from the model).
SCENARIOS = {
    "scenCold": "coldScript",
    "scenGrowth": "growthScript",
    "scenFaults": "faultScript",
    "scenSpans": "spanScript",
    "scenDevices": "deviceScript",
    "scenReinit": "reinitScript",
    "scenDrain": "drainScript",
}
REPLAY_OPS = {
    "init_s", "upload", "upload_nildata", "upload_nilbuf", "upload_foreign", "upload_mode", "upload_short",
    "upload_nilc", "validate", "encode", "complete", "abandon", "timeout", "destroy", "set_rdev", "set_rdead",
    "set_edev",
}
DIRECTED_RESULTS = {0, 2, 3, 4, 7, 8, 10, 11, 12}

ERROR_ORDINALS = {
    "None": 0, "Invalid_Store": 1, "Already_Initialized": 2, "Not_Ready": 3, "Wrong_Device": 4,
    "Wrong_Pipeline": 5, "Invalid_Encoder": 6, "Invalid_Data": 7, "Invalid_Range": 8, "Overflow": 9,
    "Device_Limit": 10, "Allocation": 11, "Mapping": 12,
}
PUBLIC_SIGNATURES = [
    "init :: proc(s: ^Store, r: ^gpu.Renderer) -> Error {",
    "prepare :: proc(box: gpu.Pixel_Box, pixels: [2]int, rgba: [4]f32) -> (Record, bool) {",
    "upload :: proc(s: ^Store, records: []Record) -> (d: Delta, e: Error) {",
    "validate_range :: proc(s: ^Store, first, count: int) -> Error {",
    "encode :: proc(s: ^Store, enc: ^gpu.Encoder, first, count: int) -> Error {",
    "destroy :: proc(s: ^Store) {",
]
PUBLIC_TYPES = {
    "quad_store/checks.odin": ["STRIDE", "RUN_ALIGNMENT", "MAX_RECORDS", "Error"],
    "quad_store/store.odin": ["Delta", "Record", "Store"],
}
PRIVATE_NAMES = {
    "quad_store/checks.odin": ["MIN_GROWTH", "sat_double", "clamp_limit", "size_check", "grow_plan", "Upload_Plan",
                               "upload_plan", "range_plan", "box_ok"],
    "quad_store/store.odin": ["MAX_EXACT_F64_INT", "storage_check", "owner_check", "alloc_check", "guards",
                              "guards_after_storage", "acquire", "reject", "range_check"],
    "quad_store/hooks.odin": ["HOOKS", "Ev", "Fault_Kind"],
}
EXPECTED_FILES = {
    "BoundsDriver.lean", "Bounds.lean", "check.py", "checks.odin", "design-review.md", "design.md",
    "hooks.odin", "implementation.md", "independent_test.odin", "lifecycle.qnt", "oracle_test.odin",
    "parity_test.odin", "readback_test.odin", "rig_test.odin", "store.odin", "store_test.odin", "review.md",
    "tests.md",
}

# Reviewed direct imports per source file.
IMPORTS = {
    "quad_store/checks.odin": set(),
    "quad_store/hooks.odin": {"vendor:darwin/Metal"},
    "quad_store/store.odin": {"core:mem", "core:sys/darwin/Foundation", "vendor:darwin/Metal", "../gpu", "../metal"},
    "quad_store/rig_test.odin": {"core:testing", "../gpu", "../metal", "core:sys/darwin/Foundation",
                                 "vendor:darwin/Metal"},
    "quad_store/store_test.odin": {"base:runtime", "core:math", "core:mem", "core:testing", "../gpu",
                                   "vendor:darwin/Metal"},
    "quad_store/parity_test.odin": {"core:math", "core:testing", "../gpu"},
    "quad_store/readback_test.odin": {"core:testing", "../gpu", "core:sys/darwin/Foundation"},
    "quad_store/independent_test.odin": {"base:intrinsics", "core:os", "core:strings", "core:testing", "../metal"},
    "quad_store/oracle_test.odin": {"core:fmt", "core:os", "core:strconv", "core:strings", "core:testing"},
    "quad_store/consumer/consumer.odin": {"../../gpu", ".."},
    "quad_store/consumer_runner/main.odin": {"core:fmt", "core:mem", "core:os", "../../gpu", "../consumer",
                                             "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "quad_store/consumer_runner/setup_test.odin": {"core:testing", "../../metal"},
    "quad_store/replay/main.odin": {"base:runtime", "core:fmt", "core:mem", "core:os", "../../gpu", "../../metal",
                                    "../../vendor/raven/quint-odin", "..", "core:sys/darwin/Foundation",
                                    "vendor:darwin/Metal"},
}
FORBIDDEN_IMPORT = re.compile(r"window|bridge|/ui\b|paths|\btext\b|images|surface|shapes|emaki|AppKit|CoreText|MetalKit",
                              re.I)
CLOSURES = {
    "quad_store": {"quad_store", "gpu", "metal"},
    "test": {"quad_store", "gpu", "metal"},
    "consumer": {"quad_store", "quad_store/consumer", "gpu", "metal"},
    "runner": {"quad_store", "quad_store/consumer", "quad_store/consumer_runner", "gpu", "metal"},
    "replay": {"quad_store", "quad_store/replay", "gpu", "metal", "vendor/raven/quint-odin"},
}

# ---- manifest -----------------------------------------------------------------------------------
# Python only writes INPUTS. Every expected value comes from the audited Lean functions.
I64_MIN, I64_MAX = -(2**63), 2**63 - 1
U32_MAX, U64_MAX = 2**32 - 1, 2**64 - 1
EXTREMES = [I64_MIN, I64_MIN + 1, -(2**32), -1, 0, 1, U32_MAX, U32_MAX + 1, 2**40, I64_MAX // 32,
            I64_MAX // 32 + 1, I64_MAX // 2, I64_MAX // 2 + 1, I64_MAX - 1, I64_MAX]
MIN_SUITES = {"dbl": 100, "clamp": 15, "size": 400, "grow": 2000, "range": 10000, "box": 5000, "chain": 128}
ERR_SETS = {"dbl": None, "clamp": None, "size": {0, 9, 10}, "grow": {0, 9, 10}, "range": {0, 8, 9, 10, 12}, "box": None,
            "chain": {0, 9, 10}}
BODY = {"dbl": ("val",), "clamp": ("val",), "size": ("err", "bytes"), "grow": ("err", "want", "bytes"),
        "range": ("err", "offset", "span"), "box": ("ok",), "chain": ("steps",)}


def xorshift32(s):
    s ^= (s << 13) & 0xFFFFFFFF
    s ^= s >> 17
    s ^= (s << 5) & 0xFFFFFFFF
    return s


def gen_cases():
    rows = []  # (kind, [ints])
    # dbl: boundary values around max/2 and random magnitudes of both signs.
    dbl = [I64_MIN, I64_MIN + 1, -2, -1, 0, 1, 2, 4095, 4096, 2**31, 2**32, 2**53, 2**53 + 1, I64_MAX // 2 - 1,
           I64_MAX // 2, I64_MAX // 2 + 1, I64_MAX - 1, I64_MAX, 2**62]
    s = RANDOM_SEED
    for _ in range(100):
        s = xorshift32(s)
        hi = s
        s = xorshift32(s)
        v = ((hi << 32) | s) >> (s % 63)
        s = xorshift32(s)
        dbl.append(-v if s & 1 else min(v, I64_MAX))
    for v in dbl:
        rows.append(("dbl", [max(I64_MIN, min(I64_MAX, v))]))
    # clamp: unsigned device limits through 2^64 - 1.
    for v in (0, 1, 4095, 2**31, U32_MAX, 2**32, 2**53, 2**62, I64_MAX - 1, I64_MAX, I64_MAX + 1, 2**63 + 1,
              U64_MAX - 1, U64_MAX, 12345678901234):
        rows.append(("clamp", [v]))
    # size: n x limit.
    ns = [I64_MIN, -(2**32), -1, 0, 1, 2, 7, 127, 128, 129, 255, 256, 257, 4096, U32_MAX - 1, U32_MAX, U32_MAX + 1,
          U32_MAX + 2, 2**58, I64_MAX // 32, I64_MAX // 32 + 1, I64_MAX // 2, I64_MAX]
    limits = [I64_MIN, -1, 0, 1, 31, 32, 33, 100, 4095, 4096, 4097, 8192, 2**31, 32 * U32_MAX - 1, 32 * U32_MAX,
              32 * U32_MAX + 1, 2**40, I64_MAX - 1, I64_MAX]
    for n in ns:
        for lim in limits:
            rows.append(("size", [n, lim]))
    # grow: capacity x limit x n.
    caps = [I64_MIN, -1, 0, 1, 31, 32, 100, 4096, 4097, 8192, 2**31, 2**40, I64_MAX // 2, I64_MAX // 2 + 1,
            I64_MAX - 1, I64_MAX]
    glimits = [-1, 0, 1, 95, 96, 100, 4095, 4096, 8191, 8192, 16384, 2**40, I64_MAX]
    gns = [-1, 0, 1, 3, 4, 128, 129, 256, 257, 4096, U32_MAX, U32_MAX + 1, I64_MAX]
    for cap in caps:
        for lim in glimits:
            for n in gns:
                rows.append(("grow", [cap, lim, n]))
    # range: a small exhaustive domain around the 8-record alignment and the capacity edges.
    for lim in (0, 512):
        for cap in (-1, 0, 96, 256, 512, 513):
            for live in (-1, 0, 1, 3, 8, 9, 16, 17):
                for first in (-1, 0, 1, 7, 8, 9, 16, 17):
                    for count in (-1, 0, 1, 3, 8, 9, 16):
                        for present in (0, 1):
                            rows.append(("range", [cap, lim, live, first, count, present]))
    base = [8192, 8192, 200, 8, 16, 1]
    for pos in range(5):
        for v in EXTREMES:
            row = list(base)
            row[pos] = v
            rows.append(("range", row))
    big = 32 * U32_MAX
    for first in EXTREMES:
        for count in EXTREMES:
            rows.append(("range", [big, big, U32_MAX, first, count, 1]))
            rows.append(("range", [big, big, U32_MAX, first - first % 8 if first > 0 else first, count, 1]))
    for first, count in ((I64_MAX - 7, 8), (I64_MAX - 7, 1), (U32_MAX - 7, 8), (U32_MAX - 7, 7), (U32_MAX - 7, 1),
                         (U32_MAX - 6, 1), (0, U32_MAX), (0, U32_MAX + 1), (8, U32_MAX)):
        rows.append(("range", [big, big, U32_MAX, first, count, 1]))
    rows.append(("range", [I64_MAX, I64_MAX, U32_MAX, 0, 1, 1]))
    rows.append(("range", [I64_MAX, I64_MIN, 1, 0, 1, 1]))
    # box: small exhaustive domain, then signed extrema in every position.
    for w in (0, 1, 3):
        for h in (0, 1, 3):
            for l, t, r, b in itertools.product((-1, 0, 1, 2, 3), repeat=4):
                rows.append(("box", [l, t, r, b, w, h]))
    for l in EXTREMES:
        for r in EXTREMES:
            rows.append(("box", [l, 0, r, 1, I64_MAX, 1]))
            rows.append(("box", [0, l, 1, r, 1, I64_MAX]))
    for w in EXTREMES:
        for h in EXTREMES:
            rows.append(("box", [0, 0, 1, 1, w, h]))
    # chain: 128 deterministic walks of 32 upload transitions each (4096 transitions).
    pool = [0, 1, 2, 7, 8, 32, 127, 128, 129, 255, 256, 257, 300, 1000, 4096, 8192, 2**20, U32_MAX, U32_MAX + 1, -1]
    chain_limits = [0, 100, 4096, 5000, 8192, 8224, 16384, 2**20, 2**40, I64_MAX]
    s = RANDOM_SEED
    for _ in range(128):
        s = xorshift32(s)
        lim = chain_limits[s % len(chain_limits)]
        steps = []
        for _ in range(32):
            s = xorshift32(s)
            steps.append(pool[s % len(pool)])
        rows.append(("chain", [lim] + steps))
    return rows


def write_manifest(path):
    rows = gen_cases()
    counts = {}
    lines = []
    for i, (kind, ints) in enumerate(rows):
        counts[kind] = counts.get(kind, 0) + 1
        lines.append(f"{i} {kind} " + " ".join(str(v) for v in ints))
    for kind, minimum in MIN_SUITES.items():
        if counts.get(kind, 0) < minimum:
            raise Gate(f"manifest suite {kind} has {counts.get(kind, 0)} rows, need at least {minimum}")
    if set(counts) != set(MIN_SUITES):
        raise Gate(f"manifest suites {sorted(counts)} != {sorted(MIN_SUITES)}")
    Path(path).write_text("\n".join(lines) + "\n")
    return rows, counts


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
        self.evidence = Path(tempfile.mkdtemp(prefix="quad_store.", dir=".raven")).resolve()
        Path(scratch_root).mkdir(parents=True, exist_ok=True)
        self.run_tmp = Path(tempfile.mkdtemp(prefix="run.", dir=scratch_root)).resolve()
        self.env = dict(
            os.environ, TMPDIR=str(self.run_tmp), TMP=str(self.run_tmp), TEMP=str(self.run_tmp),
            MTL_DEBUG_LAYER="1", ODIN_TEST_FAIL_ON_BAD_MEMORY="true",
        )
        for sub in ("logs", "bin", "lean", "quint", "neg", "mut", "actuals"):
            (self.evidence / sub).mkdir()
        self.commands = []
        self.coverage = {}
        self.notes = {}
        self.counter = 0
        self.odin_root = None
        self.test_count = 0
        self.lock = threading.Lock()
        os.environ.update(TMPDIR=self.env["TMPDIR"], TMP=self.env["TMP"], TEMP=self.env["TEMP"])

    def number(self, name):
        with self.lock:
            self.counter += 1
            return self.evidence / "logs" / f"{self.counter:03d}-{name}.log"

    def record(self, name, argv, log, rc, text, mode=None, seed=None, expect_fail=False):
        log.write_text("$ " + " ".join(argv) + "\n" + text + f"\n--- EXIT {rc} ---\n")
        with self.lock:
            self.commands.append({"name": name, "argv": argv, "mode": mode, "seed": seed, "log": str(log),
                                  "exit": rc, "expected_failure": expect_fail})

    def build(self, name, package, **options):
        """A test binary from the shared helper; control copies pass scratch."""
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
            self.record(name, argv, log, 1, str(e), expect_fail=expect_fail)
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
                # A failing tool (for example a Lean compile error) may print its diagnostics on
                # stdout. Keep them in the log instead of only in the redirected file.
                combined = err if rc == 0 else out[:20000] + err
            else:
                combined = out + err
        except subprocess.TimeoutExpired:
            rc, combined = 124, f"timeout after {timeout}s\n"
        self.record(name, argv, log, rc, combined, mode, seed, expect_fail)
        if rc == 124:
            raise Gate(f"{name}: timeout, log {log}")
        if (rc != 0) != expect_fail:
            raise Gate(f"{name}: exit {rc} (expected {'failure' if expect_fail else 'success'}), log {log}")
        if not log.read_text().rstrip().endswith(f"--- EXIT {rc} ---"):
            raise Gate(f"{name}: incomplete log {log}")
        return combined

    def finish(self, ok, error):
        manifest = {
            "overall_exit": 0 if ok else 1, "error": error, "started": self.started,
            "evidence": str(self.evidence), "versions": self.notes.get("versions", {}),
            "seed": RANDOM_SEED, "coverage": self.coverage, "notes": self.notes, "commands": self.commands,
        }
        (self.evidence / "manifest.json").write_text(json.dumps(manifest, indent=1))
        shutil.rmtree(self.run_tmp, ignore_errors=True)


# ---- hygiene ------------------------------------------------------------------------------------

def imports_of(text):
    return set(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M))


def strip_lean_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def strip_odin_comments(text):
    return re.sub(r"//[^\n]*", "", text)


def declared_private(text, name):
    lines = text.split("\n")
    idx = [i for i, line in enumerate(lines) if re.match(rf"\s*{re.escape(name)} ::", line)]
    return len(idx) == 1 and lines[idx[0] - 1].strip().startswith("@(private")


def check_hygiene(h):
    pkg = REPO / "quad_store"
    names = {p.name for p in pkg.iterdir() if p.is_file() and not p.name.startswith(".")}
    extra = names - EXPECTED_FILES
    missing = {n for n in EXPECTED_FILES if n.endswith((".odin", ".lean", ".qnt", ".py"))} - names
    if extra or missing:
        raise Gate(f"quad_store files differ from the reviewed set: extra {sorted(extra)}, missing {sorted(missing)}")
    if list(pkg.rglob("*.metal")):
        raise Gate("quad_store must not carry a shader: it reuses the existing quad pipeline")
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
        for imp in got:
            if FORBIDDEN_IMPORT.search(imp):
                raise Gate(f"{rel}: forbidden import {imp}")
    for rel in ("quad_store/store.odin", "quad_store/checks.odin", "quad_store/hooks.odin"):
        if re.search(r"vendor/raven|\braven\b", (REPO / rel).read_text()):
            raise Gate(f"{rel}: production code must not reference Raven")
    tests = sorted(pkg.glob("*_test.odin"))
    if not tests:
        raise Gate("no quad_store/*_test.odin files")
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
    store = (REPO / "quad_store/store.odin").read_text()
    checks = (REPO / "quad_store/checks.odin").read_text()
    for sig in PUBLIC_SIGNATURES:
        if sig not in store:
            raise Gate(f"public signature missing from store.odin: {sig}")
        name = sig.split(" ::")[0]
        lines = store.split("\n")
        at = [i for i, line in enumerate(lines) if line.startswith(sig)]
        if len(at) != 1 or lines[at[0] - 1].strip().startswith("@(private"):
            raise Gate(f"{name} must be one public declaration")
    for rel, names_ in PUBLIC_TYPES.items():
        text = (REPO / rel).read_text()
        for name in names_:
            m = re.search(rf"^((?:@\([^\n]*\)\n)?){name} ::", text, re.M)
            if not m or "@(private" in m.group(1):
                raise Gate(f"{name} must be public in {rel}")
    for rel, names_ in PRIVATE_NAMES.items():
        text = (REPO / rel).read_text()
        for name in names_:
            if not declared_private(text, name):
                raise Gate(f"{name} must be one @(private) declaration in {rel}")
    # The exact error order is the oracle status code.
    block = re.search(r"Error :: enum u8 \{(.*?)\n\}", checks, re.S)
    if not block:
        raise Gate("Error enum not found in checks.odin")
    got = {k: int(v) for k, v in re.findall(r"^\s*(\w+)\s*=\s*(\d+),", block.group(1), re.M)}
    if got != ERROR_ORDINALS:
        raise Gate(f"Error ordinals {got} differ from the reviewed order")
    for token in ("#assert(size_of(Record) == STRIDE)", "#assert(align_of(Record) == 16)",
                  "#assert(offset_of(Record, rect) == 0)", "#assert(offset_of(Record, color) == 16)",
                  "#assert(size_of(Record) == size_of(m.Quad_Constants))"):
        if token not in store:
            raise Gate(f"layout assertion missing from store.odin: {token}")
    if "MAX_RECORDS :: min(int(max(u32)), max(int) / STRIDE)" not in checks:
        raise Gate("MAX_RECORDS must be min(int(max(u32)), max(int) / STRIDE)")
    for rel in ("quad_store/store.odin", "quad_store/checks.odin"):
        if "HOOKS" in (REPO / rel).read_text():
            raise Gate(f"{rel} must not branch on the hook switch; hooks.odin owns it")
    hooks = (REPO / "quad_store/hooks.odin").read_text()
    if "#config(QUAD_STORE_TEST_HOOKS, false)" not in hooks:
        raise Gate("the hook switch must default to false")
    when_pos = hooks.find("when HOOKS {")
    else_pos = hooks.find("} else {", when_pos)
    for name in ("test_attach", "test_detach", "Test_Hooks", "test_arm", "test_set_limit", "Test_Fault"):
        pos = hooks.find(f"{name} ::")
        if pos < 0 or not (when_pos < pos < else_pos):
            raise Gate(f"{name} must live inside the `when HOOKS` branch of hooks.odin")
    # The shader the store draws with is the existing one: two float4 fields and records[iid].
    shader = (REPO / "metal/shaders.metal").read_text()
    if "float4 rect;" not in shader or "float4 color;" not in shader or "records[iid]" not in shader:
        raise Gate("metal/shaders.metal no longer matches the 32-byte record the store writes")
    lean = strip_lean_comments((REPO / "quad_store/Bounds.lean").read_text())
    for token in ("sorry", "axiom", "partial", "unsafe", "native_decide", "extern", "implemented_by", "csimp"):
        if re.search(rf"\b{token}\b", lean):
            raise Gate(f"quad_store/Bounds.lean uses forbidden `{token}`")
    if re.search(r"\bdef main\b|\bIO\b", lean):
        raise Gate("quad_store/Bounds.lean must stay pure (no main or IO)")
    driver = (REPO / "quad_store/BoundsDriver.lean").read_text()
    if "import quad_store.Bounds" not in driver:
        raise Gate("the driver must import quad_store.Bounds")
    # The external client is native-free: no selectors, Metal names or store internals.
    client = strip_odin_comments((REPO / "quad_store/consumer/consumer.odin").read_text())
    for pattern, what in ((r"[\w\])]->\w", "selector"), (r"\bMTL\b|\bNS\b", "native package"),
                          (r"\.(?:pipeline|mapped|capacity|live|initialized|renderer|device)\b", "store internals"),
                          (r"\.buffer\b", "store buffer"), (r"hook|test_|Test_", "test hook"),
                          (r"sat_double|size_check|grow_plan|range_plan|box_ok|upload_plan|clamp_limit", "private helper")):
        if re.search(pattern, client):
            raise Gate(f"consumer.odin uses a forbidden {what}: /{pattern}/")
    h.coverage["hygiene_files"] = len(IMPORTS)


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


def validate_oracle(raw, rows):
    """Strict versioned JSON Lines: one result per manifest id, exact ordered ids, typed fields,
    no extras, a terminal row with the exact count, and exact EOF. Structure only."""
    text = Path(raw).read_text()
    if not text.endswith("\n") or text.endswith("\n\n"):
        raise Gate("oracle: must end with exactly one newline")
    lines = text.split("\n")[:-1]
    if len(lines) != len(rows) + 1:
        raise Gate(f"oracle: {len(lines)} lines for {len(rows)} cases")
    for i, ((kind, ints), line) in enumerate(zip(rows, lines[:-1])):
        try:
            row = json.loads(line, object_pairs_hook=no_duplicate_keys)
        except ValueError as e:
            raise Gate(f"oracle row {i}: {e}")
        want = {"v", "id", "kind"} | set(BODY[kind])
        if set(row) != want or row["v"] != 1 or row["id"] != i or row["kind"] != kind \
                or not is_int(row["v"]) or not is_int(row["id"]):
            raise Gate(f"oracle row {i}: bad shape {line[:120]}")
        for key in BODY[kind]:
            if key == "steps":
                steps = row["steps"]
                if not isinstance(steps, list) or len(steps) != len(ints) - 1:
                    raise Gate(f"oracle row {i}: bad steps")
                for st in steps:
                    if not (isinstance(st, list) and len(st) == 3 and all(is_int(x) for x in st)
                            and st[0] in ERR_SETS["chain"] and st[1] >= 0 and st[2] >= 0):
                        raise Gate(f"oracle row {i}: bad step {st}")
            elif not is_int(row[key]):
                raise Gate(f"oracle row {i}: bad {key}")
        if "err" in BODY[kind] and ERR_SETS[kind] is not None and row["err"] not in ERR_SETS[kind]:
            raise Gate(f"oracle row {i}: error code {row['err']} out of range")
        if kind == "box" and row["ok"] not in (0, 1):
            raise Gate(f"oracle row {i}: bad ok")
        if line != json.dumps(row, separators=(",", ":")):
            raise Gate(f"oracle row {i}: not in canonical form")
    last = json.loads(lines[-1], object_pairs_hook=no_duplicate_keys)
    if last != {"v": 1, "end": True, "count": len(rows)} or len(rows) == 0:
        raise Gate(f"oracle: bad terminal row {lines[-1]}")
    return lines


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
                "lean": h.run("lean-version", ["lean", "--version"]).strip()}
    if not versions["quint"].startswith("0.35"):
        raise Gate(f"Quint 0.35.x required, got {versions['quint']}")
    h.notes["versions"] = versions
    info = h.run("device-info", ["system_profiler", "SPDisplaysDataType"])
    h.notes["device"] = info.strip()[:600]
    gpus = len(re.findall(r"Chipset Model:", info))
    h.notes["physical_gpus"] = gpus
    h.notes["second_physical_device"] = (
        "available: distinct-device encoder rejection is additionally exercised only through the "
        "comparison-only identity (no second renderer is constructed by the gate)" if gpus > 1 else
        "not available on this machine: encoder device rejection is covered by the comparison-only identity"
    )


def gate_proof(h):
    lean_dir = h.evidence / "lean"
    manifest = lean_dir / "cases.txt"
    rows, counts = write_manifest(manifest)
    h.coverage["manifest_cases"] = len(rows)
    h.coverage["manifest_suites"] = counts
    olean = lean_dir / "olean"
    olean.mkdir()
    disposable = lean_dir / "prove-olean"
    disposable.mkdir()
    source = REPO / "quad_store/Bounds.lean"
    driver_src = REPO / "quad_store/BoundsDriver.lean"
    digests = {p: sha256(p) for p in (source, driver_src)}
    prove_env = dict(h.env, RAVEN_LEAN_OLEAN=str(disposable))
    out = h.run("lean-prove", [".raven/raven", "lean", "prove", "quad_store/Bounds.lean"], env=prove_env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    if re.search(r"(?i)\bwarning\b", out):
        raise Gate("Lean proof compiled with warnings")
    h.coverage["lean_theorems"] = int(m.group(2))
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "quad_store/Bounds.lean"], env=env)
    if not (olean / "quad_store" / "Bounds.olean").is_file():
        raise Gate("the audited quad_store/Bounds.olean was not published")
    raw = lean_dir / "oracle.raw.jsonl"
    run_env = dict(env, QUAD_STORE_CASES=str(manifest))
    h.run("lean-driver", ["lean", "-DwarningAsError=true", "--run", "quad_store/BoundsDriver.lean"], env=run_env,
          stdout_to=raw)
    for path, digest in digests.items():
        if sha256(path) != digest:
            raise Gate(f"{path.name} changed during proof")
    lines = validate_oracle(raw, rows)
    oracle = lean_dir / "oracle.jsonl"
    shutil.copy(raw, oracle)  # published only after validation
    h.coverage["oracle_rows"] = len(rows)
    return manifest, oracle, lines


def compare_actuals(h, actuals_dir, oracle_lines, rows, label):
    seen = {}
    expected_files = set(MIN_SUITES)
    files = {p.stem: p for p in Path(actuals_dir).glob("*.jsonl")}
    if set(files) != expected_files:
        raise Gate(f"{label}: actual files {sorted(files)} != {sorted(expected_files)}")
    for stem, path in files.items():
        text = path.read_text()
        if not text.endswith("\n"):
            raise Gate(f"{label}: {path.name} is truncated")
        for line in text.split("\n")[:-1]:
            row = json.loads(line, object_pairs_hook=no_duplicate_keys)
            i = row.get("id")
            if not is_int(i) or not 0 <= i < len(rows) or row.get("kind") != rows[i][0] or rows[i][0] != stem:
                raise Gate(f"{label}: unexpected actual row {line[:100]}")
            if i in seen:
                raise Gate(f"{label}: duplicate actual id {i}")
            if line != oracle_lines[i]:
                raise Gate(f"{label}: id {i} diverges: actual {line[:160]} oracle {oracle_lines[i][:160]}")
            seen[i] = True
    if len(seen) != len(rows):
        raise Gate(f"{label}: {len(seen)} actual rows for {len(rows)} cases")
    h.coverage[f"actual_rows_{label}"] = len(seen)


# ---- quint ---------------------------------------------------------------------------------------

def itf_int(v):
    return int(v["#bigint"]) if isinstance(v, dict) else int(v)


def parse_scripts():
    text = (REPO / "quad_store/lifecycle.qnt").read_text()
    scripts = {}
    for name in SCENARIOS.values():
        m = re.search(rf"pure val {name}: List\[\(str, int\)\] = \[(.*?)\]\n", text, re.S)
        if not m:
            raise Gate(f"script {name} not found in lifecycle.qnt")
        items = re.findall(r'\("(\w+)", (-?\d+)\)', m.group(1))
        if not items:
            raise Gate(f"script {name} is empty")
        scripts[name] = [(op, int(arg)) for op, arg in items]
    for action in SCENARIOS:
        if not re.search(rf"action {action}: bool = runScript\({SCENARIOS[action]}\)", text):
            raise Gate(f"scenario action {action} does not run {SCENARIOS[action]}")
    return scripts


def check_trace(path, script=None):
    data = json.loads(Path(path).read_text())
    states = data["states"]
    if not states or states[0]["op"] != "init" or any(s["op"] == "init" for s in states[1:]):
        raise Gate(f"{path}: malformed trace")
    if script is not None:
        got = [(s["op"], itf_int(s["arg"])) for s in states[1:]]
        if len(states) != len(script) + 1 or got != script:
            raise Gate(f"{path}: action sequence {got} != script {script}")
        if itf_int(states[-1]["pc"]) != len(script):
            raise Gate(f"{path}: terminal pc is not {len(script)}")
    return states


def gate_quint(h):
    spec = "quad_store/lifecycle.qnt"
    scripts = parse_scripts()
    h.run("quint-check", [".raven/raven", "quint", "check", spec])
    qdir = h.evidence / "quint"
    ddir = qdir / "directed"
    ddir.mkdir()
    directed, ops, results = [], set(), set()
    total = 0
    for action, name in SCENARIOS.items():
        script = scripts[name]
        n = len(script)
        out = ddir / action
        out.mkdir()
        h.run(f"quint-run-{action}", ["quint", "run", spec, "--backend", "rust", "--init", "init", "--step", action,
                                       "--invariant", "safe", "--max-samples", "1", "--n-traces", "1",
                                       "--max-steps", str(n), "--seed", "42", "--out-itf",
                                       f"{out}/{{seq}}.itf.json"], seed=42)
        files = sorted(out.glob("*.itf.json"))
        if len(files) != 1:
            raise Gate(f"{action}: expected exactly one trace, got {len(files)}")
        states = check_trace(files[0], script)
        total += len(states)
        directed.append(str(files[0]))
        for s in states[1:]:
            ops.add(s["op"])
            results.add(itf_int(s["res"]))
    if ops != REPLAY_OPS:
        raise Gate(f"directed traces cover ops {sorted(ops)}, need {sorted(REPLAY_OPS)}")
    if not DIRECTED_RESULTS <= results:
        raise Gate(f"directed traces cover results {sorted(results)}, need {sorted(DIRECTED_RESULTS)}")
    out = h.run("quint-simulate", [".raven/raven", "quint", "simulate", spec, "safe", RANDOM_TRACES, RANDOM_STEPS,
                                   RANDOM_SEED], seed=RANDOM_SEED)
    m = re.search(rf"ITF directory (\S+) \(seed {RANDOM_SEED}\)", out)
    if not m:
        raise Gate("simulate did not report its trace directory")
    src = (REPO / m.group(1)).resolve()
    rdir = qdir / "random"
    shutil.copytree(src, rdir)
    random_files = sorted(str(p) for p in rdir.glob("*.itf.json"))
    if len(random_files) != RANDOM_TRACES:
        raise Gate(f"random: {len(random_files)} traces, required exactly {RANDOM_TRACES}")
    rnd_states, rnd_ops = 0, set()
    for f in random_files:
        states = check_trace(f)
        rnd_states += len(states)
        rnd_ops |= {s["op"] for s in states[1:]}
    if len(rnd_ops) < 8:
        raise Gate(f"random traces are trivial: ops {sorted(rnd_ops)}")
    h.notes["raven_trace_directory"] = str(src)
    h.coverage.update(directed_traces=len(directed), directed_states=total, random_traces=len(random_files),
                      random_states=rnd_states)
    return {"directed": (directed, total), "random": (random_files, rnd_states)}


# ---- odin ------------------------------------------------------------------------------------------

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
            # a control copy reaches siblings through symlinks that resolve into the repository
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
        # `odin build` lists the *_test.odin files beside imported dependency packages
        # (gpu, metal) although it never compiles them. quad_store's own test files carry the
        # #+test tag and must never appear in a non-test closure.
        own = [t for t in test_files if str(Path(t).parent) not in ("gpu", "metal")]
        if own:
            raise Gate(f"{label}: test files in closure: {own}")
        h.notes.setdefault("listed_dependency_test_files", {})[label] = sorted(test_files)
    h.notes.setdefault("closures", {})[label] = sorted(dirs)
    return sorted(dirs)


def odin_cmd(verb, pkg, mode, out, dep=None, extra=()):
    cmd = ["odin", verb, str(pkg), "-vet", f"-o:{mode}", *extra, f"-out:{out}"]
    if dep is not None:
        cmd += ["-export-dependencies:json", f"-export-dependencies-file:{dep}"]
    return cmd


def drain_fault_controls(h, name, argv, mode):
    """A tool that cannot prove its final drain must fail while it still owns the renderer."""
    for fault in ("no_fence", "failed_fence"):
        out = h.run(f"{name}-{fault}-{mode}", argv, mode=mode, expect_fail=True,
                    env=dict(h.env, GEKKO_DRAIN_FAULT=fault))
        if "renderer teardown failed: native references retained" not in out:
            raise Gate(f"{name}-{fault}-{mode}: no teardown diagnostic")


def check_otool(h, binary, label):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if not libs or bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    if any(re.search(r"AppKit|CoreText", lib) for lib in libs):
        raise Gate(f"{label}: links AppKit or CoreText: {libs}")
    return libs


def fresh(path):
    path = Path(path)
    for stale in (path, path.with_suffix(".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


BANNER = re.compile(r"^.*\bMetal API Validation Enabled\s*$", re.M)
DIAGNOSTICS = re.compile(r"(?i)failed assertion|validation|mtldebug|\[metal\]|metal.*(error|warning)|"
                         r"memory leak|bad free|incorrect free|skipp")


def without_banner(text):
    """MTL_DEBUG_LAYER=1 makes Metal print this benign banner; any other validation text still fails."""
    return BANNER.sub("", text)


def check_metal_clean(text, label):
    if DIAGNOSTICS.search(without_banner(text)):
        raise Gate(f"{label}: Metal validation, memory or skip diagnostics in the output")


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected or int(m.group(1)) == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    check_metal_clean(log, label)
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed", log):
        raise Gate(f"{label}: failing tests")


def gate_setup_tests(h):
    """Partial and complete setup of the offscreen fixture: one test binary per mode."""
    for mode in MODES:
        binary = h.build(f"build-setup-{mode}", "quad_store/consumer_runner", test=True, mode=mode,
                         defines=SETUP_DEFINES, flags=["-vet"])
        log = h.tests(f"setup-{mode}", binary, SETUP_TESTS)
        check_test_log(log, len(SETUP_TESTS), f"setup-{mode}")
        h.coverage[f"setup_tests_{mode}"] = len(SETUP_TESTS)


def gate_normal_builds(h):
    for mode in MODES:
        obj = fresh(h.evidence / "bin" / f"quad_store-{mode}.o")
        dep = obj.with_suffix(".deps.json")
        h.run(f"normal-package-{mode}", odin_cmd("build", "quad_store", mode, obj, dep, ["-build-mode:obj", "-no-entry-point"]),
              mode=mode)
        check_closure(h, dep, "quad_store", f"quad_store-{mode}")
        lib = fresh(h.evidence / "bin" / f"consumer-{mode}.o")
        dep = lib.with_suffix(".deps.json")
        h.run(f"consumer-library-{mode}",
              odin_cmd("build", "quad_store/consumer", mode, lib, dep, ["-build-mode:obj", "-no-entry-point"]), mode=mode)
        check_closure(h, dep, "consumer", f"consumer-{mode}")
        exe = fresh(h.evidence / "bin" / f"runner-{mode}")
        dep = exe.with_suffix(".deps.json")
        h.run(f"runner-build-{mode}", odin_cmd("build", "quad_store/consumer_runner", mode, exe, dep), mode=mode)
        check_closure(h, dep, "runner", f"runner-{mode}")
        check_otool(h, exe, f"runner-{mode}")
        out = h.run(f"runner-run-{mode}", [exe], mode=mode)
        drain_fault_controls(h, "runner", [exe], mode)
        m = re.search(r"^CONSUMER ok=(\d) outstanding=(\d+) code=(\d+)$", out, re.M)
        if not m or m.group(1) != "1" or m.group(2) != "0" or m.group(3) != "0":
            raise Gate(f"runner-{mode}: {m.group(0) if m else 'no CONSUMER line'}")
        if len(re.findall(r"^CONSUMER scale=(1|2) ", out, re.M)) != 2:
            raise Gate(f"runner-{mode}: both the 1x and the 2x scale must report")
        check_metal_clean(out, f"runner-{mode}")
    forbid = ["--forbid", "window", "--forbid", "ui", "--forbid", "bridge", "--forbid", "paths", "--forbid", "text",
              "--forbid", "shapes", "--forbid", "vendor"]
    for entry, extra, want in (("quad_store", [], {"quad_store", "gpu", "metal"}),
                               ("quad_store/consumer", ["--require", "quad_store"],
                                {"quad_store", "quad_store/consumer", "gpu", "metal"})):
        out = h.run("deps-" + entry.replace("/", "-"),
                    [sys.executable, "-B", DEPS, entry, "--require", "gpu", "--require", "metal", *forbid, *extra])
        printed = {line.strip() for line in out.splitlines() if line.strip()}
        if printed != want:
            raise Gate(f"deps {entry}: printed {sorted(printed)} != {sorted(want)}")
    # Reverse edges: neither gpu nor metal may reach quad_store.
    for pkg in ("gpu", "metal"):
        dep = fresh(h.evidence / "bin" / f"reverse-{pkg}.o").with_suffix(".deps.json")
        h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                 f"-out:{h.evidence}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                 f"-export-dependencies-file:{dep}"])
        sources = json.loads(dep.read_text())["source_files"]
        if any("/quad_store/" in os.path.realpath(s) for s in sources):
            raise Gate(f"{pkg} reaches quad_store (reverse edge)")
    # Visibility negatives: private names and the disabled hook interface must not compile.
    for case, expr, needle in (
        ("sat-double", "_ = a.sat_double(1)", "sat_double"),
        ("clamp-limit", "_ = a.clamp_limit(1)", "clamp_limit"),
        ("size-check", "_, _ = a.size_check(1, 1)", "size_check"),
        ("upload-plan", "_ = a.upload_plan(0, 0, 0)", "upload_plan"),
        ("range-plan", "_, _, _ = a.range_plan(0, 0, 0, 0, 0, true)", "range_plan"),
        ("box-ok", "_ = a.box_ok(0, 0, 1, 1, 1, 1)", "box_ok"),
        ("guards", "_, _ = a.guards(nil)", "guards"),
        ("fault-kind", "x: a.Fault_Kind", "Fault_Kind"),
        ("event-kind", "x: a.Ev", "Ev"),
        ("hook-attach", "a.test_attach(nil)", "test_attach"),
        ("hook-state", "x: a.Test_Hooks", "Test_Hooks"),
        ("hook-limit", "a.test_set_limit(1)", "test_set_limit"),
        ("hook-fault", "x: a.Test_Fault", "Test_Fault"),
    ):
        d = h.evidence / "neg" / case
        d.mkdir()
        rel = os.path.relpath(REPO / "quad_store", d)
        (d / "main.odin").write_text(f'package main\n\nimport a "{rel}"\n\nmain :: proc() {{\n\t{expr}\n}}\n')
        out = h.run(f"negative-{case}", ["odin", "build", d, "-vet", "-o:none", f"-out:{d}/bin"], expect_fail=True)
        errors = [line for line in out.splitlines() if "Error:" in line]
        if not errors or not any(needle in e for e in errors):
            raise Gate(f"negative {case}: no diagnostic naming {needle}")


def build_tests(h, label, mode, package="quad_store", scratch=None):
    return h.build(label, package, test=True, mode=mode, defines=TEST_DEFINES, flags=["-vet"], scratch=scratch)


def tests_and_replay_mode(h, mode, manifest, oracle, oracle_lines, rows, traces):
    actuals = h.evidence / "actuals" / mode
    actuals.mkdir()
    env_extra = {"QUAD_STORE_CASES": str(manifest), "QUAD_STORE_ORACLE": str(oracle),
                 "QUAD_STORE_ACTUALS": str(actuals)}
    binary = build_tests(h, f"build-unit-{mode}", mode)
    log = h.tests(f"unit-{mode}", binary, count=h.test_count, env=dict(h.env, **env_extra))
    dep = binary.deps
    check_test_log(log, h.test_count, f"unit-{mode}")
    check_closure(h, dep, "test", f"test-{mode}", test_files_expected=True)
    compare_actuals(h, actuals, oracle_lines, rows, mode)
    h.coverage[f"tests_{mode}"] = h.test_count
    exe = fresh(h.evidence / "bin" / f"replay-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"replay-build-{mode}", odin_cmd("build", "quad_store/replay", mode, exe, dep, [HOOKS]), mode=mode)
    check_closure(h, dep, "replay", f"replay-{mode}")
    check_otool(h, exe, f"replay-{mode}")
    for kind, (files, states) in traces.items():
        out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode, seed=RANDOM_SEED if kind == "random" else None)
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+)$", out, re.M)
        if not m or int(m.group(1)) != len(files) or int(m.group(2)) != states:
            raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {states} steps, "
                       f"got {m.group(0) if m else None}")
        check_metal_clean(out, f"replay-{kind}-{mode}")
        h.coverage[f"replayed_{kind}_{mode}"] = states
    replay_negatives(h, exe, traces["directed"][0], mode)
    drain_fault_controls(h, "replay-teardown", [exe, traces["directed"][0][0]], mode)


def gate_tests_and_replay(h, manifest, oracle, oracle_lines, rows, traces):
    odin_root(h)
    check_runner.parallel([(f"tests-{m}", lambda m=m: tests_and_replay_mode(
        h, m, manifest, oracle, oracle_lines, rows, traces)) for m in MODES])
    h.replay_exe = h.evidence / "bin" / "replay-none"


def replay_negatives(h, exe, directed_files, mode):
    base = next(p for p in directed_files if "/scenSpans/" in p)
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

    def bump(state_key, field):
        def go(d):
            idx = next(i for i, s in enumerate(d["states"]) if s["op"] == "encode" and itf_int(s["res"]) == 0)
            target = d["states"][idx]
            if state_key is None:
                target[field] = (itf_int(target[field]) + 1) % 13
            else:
                target[state_key][field] = itf_int(target[state_key][field]) + 99
        return go

    variant("unknown-op", lambda d: d["states"][2].__setitem__("op", "bogus"), "action bogus")
    variant("empty", lambda d: d.__setitem__("states", []), "missing states")
    variant("no-init", lambda d: d["states"].pop(0), "invalid row selector 0")
    variant("bad-result", bump(None, "res"), "field res")
    variant("bad-effects", bump(None, "eff"), "field eff")
    variant("bad-balance", bump("st", "acq"), "field st.acq")
    variant("bad-live", bump("st", "live"), "field st.live")
    bad = ndir / "malformed.itf.json"
    bad.write_text('{"states": [')
    h.run(f"replay-negative-malformed-{mode}", [exe, bad], mode=mode, expect_fail=True)


# ---- baseline and targeted semantic controls --------------------------------------------------------

def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    root.mkdir(parents=True)
    shutil.copytree(REPO / "quad_store", root / "quad_store",
                    ignore=shutil.ignore_patterns("__pycache__", "*.olean", "*.md"))
    for name in ("gpu", "metal", "vendor", "lean-odin"):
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
    own = [Path(os.path.realpath(s)) for s in sources if "/quad_store/" in os.path.realpath(s)]
    want = Path(os.path.realpath(root)) / "quad_store"
    if not own or not all(p.is_relative_to(want) for p in own):
        raise Gate(f"compiler sources do not select the control copy under {root}")


CH, ST = "quad_store/checks.odin", "quad_store/store.odin"
MUTANTS = [
    # Native effects and pixels (real Metal readbacks, exact BGRA parity).
    ("span-offset", "test", "parity_ordered_overlap",
     [(ST, "enc->setVertexBuffer(s.buffer, NS.UInteger(offset), 0)", "enc->setVertexBuffer(s.buffer, NS.UInteger(0), 0)")],
     ["pixel ("]),
    ("draw-count", "test", "parity_ordered_overlap",
     [(ST, "enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))",
       "enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count + 1))")], ["pixel ("]),
    # Record bits and checked preparation.
    ("channel-order", "test", "independent_wide_extents_bit_exact",
     [(ST, "\t\tcolor = rgba,\n\t}\n\treturn rec, true",
       "\t\tcolor = {rgba[2], rgba[1], rgba[0], rgba[3]},\n\t}\n\treturn rec, true")], ["color bits"]),
    ("box-bound", "test", "prepare_rejections",
     [(CH, "right <= w && 0 <= top", "right <= w + 1 && 0 <= top")], ["accepted or not zero"]),
    # Stale data, growth, reuse and release accounting.
    ("stale-live", "test", "upload_candidate_failures",
     [(ST, "\ts.live = 0\n\tlimit: int", "\tlimit: int")], ["at growth: state"]),
    ("stale-live-readback", "test", "failed_growth_draws_nothing_from_the_old_allocation",
     [(ST, "\ts.live = 0\n\tlimit: int", "\tlimit: int")], ["failed growth kept live"]),
    ("encode-sets-scissor", "test", "application_scissor_survives_encode_and_clips_exactly",
     [(ST, "enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))",
       "enc->setScissorRect({0, 0, 1, 1})\n\tenc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))")],
     ["pixel ("]),
    ("no-doubling", "test", "upload_growth_and_counters", [(CH, "return 2 * c", "return c")], ["want 8192"]),
    ("reuse-boundary", "test", "upload_growth_and_counters",
     [(CH, "grow = bytes > capacity,", "grow = bytes >= capacity,")], ["step 1: delta"]),
    ("release-old", "test", "upload_growth_and_counters",
     [(ST, "\t\told->release()\n\t\thook_put()\n\t\ttrace(.Release, rawptr(old))\n", "\t\t_ = old\n")], ["released"]),
    ("encoder-device", "test", "encoder_device_rejection",
     [(ST, "if hook_encoder_device(enc->device()) != rawptr(s.device) {return .Wrong_Device}",
       "if false {return .Wrong_Device}")], ["encoder device rejection"]),
    # Correspondence with the audited Lean definitions.
    ("oracle-size-boundary", "test", "oracle_size",
     [(CH, "if bytes > limit {return 0, .Device_Limit}", "if bytes >= limit {return 0, .Device_Limit}")],
     ["oracle mismatch"]),
    ("oracle-range-count", "test", "oracle_range",
     [(CH, "count > live - first {", "count >= live - first {")], ["oracle mismatch"]),
    ("oracle-growth-floor", "test", "oracle_grow", [(CH, "MIN_GROWTH :: 4096", "MIN_GROWTH :: 4095")],
     ["oracle mismatch"]),
    ("oracle-saturation", "test", "oracle_sat_double_and_clamp",
     [(CH, "if c > max(int) / 2 {return max(int)}", "if c >= max(int) / 2 {return max(int)}")], ["oracle mismatch"]),
    # Lifecycle replay through the public production operations.
    ("replay-stale-live", "replay", "scenGrowth",
     [(ST, "\ts.live = 0\n\tlimit: int", "\tlimit: int")], ["field st.live"]),
    ("replay-release-old", "replay", "scenGrowth",
     [(ST, "\t\told->release()\n\t\thook_put()\n\t\ttrace(.Release, rawptr(old))\n", "\t\t_ = old\n")],
     ["field st.rel"]),
    ("replay-candidate-release", "replay", "scenFaults",
     [(ST, "\t\tb->release()\n\t\thook_put()\n\t\ttrace(.Release, rawptr(b))\n", "\t\t_ = b\n")], ["field st.rel"]),
    ("replay-destroy-release", "replay", "scenReinit",
     [(ST, "\t\ts.buffer->release()\n\t\thook_put()\n\t\ttrace(.Release, rawptr(s.buffer))\n", "\t\t_ = s.buffer\n")],
     ["field st.rel"]),
    # Dropping the real bind aborts inside Metal validation before the replay can report, so the
    # control removes only the observation of the bind: the replay must still see the missing effect.
    ("replay-missing-bind-event", "replay", "scenSpans",
     [(ST, "\ttrace(.Bind_Pipeline, rawptr(s.pipeline))\n", "")],
     ["field eff"]),
    ("replay-encoder-device", "replay", "scenSpans",
     [(ST, "if hook_encoder_device(enc->device()) != rawptr(s.device) {return .Wrong_Device}",
       "if false {return .Wrong_Device}")], ["field res"]),
]


def copy_files(root):
    return {str(p.relative_to(root)): sha256(p) for p in (root / "quad_store").rglob("*") if p.is_file()}


def build_baselines(h, traces):
    """One unmodified copy, one test binary and one replay binary for every control."""
    root = mutation_copy(h, "baseline")
    tests = build_tests(h, "control-build-baseline", "none", root / "quad_store", h.evidence / "bin" / "control-baseline")
    assert_copy_selected(tests.deps, root)
    replay = fresh(h.evidence / "bin" / "control-baseline-replay")
    dep = replay.with_suffix(".deps.json")
    h.run("control-build-replay-baseline",
          odin_cmd("build", root / "quad_store" / "replay", "none", replay, dep, [HOOKS]))
    assert_copy_selected(dep, root)
    return root, tests, replay


def control(h, case, kind, target, edits, needles, env_extra, traces, baseline):
    """The unchanged copy passes first with the same selection; then exactly one source mutation
    must fail that very selection with the named diagnostic (never a build error or crash)."""
    base_root, base_tests, base_replay = baseline
    root = mutation_copy(h, case)
    if copy_files(root) != copy_files(base_root):
        raise Gate(f"control {case}: the copy differs from the baseline copy")
    pkg = root / "quad_store"
    env = dict(h.env, **env_extra)
    env["QUAD_STORE_ACTUALS"] = str(h.evidence / "actuals" / f"control-{case}")
    Path(env["QUAD_STORE_ACTUALS"]).mkdir()
    if kind == "test":
        names = [f"{PKG_NAME}.{target}"]
        check_test_log(h.tests(f"control-{case}-baseline", base_tests, names, env=env), 1,
                       f"control-{case}-baseline")
        for rel, old, new in edits:
            apply_once(root, rel, old, new)
        mutant = build_tests(h, f"control-{case}-build-mutant", "none", pkg, h.evidence / "bin" / f"control-{case}")
        assert_copy_selected(mutant.deps, root)
        log = h.tests(f"control-{case}-mutant", mutant, names, env=env, expect_fail=True)
    else:
        trace = next(p for p in traces["directed"][0] if f"/{target}/" in p)
        h.run(f"control-{case}-baseline", [base_replay, trace])
        for rel, old, new in edits:
            apply_once(root, rel, old, new)
        exe = fresh(h.evidence / "bin" / f"control-{case}-replay")
        dep = exe.with_suffix(".deps.json")
        h.run(f"control-{case}-build-mutant", odin_cmd("build", pkg / "replay", "none", exe, dep, [HOOKS]))
        assert_copy_selected(dep, root)
        log = h.run(f"control-{case}-mutant", [exe, trace], expect_fail=True)
        if "FAILED trace" not in log:
            raise Gate(f"control {case}: the replay did not report the divergence")
    for needle in needles:
        if needle not in log:
            raise Gate(f"control {case}: expected diagnostic {needle!r} missing")
    return case


def gate_controls(h, manifest, oracle, traces):
    env_extra = {"QUAD_STORE_CASES": str(manifest), "QUAD_STORE_ORACLE": str(oracle)}
    baseline = build_baselines(h, traces)
    h.coverage["controls"] = check_runner.parallel(
        [(m[0], lambda m=m: control(h, *m, env_extra, traces, baseline)) for m in MUTANTS])
    if len(h.coverage["controls"]) != len(MUTANTS):
        raise Gate(f"expected {len(MUTANTS)} negative controls, ran {h.coverage['controls']}")
    # Corrupt one ITF result in a private copy; the unchanged copy replays first.
    base = next(p for p in traces["directed"][0] if "/scenSpans/" in p)
    cdir = h.evidence / "mut" / "itf-result"
    cdir.mkdir()
    shutil.copy(base, cdir / "unchanged.itf.json")
    h.run("control-itf-baseline", [h.replay_exe, cdir / "unchanged.itf.json"])
    data = json.loads(Path(base).read_text())
    idx = next(i for i, s in enumerate(data["states"]) if s["op"] == "encode" and itf_int(s["res"]) == 0)
    data["states"][idx]["res"] = 5
    (cdir / "mutated.itf.json").write_text(json.dumps(data))
    out = h.run("control-itf-mutant", [h.replay_exe, cdir / "mutated.itf.json"], expect_fail=True)
    if "field res" not in out:
        raise Gate("control itf-result: the replay did not name the divergent field")
    h.coverage["controls"].append("itf-result")


def main():
    h = None
    ok, error = False, None
    try:
        h = Harness()
        print(f"evidence: {h.evidence}", flush=True)
        pinned = {rel: sha256(REPO / rel) for rel in sorted(
            str(p.relative_to(REPO)) for p in (REPO / "quad_store").rglob("*")
            if p.is_file() and p.suffix in (".odin", ".metal", ".lean", ".qnt", ".py"))}
        gate_tools(h)
        check_hygiene(h)
        odin_root(h)
        _, (manifest, oracle, oracle_lines), traces = check_runner.parallel(
            [("builds", lambda: gate_normal_builds(h)), ("proof", lambda: gate_proof(h)),
             ("quint", lambda: gate_quint(h))])
        rows = gen_cases()
        gate_setup_tests(h)
        gate_tests_and_replay(h, manifest, oracle, oracle_lines, rows, traces)  # baseline must pass first
        gate_controls(h, manifest, oracle, traces)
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
