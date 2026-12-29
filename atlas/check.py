#!/usr/bin/env python3
"""Fail-closed verification gate for the Gekko atlas package.

Run from the repository root:

    mise exec -- python3 -B atlas/check.py

Gates, in order (every one must pass, a missing check is a failure):
  tools and source hygiene (reviewed imports, private/public surface, hooks default off, shader
  byte-identical to the frozen reference); the ordered input manifest (ATLAS_CASES); Lean proof,
  axiom audit, published audited olean and the executable oracle (strict JSON Lines, published as
  ATLAS_ORACLE only after validation); Quint typecheck, directed ITF traces (one `quint run
  --step` per scenario) and 32 random traces from `raven quint simulate`; per optimization mode
  (-o:none, -o:speed) with -vet, MTL_DEBUG_LAYER=1 and ODIN_TEST_FAIL_ON_BAD_MEMORY=true: normal
  package build, external consumer build and run, odin test (oracle comparison, real Metal
  readback, measured encoder counters) with a strict comparison of the actual rows against the
  oracle, replay of every directed and random trace; dependency closure (deps.py,
  -export-dependencies, otool -L, reverse edges, negative consumer compiles); a passing unmodified
  baseline and then the targeted mutation controls on private copies under .raven.

Evidence (complete logs, binaries, manifest, oracle, actuals, ITF traces, mutation copies and
manifest.json) stays in a unique `.raven/atlas.<id>/` directory printed at the start and again at
the end, including on failure. Scratch space lives under `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*`
and only that run directory is removed on exit. Nothing here writes to git or edits sources:
every mutation is applied to a private copy.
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
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG_NAME = "gekko_atlas"
HOOKS = "-define:ATLAS_TEST_HOOKS=true"
TEST_DEFINES = [
    HOOKS,
    "-define:ODIN_TEST_TRACK_MEMORY=true",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
    "-define:ODIN_TEST_THREADS=1",
]
RANDOM_TRACES = 32
RANDOM_STEPS = 40
RANDOM_SEED = 42
SYSTEM_PREFIXES = ("/System/Library/Frameworks/", "/usr/lib/")
# SHA-256 of the original pre-migration rich_paint shader.
REFERENCE_SHADER_SHA256 = "0762a445f3bb7435ac5d9bd0b04105bf2e73753b68b0a0173c2179e6a8d00419"

# scenario action -> the script value in lifecycle.qnt that drives it (parsed from the model).
SCENARIOS = {
    "scenInitCutoffs": "cutoffsScript",
    "scenCreateFaults": "createScript",
    "scenUsage": "usageScript",
    "scenDevices": "deviceScript",
    "scenDead": "deadScript",
    "scenCleanup": "cleanupScript",
    "scenReinit": "reinitScript",
    "scenMixed": "mixedScript",
}
PUBLIC_API = ["init", "destroy", "create", "release", "borrow_texture", "upload", "preflight", "emit_prepared"]
PRIVATE_NAMES = {
    "atlas/checks.odin": ["ATLAS_BATCH_CAP", "region_ok", "upload_check", "origin_ok", "draw_geometry",
                          "batch_flush", "Facts", "facts_ok", "target_native_ok"],
    "atlas/atlas.odin": ["Atlas_Constants", "ATLAS_SOURCE", "PREPARED_MARK", "flush", "emit", "alias",
                         "slot_check", "pipeline_check"],
}
REPLAY_OPS = {
    "init_p", "init_nil", "init_after", "create", "create_nil_desc", "create_nil_tex", "create_reject",
    "upload", "preflight", "release", "destroy", "set_rdev", "set_rdead", "set_edev",
}

# Reviewed direct imports per source file.
IMPORTS = {
    "atlas/checks.odin": set(),
    "atlas/hooks.odin": set(),
    "atlas/atlas.odin": {"../gpu", "../metal", "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "atlas/rig_test.odin": {"core:testing", "../gpu", "../metal", "core:sys/darwin/Foundation",
                            "vendor:darwin/Metal"},
    "atlas/oracle_test.odin": {"core:fmt", "core:os", "core:strconv", "core:strings", "core:testing"},
    "atlas/atlas_test.odin": {"core:fmt", "core:math", "core:mem", "core:slice", "core:testing", "core:time",
                              "../gpu", "../metal", "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "atlas/independent_test.odin": {"core:fmt", "core:math", "core:testing", "../metal",
                                    "core:sys/darwin/Foundation"},
    "atlas/review_test.odin": {"base:runtime", "core:fmt", "core:slice", "core:testing", "../gpu", "../metal",
                               "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "atlas/consumer/main.odin": {"core:fmt", "core:mem", "core:os", "..", "../../gpu", "../../metal",
                                 "core:sys/darwin/Foundation", "vendor:darwin/Metal"},
    "atlas/interleave/main.odin": {"core:fmt", "core:mem", "core:os", "..", "../../gpu", "../../metal",
                                   "../../paths", "../../text", "core:sys/darwin/Foundation",
                                   "vendor:darwin/Metal"},
    "atlas/replay/main.odin": {"core:fmt", "core:mem", "core:os", "../../gpu", "../../metal",
                               "../../vendor/raven/quint-odin", "..", "core:sys/darwin/Foundation",
                               "vendor:darwin/Metal"},
}
FORBIDDEN_IMPORT = re.compile(r"window|bridge|/ui\b|paths|text|images|surface|emaki|AppKit|CoreText|MetalKit", re.I)
# The interleave fixture is the only place that may import paths and text (never window, ui, bridge).
FORBIDDEN_INTERLEAVE_IMPORT = re.compile(r"window|bridge|/ui\b|images|surface|emaki|AppKit|CoreText|MetalKit", re.I)
CLOSURES = {
    "atlas": {"atlas", "gpu", "metal"},
    "test": {"atlas", "gpu", "metal"},
    "consumer": {"atlas", "atlas/consumer", "gpu", "metal"},
    "interleave": {"atlas", "atlas/interleave", "gpu", "metal", "paths", "text"},
    "replay": {"atlas", "atlas/replay", "gpu", "metal", "vendor/raven/quint-odin"},
}

# ---- manifest -----------------------------------------------------------------------------------
# Python only writes INPUTS. Every expected value comes from the audited Lean functions.
SUITES = {"upload": 7176, "draw": 153, "verify": 28, "target": 72, "flush": 25, "batch": 271}
BASE_ADDR = 1 << 40
I32_MIN, I32_MAX = -(2**31), 2**31 - 1
U64_MAX = 2**64 - 1


def xorshift32(s):
    s ^= (s << 13) & 0xFFFFFFFF
    s ^= s >> 17
    s ^= (s << 5) & 0xFFFFFFFF
    return s


def gen_cases():
    rows = []  # (kind, [ints])
    # upload: dw dh x y w h offset stride len hv base
    for w in (1, 2, 3):
        for h in (1, 2, 3):
            for off in range(4):
                for stride in (4, 8, 12, 16):
                    for ln in range(49):
                        rows.append(("upload", [16, 16, 0, 0, w, h, off, stride, ln, 1, BASE_ADDR]))
    for x in (0, 1, 16383, 16384, -1):
        for w in (0, 1, 16384, 16385):
            rows.append(("upload", [16384, 16384, x, 0, w, 1, 0, 65536, 1 << 20, 1, BASE_ADDR]))
    for y in (0, 1, 16383, 16384, -1):
        for h in (0, 1, 16384, 16385):
            rows.append(("upload", [16384, 16384, 0, y, 1, h, 0, 65536, 1 << 20, 1, BASE_ADDR]))
    for off in (-1, 0, 5):
        for stride in (8, 12, 13, 16, 65536, 65540):
            for dl in (-1, 0, 1):
                span = stride + 12
                rows.append(("upload", [16, 16, 0, 0, 3, 2, off, stride, max(0, off + span + dl), 1, BASE_ADDR]))
    for w in (1, 2, 3):
        span = 4 * w
        for delta in (-1, 0, 1, 2):
            rows.append(("upload", [16, 16, 0, 0, w, 1, 0, 4 * w, span, 1, (U64_MAX - span) + delta]))
    rows.append(("upload", [16, 16, 0, 0, 1, 1, 0, 4, 64, 0, BASE_ADDR]))
    rows.append(("upload", [16, 16, 0, 0, 1, 1, 0, 4, -1, 1, BASE_ADDR]))
    rows.append(("upload", [16, 16, 0, 0, 1, 1, 0, 4, 1 << 62, 1, BASE_ADDR]))
    rows.append(("upload", [16, 16, 0, 0, 1, 1, (1 << 62) - 4, 4, 1 << 62, 1, BASE_ADDR]))
    # Adjacent precedence conflicts: each row violates two guards at once, so only the first
    # failure in the documented order may be reported.
    rows.append(("upload", [16, 16, 0, 0, 1, 1, 0, 65538, 200, 1, BASE_ADDR]))  # misaligned and above the ceiling
    rows.append(("upload", [16, 16, 0, 0, 1, 2, 0, 65540, 4, 1, BASE_ADDR]))  # above the ceiling and short
    for off in (5, 8):  # nonzero offset at the exclusive address wrap: accepted, then one past
        for delta in (-1, 0, 1):
            rows.append(("upload", [16, 16, 0, 0, 1, 1, off, 4, off + 4, 1, (U64_MAX - off - 4) + delta]))
    rows.append(("upload", [16, 16, 0, 0, 1, 1, 0, 4, 3, 1, U64_MAX]))  # short slice and address wrap
    rows.append(("upload", [16, 16, 0, 0, 2, 2, 0, 8, 15, 1, U64_MAX]))  # one byte short and address wrap
    # draw: sw sh ax ay w h ox oy l t r b pw ph
    def draw(ax=0, ay=0, w=4, h=4, ox=1, oy=1, l=0, t=0, r=64, b=64):
        return ("draw", [16, 16, ax, ay, w, h, ox, oy, l, t, r, b, 64, 64])
    for ax in (0, 8, 12, 16, -1):
        for w in (0, 1, 4, 8, 16, 17):
            rows.append(draw(ax=ax, w=w))
    for ay in (0, 8, 12, 16, -1):
        for h in (0, 1, 4, 8, 16, 17):
            rows.append(draw(ay=ay, h=h))
    for l in (0, 10, 63, 64):
        for r in (0, 10, 11, 64, 65):
            rows.append(draw(l=l, r=r))
    for t in (0, 10, 63, 64):
        for b in (0, 10, 11, 64, 65):
            rows.append(draw(t=t, b=b))
    origins = [I32_MIN, I32_MIN + 62, I32_MIN + 63, I32_MIN + 64, -5, 0, 60, 64,
               I32_MAX - 4, I32_MAX - 3, I32_MAX - 2, I32_MAX]
    for ox in origins:
        for w in (1, 4):
            rows.append(draw(ox=ox, w=w))
    for oy in origins:
        for h in (1, 4):
            rows.append(draw(oy=oy, h=h))
    # Adjacent precedence conflicts between the region, scissor and origin groups.
    rows.append(draw(w=0, l=10, r=10))  # bad region and bad scissor
    rows.append(draw(w=0, ox=I32_MAX))  # bad region and origin overflow
    rows.append(draw(l=10, r=10, ox=I32_MAX))  # bad scissor and origin overflow
    rows.append(draw(ay=-1, t=64, b=64, oy=I32_MIN))  # all three at once
    rows.append(draw(w=17, r=65, ox=I32_MIN))  # region and scissor and wrapped origin
    # verify: devSame typ fmt w h rw rh depth levels samples arr rd unified storage fb
    def facts(unified, storage, **over):
        f = {"devSame": 1, "typ": 1, "fmt": 1, "w": 16, "h": 16, "rw": 16, "rh": 16, "depth": 1,
             "levels": 1, "samples": 1, "arr": 1, "rd": 1, "unified": unified, "storage": storage, "fb": 0}
        f.update(over)
        return ("verify", [f[k] for k in ("devSame", "typ", "fmt", "w", "h", "rw", "rh", "depth", "levels",
                                          "samples", "arr", "rd", "unified", "storage", "fb")])
    for unified in (0, 1):
        for storage in (0, 1, 2):
            rows.append(facts(unified, storage))
    flips = [{"devSame": 0}, {"typ": 0}, {"fmt": 0}, {"w": 17}, {"h": 15}, {"depth": 2}, {"levels": 2},
             {"samples": 2}, {"arr": 2}, {"rd": 0}, {"fb": 1}]
    for flip in flips:
        for unified in (0, 1):
            rows.append(facts(unified, 0 if unified else 1, **flip))
    # target: w h memoryless
    dims = (0, 1, 16383, 16384, 16385, 4294967296)
    for w in dims:
        for h in dims:
            for ml in (0, 1):
                rows.append(("target", [w, h, ml]))
    # flush: n cur next
    for n in (0, 1, 84, 85, 86):
        for cur, nxt in ((0, 0), (0, 1), (7, 7), (4294967295, 4294967295), (4294967295, 0)):
            rows.append(("flush", [n, cur, nxt]))
    # batch: n page0 sc0 page1 sc1 ... (scissor id 0 is the full target)
    def batch(recs):
        flat = [v for rec in recs for v in rec]
        return ("batch", [len(recs)] + flat)
    for n in (0, 1, 84, 85, 86, 170, 171, 200):
        rows.append(batch([(0, 0)] * n))
    rows.append(batch([(0, 0)] * 4 + [(1, 0)] * 4 + [(0, 0)] * 4))
    rows.append(batch([(0, 1)] * 20 + [(0, 2)] * 30 + [(0, 1)] * 1 + [(0, 3)] * 34))
    rows.append(batch([(0, 1)] * 100 + [(1, 1)] * 20))
    rows.append(batch([(i % 2, 0) for i in range(6)]))
    rows.append(batch([(0, 1)] * 85 + [(0, 1)] * 2 + [(0, 2)] * 3 + [(0, 2)] * 80))
    rows.append(batch([(0, i % 2) for i in range(8)]))
    rows.append(batch([(0, 0)] * 85 + [(1, 0)] * 85 + [(0, 0)] * 1))
    s = RANDOM_SEED
    for _ in range(256):
        s = xorshift32(s)
        n = s % 201
        page = sc = 0
        recs = []
        for _ in range(n):
            s = xorshift32(s)
            if s % 5 == 0:
                page = (s >> 8) % 3
            s = xorshift32(s)
            if s % 3 == 0:
                sc = (s >> 8) % 5
            recs.append((page, sc))
        rows.append(batch(recs))
    return rows


def write_manifest(path):
    rows = gen_cases()
    counts = {}
    lines = []
    for i, (kind, ints) in enumerate(rows):
        counts[kind] = counts.get(kind, 0) + 1
        lines.append(f"{i} {kind} " + " ".join(str(v) for v in ints))
    if counts != SUITES:
        raise Gate(f"manifest suite counts {counts} != fixed {SUITES}")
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
        self.evidence = Path(tempfile.mkdtemp(prefix="atlas.", dir=".raven")).resolve()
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


def check_hygiene(h):
    h.run("prepare-reference", [sys.executable, "-B", REPO / "bench/atlas/prepare.py",
                                h.evidence / "reference-atlas"])
    for rel, allowed in IMPORTS.items():
        got = imports_of((REPO / rel).read_text())
        if got != allowed:
            raise Gate(f"{rel}: imports {sorted(got)} differ from the reviewed set {sorted(allowed)}")
        forbidden = FORBIDDEN_INTERLEAVE_IMPORT if rel == "atlas/interleave/main.odin" else FORBIDDEN_IMPORT
        for imp in got:
            if forbidden.search(imp):
                raise Gate(f"{rel}: forbidden import {imp}")
    for rel in ("atlas/atlas.odin", "atlas/checks.odin", "atlas/hooks.odin"):
        if re.search(r"vendor/raven|\braven\b", (REPO / rel).read_text()) and rel != "atlas/hooks.odin":
            raise Gate(f"{rel}: production code must not reference Raven")
    tests = sorted((REPO / "atlas").glob("*_test.odin"))
    if not tests:
        raise Gate("no atlas/*_test.odin files")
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
    prod = (REPO / "atlas/atlas.odin").read_text()
    for name in PUBLIC_API:
        m = re.search(rf"^((?:@\([^\n]*\)\n)?){name} ::\s*proc", prod, re.M)
        if not m:
            raise Gate(f"public operation {name} is missing from atlas.odin")
        if "@(private" in m.group(1):
            raise Gate(f"{name} must be public")
    for rel, names in PRIVATE_NAMES.items():
        lines = (REPO / rel).read_text().split("\n")
        for name in names:
            idx = [i for i, line in enumerate(lines) if re.match(rf"{re.escape(name)} ::", line)]
            if len(idx) != 1 or not lines[idx[0] - 1].strip().startswith("@(private"):
                raise Gate(f"{name} must be one @(private) declaration in {rel}")
    for rel in ("atlas/atlas.odin", "atlas/checks.odin"):
        if "HOOKS" in (REPO / rel).read_text():
            raise Gate(f"{rel} must not branch on the hook switch; hooks.odin owns it")
    hooks = (REPO / "atlas/hooks.odin").read_text()
    if "#config(ATLAS_TEST_HOOKS, false)" not in hooks:
        raise Gate("the hook switch must default to false")
    for name in ("test_attach", "test_detach", "Test_Hooks", "test_arm_nil_at"):
        pos = hooks.find(f"{name} ::")
        when_pos = hooks.find("when HOOKS {")
        else_pos = hooks.find("} else {", when_pos)
        if pos < 0 or not (when_pos < pos < else_pos):
            raise Gate(f"{name} must live inside the `when HOOKS` branch of hooks.odin")
    if sha256(REPO / "atlas/atlas.metal") != REFERENCE_SHADER_SHA256:
        raise Gate("atlas.metal differs from the frozen reference shader")
    lean = strip_lean_comments((REPO / "atlas/Atlas.lean").read_text())
    for token in ("sorry", "axiom", "partial", "unsafe", "native_decide", "extern", "implemented_by", "csimp"):
        if re.search(rf"\b{token}\b", lean):
            raise Gate(f"atlas/Atlas.lean uses forbidden `{token}`")
    if re.search(r"\bdef main\b|IO\b", lean):
        raise Gate("atlas/Atlas.lean must stay pure (no main or IO)")
    driver = (REPO / "atlas/AtlasDriver.lean").read_text()
    if "import atlas.Atlas" not in driver:
        raise Gate("the driver must import atlas.Atlas")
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
    for i, ((kind, _), line) in enumerate(zip(rows, lines[:-1])):
        try:
            row = json.loads(line, object_pairs_hook=no_duplicate_keys)
        except ValueError as e:
            raise Gate(f"oracle row {i}: {e}")
        base = {"v", "id", "kind"}
        extra = {"upload": {"err", "span"}, "draw": {"err"}, "verify": {"ok"}, "target": {"ok"},
                 "flush": {"flush"}, "batch": {"events", "stats"}}[kind]
        if set(row) != base | extra or row["v"] != 1 or row["id"] != i or row["kind"] != kind \
                or not is_int(row["v"]) or not is_int(row["id"]):
            raise Gate(f"oracle row {i}: bad shape {line[:120]}")
        for key in extra - {"events", "stats"}:
            if not is_int(row[key]) or row[key] < 0:
                raise Gate(f"oracle row {i}: bad {key}")
        if "err" in row and row["err"] > 7:
            raise Gate(f"oracle row {i}: error code out of range")
        if kind == "batch":
            ev, st = row["events"], row["stats"]
            if not isinstance(ev, list) or not all(isinstance(e, list) and len(e) == 4 and all(is_int(x) for x in e)
                                                   for e in ev):
                raise Gate(f"oracle row {i}: bad events")
            if not isinstance(st, list) or len(st) != 10 or not all(is_int(x) and x >= 0 for x in st):
                raise Gate(f"oracle row {i}: bad stats")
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
    h.notes["device"] = h.run("device-info", ["system_profiler", "SPDisplaysDataType"]).strip()[:600]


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
    source = REPO / "atlas/Atlas.lean"
    driver_src = REPO / "atlas/AtlasDriver.lean"
    digests = {p: sha256(p) for p in (source, driver_src)}
    prove_env = dict(h.env, RAVEN_LEAN_OLEAN=str(disposable))
    out = h.run("lean-prove", [".raven/raven", "lean", "prove", "atlas/Atlas.lean"], env=prove_env)
    m = re.search(r"axiom audit ok: .*\((\d+) declarations, (\d+) theorems", out)
    if not m or int(m.group(2)) == 0:
        raise Gate("Lean axiom audit evidence missing or zero theorems")
    if re.search(r"(?i)\bwarning\b", out):
        raise Gate("Lean proof compiled with warnings")
    h.coverage["lean_theorems"] = int(m.group(2))
    env = dict(h.env, RAVEN_LEAN_OLEAN=str(olean), RAVEN_LEAN_SRC=".", LEAN_PATH=str(olean))
    h.run("lean-olean", [".raven/raven", "lean", "olean", "atlas/Atlas.lean"], env=env)
    if not (olean / "atlas" / "Atlas.olean").is_file():
        raise Gate("the audited atlas/Atlas.olean was not published")
    raw = lean_dir / "oracle.raw.jsonl"
    run_env = dict(env, ATLAS_CASES=str(manifest))
    h.run("lean-driver", ["lean", "-DwarningAsError=true", "--run", "atlas/AtlasDriver.lean"], env=run_env,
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
    expected_files = {"upload", "draw", "verify", "target", "flush", "batch"}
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
            if not is_int(i) or not 0 <= i < len(rows) or row.get("kind") != rows[i][0] or rows[i][0] != stem \
                    and not (stem in ("verify", "target") and rows[i][0] == stem):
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
    text = (REPO / "atlas/lifecycle.qnt").read_text()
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
    spec = "atlas/lifecycle.qnt"
    scripts = parse_scripts()
    h.run("quint-check", [".raven/raven", "quint", "check", spec])
    qdir = h.evidence / "quint"
    ddir = qdir / "directed"
    ddir.mkdir()
    directed, ops, results, cutoffs = [], set(), set(), set()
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
            if s["op"] in ("init_nil", "init_after"):
                cutoffs.add((s["op"], itf_int(s["arg"])))
    need_cutoffs = {(op, k) for op in ("init_nil", "init_after") for k in range(1, 8)}
    if cutoffs != need_cutoffs:
        raise Gate(f"directed traces miss acquisition cutoffs {sorted(need_cutoffs - cutoffs)}")
    if ops != REPLAY_OPS:
        raise Gate(f"directed traces cover ops {sorted(ops)}, need {sorted(REPLAY_OPS)}")
    if not {0, 1, 2, 3, 5, 6, 7} <= results:
        raise Gate(f"directed traces cover results {sorted(results)}")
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
    if len(rnd_ops) < 6:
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
            # a mutation copy reaches siblings through symlinks that resolve into the repository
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
        # (gpu, metal) although it never compiles them. Test files of the package being
        # built (atlas, consumer, replay) must never appear in a non-test closure.
        own = [t for t in test_files if str(Path(t).parent) not in ("gpu", "metal", "paths", "text", "vendor/raven/quint-odin")]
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


def check_otool(h, binary, label, allow_text=False):
    out = h.run(f"otool-{label}", ["otool", "-L", binary])
    libs = [line.split(" (")[0].strip() for line in out.splitlines()[1:] if line.startswith("\t")]
    bad = [lib for lib in libs if not lib.startswith(SYSTEM_PREFIXES)]
    if not libs or bad:
        raise Gate(f"{label}: dependency paths outside system locations: {bad}")
    banned = r"AppKit" if allow_text else r"AppKit|CoreText"
    if any(re.search(banned, lib) for lib in libs):
        raise Gate(f"{label}: links {banned}: {libs}")


def fresh(path):
    path = Path(path)
    for stale in (path, path.with_suffix(".deps.json")):
        if stale.exists():
            stale.unlink()
    return path


BANNER = re.compile(r"^.*\bMetal API Validation Enabled\s*$", re.M)


def without_banner(text):
    """MTL_DEBUG_LAYER=1 makes Metal print this benign banner; any other validation text still fails."""
    return BANNER.sub("", text)


def check_test_log(log, expected, label):
    m = re.search(r"Finished (\d+) tests?", log)
    if not m or int(m.group(1)) != expected or int(m.group(1)) == 0:
        raise Gate(f"{label}: expected {expected} executed tests, saw {m.group(0) if m else None}")
    if re.search(r"(?i)memory leak|bad free|incorrect free|failed assertion|validation|mtldebug|skipp", without_banner(log)):
        raise Gate(f"{label}: memory, validation or skip diagnostics in the log")
    if re.search(r"(?i)\b(was|were) not successful|test failed|tests failed", log):
        raise Gate(f"{label}: failing tests")


def gate_normal_builds(h):
    for mode in MODES:
        obj = fresh(h.evidence / "bin" / f"atlas-{mode}.o")
        dep = obj.with_suffix(".deps.json")
        h.run(f"normal-package-{mode}", odin_cmd("build", "atlas", mode, obj, dep, ["-build-mode:obj", "-no-entry-point"]),
              mode=mode)
        check_closure(h, dep, "atlas", f"atlas-{mode}")
        exe = fresh(h.evidence / "bin" / f"consumer-{mode}")
        dep = exe.with_suffix(".deps.json")
        h.run(f"consumer-build-{mode}", odin_cmd("build", "atlas/consumer", mode, exe, dep), mode=mode)
        check_closure(h, dep, "consumer", f"consumer-{mode}")
        check_otool(h, exe, f"consumer-{mode}")
        out = h.run(f"consumer-run-{mode}", [exe], mode=mode)
        drain_fault_controls(h, "consumer", [exe], mode)
        m = re.search(r"^CONSUMER ok=(\d) outstanding=(\d+) code=(\d+)$", out, re.M)
        if not m or m.group(1) != "1" or m.group(2) != "0" or m.group(3) != "0":
            raise Gate(f"consumer-{mode}: {m.group(0) if m else 'no CONSUMER line'}")
        if re.search(r"(?i)failed assertion|validation|mtldebug", without_banner(out)):
            raise Gate(f"consumer-{mode}: Metal validation diagnostics")
        # Interleave fixture: the only atlas package that may reach paths and text (never window/ui/bridge).
        exe = fresh(h.evidence / "bin" / f"interleave-{mode}")
        dep = exe.with_suffix(".deps.json")
        h.run(f"interleave-build-{mode}", odin_cmd("build", "atlas/interleave", mode, exe, dep), mode=mode)
        check_closure(h, dep, "interleave", f"interleave-{mode}")
        check_otool(h, exe, f"interleave-{mode}", allow_text=True)
        out = h.run(f"interleave-run-{mode}", [exe], mode=mode)
        drain_fault_controls(h, "interleave", [exe], mode)
        m = re.search(r"^INTERLEAVE ok=(\d) outstanding=(\d+) code=(\d+)$", out, re.M)
        if not m or m.group(1) != "1" or m.group(2) != "0" or m.group(3) != "0":
            raise Gate(f"interleave-{mode}: {m.group(0) if m else 'no INTERLEAVE line'}")
        if re.search(r"(?i)failed assertion|validation|mtldebug", without_banner(out)):
            raise Gate(f"interleave-{mode}: Metal validation diagnostics")
    out = h.run("deps-atlas-interleave", [sys.executable, "-B", DEPS, "atlas/interleave", "--require", "atlas",
                                          "--require", "paths", "--require", "text", "--require", "gpu",
                                          "--require", "metal", "--forbid", "window", "--forbid", "ui",
                                          "--forbid", "bridge"])
    printed = {line.strip() for line in out.splitlines() if line.strip()}
    if printed != CLOSURES["interleave"]:
        raise Gate(f"deps atlas/interleave: printed {sorted(printed)}")
    forbid =["--forbid", "window", "--forbid", "ui", "--forbid", "bridge", "--forbid", "paths", "--forbid", "text"]
    for entry, extra, want in (("atlas", [], {"atlas", "gpu", "metal"}),
                               ("atlas/consumer", ["--require", "atlas"],
                                {"atlas", "atlas/consumer", "gpu", "metal"})):
        out = h.run("deps-" + entry.replace("/", "-"),
                    [sys.executable, "-B", DEPS, entry, "--require", "gpu", "--require", "metal", *forbid, *extra])
        printed = {line.strip() for line in out.splitlines() if line.strip()}
        if printed != want:
            raise Gate(f"deps {entry}: printed {sorted(printed)} != {sorted(want)}")
        if "atlas" not in {line.strip() for line in out.splitlines()}:
            raise Gate(f"deps {entry}: the literal atlas line is missing")
    # Reverse edges: neither gpu nor metal may reach atlas.
    for pkg in ("gpu", "metal"):
        dep = fresh(h.evidence / "bin" / f"reverse-{pkg}.o").with_suffix(".deps.json")
        h.run(f"reverse-{pkg}", ["odin", "build", pkg, "-build-mode:obj", "-no-entry-point",
                                 f"-out:{h.evidence}/bin/reverse-{pkg}.o", "-export-dependencies:json",
                                 f"-export-dependencies-file:{dep}"])
        sources = json.loads(dep.read_text())["source_files"]
        if any("/atlas/" in os.path.realpath(s) for s in sources):
            raise Gate(f"{pkg} reaches atlas (reverse edge)")
    # Visibility negatives: private names and the disabled hook interface must not compile.
    for case, expr, needle in (
        ("constants", "x: a.Atlas_Constants", "Atlas_Constants"),
        ("batch-cap", "x := a.ATLAS_BATCH_CAP", "ATLAS_BATCH_CAP"),
        ("packing", "_ = a.upload_check(1, 1, 0, 0, 1, 1, 0, 4, 4, true, 0)", "upload_check"),
        ("flush", "_ = a.batch_flush(1, 0, 0)", "batch_flush"),
        ("hook", "a.test_attach(nil)", "test_attach"),
    ):
        d = h.evidence / "neg" / case
        d.mkdir()
        rel = os.path.relpath(REPO / "atlas", d)
        (d / "main.odin").write_text(f'package main\n\nimport a "{rel}"\n\nmain :: proc() {{\n\t{expr}\n}}\n')
        out = h.run(f"negative-{case}", ["odin", "build", d, "-vet", "-o:none", f"-out:{d}/bin"], expect_fail=True)
        errors = [line for line in out.splitlines() if "Error:" in line]
        if not errors or not any(needle in e for e in errors):
            raise Gate(f"negative {case}: no diagnostic naming {needle}")


def build_tests(h, label, mode, package="atlas", scratch=None):
    return h.build(label, package, test=True, mode=mode, defines=TEST_DEFINES, flags=["-vet"], scratch=scratch)


def tests_and_replay_mode(h, mode, manifest, oracle, oracle_lines, rows, traces):
    actuals = h.evidence / "actuals" / mode
    actuals.mkdir()
    env_extra = {"ATLAS_CASES": str(manifest), "ATLAS_ORACLE": str(oracle), "ATLAS_ACTUALS": str(actuals)}
    binary = build_tests(h, f"build-unit-{mode}", mode)
    log = h.tests(f"unit-{mode}", binary, count=h.test_count, env=dict(h.env, **env_extra))
    dep = binary.deps
    check_test_log(log, h.test_count, f"unit-{mode}")
    check_closure(h, dep, "test", f"test-{mode}", test_files_expected=True)
    compare_actuals(h, actuals, oracle_lines, rows, mode)
    h.coverage[f"tests_{mode}"] = h.test_count
    perf = re.findall(r"^PERF (\w+) records=(\d+) samples=(\d+) median_ns=(\d+) p95_ns=(\d+)$", log, re.M)
    if {p[0] for p in perf} != {"short", "long", "alternating", "multipage"}:
        raise Gate(f"unit-{mode}: performance fixtures missing from the log: {perf}")
    h.coverage[f"perf_{mode}"] = [{"fixture": p[0], "records": int(p[1]), "samples": int(p[2]),
                                   "median_ns": int(p[3]), "p95_ns": int(p[4])} for p in perf]
    exe = fresh(h.evidence / "bin" / f"replay-{mode}")
    dep = exe.with_suffix(".deps.json")
    h.run(f"replay-build-{mode}", odin_cmd("build", "atlas/replay", mode, exe, dep, [HOOKS]), mode=mode)
    check_closure(h, dep, "replay", f"replay-{mode}")
    check_otool(h, exe, f"replay-{mode}")
    for kind, (files, states) in traces.items():
        out = h.run(f"replay-{kind}-{mode}", [exe, *files], mode=mode, seed=RANDOM_SEED if kind == "random" else None)
        m = re.search(r"^REPLAY traces=(\d+) steps=(\d+)$", out, re.M)
        if not m or int(m.group(1)) != len(files) or int(m.group(2)) != states:
            raise Gate(f"replay-{kind}-{mode}: expected {len(files)} traces and {states} steps, "
                       f"got {m.group(0) if m else None}")
        if re.search(r"(?i)failed assertion|validation|mtldebug", without_banner(out)):
            raise Gate(f"replay-{kind}-{mode}: Metal validation diagnostics")
        h.coverage[f"replayed_{kind}_{mode}"] = states
        d = re.search(r"^REPLAY_DEVICES physical=(\d+) mode=(simulated|physical)$", out, re.M)
        if not d:
            raise Gate(f"replay-{kind}-{mode}: no REPLAY_DEVICES line")
        h.coverage[f"devices_physical_{mode}"] = int(d.group(1))
        h.coverage[f"device_tag_coverage_{mode}"] = d.group(2)  # simulated logical tags; physical not exercised
    replay_negatives(h, exe, traces["directed"][0], mode)
    drain_fault_controls(h, "replay-teardown", [exe, traces["directed"][0][0]], mode)


def gate_tests_and_replay(h, manifest, oracle, oracle_lines, rows, traces):
    odin_root(h)
    check_runner.parallel([(f"tests-{m}", lambda m=m: tests_and_replay_mode(
        h, m, manifest, oracle, oracle_lines, rows, traces)) for m in MODES])
    h.replay_exe = h.evidence / "bin" / "replay-none"


def replay_negatives(h, exe, directed_files, mode):
    base = next(p for p in directed_files if "/scenUsage/" in p)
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
    variant("bad-result", lambda d: d["states"][3].__setitem__("res", 4), "field res")
    variant("bad-balance", lambda d: d["states"][3]["st"].__setitem__("acq", 99), "field st.acq")
    bad = ndir / "malformed.itf.json"
    bad.write_text('{"states": [')
    h.run(f"replay-negative-malformed-{mode}", [exe, bad], mode=mode, expect_fail=True)


# ---- baseline and targeted mutation controls ----------------------------------------------------------

def mutation_copy(h, case):
    root = h.evidence / "mut" / case
    root.mkdir(parents=True)
    shutil.copytree(REPO / "atlas", root / "atlas", ignore=shutil.ignore_patterns("__pycache__", "*.olean"))
    for name in ("gpu", "metal", "paths", "text", "vendor"):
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
    atlas_sources = [Path(os.path.realpath(s)) for s in sources if "/atlas/" in os.path.realpath(s)]
    want = Path(os.path.realpath(root)) / "atlas"
    if not atlas_sources or not all(p.is_relative_to(want) for p in atlas_sources):
        raise Gate(f"compiler sources do not select the mutation copy under {root}")


MUTANTS = [
    ("upload-one-short", "test", "oracle_upload_tail",
     [("atlas/checks.odin", "if remaining < row || h - 1 > (remaining - row) / stride {",
       "if remaining < row || h - 1 > (remaining - row + 1) / stride {")], ["oracle mismatch"]),
    ("upload-offset", "test", "upload_interior_pixels",
     [("atlas/atlas.odin", "rawptr(uintptr(data) + uintptr(offset))", "rawptr(data)")], ["page texel"]),
    ("slot-device", "replay", "scenDevices",
     [("atlas/atlas.odin", "if t.device != p.device || tag_foreign_slot(p, t) {", "if false {")], ["field res"]),
    ("page-flush", "test", "events_aba",
     [("atlas/atlas.odin", "if batch_flush(n, page, d.page) {", "if n > 0 && n == ATLAS_BATCH_CAP {")], ["stats"]),
    ("flush-at-84", "test", "events_uniform_85",
     [("atlas/checks.odin", "(next != cur || n == ATLAS_BATCH_CAP)", "(next != cur || n == ATLAS_BATCH_CAP - 1)")],
     ["stats"]),
    ("mixed-base", "test", "events_mixed_20_30_1_34",
     [("atlas/atlas.odin", "base := i // the shader", "base := i - 1 if i > 0 else 0 // the shader")], ["draw 1 is"]),
    ("rebind-texture", "test", "events_cache_across_capacity",
     [("atlas/atlas.odin", "if r.bound_tex != tex {", "if true {")], ["stats"]),
    ("rebind-scissor", "test", "events_cache_across_capacity",
     [("atlas/atlas.odin", "if scissors[0] != r.bound_sc {", "if true {")], ["stats"]),
    ("omit-restore", "test", "pixels_quad_after_narrow",
     [("atlas/atlas.odin", "if run.bound_sc != full {", "if run.bound_sc != full && false {")], ["pixel ("]),
    ("shader-origin", "test", "pixels_negative_clip",
     [("atlas/atlas.metal", "- in.origin;", "- in.origin - int2(1, 0);")], ["pixel ("]),
    ("blend-dest", "test", "pixels_translucent_aba",
     [("atlas/atlas.odin", "att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)",
       "att->setDestinationRGBBlendFactor(.Zero)")], ["pixel ("]),
    # Independent controls: each fails a test whose expectation is derived without production code.
    ("uniform-miss", "test", "independent_event_replay",
     [("atlas/atlas.odin", "} else if d.scissor != scissors[0] {", "} else if false {")], ["drawn under"]),
    ("alias-check", "test", "preflight_rejections",
     [("atlas/atlas.odin", "if alias(slot.tex, target) {", "if alias(slot.tex, target) && false {")],
     ["source aliases the target"]),
    ("scissor-bound", "test", "preflight_rejections",
     [("atlas/checks.odin", "l < r && r <= tw", "l < r && true")], ["scissor past the target"]),
    ("upload-pitch", "test", "upload_interior_pixels",
     [("atlas/atlas.odin", "NS.UInteger(stride))", "NS.UInteger(4 * dst.w))")], ["page texel"]),
    ("blend-source", "test", "independent_translucent_partial_clip",
     [("atlas/atlas.odin", "att->setSourceRGBBlendFactor(.One)", "att->setSourceRGBBlendFactor(.SourceAlpha)")],
     ["pixel ("]),
    ("init-temp-release", "replay", "scenInitCutoffs",
     [("atlas/atlas.odin", "if a.lib != nil {", "if a.lib != nil && false {")], ["field st.rel"]),
]


def copy_files(root):
    return {str(p.relative_to(root)): sha256(p) for p in (root / "atlas").rglob("*") if p.is_file()}


def build_baselines(h, traces):
    """One unmodified copy, one test binary and one replay binary for every control."""
    root = mutation_copy(h, "baseline")
    tests = build_tests(h, "control-build-baseline", "none", root / "atlas", h.evidence / "bin" / "control-baseline")
    assert_copy_selected(tests.deps, root)
    replay = fresh(h.evidence / "bin" / "control-baseline-replay")
    dep = replay.with_suffix(".deps.json")
    h.run("control-build-replay-baseline",
          odin_cmd("build", root / "atlas" / "replay", "none", replay, dep, [HOOKS]))
    assert_copy_selected(dep, root)
    return root, tests, replay


def control(h, case, kind, target, edits, needles, env_extra, traces, baseline):
    """The unchanged copy passes first with the same selection; then exactly one source mutation
    must fail that very selection with the named diagnostic (never a build error or crash)."""
    base_root, base_tests, base_replay = baseline
    root = mutation_copy(h, case)
    if copy_files(root) != copy_files(base_root):
        raise Gate(f"control {case}: the copy differs from the baseline copy")
    pkg = root / "atlas"
    env = dict(h.env, **env_extra)
    env["ATLAS_ACTUALS"] = str(h.evidence / "actuals" / f"control-{case}")
    Path(env["ATLAS_ACTUALS"]).mkdir()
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
    env_extra = {"ATLAS_CASES": str(manifest), "ATLAS_ORACLE": str(oracle)}
    baseline = build_baselines(h, traces)
    h.coverage["controls"] = check_runner.parallel(
        [(m[0], lambda m=m: control(h, *m, env_extra, traces, baseline)) for m in MUTANTS])
    if len(h.coverage["controls"]) != len(MUTANTS):
        raise Gate(f"expected {len(MUTANTS)} negative controls, ran {h.coverage['controls']}")
    # Corrupt one ITF result in a private copy; the unchanged copy replays first.
    base = next(p for p in traces["directed"][0] if "/scenUsage/" in p)
    cdir = h.evidence / "mut" / "itf-result"
    cdir.mkdir()
    shutil.copy(base, cdir / "unchanged.itf.json")
    h.run("control-itf-baseline", [h.replay_exe, cdir / "unchanged.itf.json"])
    data = json.loads(Path(base).read_text())
    idx = next(i for i, s in enumerate(data["states"]) if s["op"] == "upload" and itf_int(s["res"]) == 0)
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
            str(p.relative_to(REPO)) for p in (REPO / "atlas").rglob("*")
            if p.is_file() and p.suffix in (".odin", ".metal", ".lean", ".qnt", ".py"))}
        gate_tools(h)
        check_hygiene(h)
        odin_root(h)
        _, (manifest, oracle, oracle_lines), traces = check_runner.parallel(
            [("builds", lambda: gate_normal_builds(h)), ("proof", lambda: gate_proof(h)),
             ("quint", lambda: gate_quint(h))])
        rows = gen_cases()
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
