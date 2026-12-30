#!/usr/bin/env python3
"""Fail-closed, foreground verification runner for pixel_buffer.

Run from the repository root:  python3 -B pixel_buffer/check.py [--no-mutation]

Every stage logs argv, cwd, wall time, exit status, log path, counts and checksums to
`manifest.json` and `check.log` in `pixel-buffer-<stamp>-<pid>` under Raven home.
The same lines go to stdout. The coordinator redirects stdout to `pixel-buffer-check.log` in Raven home
itself, so this script never opens, truncates or appends that file. Missing, skipped or
timed-out stages fail the run. Standard library only. Nothing here writes outside Raven home and
the private scratch root from scripts/odin_paths.py.

Stages: 1 static scan and host facts, 2 odin vet/test (debug + speed, leak checks, Metal
validation evidence), 3 dependency closures, otool allowlists and visibility probes, 4 Lean proof
and Lean/Odin vector comparison against an independent Python oracle, 5 Quint check/test/run and
strict ITF replay, 6 consumer + probe (each selected mode), 7 benchmark, 8 mutation controls,
9 manifest reconciliation.
"""
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent.parent
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "pixel_buffer"))
import check_modes  # noqa: E402
import gate_verdicts  # noqa: E402
import inventory  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
PKG = "pixel_buffer"
SEED = 20261216
U64 = 2**64 - 1
BGRA = 0x42475241
STAGES = ["static", "odin-test", "deps", "lean", "quint", "consumer", "bench", "mutation"]
MODES = dict(check_modes.select(("debug", ["-debug"]), ("speed", ["-o:speed"])))
NATIVE_ENV = {"MTL_DEBUG_LAYER": "1"}

REQUIRED_TESTS = {
    PKG: ["test_init_destroy_and_fault_prefixes", "test_direct_import_draw_retire",
          "test_unsubmitted_frame_and_cancel", "test_copy_policy_and_padding",
          "test_rejections_preserve_state", "test_acquire_faults_roll_back",
          "test_direct_lease_identity", "test_owner_ids_and_wrong_pool", "test_wrong_thread_rejected",
          "test_nested_busy_inside_cv_release_callback", "test_non_bgra_formats_rejected",
          "test_init_allocator_failure_and_ledger", "test_target_aliasing_rules",
          "test_draw_rejections_preserve_target_and_slot", "test_encoder_device_mismatch_ends_once",
          "test_metal_validation_classes", "test_region_real_orientations_and_retry"],
    PKG + "/decisions": ["test_region_transaction", "test_region_all_orientations_and_clip_invariance",
                          "test_layout_exact_span_boundary", "test_layout_precedence_and_failure_zero",
                         "test_layout_overflow_and_pitch", "test_layout_copy_rules",
                         "test_slot_scan_wide_capacity", "test_generation_saturation_and_exhaustion",
                         "test_failed_init_burns_epoch", "test_ledger_through_lifecycle",
                         "test_bound_cancel_requires_not_enqueued", "test_rejection_precedence",
                         "test_layout_matches_wide_oracle", "test_seeded_walk_preserves_contracts"],
}


def _alpha_cases():
    out = {}
    for path in ("direct", "copy"):
        for a in (0, 128, 255):
            for mode in ("Straight", "Premultiplied"):
                out[f"alpha_{path}_{a}_{mode}"] = f"alpha_{path}_{a}_{mode}"
    return out


# Category -> one concrete case name printed by consumer/main.odin that must report PASS.
CONSUMER_CASES = {
    "exact": "direct_pixels_exact", "padded": "direct_padded_source",
    "scaling": "nonsquare_scale_bilinear", "copy-scaling": "copy_nonsquare_scale_bilinear",
    "alpha-zero": "alpha_zero_straight_preserves_target", "copy-alpha-zero": "copy_alpha_zero_straight_preserves_target",
    "copy": "copy_path_and_pixels", "copy-optin": "copy_requires_opt_in",
    "lifetime": "lifetime_reverse_retirement", "stale": "lifetime_stale_ticket",
    "unsubmitted": "unsubmitted_frame_cancel", "negative": "reject_planar_420",
    "non-bgra": "reject_nonplanar_non_bgra", "bad-alpha-ready": "reject_bad_alpha",
    "owner": "reject_wrong_owner_ticket", "pressure": "cache_pressure_60_frames",
    "allocator": "odin_allocator_clean", "teardown": "teardown_status", **_alpha_cases(),
}
MEM_STAGES = ("before", "during", "after_drain", "after_destroy")
DIRECTED = ["pressureTest", "failedImportTest", "readyCancelTest", "terminalErrorTest",
            "fastTerminalTest", "epochGapTest", "exhaustionTest", "saturationTest"]
# Every one of these edge counters must be nonzero in the directed set and in the random set.
EDGE_NAMES = ["submit", "reuse", "import_fail", "full", "pending", "completed", "gpu_error", "abandoned",
              "ready_cancel", "stale", "owner", "duplicate"]

# Exact repository directory closures (deps.py output) per entry, and subtrees that must be absent.
HEADLESS_FORBID = ["gpu", "metal", "gputest", "window", "ui"]
CLOSURES = {
    "decisions": (PKG + "/decisions", {PKG + "/decisions"}, HEADLESS_FORBID),
    "pixel_buffer": (PKG, {"gpu", "metal", PKG, PKG + "/decisions"},
                     ["gputest", "window", "ui", PKG + "/replay", PKG + "/vectors", PKG + "/consumer", PKG + "/probe"]),
    "probe": (PKG + "/probe", {"gpu", "metal", PKG, PKG + "/decisions", PKG + "/probe"}, ["gputest", "window", "ui"]),
    "consumer": (PKG + "/consumer", {"gpu", "gputest", "gputest/lifecycle", "metal", PKG, PKG + "/decisions",
                                     PKG + "/consumer"}, ["window", "ui", PKG + "/replay"]),
    "vectors": (PKG + "/vectors", {PKG + "/decisions", PKG + "/vectors"}, HEADLESS_FORBID),
    "replay": (PKG + "/replay", {PKG + "/decisions", PKG + "/replay", "vendor/raven/quint-odin"}, HEADLESS_FORBID),
}
# The eight allowed linked libraries. Frameworks are matched by exact name, never by prefix, so
# AVFoundation, CoreMedia, AppKit, MetalKit and QuartzCore are all rejected.
ALLOWED_FRAMEWORKS = ("Metal", "Foundation", "CoreGraphics", "CoreFoundation", "CoreVideo", "IOSurface")
ALLOWED_SYSTEM_LIBS = ("/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib")
FRAMEWORK_RE = re.compile(r"^/System/Library/Frameworks/(\w+)\.framework/Versions/[A-Z]/\1$")
REQUIRED_NATIVE_FRAMEWORKS = {"Metal", "CoreVideo", "IOSurface", "CoreFoundation"}
# Private names that must not be reachable through the public package.
PRIVATE_NAMES = ["CVPixelBufferGetWidth", "CFRelease", "CVMetalTextureCacheCreate", "IOSurfaceGetID",
                 "Native", "Lease", "Fault_Plan", "faults", "make_pipelines", "SHADER_SOURCE", "totals",
                 "native_of", "enter", "import_direct", "observe_layout", "draw_impl", "Region_Uniforms", "observe_draw"]
VALIDATION_DIAG = re.compile(
    r"failed assertion|validation (?:error|failure|warning)|\[MTLDebug\w+ [A-Za-z:]+\]|"
    r"MTLDebug\w*[ :].*(?:error|invalid|violat)", re.I)


class Fail(Exception):
    pass


def fail(msg):
    raise Fail(msg)


class Run:
    def __init__(self):
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.art = raven_output.home() / f"pixel-buffer-{stamp}-{os.getpid()}"
        self.art.mkdir(parents=True)
        # This script's own log lives in the artifact directory. The coordinator's
        # The index pixel-buffer-check.log is written only by the coordinator.
        self.logfile = self.art / "check.log"
        self.logfile.write_text("")
        self.commands = []
        self.done = []
        self.shared = {}
        self.manifest_extra = {}
        root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True,
                              capture_output=True)
        if root.returncode or not root.stdout.strip():
            fail("scripts/odin_paths.py failed")
        Path(root.stdout.strip()).mkdir(parents=True, exist_ok=True)
        self.tmp = Path(subprocess.run(["mktemp", "-d", root.stdout.strip() + "/run.XXXXXXXX"], text=True,
                                       capture_output=True, check=True).stdout.strip())
        self.env = dict(os.environ, TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))

    def log(self, line):
        print(line, flush=True)
        with open(self.logfile, "a") as f:
            f.write(line + "\n")

    def close(self):
        shutil.rmtree(self.tmp, ignore_errors=True)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def run_cmd(run, label, argv, timeout=1200, env=None, ok=(0,), cwd=ROOT):
    log = run.art / f"{label}.log"
    t0 = time.time()
    try:
        p = subprocess.run([str(a) for a in argv], cwd=cwd, env={**run.env, **(env or {})}, text=True,
                           capture_output=True, timeout=timeout)
        code, text = p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        code, text = -9, "TIMEOUT"
    log.write_text(text)
    run.commands.append({"label": label, "argv": [str(a) for a in argv], "cwd": str(cwd), "exit": code,
                         "seconds": round(time.time() - t0, 2), "log": str(log)})
    run.log(f"[{label}] exit={code} {time.time() - t0:.1f}s log={log}")
    if code not in ok:
        tail = "\n".join(text.splitlines()[-25:])
        fail(f"{label} exited {code}\n{tail}")
    return code, text, log


def validation_evidence(run, label, text, require=True):
    """Reject Metal validation diagnostics and require MTLDebug* runtime class evidence."""
    hits = [l for l in text.splitlines() if VALIDATION_DIAG.search(l)]
    if hits:
        fail(f"{label}: Metal validation diagnostics:\n" + "\n".join(hits[:10]))
    lines = re.findall(r"^VALIDATION device_class=(\S+) command_class=(\S+)", text, re.M)
    if require:
        if not lines:
            fail(f"{label}: no VALIDATION class evidence line")
        if not any("MTLDebug" in dev for dev, _ in lines):
            fail(f"{label}: Metal validation is not active, device classes: {lines}")
    run.manifest_extra.setdefault("validation", {})[label] = lines
    run.log(f"validation {label}: classes={lines}")


# ---- stage 1: static -----------------------------------------------------------------------

def static(run):
    for path in sorted((ROOT / PKG).rglob("*.odin")):
        text = path.read_text()
        if "//+build" in text and "darwin" not in text:
            fail(f"{path}: non-darwin build tag")
    for pkg, names in REQUIRED_TESTS.items():
        text = "".join(p.read_text() for p in (ROOT / pkg).glob("*_test.odin"))
        for n in names:
            if not re.search(rf"^{n} :: proc\(t: \^testing\.T\)", text, re.M):
                fail(f"required test {n} missing from {pkg}")
    lean = (ROOT / PKG / "Decisions.lean").read_text()
    if re.search(r"\bsorry\b|\baxiom\b|\bnative_decide\b", lean):
        fail("Decisions.lean uses sorry/axiom/native_decide")
    run.manifest_extra["hashes"] = {str(p.relative_to(ROOT)): sha(p) for p in sorted((ROOT / PKG).rglob("*"))
                                    if p.is_file() and "." in p.name and p.suffix != ".log"}
    for label, argv in (("odin-version", ["odin", "version"]), ("lean-version", ["mise", "exec", "--", "lean", "--version"]),
                        ("quint-version", ["mise", "exec", "--", "quint", "--version"]),
                        ("sdk", ["xcrun", "--show-sdk-version"]),
                        ("host-model", ["sysctl", "-n", "hw.model"]),
                        ("os-version", ["sw_vers", "-productVersion"]),
                        ("submodules", ["git", "submodule", "status"])):
        _, text, _ = run_cmd(run, label, argv)
        run.manifest_extra.setdefault("versions", {})[label] = text.strip()
        if label == "odin-version" and "dev-2026-12" not in text:
            fail(f"expected Odin dev-2026-12, got {text.strip()}")
    run.manifest_extra["environment"] = {k: os.environ.get(k) for k in ("MTL_DEBUG_LAYER", "ODIN_BUILD_ROOT", "HOME")}
    run.manifest_extra["environment"]["native_env"] = NATIVE_ENV


# ---- stage 2: odin vet/test ----------------------------------------------------------------

def odin_test(run):
    for opt, extra in MODES.items():
        for pkg in (PKG + "/decisions", PKG):
            label = f"test-{pkg.replace('/', '-')}-{opt}"
            out = run.art / label
            odin, names = inventory.functional_tests(ROOT, pkg)
            missing = sorted(set(REQUIRED_TESTS[pkg]) - set(names))
            if missing:
                fail(f"{label}: required tests are not functional tests: {missing}")
            _, text, _ = run_cmd(run, label, [
                "odin", "test", pkg, "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                f"-out:{out}", *extra, "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_FANCY=false", "-define:ODIN_TEST_TRACK_MEMORY=true",
                "--", inventory.selection(odin, names)],
                env=NATIVE_ENV, timeout=1800)
            if re.search(r"leaked|bad free|incorrect free", text, re.I):
                fail(f"{label}: allocation leak or bad free reported")
            # The success sentence and a count equal to the selection read from the sources: a
            # name the binary does not know, a dropped test and a benchmark are all refused.
            try:
                gate_verdicts.tests_ran(text, names)
            except gate_verdicts.Reject as error:
                fail(f"{label}: {error}")
            if not inventory.completed(text, names) or re.search(r"\b\d+ tests? failed\b", text):
                fail(f"{label}: no success sentence")
            if inventory.BENCHMARK_OUTPUT.search(text):
                fail(f"{label}: a benchmark ran in the ordinary selection")
            if pkg == PKG:
                validation_evidence(run, label, text)
            run.manifest_extra.setdefault("test_counts", {})[label] = len(names)


# ---- stage 3: deps -------------------------------------------------------------------------

def closure(run, label, entry, expected, forbid):
    argv = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py", entry,
            "--collection", "gekko=.", "--forbid-tests-under", "."]
    for d in sorted(expected):
        argv += ["--require", d]
    for d in forbid:
        argv += ["--forbid", d]
    _, text, _ = run_cmd(run, label, argv)
    got = {l.strip() for l in text.splitlines() if l.strip() and (ROOT / l.strip()).is_dir()}
    if got != expected:
        fail(f"{label}: closure {sorted(got)} != exact expected {sorted(expected)}")
    run.manifest_extra.setdefault("closures", {})[label] = sorted(got)


def otool_check(run, name, mode, binary):
    _, text, _ = run_cmd(run, f"otool-{name}-{mode}", ["otool", "-L", binary])
    libs = [l.split(" (")[0].strip() for l in text.splitlines()[1:] if l.strip()]
    frameworks = set()
    for lib in libs:
        m = FRAMEWORK_RE.match(lib)
        if m and m.group(1) in ALLOWED_FRAMEWORKS:
            frameworks.add(m.group(1))
        elif lib not in ALLOWED_SYSTEM_LIBS:
            fail(f"{name}-{mode} links a library outside the allowed eight: {lib}")
    if name in ("vectors", "replay"):
        if libs != ["/usr/lib/libSystem.B.dylib"]:
            fail(f"{name}-{mode} must link only libSystem.B.dylib, links {libs}")
    elif not REQUIRED_NATIVE_FRAMEWORKS <= frameworks:
        fail(f"{name}-{mode} lacks expected frameworks, links {libs}")
    run.manifest_extra.setdefault("otool", {})[f"{name}-{mode}"] = libs


def deps(run):
    for label, (entry, expected, forbid) in CLOSURES.items():
        closure(run, f"deps-{label}", entry, expected, forbid)
    bins = run.manifest_extra.setdefault("binaries", {})
    for name in ("probe", "consumer", "vectors", "replay"):
        for mode, flags in MODES.items():
            out = run.art / f"bin-{name}-{mode}"
            run_cmd(run, f"build-{name}-{mode}", ["odin", "build", f"{PKG}/{name}", "-collection:gekko=.", "-vet",
                                                  "-strict-style", "-warnings-as-errors", *flags, f"-out:{out}"],
                    timeout=1800)
            otool_check(run, name, mode, out)
            bins[f"{name}-{mode}"] = sha(out)
    # Visibility. A passing public access in the same harness must compile first, then every private
    # name (C symbol and Odin declaration alike) must be rejected with a diagnostic naming it.
    positive = run.art / "visibility-positive"
    positive.mkdir()
    (positive / "main.odin").write_text(
        'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() { _ = pb.Status.Ok; _ = pb.Policy.Direct_Only }\n')
    run_cmd(run, "visibility-positive", ["odin", "check", positive, "-collection:gekko=.", "-no-entry-point"])
    for sym in PRIVATE_NAMES:
        probe = run.art / f"negative-{sym}"
        probe.mkdir()
        (probe / "main.odin").write_text(
            f'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() {{ _ = pb.{sym} }}\n')
        code, text, _ = run_cmd(run, f"negative-visibility-{sym}",
                                ["odin", "check", probe, "-collection:gekko=.", "-no-entry-point"], ok=(0, 1))
        if code == 0:
            fail(f"negative probe compiled: private name {sym} leaked through the public package")
        if sym not in text:
            fail(f"negative probe for {sym} failed for an unrelated reason:\n{text[-400:]}")


# ---- stage 4: Lean and vectors -------------------------------------------------------------

def layout_oracle(k, mutate_span=False):
    """Independent re-derivation of plan_layout from design.md, with Python big integers.
    `mutate_span` models the layout-span mutation (size + 1 < span) for the predicted divergence."""
    fourcc, planar, planes, w, h, ext, pitch, size, surface, policy = k
    if policy > 1:
        return (4, 0, 0, 0, 0)
    if fourcc != BGRA or planar or planes:
        return (5, 0, 0, 0, 0)
    if not (1 <= w <= 16384 and 1 <= h <= 16384):
        return (6, 0, 0, 0, 0)
    if ext:
        return (7, 0, 0, 0, 0)
    row = 4 * w
    if pitch < row:
        return (7, 0, 0, 0, 0)
    span = (h - 1) * pitch + row
    if pitch > 2**63 - 1 or span > 2**63 - 1:
        return (8, 0, 0, 0, 0)
    if (((size + 1) & U64) if mutate_span else size) < span:
        return (7, 0, 0, 0, 0)
    if surface:
        path = 1
    elif policy == 0:
        return (9, 0, 0, 0, 0)
    elif pitch > 65536 or pitch % 4:
        return (7, 0, 0, 0, 0)
    else:
        path = 2
    return (0, path, row, row * h, span)


T_FIELDS = ["op", "ident", "reent", "owner", "last", "cap", "capArg", "ready", "failAt", "srcNil", "layStatus",
            "layPath", "afail", "part", "dfail", "cmd", "tOwner", "tGen", "tSlot", "p0", "g0", "a0", "p1", "g1", "a1"]
T_DEFAULT = dict(op=0, ident=0, reent=0, owner=1, last=1, cap=2, capArg=1, ready=1, failAt=0, srcNil=0,
                 layStatus=0, layPath=1, afail=0, part=0, dfail=0, cmd=0, tOwner=1, tGen=1, tSlot=0,
                 p0=0, g0=1, a0=0, p1=0, g1=0, a1=0)


def tkey(**kw):
    d = dict(T_DEFAULT, **kw)
    if "a0" not in kw:
        d["a0"] = 1 if d["p0"] else 0
    if "a1" not in kw:
        d["a1"] = 1 if d["p1"] else 0
    return ("T", [int(d[f]) for f in T_FIELDS])


def gen_keys(rng):
    keys = []
    axis = [0, 1, 2, 3, 16383, 16384, 16385, U64]
    heights = (0, 1, 2, 16384, 16385, U64)
    for w in axis:
        for h in heights:
            for dp in (-1, 0, 1, 4, 3):
                pitch = min(U64, max(0, 4 * w + dp))
                span = (h - 1) * pitch + 4 * w if h else 0
                for ds in (-1, 0, 1):
                    size = min(U64, max(0, span + ds))
                    for surface in (0, 1):
                        for pol in (0, 1):
                            keys.append(("L", [BGRA, 0, 0, w, h, 0, pitch, size, surface, pol]))
    # Pitch boundaries around row, 65536 and the signed limit L = 2^63 - 1.
    for w, h in ((4, 2), (3, 2), (1, 1), (16384, 1), (16384, 2)):
        row = 4 * w
        for pitch in (row - 1, row, row + 1, 65535, 65536, 65537, 65540, 2**63 - 1, 2**63):
            pitch = min(U64, max(0, pitch))
            span = (h - 1) * pitch + row
            for size in (span - 1, span, span + 1, 200000):
                size = min(U64, max(0, size))
                for surface in (0, 1):
                    for pol in (0, 1):
                        keys.append(("L", [BGRA, 0, 0, w, h, 0, pitch, size, surface, pol]))
    keys += [("L", [BGRA, 0, 0, 4, 2, 1, 16, 32, 1, 0]), ("L", [BGRA, 1, 0, 4, 2, 0, 16, 32, 1, 0]),
             ("L", [BGRA, 0, 1, 4, 2, 0, 16, 32, 1, 0]), ("L", [BGRA + 1, 0, 0, 4, 2, 0, 16, 32, 1, 0]),
             ("L", [BGRA, 0, 0, 4, 2, 0, 16, 32, 1, 2]), ("L", [BGRA, 0, 0, 16384, 16384, 0, 2**63, U64, 1, 1]),
             ("L", [BGRA, 0, 0, 16384, 16384, 0, 2**63 - 1, U64, 1, 1]),
             ("L", [BGRA, 0, 0, 4, 2, 0, 65540, 200000, 0, 1]), ("L", [BGRA, 0, 0, 4, 2, 0, 65536, 200000, 0, 1]),
             ("L", [BGRA, 0, 0, 4, 2, 0, 65537, 200000, 0, 1]), ("L", [BGRA, 0, 0, 3, 2, 0, 16, 27, 0, 0]),
             ("L", [BGRA, 0, 0, 3, 2, 0, 16, 28, 0, 0])]
    # Systematic transition cross products (pool of capacity 2, owner 1, epoch 1).
    tickets = [dict(), dict(tOwner=7), dict(tGen=2), dict(tSlot=5)]
    for op in range(6):
        for p0 in range(4):
            for tk in tickets:
                for dfail in range(6):
                    for cmd in range(5):
                        keys.append(tkey(op=op, p0=p0, dfail=dfail, cmd=cmd, **tk))
    for afail in range(6):
        for part in (0, 1):
            for lay in (0, 4, 5, 6, 7, 8, 9):
                for lp in (1, 2):
                    for p0, p1 in ((0, 0), (1, 0), (1, 1), (0, 1)):
                        keys.append(tkey(op=2, afail=afail, part=part, layStatus=lay, layPath=lp, p0=p0, p1=p1,
                                         g1=1 if p1 else 0))
    for gens in ((U64, U64 - 1), (U64 - 1, U64), (U64, U64), (U64 - 1, U64 - 1)):
        for p0, p1 in ((0, 0), (1, 0), (0, 1)):
            for op in (2, 4, 5):
                keys.append(tkey(op=op, owner=3, last=3, p0=p0, p1=p1, g0=gens[0], g1=gens[1], tOwner=3,
                                 tGen=gens[0] if op != 2 else 0, srcNil=0))
    for fail_at in (0, 1, 2, 3, 4, 5, 6, 7, 255):
        for ready in (0, 1):
            for cap_arg in (0, 1, 2, 16, 17):
                for last in (0, 1, U64 - 1, U64):
                    for owner in (0, 1):
                        if owner and last < 1:
                            continue
                        keys.append(tkey(op=0, failAt=fail_at, ready=ready, capArg=cap_arg, last=last, owner=owner,
                                         cap=2 if owner else 0, g0=0, g1=0, tOwner=0, tGen=0))
    # Closed pools reject every operation except init and destroy.
    for op in (2, 3, 4, 5):
        keys.append(tkey(op=op, owner=0, cap=0, last=1, g0=0, tOwner=0, tGen=0))
    for owner in (0, 1):
        for p0 in range(4):
            for p1 in range(4):
                keys.append(tkey(op=1, owner=owner, cap=2 if owner else 0, p0=p0 if owner else 0,
                                 p1=p1 if owner else 0, g1=1 if (p1 and owner) else 0))
    # Random reachable-shaped states: a closed pool has capacity 0 and vacant slots.
    for _ in range(6000):
        op = rng.randrange(6)
        owner = rng.choice([0, 1, 2, 7])
        cap = 0 if owner == 0 else rng.choice([1, 2])
        slots = []
        for i in range(2):
            if i >= cap:
                slots += [0, 0, 0]
            else:
                slots += [rng.choice([0, 1, 2, 3]), rng.choice([0, 1, 2, U64 - 1, U64]), rng.choice([0, 1, 2])]
        keys.append(("T", [op, rng.random() < .1, rng.random() < .1, owner,
                           rng.choice([0, 1, 2, U64 - 1, U64]), cap, rng.choice([0, 1, 2, 3, 17]),
                           rng.random() < .85, rng.choice([0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 255]), rng.random() < .1,
                           rng.choice([0, 0, 0, 4, 5, 6, 7, 8, 9]), rng.choice([0, 1, 2]), rng.choice([0, 0, 1, 2, 3, 4, 5]),
                           rng.random() < .3, rng.choice([0, 0, 1, 2, 3, 4, 5]), rng.choice([0, 1, 2, 3, 4]),
                           rng.choice([0, 1, 2, 7]), rng.choice([0, 1, 2, 3, U64]), rng.choice([0, 1, 2, 3])] + slots))
    # Deduplicate, preserving order: a vector set with repeated keys would overstate coverage.
    seen, unique = set(), []
    for tag, cells in keys:
        ident = (tag, tuple(int(c) for c in cells))
        if ident not in seen:
            seen.add(ident)
            unique.append((tag, [int(c) for c in cells]))
    return unique


def key_coverage(keys):
    """The key set itself must contain the axes the design requires."""
    ts = [c for t, c in keys if t == "T"]
    ls = [c for t, c in keys if t == "L"]
    need = {
        "dfail=5": any(c[14] == 5 for c in ts), "cmd=3": any(c[15] == 3 for c in ts), "cmd=4": any(c[15] == 4 for c in ts),
        "u64-max width": any(c[3] == U64 for c in ls), "u64-max height": any(c[4] == U64 for c in ls),
        "u64-max pitch": any(c[6] == U64 for c in ls), "pitch=65537": any(c[6] == 65537 for c in ls),
        "pitch=L": any(c[6] == 2**63 - 1 for c in ls), "pitch=L+1": any(c[6] == 2**63 for c in ls),
        "gen=max": any(c[20] == U64 or c[23] == U64 for c in ts), "epoch=max": any(c[4] == U64 for c in ts),
        "failAt=6": any(c[8] == 6 for c in ts), "failAt=7": any(c[8] == 7 for c in ts),
        "spec example w3h2p16s28": [BGRA, 0, 0, 3, 2, 0, 16, 28, 0, 0] in ls,
    }
    missing = [k for k, v in need.items() if not v]
    if missing:
        fail(f"key set lacks required axes: {missing}")


def check_geometry_audit(source, output):
    names = {"endpoint_check", "scissor_exact", "skip_exact", "narrow", "cell_index",
             "clip_invariant", "bounded_center", "full_identity", "all_orientations"}
    if re.search(r"\b(?:sorry|admit|axiom|native_decide)\b", source):
        fail("unproved geometry claim")
    if not names <= set(re.findall(r"^theorem (\w+)", source, re.M)):
        fail("incomplete geometry theorem set")
    success = re.search(r"^axiom audit ok: (?:.*/)?pixel_buffer/region/Geometry\.lean "
                        r"\(\d+ declarations, (\d+) theorems, only propext/Classical\.choice/Quot\.sound\)$",
                        output, re.M)
    if not success or int(success.group(1)) < len(names):
        fail("geometry audit missing or incomplete")


def lean_stage(run):
    geometry = PKG + "/region/Geometry.lean"
    _, audit, _ = run_cmd(run, "lean-geometry", ["bin/raven", "lean", "prove", geometry], timeout=1800)
    check_geometry_audit((ROOT / geometry).read_text(), audit)
    src = PKG + "/Decisions.lean"
    _, text, _ = run_cmd(run, "lean-prove", ["bin/raven", "lean", "prove", src], timeout=1800)
    if re.search(r"sorryAx|Lean\.ofReduceBool|Classical\.choice.*native", text):
        fail("axiom audit reports a forbidden axiom")
    rng = random.Random(SEED)
    rows = gen_keys(rng)
    key_coverage(rows)
    lines = ["\t".join([tag] + [str(int(x)) for x in cells]) for tag, cells in rows]
    if len(set(lines)) != len(lines):
        fail("duplicate keys in the vector key set")
    keys = run.art / "KEYS"
    keys.write_text("\n".join(lines) + "\n")
    _, lean_out, _ = run_cmd(run, "vectors-lean", ["mise", "exec", "--", "lean", "--run", src, keys], timeout=1800)
    l = lean_out.splitlines()
    outputs = {}
    for mode in MODES:
        _, odin_out, _ = run_cmd(run, f"vectors-odin-{mode}", [run.art / f"bin-vectors-{mode}", "--keys", keys])
        outputs[mode] = odin_out.splitlines()
    first, *rest = MODES
    if any(outputs[mode] != outputs[first] for mode in rest):
        fail(f"vectors differ between the {' and '.join(MODES)} builds")
    o = outputs[first]
    if len(o) != len(lines) or len(l) != len(lines):
        fail(f"vector row counts differ: keys={len(lines)} odin={len(o)} lean={len(l)}")
    layout_rows = 0
    classes = set()
    t_status = set()
    for i, (key, ro, rl) in enumerate(zip(rows, o, l)):
        if ro != rl:
            fail(f"row {i}: lean and odin differ\n lean: {rl}\n odin: {ro}")
        cells = [int(x) for x in ro.split("\t")[1:]]
        if key[0] == "L":
            want = layout_oracle([int(x) for x in key[1]])
            if tuple(cells[10:15]) != want:
                fail(f"row {i}: layout disagrees with Python oracle: got {cells[10:15]} want {want}")
            layout_rows += 1
            classes.add(("L", want[0]))
        else:
            classes.add(("T", cells[25]))
            t_status.add(cells[25])
    missing = sorted(set(range(23)) - t_status)
    if missing:
        fail(f"transition vectors never produced statuses {missing}")
    if {s for k, s in classes if k == "L"} < {0, 4, 5, 6, 7, 8, 9}:
        fail(f"layout vectors miss decision classes: {sorted(classes)}")
    run.shared["keys"], run.shared["keyrows"], run.shared["lean"] = keys, rows, l
    run.manifest_extra["vectors"] = {"rows": len(lines), "unique_rows": len(set(lines)), "layout_rows": layout_rows,
                                     "classes": len(classes), "transition_statuses": sorted(t_status),
                                     "keys_sha256": sha(keys), "modes_compared": list(MODES)}


# ---- stage 5: Quint ------------------------------------------------------------------------

def parse_replay(label, text, traces):
    m = re.search(r"COVERAGE traces=(\d+) steps=(\d+) reordered=(\d+) scenario0=(\d+) scenario1=(\d+) scenario2=(\d+)", text)
    if not m or int(m.group(1)) != traces:
        fail(f"replay-{label}: missing or mismatched COVERAGE line")
    cov = {"traces": int(m.group(1)), "steps": int(m.group(2)), "reordered": int(m.group(3))}
    e = re.search(r"^EDGES (.*)$", text, re.M)
    if not e:
        fail(f"replay-{label}: missing EDGES line")
    edges = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", e.group(1))}
    cov["edges"] = edges
    cov["hist"] = {f"{a} {b}": int(n) for a, b, n in re.findall(r"HIST (\w+) (\d+) (\d+)", text)}
    if edges.get("empty_traces", 1) != 0:
        fail(f"replay-{label}: {edges.get('empty_traces')} empty or init-only traces")
    zero = [n for n in EDGE_NAMES if edges.get(n, 0) < 1]
    if zero:
        fail(f"replay-{label}: edge counters with zero coverage: {zero} ({edges})")
    return cov


def random_traces(run, spec, qdir):
    # Use a relative output name because Quint splits at the first dot.
    # Load mise in the checkout before entering external Raven storage.
    # Never retry a failed invariant check, even if all traces were written.
    run_cmd(run, "quint-run", [
        "mise", "exec", "--", "/bin/sh", "-c", 'cd "$1" && shift && exec quint "$@"',
        "quint-in-raven", str(qdir), "run", str(ROOT / spec), "--backend", "rust",
        "--init", "init", "--step", "step", "--invariant", "safe", "--seed", SEED,
        "--max-samples", 100, "--n-traces", 100, "--max-steps", 50,
        "--out-itf", "random.itf.json"], timeout=1800, cwd=ROOT)
    traces = sorted(qdir.glob("random*.itf.json"))
    if len(traces) != 100:
        fail(f"quint run wrote {len(traces)} traces, expected 100")
    return traces


def quint_stage(run):
    spec = PKG + "/lifecycle.qnt"
    run_cmd(run, "quint-check", ["bin/raven", "quint", "check", spec])
    qdir = run.art / "quint"
    qdir.mkdir()
    directed = []
    for name in DIRECTED:
        _, text, _ = run_cmd(run, f"quint-test-{name}", [
            "mise", "exec", "--", "quint", "test", spec, "--backend", "rust", "--seed", SEED, "--match", f"^{name}$",
            "--max-samples", 1, "--out-itf", str(qdir / f"{name}.{{}}.itf.json")], timeout=900)
        files = sorted(qdir.glob(f"{name}*.itf.json"))
        if len(files) != 1:
            fail(f"{name}: expected exactly one trace, found {len(files)}")
        directed += files
    rand = random_traces(run, spec, qdir)
    cov = {}
    for label, group in (("directed", directed), ("random", rand)):
        texts = {}
        for mode in MODES:
            _, text, _ = run_cmd(run, f"replay-{label}-{mode}", [run.art / f"bin-replay-{mode}", *group], timeout=1800)
            texts[mode] = text
        first, *rest = MODES
        if any(texts[mode] != texts[first] for mode in rest):
            fail(f"replay-{label}: {' and '.join(MODES)} builds report different results")
        cov[label] = parse_replay(label, texts[first], len(group))
        hist = cov[label]["hist"]
        if label == "directed":
            need = ["acquire 0", "draw 0", "poll 0", "cancel 0", "acquire 10", "acquire 13", "poll 22",
                    "poll 21", "acquire 11"]
            missing = [n for n in need if hist.get(n, 0) < 1]
            if missing:
                fail(f"directed replay lacks witnesses {missing}")
            if cov[label]["reordered"] < 1:
                fail("directed replay has no reordered completion")
            if not any(k.split()[0] in ("poll", "cancel", "draw") and k.split()[1] == "16" for k in hist):
                fail("directed replay has no stale-ticket rejection")
            if not any(k.split()[0] in ("poll", "cancel") and k.split()[1] == "17" for k in hist):
                fail("directed replay has no duplicate-release rejection")
        else:
            if cov[label]["traces"] != 100 or cov[label]["steps"] < 4000:
                fail(f"random replay is too shallow: {cov[label]['traces']} traces, {cov[label]['steps']} steps")
            if hist.get("poll 0", 0) < 1:
                fail("random replay recorded no normal poll Ok completion")
            if hist.get("acquire 0", 0) < 1 or hist.get("acquire 10", 0) < 1:
                fail("random replay lacks acquire Ok or Full")
            if cov[label]["reordered"] < 1:
                fail("random replay has no reordered completion")
    run.shared["directed"], run.shared["random"] = directed, rand
    run.manifest_extra["quint"] = {"seed": SEED, **cov}


# ---- stage 6/7: consumer, probe, benchmark ------------------------------------------------

def consumer_stage(run):
    for mode in MODES:
        _, text, _ = run_cmd(run, f"probe-{mode}", [run.art / f"bin-probe-{mode}"], env=NATIVE_ENV)
        if not re.search(r"PROBE ok=true", text):
            fail(f"probe-{mode} did not report ok=true")
        validation_evidence(run, f"probe-{mode}", text)
        _, text, _ = run_cmd(run, f"consumer-{mode}", [run.art / f"bin-consumer-{mode}"], env=NATIVE_ENV, timeout=1800)
        validation_evidence(run, f"consumer-{mode}", text)
        m = re.search(r"CONSUMER cases=(\d+) passed=(\d+) failed=(\d+) leaks=(\d+)", text)
        if not m or int(m.group(1)) < len(CONSUMER_CASES) or m.group(1) != m.group(2) or m.group(3) != "0" or m.group(4) != "0":
            fail(f"consumer-{mode} summary bad: {m.group(0) if m else 'missing'}")
        # Output lines are "CASE <name> PASS|FAIL ...".
        if re.search(r"^CASE \S+ FAIL", text, re.M):
            fail("consumer reported a failing case:\n" + "\n".join(re.findall(r"^CASE \S+ FAIL.*$", text, re.M)))
        passed_cases = set(re.findall(r"^CASE (\S+) PASS", text, re.M))
        for c in CONSUMER_CASES.values():
            if c not in passed_cases:
                fail(f"consumer-{mode} case {c} did not report PASS")
        if len(passed_cases) < 40:
            fail(f"consumer-{mode} reported only {len(passed_cases)} passing cases")
        if not re.search(r"^COUNTERS ", text, re.M):
            fail("consumer did not print counter evidence")
        stages = set(re.findall(r"^MEM stage=(\w+) ", text, re.M))
        if not set(MEM_STAGES) <= stages:
            fail(f"consumer-{mode} memory samples {sorted(stages)} lack {sorted(set(MEM_STAGES) - stages)}")
        run.manifest_extra.setdefault("consumer", {})[mode] = {"summary": m.group(0), "cases": len(passed_cases)}


def host_define(text):
    # Odin parses -define values as bool, integer or float before string: always start with a letter
    # and avoid '=' so a context string is never mistaken for another type or split.
    return re.sub(r"[^A-Za-z0-9_.:+-]", "_", text.strip())


def bench_stage(run):
    # Same source: a counting build (counters on) in the selected mode and, in the release check,
    # a timing build without counters first.
    # The Odin package name is gekko_pixel_buffer; ODIN_TEST_NAMES needs the qualified name.
    v = run.manifest_extra["versions"]
    ctx = [f"-define:PIXEL_BUFFER_HOST_MODEL=model_{host_define(v['host-model'])}",
           f"-define:PIXEL_BUFFER_OS_VERSION=macOS_{host_define(v['os-version'])}",
           f"-define:PIXEL_BUFFER_SDK=MacOSX_SDK_{host_define(v['sdk'])}",
           "-define:PIXEL_BUFFER_VALIDATION=metal_validation_off"]
    mode = check_modes.binary_mode()
    builds = []
    if check_modes.release():
        builds.append(("bench-speed", ["-o:speed", "-define:PIXEL_BUFFER_COUNTERS=false",
                                       "-define:ODIN_TEST_TRACK_MEMORY=false"], False))
    else:
        print("bench-speed: timing runs only with ODIN_CHECK_RELEASE=1", flush=True)
    builds.append(("bench-counts", [f"-o:{mode}", "-define:PIXEL_BUFFER_COUNTERS=true"], True))
    for label, extra, counters in builds:
        flags = host_define(f"odin-test_o:{mode}_counters_" + ("on" if counters else "off") + "_track_memory_" +
                            ("on" if counters else "off"))
        _, text, _ = run_cmd(run, label, ["odin", "test", PKG, "-collection:gekko=.", "-define:PIXEL_BUFFER_BENCH=true",
                                          "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FANCY=false",
                                          "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_direct_vs_copy",
                                          f"-define:PIXEL_BUFFER_FLAGS={flags}", *ctx,
                                          f"-out:{run.art / label}", *extra], env={"MTL_DEBUG_LAYER": "0"}, timeout=1800)
        # Exactly one selected test must have run and passed; a name mismatch would run zero or all.
        if not re.search(r"Finished 1 test\b", text) or not re.search(r"The test was successful|All tests were successful", text):
            fail(f"{label}: expected exactly the benchmark test to run and succeed")
        if re.search(r"leaked|bad free|incorrect free", text, re.I):
            fail(f"{label}: allocation leak or bad free reported")
        for tag in ("BENCH", "SAMPLES", "HARDWARE") + (("COUNTS",) if counters else ()):
            if not re.search(rf"^{tag} ", text, re.M):
                fail(f"{label}: missing {tag} line")
        if len(re.findall(r"^BENCH path=", text, re.M)) < 4:
            fail(f"{label}: expected direct and copy BENCH rows for both sizes")
        hw = re.findall(r"^HARDWARE (.*)$", text, re.M)
        for line in hw:
            for key in ("depth=", "span=", "host_model=", "os_version=", "sdk=", "flags=", "validation=", "device=", "unified="):
                if key not in line or re.search(rf"{key}unknown(\s|$)", line):
                    fail(f"{label}: HARDWARE line lacks a real {key} value: {line}")
        if counters:
            check_counts(label, text)
        run.manifest_extra.setdefault("bench", {})[label] = [
            l for l in text.splitlines() if l.startswith(("BENCH", "COUNTS", "HARDWARE", "ALLOC"))]
    # No speedup is asserted; Direct and Copy are reported separately.


def check_counts(label, text):
    rows = re.findall(r"^COUNTS (.*)$", text, re.M)
    parsed = []
    for r in rows:
        d = dict(re.findall(r"(\w+)=(\S+)", r))
        parsed.append(d)
    by = {(d["path"], d["size"]): d for d in parsed}
    sizes = {d["size"] for d in parsed}
    if len(sizes) < 2 or len(parsed) != 2 * len(sizes):
        fail(f"{label}: expected separate direct and copy COUNTS rows for two sizes, got {len(parsed)}")
    for size in sizes:
        dr, cp = by[("direct", size)], by[("copy", size)]
        frames = int(dr["frames"])
        if frames < 100:
            fail(f"{label}: fewer than 100 measured frames ({frames}) at {size}")
        for k in ("locks", "unlocks", "upload_calls", "upload_bytes", "uploads"):
            if int(dr[k]) != 0:
                fail(f"{label}: Direct path at {size} recorded {k}={dr[k]}, want 0 explicit copies")
        if int(dr["mapping_attempts"]) != frames or int(dr["wrappers"]) != frames:
            fail(f"{label}: Direct mapping/wrapper counts {dr} do not equal {frames} measured frames")
        want_bytes = frames * int(cp["logical_bytes_per_frame"])
        if (int(cp["locks"]), int(cp["unlocks"]), int(cp["upload_calls"]), int(cp["uploads"])) != (frames,) * 4:
            fail(f"{label}: Copy lock/unlock/upload counts {cp} do not equal {frames} measured frames")
        if int(cp["upload_bytes"]) != want_bytes:
            fail(f"{label}: Copy upload_bytes {cp['upload_bytes']} != {want_bytes}")
        if int(cp["mapping_attempts"]) != 0 or int(cp["wrappers"]) != 0:
            fail(f"{label}: Copy path performed Direct mappings: {cp}")
        if cp["warmup_excluded"] != "true" or dr["warmup_excluded"] != "true":
            fail(f"{label}: COUNTS rows must exclude warmup")


# ---- stage 8: mutation controls ------------------------------------------------------------

DEC = f"{PKG}/decisions/decisions.odin"
# (name, file, anchor, replacement, tests that must be reported failing, prediction)
# Every anchor must occur exactly once. The production tree is never edited: mutants live in a
# private checkout view under Raven home, and the clean control runs the identical command on an
# identical unmodified copy first.
MUTATIONS = [
    ("layout-span", DEC, "if v.data_size < span {", "if v.data_size + 1 < span {",
     ["test_layout_exact_span_boundary", "test_layout_matches_wide_oracle"],
     "a buffer one byte short of the span is accepted"),
    ("layout-pitch-floor", DEC, "if v.pitch < row {return {status = .Layout}}",
     "if v.pitch + 1 < row {return {status = .Layout}}",
     ["test_layout_overflow_and_pitch", "test_layout_matches_wide_oracle"],
     "pitch one byte under the row width is accepted"),
    ("layout-overflow-guard", DEC, "(v.height - 1) > (SIGNED_MAX - row) / v.pitch",
     "(v.height - 1) > (SIGNED_MAX - row) / v.pitch + 1",
     ["test_layout_matches_wide_oracle"], "a span just beyond the signed limit is no longer Overflow"),
    ("generation-saturation", DEC, "if pick < 0 && s.slots[i].gen < max(u64) {pick = i}", "if pick < 0 {pick = i}",
     ["test_generation_saturation_and_exhaustion"], "a saturated slot is reused and its generation wraps"),
    ("stale-ticket-gate", DEC, "if t.generation != sl.gen {return 0, .Stale}", "if t.generation > sl.gen {return 0, .Stale}",
     ["test_ledger_through_lifecycle"], "an older generation reaches the slot instead of being Stale"),
    ("bound-cancel", DEC, "if st.cmd != .Not_Enqueued {return reject(.Phase)}", "if st.cmd == .Completed {return reject(.Phase)}",
     ["test_bound_cancel_requires_not_enqueued"], "a submitted Bound frame can be cancelled"),
    ("command-release", DEC, "fx := release_fx(sl^, true, sl.phase == .Bound)", "fx := release_fx(sl^, false, sl.phase == .Bound)",
     ["test_ledger_through_lifecycle", "test_seeded_walk_preserves_contracts"],
     "completion forgets to release the command, unbalancing the ledger"),
    ("epoch-burn", DEC, "s.last_epoch = e\n\tif st.init_fail_at != 0 {",
     "if st.init_fail_at == 0 {s.last_epoch = e}\n\tif st.init_fail_at != 0 {",
     ["test_failed_init_burns_epoch"], "a failed init no longer burns its epoch"),
    ("direct-flush", DEC, "if sl.path == .Direct {fx.flush = 1}", "if sl.path == .Copy {fx.flush = 1}",
     ["test_bound_cancel_requires_not_enqueued"], "Direct retirement stops flushing the texture cache"),
    ("destroy-busy", DEC, "if s.slots[i].phase != .Vacant {return reject(.Busy)}",
     "if s.slots[i].phase == .In_Flight {return reject(.Busy)}",
     ["test_slot_scan_wide_capacity"], "destroy succeeds while Ready frames are still held"),
    ("owner-first", DEC, "if t.owner != s.active_owner {return 0, .Owner}", "if false {return 0, .Owner}",
     ["test_rejection_precedence"], "a foreign-owner ticket is reported as Stale, not Owner"),
]
MUTATION_FLAGS = ["-vet", "-strict-style", "-warnings-as-errors", "-define:ODIN_TEST_THREADS=1",
                  "-define:ODIN_TEST_FANCY=false"]
BUILD_FLAGS = ["-vet", "-strict-style", "-warnings-as-errors", f"-o:{check_modes.binary_mode()}"]


def make_tree(run, name):
    """A disposable checkout view: symlinks to every top-level entry except pixel_buffer, Git metadata and the legacy output link, plus a private real copy of pixel_buffer that a mutation may edit."""
    tree = run.art / f"mutant-{name}"
    tree.mkdir()
    for entry in ROOT.iterdir():
        if entry.name in (PKG, ".raven", ".git"):
            continue
        (tree / entry.name).symlink_to(entry)
    shutil.copytree(ROOT / PKG, tree / PKG, ignore=shutil.ignore_patterns("*.log"))
    return tree


def apply_mutation(tree, rel, old, new, name):
    target = tree / rel
    orig = (ROOT / rel).read_text()
    if orig.count(old) != 1:
        fail(f"mutation {name}: anchor occurs {orig.count(old)} times, expected exactly once")
    if old == new:
        fail(f"mutation {name}: replacement equals anchor")
    target.write_text(orig.replace(old, new, 1))
    return sha(ROOT / rel)


def decision_mutations(run):
    done = 0
    for name, rel, old, new, expect_failing, why in MUTATIONS:
        tree = make_tree(run, name)

        def odin_test_cmd(tag):
            return ["odin", "test", tree / PKG / "decisions", f"-collection:gekko={tree}",
                    f"-out:{run.art / ('mut-' + tag + '-' + name)}", *MUTATION_FLAGS]

        # 1. Equivalent clean pass: same command, same flags, same unmodified copy.
        _, clean_text, _ = run_cmd(run, f"mutation-{name}-clean", odin_test_cmd("clean"), timeout=1800)
        if "All tests were successful" not in clean_text:
            fail(f"mutation {name}: clean control did not pass")
        # 2. Apply the mutation in the copy only and record the baseline input digest.
        digest = apply_mutation(tree, rel, old, new, name)
        code, text, _ = run_cmd(run, f"mutation-{name}-mutant", odin_test_cmd("bad"), ok=(0, 1), timeout=1800)
        if code == 0:
            fail(f"mutation {name} survived ({why})")
        if re.search(r"\) (?:Syntax )?Error:", text):
            fail(f"mutation {name}: the mutant failed to compile, which is not the predicted divergence")
        if "All tests were successful" in text:
            fail(f"mutation {name}: failure exit but success sentence printed")
        # 3. Precise divergence: the predicted test names must be the failures.
        for test in expect_failing:
            if test in clean_text:
                if not re.search(r"\b\d+ tests? failed\b", text):
                    fail(f"mutation {name}: no failure summary for predicted test {test}")
            elif test not in text:
                fail(f"mutation {name}: predicted failing test {test} not reported ({why})")
        run.log(f"mutation {name}: input_sha256={digest} killed by {', '.join(expect_failing)} ({why})")
        run.manifest_extra.setdefault("mutation_digests", {})[name] = digest
        done += 1
    return done


def first_diff(a, b):
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return i, x, y
    return None


def vector_mutation(run):
    """The vector comparison stage must see a mutated layout decision at the predicted first row."""
    name = "vector-layout-span"
    keys, rows, lean = run.shared["keys"], run.shared["keyrows"], run.shared["lean"]
    tree = make_tree(run, name)
    clean_bin, mut_bin = run.art / "mut-vectors-clean", run.art / "mut-vectors-bad"
    build = lambda out: ["odin", "build", tree / PKG / "vectors", f"-collection:gekko={tree}", *BUILD_FLAGS, f"-out:{out}"]
    run_cmd(run, f"mutation-{name}-clean-build", build(clean_bin), timeout=1800)
    _, clean_out, _ = run_cmd(run, f"mutation-{name}-clean", [clean_bin, "--keys", keys])
    if clean_out.splitlines() != lean:
        fail(f"mutation {name}: clean vectors do not match the Lean rows")
    # Predicted first divergence from the independent oracle with the span guard weakened.
    predicted = None
    for i, (tag, cells) in enumerate(rows):
        if tag == "L" and layout_oracle(cells) != layout_oracle(cells, mutate_span=True):
            predicted = (i, layout_oracle(cells), layout_oracle(cells, mutate_span=True))
            break
    if predicted is None:
        fail(f"mutation {name}: no key exercises the mutated guard")
    digest = apply_mutation(tree, DEC, "if v.data_size < span {", "if v.data_size + 1 < span {", name)
    run_cmd(run, f"mutation-{name}-mutant-build", build(mut_bin), timeout=1800)
    _, mut_out, _ = run_cmd(run, f"mutation-{name}-mutant", [mut_bin, "--keys", keys])
    diff = first_diff(mut_out.splitlines(), lean)
    if diff is None:
        fail(f"mutation {name} survived: vector output equals the Lean rows")
    idx, got, want = diff
    got_cells = [int(x) for x in got.split("\t")[1:]]
    want_cells = [int(x) for x in want.split("\t")[1:]]
    if idx != predicted[0] or tuple(got_cells[10:15]) != predicted[2] or tuple(want_cells[10:15]) != predicted[1]:
        fail(f"mutation {name}: first divergence row {idx} got {got_cells[10:15]} want {want_cells[10:15]}; "
             f"predicted row {predicted[0]} mutant {predicted[2]} lean {predicted[1]}")
    run.log(f"mutation {name}: keys_sha256={sha(keys)} input_sha256={digest} first divergence row {idx} "
            f"key={rows[idx][1]} lean={predicted[1]} mutant={predicted[2]}")
    run.manifest_extra.setdefault("mutation_digests", {})[name] = {"keys": sha(keys), "source": digest, "row": idx}


def itf_states(doc):
    return doc["states"]


def quint_mutations(run):
    """Strict ITF replay must reject a falsified completion slot and a malformed row."""
    candidates = sorted((run.art / "quint").glob("pressureTest*.itf.json"))
    if len(candidates) != 1:
        fail("quint mutation: expected exactly one pressureTest trace")
    trace = candidates[0]
    replay = run.art / f"bin-replay-{list(MODES)[-1]}"
    # Clean control first on the identical command and file.
    _, clean_text, _ = run_cmd(run, "mutation-quint-clean", [replay, trace])
    if "COVERAGE traces=1" not in clean_text:
        fail("quint mutation: clean replay of pressureTest did not pass")
    digest = sha(trace)
    doc = json.loads(trace.read_text())
    states = itf_states(doc)
    # B's acquisition is the first acquire Ok whose ticket names slot 1 generation 1.
    target = None
    for i, st in enumerate(states):
        act = st.get("act", {})
        tk = st.get("tk", {})
        if (act.get("op") == "acquire" and st.get("status") == {"#bigint": "0"}
                and tk.get("s") == {"#bigint": "1"} and tk.get("g") == {"#bigint": "1"}):
            target = i
            break
    if target is None:
        fail("quint mutation: B's acquisition is not in the pressureTest trace")
    # Falsify B's slot in the model's completion record: the ticket must name slot 0, not 1.
    bad = json.loads(trace.read_text())
    bad["states"][target]["tk"]["s"] = {"#bigint": "0"}
    falsified = run.art / "quint" / "mutant-falsified-slot.itf.json"
    falsified.write_text(json.dumps(bad))
    code, text, _ = run_cmd(run, "mutation-quint-falsified-slot", [replay, falsified], ok=(1,))
    m = re.search(rf"step {target} action acquire kind STATE_MISMATCH", text)
    fields = re.findall(r"^\s+field (\S+): expected (\S+) actual (\S+)$", text, re.M)
    if not m or fields != [("tk.s", "0", "1")]:
        fail(f"quint mutation falsified-slot: wrong diagnostic (step {target}), fields={fields}\n{text[-600:]}")
    run.log(f"mutation quint-falsified-slot: input_sha256={digest} step={target} field=tk.s expected 0 actual 1")
    # Malformed ITF: an extra field in the effects record must be a strict decode failure.
    junk = json.loads(trace.read_text())
    junk["states"][1]["fx"]["bogus"] = 1
    malformed = run.art / "quint" / "mutant-extra-field.itf.json"
    malformed.write_text(json.dumps(junk))
    code, text, _ = run_cmd(run, "mutation-quint-extra-field", [replay, malformed], ok=(1,))
    if not re.search(r"step 1 action \S+ kind DECODE", text) or not ("bogus" in text or "fx" in text):
        fail(f"quint mutation extra-field: wrong diagnostic\n{text[-600:]}")
    run.log(f"mutation quint-extra-field: input_sha256={digest} step=1 DECODE names bogus")
    run.manifest_extra.setdefault("mutation_digests", {})["quint"] = {"trace": digest, "falsified_step": target}


def pattern_bad(w, h, seed):
    """Channel mismatches of an R/B swap on the 1:1 opaque Direct case, from the pattern formula."""
    bad = 0
    for y in range(h):
        for x in range(w):
            b = (x * 37 + y * 11 + seed * 5 + 3) % 256
            r = (x * 91 + y * 29 + seed * 3 + 11) % 256
            if b != r:
                bad += 2
    return bad


NATIVE_MUTATIONS = [
    # name, file, anchor, replacement, case that must FAIL, regex for its detail, prediction
    ("shader-rb-swap", f"{PKG}/draw.metal", "return tex.sample(s, uv);", "return tex.sample(s, uv).bgra;",
     "direct_pixels_exact", lambda: rf"bad={pattern_bad(7, 5, 1)}$", "red and blue are exchanged at every pixel"),
    ("pool-dropped-release", f"{PKG}/pool.odin", "CFRelease(lease.input)\n\t\tbump(&totals.input_released)",
     "_ = lease.input\n\t\tbump(&totals.input_released)",
     "copy_backing_released_once", lambda: r"released=0$", "the pool never releases the retained input"),
]


def native_mutations(run):
    done = 0
    for name, rel, old, new, case, detail, why in NATIVE_MUTATIONS:
        tree = make_tree(run, name)
        clean_bin, mut_bin = run.art / f"mut-consumer-clean-{name}", run.art / f"mut-consumer-bad-{name}"
        build = lambda out: ["odin", "build", tree / PKG / "consumer", f"-collection:gekko={tree}", *BUILD_FLAGS, f"-out:{out}"]
        run_cmd(run, f"mutation-{name}-clean-build", build(clean_bin), timeout=1800)
        _, clean_text, _ = run_cmd(run, f"mutation-{name}-clean", [clean_bin], env=NATIVE_ENV, timeout=1800)
        if not re.search(r"CONSUMER cases=\d+ passed=\d+ failed=0 leaks=0", clean_text):
            fail(f"mutation {name}: clean consumer control did not pass")
        digest = apply_mutation(tree, rel, old, new, name)
        run_cmd(run, f"mutation-{name}-mutant-build", build(mut_bin), timeout=1800)
        code, text, _ = run_cmd(run, f"mutation-{name}-mutant", [mut_bin], env=NATIVE_ENV, ok=(0, 1), timeout=1800)
        if code == 0:
            fail(f"mutation {name} survived ({why})")
        line = re.search(rf"^CASE {case} FAIL (.*)$", text, re.M)
        if not line or not re.search(detail(), line.group(1)):
            fail(f"mutation {name}: predicted CASE {case} FAIL {detail()} not reported (got {line.group(0) if line else 'none'})")
        run.log(f"mutation {name}: input_sha256={digest} CASE {case} FAIL {line.group(1)} ({why})")
        run.manifest_extra.setdefault("mutation_digests", {})[name] = digest
        done += 1
    return done


def mutation_stage(run):
    done = decision_mutations(run)
    vector_mutation(run)
    quint_mutations(run)
    done += 1 + 2  # vector comparison and the two ITF controls
    done += native_mutations(run)
    expected = len(MUTATIONS) + 1 + 2 + len(NATIVE_MUTATIONS)
    if done != expected:
        fail(f"only {done} of {expected} mutation controls ran")
    run.manifest_extra["mutations"] = done


def main():
    run = Run()
    stage_fns = dict(zip(STAGES, [static, odin_test, deps, lean_stage, quint_stage, consumer_stage, bench_stage, mutation_stage]))
    skip = {"mutation"} if "--no-mutation" in sys.argv else set()
    status = 0
    run.log(f"pixel_buffer check: artifacts {run.art} log {run.logfile}")
    try:
        for s in STAGES:
            if s in skip:
                run.log(f"stage {s}: SKIPPED by flag")
                continue
            run.log(f"== stage {s}")
            stage_fns[s](run)
            run.done.append(s)
        want = [s for s in STAGES if s not in skip]
        if run.done != want:
            fail(f"manifest mismatch: ran {run.done}, wanted {want}")
        if skip:
            # A required stage was skipped by flag: the run is diagnostic only and must not read as a pass.
            fail(f"required stage(s) skipped: {sorted(skip)}; this run is not a passing gate")
        run.log("pixel_buffer check: PASS")
    except Fail as e:
        run.log(f"pixel_buffer check: FAIL: {e}")
        status = 1
    finally:
        (run.art / "manifest.json").write_text(json.dumps(
            {"stages_done": run.done, "commands": run.commands, **run.manifest_extra}, indent=1, default=str))
        run.log(f"manifest: {run.art / 'manifest.json'} exit={status}")
        run.close()
    return status


if __name__ == "__main__":
    sys.exit(main())
