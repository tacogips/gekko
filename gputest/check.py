#!/usr/bin/env python3
"""Acceptance gate for the gputest package. Run from the Gekko root:

    python3 -B gputest/check.py

Fails closed. Every command runs in the foreground, to termination, with its argv, environment
overrides, exit status and complete log path recorded under a fresh `gputest-*` directory under Raven home.
Negative controls run only after a fully clean baseline. A control whose mutated copy does not
compile is a failure, never a kill, and baseline binaries are hash-verified across all controls.

Gates: 1 imports, privacy and linkage; 2 Lean correspondence and the unobserved timing process;
3 real GPU oracle (consumer); 4 in-package tests; 5 Quint model, ITF replay and simulation coverage;
6 negative controls in each selected mode (-o:none; -o:speed only in the release check).
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path.cwd().resolve()
sys.path.append(str(ROOT / "scripts"))
import fault_controls
import odin_build
import check_modes  # noqa: E402

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[1]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output
SEED = int(os.environ.get("GPUTEST_SEED", "47"))
OPTS = check_modes.modes()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
ODIN = ["mise", "exec", "--", "odin"]
REQUIRED_CASES = (
    "clear_channels", "shared_private_parity", "overlap_order", "observed_parity_counts",
    "clear_only_and_scale_parity", "mixed_observed_pass", "clear_sync_positive", "gpu_interval",
    "unobserved_timing", "invisible_draws", "observe_scope_rules", "invalid_inputs",
    "allocation_retry", "diagnostic_passes", "reuse_cycles", "concurrent_observation",
    "zero_allocation", "lifecycle_balance",
    "diagnostic_targets", "absent_quad_pipeline", "completed_command",
)
# In-package native tests that the diagnostic target and scope work must add. Each must exist as an
# @(test) in the package and the total run count must equal the total source count.
REQUIRED_NATIVE_TESTS = (
    "test_diagnostic_kinds_inspect_native_resources", "test_diagnostic_target_rejects_invalid_owners",
    "test_diagnostic_capability_failures_and_rollback", "test_diagnostic_argument_and_exhaustion_precedence",
    "test_memoryless_and_multisample_are_rejected_before_any_encoder",
    "test_absent_quad_pipeline_scope_runs_observed_and_restores",
    "test_absent_quad_pipeline_admission_and_precedence", "test_completed_command_borrow_variants",
    "test_independent_fixtures_run_scopes_simultaneously",
    "test_scopes_refuse_overlapping_operations_and_siblings",
    "test_scope_nil_user_sibling_observer_and_failed_exit",
)
REQUIRED_LIFECYCLE_TESTS = (
    "unsupported_is_make_diag_only", "diag_target_is_read_only_and_phase_independent",
    "release_diag_clears_target_and_missing_has_none", "absent_scope_cycle_and_exclusion",
    "absent_scope_sibling_observation_and_entry_busy", "completed_borrow_blocks_close_and_nesting",
    "scope_owner_checks_precede_reservation_and_phase", "reservation_blocks_constructors_before_arguments",
    "observer_count_never_underflows_and_exits_balance",
)
NEW_OPS = ("diag_target", "absent_enter", "absent_exit", "completed_enter", "completed_exit")
GUARD_OPS = NEW_OPS + ("close", "observe_enter", "observe_exit")
GUARD_ROWS = len(GUARD_OPS) * 9 * 3 * 13  # 2,808
GUARD_CELLS = 11
# Statuses each new operation must exhibit in the directed traces, so that an empty witness fails.
REQUIRED_DIRECTED_STATUSES = {
    "diag_target": {0, 1, 2},
    "absent_enter": {0, 1, 2, 3, 4},
    "absent_exit": {0, 1, 2, 3},
    "completed_enter": {0, 1, 2, 3, 4},
    "completed_exit": {0, 1, 2, 3},
}
state = {}  # facts shared between stages: guards path, hashes, coverage
PRODUCTION = (
    "atlas", "bridge", "gpu", "ime", "layout", "metal", "pasteboard", "paths", "quad_store",
    "shapes", "surface", "text", "ui", "window", "images",
)
DIRECTED_TESTS = (
    "privateUnstagedTest", "successReuseTest", "illegalTransitionsTest", "staleGenerationTest",
    "failedAcquisitionTest", "observedUnwindTest", "concurrentCommandsTest", "diagnosticTest",
    "diagnosticTargetTest", "diagnosticUnsupportedTest", "absentScopeTest", "absentSiblingTest",
    "absentUnwindTest", "completedBorrowTest", "completedCloseTest", "scopeRefusalMatrixTest",
    "scopeCleanupReuseTest",
)
CLASS_NAMES = ("GekkoGputestCommandObserverV1", "GekkoGputestEncoderObserverV1")
M = 2**63 - 1
records, failures, warnings = [], [], []
hashes = {}


def fail(msg):
    print(f"FAIL: {msg}", flush=True)
    failures.append(msg)


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Run:
    def __init__(self):
        raven = raven_output.home()
        raven.mkdir(exist_ok=True)
        self.art = Path(tempfile.mkdtemp(prefix="gputest-", dir=raven)).resolve()
        # Probe binaries embed source paths. Their directory name must not mention the package
        # under test, or a clean link scan would be indistinguishable from a leak.
        self.probes = Path(tempfile.mkdtemp(prefix="linkprobe-", dir=raven)).resolve()
        out = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT,
                             capture_output=True, text=True, check=True).stdout.strip()
        self.tmp = Path(tempfile.mkdtemp(prefix="run.", dir=Path(out).resolve())).resolve()
        self.env = dict(os.environ)
        for k in ("TMPDIR", "TMP", "TEMP"):
            self.env[k] = str(self.tmp)

    def cleanup(self):
        shutil.rmtree(self.tmp, ignore_errors=True)


def run_cmd(run, name, argv, env=None, timeout=900, expect_nonzero=False, expect_ok=True):
    # Resolve mise tools from the checkout. Mutant source and output paths
    # are absolute and may be in a separate Raven home without mise.toml.
    argv = (odin_build.shared(argv, ROOT) if not expect_nonzero else [str(a) for a in argv])
    e = dict(run.env)
    e.update(env or {})
    log = run.art / f"{name}.log"
    t0 = time.time()
    try:
        p = subprocess.run(argv, cwd=ROOT, env=e, capture_output=True, text=True, timeout=timeout)
        code, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as x:
        code, out = 124, (x.stdout.decode() if isinstance(x.stdout, bytes) else x.stdout) or ""
        err = ((x.stderr.decode() if isinstance(x.stderr, bytes) else x.stderr) or "") + f"\nTIMEOUT {timeout}s\n"
    dt = time.time() - t0
    log.write_text(f"COMMAND {json.dumps(argv)}\nCWD {ROOT}\nENV_OVERRIDES {json.dumps(env or {})}\n"
                   f"---- STDOUT ----\n{out}\n---- STDERR ----\n{err}\nEXIT {code}\nSECONDS {dt:.2f}\n")
    ok = (code != 0) if expect_nonzero else (code == 0)
    records.append({"name": name, "argv": argv, "env_overrides": dict(env or {}), "exit": code, "ok": ok, "seconds": round(dt, 2), "log": str(log)})
    print(f"[{'ok' if ok else 'FAILED' if expect_ok else 'deferred'}] {name} exit={code} log={log}", flush=True)
    if not ok and expect_ok:
        fail(f"{name}: exit {code} (see {log})")
    return code, out + "\n" + err, log


def require_root():
    need = ["AGENTS.md", "gputest/design.md", "gputest/Readback.lean", "gputest/lifecycle.qnt",
            "gputest/consumer/main.odin", "gputest/replay/main.odin", "gputest/vectors/main.odin",
            "bin/raven", "scripts/odin_paths.py", DEPS]
    missing = [n for n in need if not (ROOT / n).exists()]
    if missing:
        print("missing prerequisites (run from the Gekko root after mise run build:raven):", missing)
        sys.exit(2)
    if shutil.which("mise") is None:
        print("missing prerequisite: mise")
        sys.exit(2)


def versions(run):
    out = {}
    for label, argv in (("odin", ODIN + ["version"]), ("lean", ["mise", "exec", "--", "lean", "--version"]),
                        ("quint", ["mise", "exec", "--", "quint", "--version"]),
                        ("raven", ["bin/raven", "--help"])):
        code, text, _ = run_cmd(run, f"version-{label}", argv, timeout=120)
        out[label] = text.strip().splitlines()[0] if text.strip() else "UNAVAILABLE"
    return out


# ---- Gate 1: imports, privacy, dependencies ---------------------------------------------

def direct_imports(path):
    return [m.group(1) for line in path.read_text().splitlines()
            if (m := re.match(r'\s*import\s+(?:\w+\s+)?"([^"]+)"', line))]


# Names that must never be exported from package gputest.
PRIVATE_NAMES = ("PIXEL", "Fault_Plan", "inject", "MACH_TASK_BASIC_INFO", "Mach_Time_Value",
                 "Mach_Task_Basic_Info", "mach_task_self_", "task_info", "objc_disposeClassPair",
                 "CMD_CLASS_NAME", "ENC_CLASS_NAME", "Diag_Stage")


def check_privacy():
    """No native or foreign name is exported: each declaration, or its foreign block, is private."""
    for src in sorted((ROOT / "gputest").glob("*.odin")):
        if src.name.endswith("_test.odin"):
            continue
        lines = src.read_text().splitlines()
        text = "\n".join(lines)
        foreign_private = {}
        for i, line in enumerate(lines):
            m = re.match(r"\s*foreign\s+(\w+)\s*\{", line)
            if m:
                attr = lines[i - 1] if i else ""
                foreign_private[i] = "private" in attr
        for name in PRIVATE_NAMES:
            for i, line in enumerate(lines):
                if not re.match(rf"{re.escape(name)}\s*(::|:)", line):
                    continue
                prev = lines[i - 1] if i else ""
                if "@(private" in prev:
                    continue
                # Declarations indented into a foreign block start with a tab; those are checked
                # through the block attribute. Top level declarations must carry the attribute.
                fail(f"{src}:{i + 1}: {name} is exported (needs @(private))")
            for i, line in enumerate(lines):
                if re.match(rf"\s+{re.escape(name)}\s*(::|:)", line):
                    # inside a foreign block: find the enclosing block header
                    j = i
                    while j >= 0 and j not in foreign_private:
                        j -= 1
                    if j < 0 or not foreign_private[j]:
                        fail(f"{src}:{i + 1}: foreign declaration {name} is not private")
        if src.name == "types.odin":
            code = "\n".join(l.split("//")[0] for l in lines)
            if re.search(r"\bMTL\.", code) or 'vendor:darwin/Metal' in code:
                fail(f"{src}: public records mention the native Metal API")
            if re.search(r"\bstaging\s*:\s*\^", code):
                fail(f"{src}: staging must be opaque")
        if re.search(r"^\s*(task_info|mach_task_self_)\b", text, flags=re.M) and src.name != "sample.odin":
            fail(f"{src}: Mach declarations outside sample.odin")


def check_required_tests():
    """Static presence of the tests the scope work requires. Run counts are checked after each odin test."""
    for pkg, names in (("gputest", REQUIRED_NATIVE_TESTS), ("gputest/lifecycle", REQUIRED_LIFECYCLE_TESTS)):
        text = "\n".join(p.read_text() for p in (ROOT / pkg).glob("*_test.odin"))
        for n in names:
            if not re.search(rf"@\(test\)\s*\n\s*{re.escape(n)}\s*::", text):
                fail(f"{pkg}: required test {n} is missing")


def check_imports():
    allowed_local = {
        "gputest": {"../gpu", "../metal", "lifecycle"},
        "gputest/lifecycle": set(),
        "gputest/frame": {"..", "../../gpu"},
        "gputest/consumer": {"..", "../../gpu", "../../paths", "../../text"},
        "gputest/vectors": {".."},
        "gputest/replay": {"../lifecycle", "../../vendor/raven/quint-odin"},
    }
    for d, allowed in allowed_local.items():
        for src in sorted((ROOT / d).glob("*.odin")):
            for imp in direct_imports(src):
                if ":" not in imp:
                    norm = imp.rstrip("/") or "."
                    if norm not in allowed and not (src.name.endswith("_test.odin") and norm == ".."):
                        fail(f"{src}: local import {imp} not allowed")
                elif not re.match(r"^(core:|base:|vendor:darwin/Metal$)", imp):
                    fail(f"{src}: unexpected import {imp}")
    # Consumers and benchmarks may never touch the native API, directly or through core:sys/darwin.
    native_re = re.compile(r"\b(MTL|NS|objc|ObjC)\.|intrinsics\.objc")
    for d in ("gputest/consumer", "gputest/vectors", "gputest/replay"):
        for src in (ROOT / d).glob("*.odin"):
            for imp in direct_imports(src):
                low = imp.lower()
                if low.startswith("vendor:darwin") or "sys/darwin" in low or low.rstrip("/").endswith("/metal") \
                        or low.rstrip("/") == "metal":
                    fail(f"{src}: consumer imports native API ({imp})")
            code = "\n".join(l.split("//")[0] for l in src.read_text().splitlines())
            if native_re.search(code):
                fail(f"{src}: consumer source references native API symbols")
    # No exported gputest procedure signature may name a native type.
    sig_re = re.compile(r"^(\w+)\s*::\s*proc\b[^\n]*", flags=re.M)
    for src in sorted((ROOT / "gputest").glob("*.odin")):
        if src.name.endswith("_test.odin"):
            continue
        text = src.read_text()
        for m in sig_re.finditer(text):
            before = text[:m.start()].rstrip().splitlines()
            if before and before[-1].startswith("@(private"):
                continue
            if re.search(r"\b(MTL|NS|objc)\.|\bm\.[A-Z]|\^m\.", m.group(0)):
                fail(f"{src}: exported proc {m.group(1)} exposes a native type")
    check_privacy()
    # No production package may mention gputest.
    for pkg in PRODUCTION:
        for src in (ROOT / pkg).glob("*.odin"):
            if src.name.endswith("_test.odin"):
                continue
            if any("gputest" in i for i in direct_imports(src)):
                fail(f"{src}: production source imports gputest")


def source_closure(entry):
    """Transitive local package closure from non-test sources only (independent of the compiler)."""
    seen, todo = set(), [(ROOT / entry).resolve()]
    while todo:
        d = todo.pop()
        if d in seen or not d.is_dir():
            continue
        seen.add(d)
        for src in d.glob("*.odin"):
            if src.name.endswith("_test.odin"):
                continue
            for imp in direct_imports(src):
                if ":" not in imp:
                    todo.append((d / imp).resolve())
    out = set()
    for d in seen:
        try:
            out.add(str(d.relative_to(ROOT)))
        except ValueError:
            out.add(str(d))
    return out


def closure(run, name, entry, args, foreign_ok=False):
    """deps.py closure. With foreign_ok, a compile failure located wholly inside `entry` (a package
    outside this task's write scope) is reported as a warning and the closure falls back to the
    source scan; a failure that mentions gputest is always a failure."""
    code, text, log = run_cmd(run, name, ["mise", "exec", "--", "python3", DEPS, entry, *args], timeout=600,
                              expect_ok=not foreign_ok)
    if code != 0:
        if foreign_ok:
            err_paths = re.findall(r"^(/\S+?\.odin)\(", text, flags=re.M)
            own = str((ROOT / entry).resolve()) + "/"
            if err_paths and all(p.startswith(own) for p in err_paths) and "gputest" not in text:
                print(f"WARN {name}: package {entry} has its own compile errors; using the source scan ({log})",
                      flush=True)
                warnings.append(f"{name}: foreign compile errors in {entry}")
                return source_closure(entry)
            fail(f"{name}: exit {code} (see {log})")
        return None
    return {l.strip() for l in text.splitlines() if l.strip() and (ROOT / l.strip()).is_dir()}


def check_dependencies(run):
    for pkg in PRODUCTION:
        if (ROOT / pkg).is_dir():
            sc = source_closure(pkg)
            if any(p == "gputest" or p.startswith("gputest/") for p in sc):
                fail(f"production package {pkg} depends on gputest by source scan: {sorted(sc)}")
            c = closure(run, "deps-prod-" + pkg, pkg, ["--forbid", "gputest"], foreign_ok=True)
            if c is not None and any(p == "gputest" or p.startswith("gputest/") for p in c):
                fail(f"production package {pkg} closure contains gputest: {sorted(c)}")
    c = closure(run, "deps-gputest", "gputest", ["--require", "gpu", "--require", "metal", "--require", "gputest/lifecycle"])
    if c is not None and not {"gputest", "gputest/lifecycle", "gpu", "metal"} <= c:
        fail(f"gputest closure incomplete: {sorted(c)}")
    c = closure(run, "deps-consumer", "gputest/consumer", ["--require", "gputest", "--require", "gpu"])
    if c is not None and "gputest/replay" in c:
        fail("consumer closure contains replay")
    closure(run, "deps-vectors", "gputest/vectors", ["--require", "gputest"])
    want = {"gputest/replay", "gputest/lifecycle"}
    c = closure(run, "deps-replay", "gputest/replay",
                ["--require", "gputest/lifecycle", "--forbid", "gpu", "--forbid", "metal"])
    if c is not None:
        extra = {d for d in c if not d.startswith("vendor/raven/quint-odin")} - (want | {"gputest/replay"})
        if extra:
            fail(f"replay closure has unexpected packages {sorted(extra)}")
        if "gputest" in c:
            fail("replay closure contains gputest (must depend on lifecycle only)")


# ---- Gate 1: real linked probes, nm / otool / strings -------------------------------------

def package_name(pkg):
    for src in sorted((ROOT / pkg).glob("*.odin")):
        if src.name.endswith("_test.odin"):
            continue
        m = re.search(r"^package\s+(\w+)", src.read_text(), flags=re.M)
        if m:
            return m.group(1)
    return None


PROBES = {
    "gpu": ("gpu", """
	r: gpu.Renderer
	_ = gpu.renderer_init(&r)
	cmd: ^gpu.Command
	pass: ^gpu.Pass
	tgt: ^gpu.Target
	_ = gpu.ready(&r)
	_ = gpu.check_overlay(&r, cmd, tgt, {1, 1})
	pass = gpu.overlay_pass(tgt)
	enc := gpu.begin_overlay(cmd, pass)
	gpu.end_overlay(enc)
	enc = gpu.begin_clear(&r, cmd, pass, {1, 1}, {})
	enc = gpu.begin_preserving(cmd, pass, tgt)
	gpu.emit_quads(&r, enc, {1, 1}, {1, 1}, nil, nil)
	_, _ = gpu.encode_quads(&r, cmd, pass, 1, 1, nil)
	_ = gpu.drain(&r)
	gpu.renderer_destroy(&r)
"""),
    "paths": ("paths", """
	r: gpu.Renderer
	_ = gpu.renderer_init(&r)
	p: paths.Painter
	_ = paths.painter_init(&p, &r)
	pr: paths.Prepared
	tg := paths.Target{logical = {1, 1}, pixels = {1, 1}}
	cmds := [?]paths.Command{{verb = .Move}, {verb = .Close}}
	_ = paths.prepare(&p, tg, cmds[:], paths.fill_style(), &pr)
	draws := [?]paths.Draw{{prepared = &pr}}
	enc: ^gpu.Encoder
	cmd: ^gpu.Command
	pass: ^gpu.Pass
	_ = paths.emit_paths(&p, enc, tg, draws[:], nil)
	_ = paths.encode_paths(&p, cmd, pass, tg, draws[:], {})
	paths.prepared_destroy(&pr)
	paths.painter_destroy(&p)
	gpu.renderer_destroy(&r)
"""),
    "text": ("text", """
	r: gpu.Renderer
	_ = gpu.renderer_init(&r)
	tp: text.Painter
	_ = text.painter_init(&tp, &r)
	bm: text.Bitmap
	sp: text.Sprite
	_ = text.upload(&sp, &tp, &bm)
	draws := [?]text.Draw{{sprite = &sp}}
	tgt: ^gpu.Target
	enc: ^gpu.Encoder
	cmd: ^gpu.Command
	_ = text.emit_draws(&tp, enc, tgt, {1, 1}, draws[:], nil)
	_ = text.encode(&tp, cmd, tgt, {1, 1}, draws[:])
	text.sprite_destroy(&sp)
	text.painter_destroy(&tp)
	gpu.renderer_destroy(&r)
"""),
    "shapes": ("shapes", """
	r: gpu.Renderer
	_ = gpu.renderer_init(&r)
	p: shapes.Painter
	_ = shapes.init(&p, &r)
	_, _ = shapes.upload(&p, nil)
	enc: ^gpu.Encoder
	_ = shapes.emit(&p, enc, {1, 1}, 0, 0)
	shapes.destroy(&p)
	gpu.renderer_destroy(&r)
"""),
    "surface": ("surface", """
	r: gpu.Renderer
	_ = gpu.renderer_init(&r)
	c: surface.Compositor
	_ = surface.init(&c, &r)
	surface.destroy(&c)
	gpu.renderer_destroy(&r)
"""),
}


def tool_texts(run, label, binary):
    _, nm, _ = run_cmd(run, f"nm-{label}", ["nm", "-m", binary], timeout=300)
    _, otool, _ = run_cmd(run, f"otool-{label}", ["otool", "-L", binary], timeout=120)
    _, strs, _ = run_cmd(run, f"strings-{label}", ["strings", "-a", binary], timeout=300)
    return nm, otool, strs


def linked_package(nm, pkgname):
    """Odin dev-2026-12 emits _package::proc on Darwin. Require defined code."""
    symbol = rf"^[0-9a-fA-F]+\s+\(__TEXT,__text\)\s+.*\s_{re.escape(pkgname)}::\w+"
    return re.search(symbol, nm, re.M) is not None


def check_production_probes(run):
    """Builds real host executables that call the production entry points, so the linker keeps the
    code, then scans the linked image: no gputest symbol or observer class may be present."""
    for name, (pkg, body) in PROBES.items():
        pdir = run.probes / name
        pdir.mkdir()
        needs = {"gpu"} | {pkg}
        imports = "\n".join(
            f'import {p} "{os.path.relpath(ROOT / p, pdir)}"' for p in sorted(needs))
        src = f'package main\n\nimport "core:os"\n{imports}\n\nmain :: proc() {{\n\tif len(os.args) < 99 {{return}}\n{body}}}\n'
        (pdir / "main.odin").write_text(src)
        binary = pdir / f"probe-{name}"
        code, _, log = run_cmd(run, f"build-probe-{name}", ODIN + ["build", pdir, "-o:none", f"-out:{binary}"], timeout=900)
        if code != 0:
            fail(f"probe {name} did not link ({log})")
            continue
        nm, otool, strs = tool_texts(run, f"probe-{name}", binary)
        pkgname = package_name(pkg)
        if pkgname is None or not linked_package(nm, pkgname):
            fail(f"probe {name}: package {pkgname} not linked into the image, so the scan proves nothing ({log})")
        low_nm, low_strs = nm.lower(), strs.lower()
        if "gputest" in low_nm or "gputest" in low_strs:
            fail(f"probe {name}: image references gputest")
        for cls in CLASS_NAMES:
            if cls in strs or cls in nm:
                fail(f"probe {name}: image contains observer class {cls}")
        hashes[f"probe-{name}"] = sha256(binary)


def forbidden_libs(otool):
    return [l for l in ("Metal", "Foundation", "libobjc", "CoreFoundation", "QuartzCore", "CoreGraphics", "CoreText",
                        "AppKit") if re.search(rf"\b{l}\b", otool)]


def check_linkage(run, binary, label):
    """Dynamic libraries stay in the OS; the consumer is the positive witness for the scanners."""
    nm, otool, strs = tool_texts(run, label, binary)
    for path in re.findall(r"^\s+(\S+) \(", otool, flags=re.M):
        if not path.startswith(("/usr/lib/", "/System/Library/")):
            fail(f"{label} links unexpected library {path}")
    if label.startswith("consumer"):
        # Positive witness: the observer classes and gputest symbols ARE detectable when linked.
        for cls in CLASS_NAMES:
            if cls not in strs:
                fail(f"{label}: scanner cannot see observer class {cls}; the production scans prove nothing")
        if not linked_package(nm, "gputest"):
            fail(f"{label}: no gputest symbols linked")
        if not forbidden_libs(otool):
            fail(f"{label}: expected Metal/Foundation in an observing consumer")
    if label.startswith("replay"):
        libs = forbidden_libs(otool)
        if libs:
            fail(f"{label}: replay links native libraries {libs}")
        if linked_package(nm, "gputest") or any(c in strs for c in CLASS_NAMES) or \
                re.search(r"\bMTL|_objc_(msgSend|allocateClassPair|registerClassPair|lookUpClass)", nm):
            fail(f"{label}: replay contains gputest Darwin or observer symbols")


# ---- Gate 2: Lean and its independent Python regeneration --------------------------------

COLUMNS = ("limit", "w", "h", "axis_ok", "decision", "row", "stride", "staged", "packed", "last_staged",
           "last_packed", "staged_fit_exact", "staged_fit_short", "packed_fit_exact", "packed_fit_short")


def decide(limit, w, h):
    """Written from the specification, not from the Odin or Lean source."""
    if limit < 255 or limit > M or w <= 0 or h <= 0:
        return "invalid"
    if (limit - 255) // 4 < w:
        return "add"
    stride = (4 * w + 255) // 256 * 256
    if limit // stride < h:
        return "height"
    return "ok"


def py_row(limit, w, h):
    d = decide(limit, w, h)
    has_row = d in ("height", "ok")
    is_ok = d == "ok"
    s = (4 * w + 255) // 256 * 256 if w > 0 else 0
    staged, packed = h * s, h * 4 * w
    fit = lambda cap, need: 1 if need <= cap else 0
    opt = lambda present, v: v if present else -1
    return (limit, w, h, 1 if (1 <= w <= 16384 and 1 <= h <= 16384) else 0, d,
            opt(has_row, 4 * w), opt(has_row, s), opt(is_ok, staged), opt(is_ok, packed),
            opt(is_ok, (h - 1) * s + 4 * (w - 1)), opt(is_ok, (h - 1) * 4 * w + 4 * (w - 1)),
            opt(is_ok, fit(staged, staged)), opt(is_ok, fit(staged - 1, staged)),
            opt(is_ok, fit(packed, packed)), opt(is_ok, fit(packed - 1, packed)))


def python_keys():
    """The key union of the specification: small limits over a width/height grid, plus the M group
    (axis grid, width neighbors of the addition boundary, heights around M / stride)."""
    keys = []
    for limit in (255, 256, 258, 259, 510, 511, 767, 1023):
        for w in range(-1, 194):
            for h in range(-1, 6):
                keys.append((limit, w, h))
    axis = [-2**63, -1, 0, 1, 2, 63, 64, 65, 127, 128, 129, 16383, 16384, 16385, M]
    mk = [(w, h) for w in axis for h in axis]
    b = (M - 255) // 4
    mk += [(w, 1) for w in (b - 1, b, b + 1)]
    for w in axis:
        if w > 0 and 4 * w + 255 <= M:
            q = M // ((4 * w + 255) // 256 * 256)
            mk += [(w, h) for h in (q - 1, q, q + 1)]
    seen = set()
    for w, h in mk:
        if (w, h) not in seen:
            seen.add((w, h))
            keys.append((M, w, h))
    return keys


def check_lean(run):
    digest = sha256(ROOT / "gputest/Readback.lean")
    print("proofs of gputest/Readback.lean: verify:formal", flush=True)
    code, text, log = run_cmd(run, "lean-vectors", ["mise", "exec", "--", "lean", "--run", "gputest/Readback.lean"],
                              timeout=1800)
    if code != 0:
        return None
    if sha256(ROOT / "gputest/Readback.lean") != digest:
        fail("Readback.lean changed during vector evaluation")
    rows = [l for l in text.split("\n---- STDERR")[0].splitlines() if l.startswith("ROW\t")]
    keys = python_keys()
    (run.art / "keys.tsv").write_text("".join(f"{a}\t{b}\t{c}\n" for a, b, c in keys))
    if len(set(keys)) != len(keys):
        fail("python key generator produced duplicate keys")
    got_keys = [tuple(int(x) for x in l.split("\t")[1:4]) for l in rows]
    if got_keys != keys:
        missing = set(keys) - set(got_keys)
        extra = set(got_keys) - set(keys)
        fail(f"Lean key union differs from the independent specification: {len(rows)} rows vs {len(keys)} keys, "
             f"{len(missing)} missing, {len(extra)} extra, order_ok={sorted(got_keys) == sorted(keys)} ({log})")
        return None
    bad = 0
    for l, k in zip(rows, keys):
        cells = l.split("\t")[1:]
        want = py_row(*k)
        if len(cells) != 15:
            fail(f"Lean row for {k} has {len(cells)} columns, want 15")
            bad += 1
            continue
        for i, (cell, w) in enumerate(zip(cells, want)):
            if cell != str(w):
                fail(f"independent oracle disagrees with Lean at {k} column {COLUMNS[i]}: lean={cell} python={w}")
                bad += 1
                break
        if bad > 10:
            break
    if bad:
        return None
    expected = run.art / "vectors.expected"
    expected.write_text("\n".join(rows) + "\n")
    decisions = {l.split("\t")[5] for l in rows}
    if not {"ok", "invalid", "add", "height"} <= decisions:
        fail(f"Lean vectors lack decision coverage: {sorted(decisions)}")
    print(f"lean vectors: {len(rows)} rows, all 15 columns match the Python oracle, decisions {sorted(decisions)}",
          flush=True)
    if not check_guard_table(run, text, log):
        return None
    return expected


def python_guard_keys():
    """The ordered Cartesian product of the design: operations, then phase 0..8, scope 0..2, probe 0..12."""
    return [(op, ph, sc, pr) for op in GUARD_OPS for ph in range(9) for sc in range(3) for pr in range(13)]


CANON = re.compile(r"^(0|[1-9][0-9]*)$")


def check_guard_table(run, text, log):
    """Lean's GUARD rows: exact key sequence and widths, canonical decimals. Only GUARD lines are saved."""
    guards = [l for l in text.split("\n---- STDERR")[0].splitlines() if l.startswith("GUARD\t")]
    keys = python_guard_keys()
    if len(set(keys)) != len(keys) or len(keys) != GUARD_ROWS:
        fail(f"python guard key generator is inconsistent: {len(keys)} keys, want {GUARD_ROWS}")
        return False
    if len(guards) != GUARD_ROWS:
        fail(f"Lean emitted {len(guards)} GUARD rows, want {GUARD_ROWS} ({log})")
        return False
    bad = 0
    for i, (line, key) in enumerate(zip(guards, keys)):
        cells = line.split("\t")
        if len(cells) != GUARD_CELLS:
            fail(f"GUARD row {i} has {len(cells)} cells, want {GUARD_CELLS}")
            bad += 1
        elif not all(CANON.match(c) for c in cells[2:]):
            fail(f"GUARD row {i} has a non-canonical unsigned decimal: {cells[2:]}")
            bad += 1
        elif (cells[1], int(cells[2]), int(cells[3]), int(cells[4])) != key:
            fail(f"GUARD row {i}: key {cells[1:5]} differs from the independent sequence {key}")
            bad += 1
        elif int(cells[5]) > 13 or int(cells[6]) > 2 or int(cells[8]) > 8 or int(cells[10]) > 1:
            fail(f"GUARD row {i}: result cell out of range {cells[5:]}")
            bad += 1
        if bad > 10:
            break
    if bad:
        return False
    path = run.art / "guards.tsv"
    path.write_bytes(("\n".join(guards) + "\n").encode())
    state["guards"] = path
    state["guard_rows"] = len(guards)
    state["guard_sha256"] = sha256(path)
    statuses = sorted({int(l.split("\t")[5]) for l in guards})
    for need in (0, 1, 2, 3, 4):
        if need not in statuses:
            fail(f"GUARD table never produces status {need}: {statuses}")
            return False
    print(f"lean guards: {len(guards)} rows, keys and widths match the independent generator, statuses {statuses}",
          flush=True)
    return True


# ---- Gate 5: Quint ---------------------------------------------------------------------

def load_states(path):
    data = json.loads(Path(path).read_text())
    return data["states"]


def run_quint(run):
    spec = "gputest/lifecycle.qnt"
    print(f"proofs of {spec}: verify:formal", flush=True)
    qdir = run.art / "quint"
    (qdir / "directed").mkdir(parents=True)
    (qdir / "random").mkdir()
    code, text, log = run_cmd(run, "quint-test-directed", [
        "mise", "exec", "--", "quint", "test", spec, "--backend", "rust", "--seed", str(SEED),
        "--max-samples", "1", "--out-itf", f"{qdir}/directed/{{test}}.itf.json"], timeout=1800)
    if code != 0:
        return None
    directed = sorted((qdir / "directed").glob("*.itf.json"))
    got = {p.name.split(".")[0] for p in directed}
    required = {*DIRECTED_TESTS, "canonicalCandidatesTest"}
    if not required <= got:
        fail(f"directed ITF missing {sorted(required - got)} ({log})")
    # The unwind witness must contain the imbalance case, not only the random traces.
    unwind = [p for p in directed if p.name.startswith("observedUnwindTest.")]
    if unwind:
        states = load_states(unwind[0])
        witness = [s for s in states if isinstance(s.get("act"), dict) and s["act"].get("imb") is True]
        if not witness:
            fail("observedUnwindTest.itf.json has no imbalance (imb=true) witness")
    check_directed_witnesses(directed)
    code, text, log = run_cmd(run, "quint-run-random", [
        "mise", "exec", "--", "quint", "run", spec, "--backend", "rust", "--init", "init", "--step", "step",
        "--invariant", "safe", "--seed", str(SEED), "--max-samples", "100", "--n-traces", "100",
        "--max-steps", "50", "--out-itf", f"{qdir}/random/{{seq}}.itf.json"], timeout=1800)
    if code != 0:
        return None
    random_files = sorted((qdir / "random").glob("*.itf.json"))
    long_traces = 0
    ops = set()
    for p in random_files:
        st = load_states(p)
        long_traces += len(st) >= 10
        ops |= {s.get("act", {}).get("op", str(s.get("act", ""))) if isinstance(s.get("act"), dict) else str(s.get("act")) for s in st}
    if len(random_files) < 50 or long_traces < len(random_files) // 2 or len(ops) < 8:
        fail(f"random ITF too trivial: {len(random_files)} files, {long_traces} long, {len(ops)} distinct acts")
    rcov = coverage(random_files)
    state["coverage_random"] = {op: sorted(s) for op, s in rcov.items()}
    for op in NEW_OPS:
        if not rcov[op]:
            fail(f"random traces never exercised the new operation {op}")
    state["trace_paths"] = {"directed": [str(p) for p in directed],
                            "random": [str(p) for p in random_files]}
    return [str(p) for p in directed], [str(p) for p in random_files]


def num(v):
    """Quint ITF integers are {"#bigint": "N"}. Everything else is returned unchanged."""
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


def trace_steps(path):
    """Every non-start step of a trace with decoded op, slot, outcome, status and key snapshot fields.
    `i` is the state index in the ITF file (state 0 is the start state)."""
    out = []
    for i, s in enumerate(load_states(path)):
        act = s.get("act")
        if not isinstance(act, dict) or act.get("op") == "start":
            continue
        out.append({
            "i": i, "op": act["op"], "slot": num(act["slot"]), "outcome": num(act["outcome"]),
            "imm": act.get("imm"), "status": num(s["status"]),
            "f": {k: num(v) for k, v in s["f"].items()},
            "d": {k: num(v) for k, v in s["d"].items()},
            "k": [{k2: num(v) for k2, v in kk.items()} for kk in s["k"]],
            "c": [{k2: num(v) for k2, v in cc.items()} for cc in s["c"]],
        })
    return out


def coverage(paths):
    """op -> set of statuses seen, for the new operations."""
    cov = {op: set() for op in NEW_OPS}
    for p in paths:
        for st in trace_steps(p):
            if st["op"] in cov:
                cov[st["op"]].add(st["status"])
    return cov


def find_steps(path, pred):
    return [st for st in trace_steps(path) if pred(st)]


# Unique indicated action of each step control: (action name, predicate over the clean trace's steps).
STEP_CONTROLS = {
    "completed-close-false-success": ("close", lambda s: s["op"] == "close" and s["status"] == 3 and s["f"]["scope"] == 2),
    "absent-sibling-observe-false-success": (
        "observe_enter", lambda s: s["op"] == "observe_enter" and s["slot"] == 1 and s["outcome"] == 0
        and s["status"] == 3 and s["f"]["scope"] == 1),
    "unsupported-misclassified": ("make_diag", lambda s: s["op"] == "make_diag" and s["status"] == 13),
}


def check_directed_witnesses(directed):
    """The directed traces must contain the actual transitions, not just run. A trace that is empty or
    mislabeled fails here."""
    by = {Path(p).name.split(".")[0]: str(p) for p in directed}
    cov = coverage(directed)
    state["coverage_directed"] = {op: sorted(s) for op, s in cov.items()}
    for op, need in REQUIRED_DIRECTED_STATUSES.items():
        if not need <= cov[op]:
            fail(f"directed traces lack statuses {sorted(need - cov[op])} for {op} (saw {sorted(cov[op])})")
    if not all(n in by for n in DIRECTED_TESTS):
        return

    def only(name, pred, what):
        hits = find_steps(by[name], pred)
        if len(hits) != 1:
            fail(f"{name}: expected exactly one {what}, found {len(hits)}")
            return None
        return hits[0]

    st = only("diagnosticUnsupportedTest", lambda s: s["status"] == 13, "status-13 step")
    if st and not (st["op"] == "make_diag" and st["outcome"] == 9):
        fail(f"diagnosticUnsupportedTest: the status-13 step is {st['op']} outcome {st['outcome']}")
    malformed = find_steps(by["diagnosticUnsupportedTest"], lambda s: s["outcome"] == 9 and s["op"] != "make_diag")
    if not malformed or any(m["status"] not in (1, 4) for m in malformed) or \
            not any(m["status"] == 4 for m in malformed):
        fail("diagnosticUnsupportedTest: outcome 9 on other operations must give Bad_Input (4)")
    only("absentSiblingTest", STEP_CONTROLS["absent-sibling-observe-false-success"][1],
         "sibling observe_enter refused with Busy after a successful setup")
    only("completedCloseTest", STEP_CONTROLS["completed-close-false-success"][1],
         "close refused with Busy on the designated Completed command")
    unwind = find_steps(by["absentUnwindTest"], lambda s: s["op"] == "observe_exit" and s["f"]["scope"] == 1)
    if not any(s["status"] == 9 and s["k"][0]["ph"] == 8 for s in unwind) or \
            not any(s["status"] == 0 and s["k"][0]["ph"] == 8 for s in unwind):
        fail("absentUnwindTest: no Discard_Required unwind (fault and read-only callback failure) under Absent")
    exits = find_steps(by["absentUnwindTest"], lambda s: s["op"] == "absent_exit" and s["status"] == 0)
    if not exits or not all(s["k"][0]["ph"] == 8 and s["f"]["scope"] == 0 for s in exits):
        fail("absentUnwindTest: absent_exit must preserve Discard_Required and clear the scope")
    borrow = find_steps(by["completedBorrowTest"], lambda s: s["f"]["scope"] == 2)
    if len(borrow) < 8:
        fail("completedBorrowTest: the borrow is not exercised")
    done = find_steps(by["completedBorrowTest"], lambda s: s["op"] == "completed_exit" and s["status"] == 0)
    if len(done) < 2 or not any(s["k"][0]["consumed"] for s in done):
        fail("completedBorrowTest: completed_exit must succeed, also after consumption")
    tg = find_steps(by["diagnosticTargetTest"], lambda s: s["op"] == "diag_target" and s["status"] == 0)
    if len(tg) < 4 or not all(s["d"]["has_target"] for s in tg):
        fail("diagnosticTargetTest: diag_target must succeed in several phases on a textured diagnostic")
    reuse = find_steps(by["scopeCleanupReuseTest"], lambda s: s["op"] == "destroy" and s["status"] == 0)
    if not reuse or reuse[-1]["f"]["scope"] != 0 or reuse[-1]["f"]["observing_count"] != 0:
        fail("scopeCleanupReuseTest: balanced cleanup is missing")


def itf_mutate_phase(src, dst):
    """Sets k[0].ph to Sealed immediately after the first begin."""
    base = json.loads(Path(src).read_text())
    for s in base["states"]:
        act = s.get("act")
        if isinstance(act, dict) and act.get("op") == "begin":
            ph = s["k"][0]["ph"]
            assert ph["#bigint"] == "1", ph
            ph["#bigint"] = "4"
            Path(dst).write_text(json.dumps(base))
            return True
    return False


def replay_all(run, binary, label, traces):
    # The Lean guard table is checked against the real lifecycle.transition before any trace is parsed.
    guards = state.get("guards")
    if guards is None:
        fail("no guard table; the guard replay cannot be skipped")
    else:
        code, text, log = run_cmd(run, f"replay-guards-{label}", [binary, "--guards", guards], timeout=900)
        if code == 0 and not re.search(rf"^MATCH {GUARD_ROWS} guards$", text, flags=re.M):
            fail(f"replay-guards-{label}: exit 0 without 'MATCH {GUARD_ROWS} guards' ({log})")
    run_cmd(run, f"replay-directed-{label}", [binary, *traces[0]], timeout=900)
    run_cmd(run, f"replay-random-{label}", [binary, *traces[1]], timeout=900)
    # Malformed and falsified inputs run only in the control stage, after every clean baseline.


# ---- Gate 3/4: build, test, run ----------------------------------------------------------

def count_tests(d):
    return sum(len(re.findall(r"^@\(test\)", p.read_text(), flags=re.M)) for p in (ROOT / d).glob("*_test.odin"))


def odin_test(run, pkg, opt, env=None):
    want = count_tests(pkg)
    e = {"MTL_DEBUG_LAYER": "1"}
    e.update(env or {})
    code, text, log = run_cmd(run, f"test-{pkg.replace('/', '-')}-{opt}", ODIN + [
        "test", pkg, "-vet", f"-o:{opt}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        "-define:ODIN_TEST_THREADS=1", f"-out:{run.art}/test-{pkg.replace('/', '-')}-{opt}"], env=e, timeout=1800)
    if code == 0:
        m = re.search(r"Finished (\d+) tests?.*All tests were successful", text, flags=re.S)
        if not m or int(m.group(1)) != want or want == 0:
            fail(f"{pkg} {opt}: ran {m.group(1) if m else 'none'} of {want} tests ({log})")
        if pkg == "gputest" and text.splitlines().count("gputest.init: renderer already initialized") != 1:
            fail(f"{pkg} {opt}: expected the busy renderer diagnostic exactly once ({log})")
        if "skipped" in text.lower():
            fail(f"{pkg} {opt}: skipped tests ({log})")


def build(run, pkg, opt, out):
    code, _, _ = run_cmd(run, f"build-{pkg.replace('/', '-')}-{opt}", ODIN + [
        "build", pkg, "-vet", f"-o:{opt}", f"-out:{out}"], timeout=900)
    return code == 0


def parse_consumer(text, cases, label, log):
    m = re.search(r"SUMMARY cases=(\d+) failed=(\d+) expectations=(\d+) leaks=(\d+)", text)
    if not m:
        fail(f"consumer {label}: no SUMMARY ({log})")
        return
    ran, failed, exp, leaks = map(int, m.groups())
    if ran != len(cases) or failed or leaks or exp == 0:
        fail(f"consumer {label}: ran={ran}/{len(cases)} failed={failed} leaks={leaks} expectations={exp} ({log})")
    for c in cases:
        if not re.search(rf"^CASE {c} PASS", text, flags=re.M):
            fail(f"consumer {label}: {c} did not pass ({log})")


def oracle_events():
    """The mixed observed pass: 128 quads (127 + 1 instances), 1 path, 1 sprite, one encoder."""
    def event(kind, length=0, vertices=0, instances=0):
        return dict(kind=kind, encoder=1, length=length, index=0, start=0, vertices=vertices, instances=instances)
    return [event("Open"), event("Vertex", length=4064),
            event("Draw_Instanced", vertices=4, instances=127),
            event("Vertex", length=32), event("Draw_Instanced", vertices=4, instances=1),
            event("Vertex", length=64), event("Fragment", length=64),
            event("Draw", vertices=4, instances=1),
            event("Vertex", length=32), event("Draw", vertices=4, instances=1),
            event("End")]


def oracle_doc():
    return {"vertex_bytes": 4192, "events": oracle_events(), "pixel": [0, 0, 255, 255]}


def write_json(path, doc):
    Path(path).write_text(json.dumps(doc))
    return path


def check_build_and_run(run, vectors, traces):
    bins = {}
    for opt in OPTS:
        odin_test(run, "gputest/lifecycle", opt)
        odin_test(run, "gputest", opt)
        odin_test(run, "gputest/frame", opt)
        vb, cb, rb = (run.art / f"{n}-{opt}" for n in ("vectors", "consumer", "replay"))
        ok_v = build(run, "gputest/vectors", opt, vb)
        ok_c = build(run, "gputest/consumer", opt, cb)
        ok_r = build(run, "gputest/replay", opt, rb)
        if ok_v and vectors is not None:
            run_cmd(run, f"vectors-{opt}", [vb, "--expect", vectors, "--keys", run.art / "keys.tsv"], timeout=900)
            code, text, _ = run_cmd(run, f"vectors-emit-{opt}", [vb, "--keys", run.art / "keys.tsv"], timeout=900)
            got = [l for l in text.split("\n---- STDERR")[0].splitlines() if l.startswith("ROW\t")]
            if got != vectors.read_text().splitlines():
                fail(f"vectors {opt}: emitted rows differ from Lean table")
        if ok_r and traces:
            replay_all(run, rb, opt, traces)
        if ok_c:
            code, listing, _ = run_cmd(run, f"consumer-list-{opt}", [cb, "--list"], timeout=60)
            cases = [l.strip() for l in listing.splitlines() if re.fullmatch(r"[a-z_0-9]+", l.strip())]
            miss = [c for c in REQUIRED_CASES if c not in cases]
            if miss:
                fail(f"consumer lacks cases {miss}")
            code, text, log = run_cmd(run, f"consumer-run-{opt}", [cb, f"--seed={SEED}"],
                                      env={"MTL_DEBUG_LAYER": "1", "ODIN_TEST_FAIL_ON_BAD_MEMORY": "true"},
                                      timeout=1800)
            parse_consumer(text, cases, opt, log)
            # Debug layer off: same cases, same results.
            code, text, log = run_cmd(run, f"consumer-nodebug-{opt}", [cb, f"--seed={SEED}"],
                                      env={"MTL_DEBUG_LAYER": "0"}, timeout=1800)
            parse_consumer(text, cases, opt + "-nodebug", log)
            # Dedicated timed process: only the unobserved case, debug layer off. No observer class
            # may ever have been registered and no control block may exist.
            code, text, log = run_cmd(run, f"consumer-unobserved-{opt}", [cb, "--only=unobserved_timing"],
                                      env={"MTL_DEBUG_LAYER": "0"}, timeout=900)
            m = re.search(r"^UNOBSERVED registered=(\w+) blocks=(\d+) intervals=(\d+)$", text, flags=re.M)
            if not m or m.group(1) != "false" or m.group(2) != "0" or m.group(3) != "20":
                fail(f"consumer unobserved {opt}: observer registered or intervals invalid: {m.group(0) if m else 'no line'} ({log})")
            if not re.search(r"^CASE unobserved_timing PASS", text, flags=re.M):
                fail(f"consumer unobserved {opt}: case did not pass ({log})")
            run_cmd(run, f"consumer-oracle-{opt}", [cb, "--expect", write_json(run.art / f"oracle-{opt}.json", oracle_doc())],
                    env={"MTL_DEBUG_LAYER": "1"}, timeout=900)
        if ok_v and ok_c and ok_r:
            bins[opt] = {"vectors": vb, "consumer": cb, "replay": rb}
            for n, b in bins[opt].items():
                hashes[f"{n}-{opt}"] = sha256(b)
    return bins


# ---- Gate 6: negative controls ------------------------------------------------------------

RESERVATION_GUARD = "if !(designated && (inp.op == .Observe_Enter || inp.op == .Observe_Exit)) {return .Busy, {}}"
CONTROLS = [
    # (name, file, old, new, runner, expected exit, diagnostic regex, trace basename or None)
    ("stride-alignment", "readback.odin", "stride := ((row + 255) / 256) * 256",
     "stride := ((row + 255) / 128) * 128", "vectors", 2, r"MISMATCH key=.*field=stride", None),
    ("height-bound", "readback.odin", "if h > limit / stride {", "if h >= limit / stride {",
     "vectors", 2, r"MISMATCH key=.*field=decision", None),
    ("add-bound", "readback.odin", "if w > (limit - 255) / 4 {", "if w > (limit - 255) / 3 {",
     "vectors", 2, r"MISMATCH key=.*field=decision", None),
    ("not-staged-removed", "lifecycle/lifecycle.odin",
     "if !k.staged && c.storage != .Shared {return .Not_Staged, {}}", "",
     "replay", 2, r"(?s)kind STATE_MISMATCH.*field status: expected 12 actual 0\b", "privateUnstagedTest.itf.json"),
    # The reservation guard is shared by every operation. Each mutation replaces the targeted .Busy
    # refusal by a false success at the guard itself, so the forbidden operation never mutates and the
    # structural invariant stays enabled: the status comparison must be what kills the mutant.
    ("completed-close-false-success", "lifecycle/lifecycle.odin", RESERVATION_GUARD,
     "if !(designated && (inp.op == .Observe_Enter || inp.op == .Observe_Exit)) {if inp.op == .Close {return .Ok, {}}; return .Busy, {}}",
     "replay", 2, r"(?s)kind STATE_MISMATCH.*field status: expected 3 actual 0\b", "completedCloseTest.itf.json"),
    ("absent-sibling-observe-false-success", "lifecycle/lifecycle.odin", RESERVATION_GUARD,
     "if !(designated && (inp.op == .Observe_Enter || inp.op == .Observe_Exit)) {if inp.op == .Observe_Enter {return .Ok, {}}; return .Busy, {}}",
     "replay", 2, r"(?s)kind STATE_MISMATCH.*field status: expected 3 actual 0\b", "absentSiblingTest.itf.json"),
    ("unsupported-misclassified", "lifecycle/lifecycle.odin", "return .Unsupported", "return .Unavailable",
     "replay", 2, r"(?s)kind STATE_MISMATCH.*field status: expected 13 actual 7\b", "diagnosticUnsupportedTest.itf.json"),
]


def link_tree(root):
    """A mutable copy of gputest beside symlinks to every other top level directory."""
    shutil.copytree(ROOT / "gputest", root / "gputest", ignore=shutil.ignore_patterns("*.log"))
    for d in ROOT.iterdir():
        if d.is_dir() and d.name not in ("gputest", ".raven", ".git"):
            (root / d.name).symlink_to(d)


def source_control(run, opt, ctrl, vectors, traces, bins):
    name, rel, old, new, runner, want_exit, diag, trace = ctrl
    root = run.art / "controls" / f"{name}-{opt}"
    link_tree(root)
    target = root / "gputest" / rel
    text = target.read_text()
    if text.count(old) != 1:
        fail(f"control {name}: expected exactly one site, found {text.count(old)}")
        return
    target.write_text(text.replace(old, new))
    binary = root / f"{runner}-control"
    code, _, log = run_cmd(run, f"control-{name}-{opt}-build", ODIN + ["build", root / "gputest" / runner, "-vet",
                                                                      f"-o:{opt}", f"-out:{binary}"],
                           timeout=900)
    if code != 0:
        fail(f"control {name}: mutated copy did not compile; compile errors never count as kills ({log})")
        return
    if runner == "vectors":
        argv = ["--expect", vectors, "--keys", run.art / "keys.tsv"]
    else:
        selected = [p for p in traces[0] if Path(p).name == trace]
        if len(selected) != 1:
            fail(f"control {name}: expected exactly one directed trace named {trace}, found {len(selected)}")
            return
        argv = ["--itf", selected[0]]
    base_code, _, base_log = run_cmd(run, f"control-{name}-{opt}-baseline", [bins[opt][runner], *argv], timeout=900)
    if base_code:
        fail(f"control {name}: unmodified baseline failed ({base_log})")
        return
    code, text, log = run_cmd(run, f"control-{name}-{opt}-run", [binary, *argv], timeout=900, expect_nonzero=True)
    if code != want_exit or not re.search(diag, text):
        fail(f"control {name} {opt}: exit {code} (want {want_exit}) or diagnostic missing ({log})")
        return
    if name in STEP_CONTROLS:
        # The first divergence must be the unique indicated action of the clean trace.
        action, pred = STEP_CONTROLS[name]
        hits = find_steps(selected[0], pred)
        if len(hits) != 1:
            fail(f"control {name}: the clean trace has {len(hits)} indicated actions, want exactly one")
            return
        idx = hits[0]["i"]
        m = re.search(rf"MISMATCH step (\d+) action {action}\b", text)
        # The replay reports the ITF state index (state 0 is start): exactly the clean trace's index.
        if not m or int(m.group(1)) != idx:
            fail(f"control {name} {opt}: first divergence {m.group(0) if m else 'missing'} is not the indicated "
                 f"{action} at state {idx} ({log})")
            return
    print(f"control {name} {opt} killed with exit {code}", flush=True)


OBSERVER_ANCHOR = "sat_add(s, &s.counts.vertex_bytes, u64(length))"


def observer_control(run, opt, bins):
    """A consumer built from a gputest whose observer under-reports vertex bytes must disagree with
    the hand-derived expectation of the mixed pass."""
    root = run.art / "controls" / f"observer-undercount-{opt}"
    link_tree(root)
    target = root / "gputest/observe.odin"
    src = target.read_text()
    old = OBSERVER_ANCHOR
    if src.count(old) != 1:
        fail(f"control observer-undercount: expected exactly one vertex_bytes site, found {src.count(old)}")
        return
    target.write_text(src.replace(old, "sat_add(s, &s.counts.vertex_bytes, u64(length) / 2)"))
    binary = root / "consumer-control"
    code, _, log = run_cmd(run, f"control-observer-{opt}-build", ODIN + ["build", root / "gputest/consumer", "-vet",
                                                                         f"-o:{opt}", f"-out:{binary}"],
                           timeout=900)
    if code != 0:
        fail(f"control observer-undercount did not compile ({log})")
        return
    doc = write_json(run.art / f"oracle-control-{opt}.json", oracle_doc())
    code, _, base_log = run_cmd(run, f"control-observer-{opt}-baseline", [bins[opt]["consumer"], "--expect", doc],
                                env={"MTL_DEBUG_LAYER": "1"}, timeout=900)
    if code:
        fail(f"control observer-undercount: baseline failed ({base_log})")
        return
    code, text, log = run_cmd(run, f"control-observer-{opt}-run", [binary, "--expect", doc],
                              env={"MTL_DEBUG_LAYER": "1"}, timeout=900, expect_nonzero=True)
    if code != 2 or not re.search(r"^MISMATCH vertex_bytes expected 4192 actual 2096$", text, re.M):
        fail(f"control observer-undercount {opt}: expected a vertex_bytes diagnostic ({log})")
    else:
        print(f"control observer-undercount {opt} killed with exit {code}", flush=True)


def expect_exit(run, name, argv, want, diag, env=None):
    code, text, log = run_cmd(run, name, argv, env=env, timeout=900, expect_nonzero=want != 0)
    if code != want or (diag and not re.search(diag, text, flags=re.M)):
        fail(f"{name}: exit {code} (want {want}) or diagnostic /{diag}/ missing ({log})")
    return code == want


def replay_input_controls(run, opt, bins, traces):
    """Unmodified binary, mutated expectation or undecodable input."""
    b = bins[opt]["replay"]
    cdir = run.art / "controls" / f"inputs-replay-{opt}"
    cdir.mkdir(parents=True)
    src = [p for p in traces[0] if Path(p).name == "successReuseTest.itf.json"]
    if len(src) != 1:
        fail("replay controls: successReuseTest trace missing")
        return
    expect_exit(run, f"ctl-replay-{opt}-clean-1", [b, "--itf", src[0]], 0, r"^MATCH")
    mut = cdir / "k0-phase.itf.json"
    if not itf_mutate_phase(src[0], mut):
        fail("replay controls: no begin step to mutate")
        return
    code, text, log = run_cmd(run, f"ctl-replay-{opt}-k0-phase", [b, "--itf", mut], timeout=120, expect_nonzero=True)
    if code != 2 or not (re.search(r"MISMATCH step \d+ action begin", text) and re.search(r"k\[0\]\.phase", text)):
        fail(f"replay k0-phase control: exit {code} (want 2) or it does not name the step and k[0].phase ({log})")
    trunc = cdir / "truncated.itf.json"
    body = Path(src[0]).read_text()
    trunc.write_text(body[: len(body) // 2])
    expect_exit(run, f"ctl-replay-{opt}-truncated", [b, "--itf", trunc], 3, r"ITF decode error")
    # Wrong expected status (exit 2) on the first non-start step.
    base = json.loads(Path(src[0]).read_text())
    step = next(s for s in base["states"] if isinstance(s.get("act"), dict) and s["act"].get("op") != "start")
    old = step["status"]
    step["status"] = {"#bigint": "12" if num(old) != 12 else "0"}
    wrong = cdir / "wrong-status.itf.json"
    wrong.write_text(json.dumps(base))
    expect_exit(run, f"ctl-replay-{opt}-wrong-status", [b, "--itf", wrong], 2, r"field status: expected")
    # Malformed inputs (exit 3): not JSON at all, and a missing required state field.
    (cdir / "garbage.itf.json").write_text("not json")
    expect_exit(run, f"ctl-replay-{opt}-garbage", [b, "--itf", cdir / "garbage.itf.json"], 3, r"ITF decode error")
    base = json.loads(Path(src[0]).read_text())
    del base["states"][1]["status"]
    (cdir / "no-status.itf.json").write_text(json.dumps(base))
    expect_exit(run, f"ctl-replay-{opt}-no-status", [b, "--itf", cdir / "no-status.itf.json"], 3, r"ITF decode error")

    # scope_cmd_gen on an active-scope snapshot: a changed value must mismatch, a deleted field must not decode.
    scoped = [p for p in traces[0] if Path(p).name == "absentScopeTest.itf.json"]
    if len(scoped) != 1:
        fail("replay controls: absentScopeTest trace missing")
        return
    expect_exit(run, f"ctl-replay-{opt}-scope-clean-1", [b, "--itf", scoped[0]], 0, r"^MATCH")
    hits = find_steps(scoped[0], lambda s: s["f"].get("scope") == 1)
    if not hits:
        fail("replay controls: absentScopeTest has no active-scope snapshot")
        return
    idx = hits[0]["i"]
    base = json.loads(Path(scoped[0]).read_text())
    f = base["states"][idx]["f"]
    if "scope_cmd_gen" not in f:
        fail("replay controls: snapshot has no f.scope_cmd_gen")
        return
    f["scope_cmd_gen"] = {"#bigint": str(num(f["scope_cmd_gen"]) + 1)}
    (cdir / "scope-gen.itf.json").write_text(json.dumps(base))
    expect_exit(run, f"ctl-replay-{opt}-scope-gen", [b, "--itf", cdir / "scope-gen.itf.json"], 2,
                r"scope_cmd_gen")
    base = json.loads(Path(scoped[0]).read_text())
    del base["states"][idx]["f"]["scope_cmd_gen"]
    (cdir / "scope-gen-deleted.itf.json").write_text(json.dumps(base))
    expect_exit(run, f"ctl-replay-{opt}-scope-gen-deleted", [b, "--itf", cdir / "scope-gen-deleted.itf.json"], 3,
                r"ITF decode error")
    # New start-state fields: missing and mistyped must not decode.
    for field in ("scope", "observing_count"):
        base = json.loads(Path(src[0]).read_text())
        if field not in base["states"][0]["f"]:
            continue
        saved = base["states"][0]["f"][field]
        del base["states"][0]["f"][field]
        (cdir / f"missing-{field}.itf.json").write_text(json.dumps(base))
        expect_exit(run, f"ctl-replay-{opt}-missing-{field}", [b, "--itf", cdir / f"missing-{field}.itf.json"], 3,
                    r"ITF decode error")
        base["states"][0]["f"][field] = "zero"
        (cdir / f"mistyped-{field}.itf.json").write_text(json.dumps(base))
        expect_exit(run, f"ctl-replay-{opt}-mistyped-{field}", [b, "--itf", cdir / f"mistyped-{field}.itf.json"], 3,
                    r"ITF decode error")
        base["states"][0]["f"][field] = saved
        base["states"][0]["f"]["extra_field"] = {"#bigint": "0"}
        (cdir / f"extra-{field}.itf.json").write_text(json.dumps(base))
        expect_exit(run, f"ctl-replay-{opt}-extra-{field}", [b, "--itf", cdir / f"extra-{field}.itf.json"], 3,
                    r"ITF decode error")

    # Guard table: falsified expected status (exit 2), truncated row (exit 3).
    guards = state.get("guards")
    if guards is not None:
        expect_exit(run, f"ctl-replay-{opt}-guards-clean-1", [b, "--guards", guards], 0, rf"^MATCH {GUARD_ROWS} guards$")
        rows = Path(guards).read_text().splitlines()
        cells = rows[0].split("\t")
        cells[5] = "12" if cells[5] != "12" else "0"
        bad = cdir / "guards-status.tsv"
        bad.write_text("\n".join(["\t".join(cells)] + rows[1:]) + "\n")
        expect_exit(run, f"ctl-replay-{opt}-guards-status", [b, "--guards", bad], 2, r"status")
        cut = cdir / "guards-truncated.tsv"
        cut.write_text("\n".join(rows[:-1] + ["\t".join(rows[-1].split("\t")[:-2])]) + "\n")
        expect_exit(run, f"ctl-replay-{opt}-guards-truncated", [b, "--guards", cut], 3, r"decode error|guard")
        expect_exit(run, f"ctl-replay-{opt}-guards-clean-2", [b, "--guards", guards], 0, rf"^MATCH {GUARD_ROWS} guards$")
    expect_exit(run, f"ctl-replay-{opt}-scope-clean-2", [b, "--itf", scoped[0]], 0, r"^MATCH")
    expect_exit(run, f"ctl-replay-{opt}-clean-2", [b, "--itf", src[0]], 0, r"^MATCH")


def vectors_input_controls(run, opt, bins, vectors):
    b = bins[opt]["vectors"]
    keys = run.art / "keys.tsv"
    cdir = run.art / "controls" / f"inputs-vectors-{opt}"
    cdir.mkdir(parents=True)
    rows = vectors.read_text().splitlines()
    expect_exit(run, f"ctl-vectors-{opt}-clean-1", [b, "--expect", vectors, "--keys", keys], 0, r"^MATCH \d+ rows")

    target = None
    for i, l in enumerate(rows):
        c = l.split("\t")
        if c[1:4] == [str(M), "65", "1"]:
            target = i
    if target is None:
        fail("vectors controls: key (M,65,1) not in the Lean table")
        return
    cells = rows[target].split("\t")
    if cells[1 + 6] != "512":
        fail(f"vectors controls: (M,65,1) stride is {cells[7]}, not 512")
        return
    cells[1 + 6] = "256"
    mutated = rows[:target] + ["\t".join(cells)] + rows[target + 1:]
    p = cdir / "stride.tsv"
    p.write_text("\n".join(mutated) + "\n")
    expect_exit(run, f"ctl-vectors-{opt}-stride", [b, "--expect", p, "--keys", keys], 2,
                rf"^MISMATCH key=\({M},65,1\) field=stride expected=256 actual=512$")

    def variant(name, new_rows, want_diag):
        q = cdir / f"{name}.tsv"
        q.write_text("\n".join(new_rows) + "\n")
        expect_exit(run, f"ctl-vectors-{opt}-{name}", [b, "--expect", q, "--keys", keys], 3, want_diag)

    short = rows[:target] + ["\t".join(rows[target].split("\t")[:-1])] + rows[target + 1:]
    variant("short-row", short, r"ITF decode error")
    extra_cell = rows[:target] + [rows[target] + "\t0"] + rows[target + 1:]
    variant("extra-field", extra_cell, r"ITF decode error")
    variant("duplicate-key", rows + [rows[0]], r"ITF decode error: duplicate key")
    variant("missing-key", rows[:target] + rows[target + 1:], r"ITF decode error: missing key")
    foreign = "\t".join(["ROW", "255", "500", "500"] + rows[0].split("\t")[4:])
    variant("extra-key", rows + [foreign], r"ITF decode error: extra key")
    bad_dec = rows[:target] + [rows[target].replace("\tok\t", "\tfine\t", 1)] + rows[target + 1:]
    variant("bad-decision", bad_dec, r"ITF decode error")
    expect_exit(run, f"ctl-vectors-{opt}-clean-2", [b, "--expect", vectors, "--keys", keys], 0, r"^MATCH \d+ rows")


def consumer_input_controls(run, opt, bins):
    b = bins[opt]["consumer"]
    env = {"MTL_DEBUG_LAYER": "1"}
    cdir = run.art / "controls" / f"inputs-consumer-{opt}"
    cdir.mkdir(parents=True)
    clean = write_json(cdir / "clean.json", oracle_doc())
    expect_exit(run, f"ctl-consumer-{opt}-clean-1", [b, "--expect", clean], 0, r"^MATCH$", env)

    doc = oracle_doc()
    doc["vertex_bytes"] = 4193
    expect_exit(run, f"ctl-consumer-{opt}-vertex-bytes", [b, "--expect", write_json(cdir / "vb.json", doc)], 2,
                r"^MISMATCH vertex_bytes expected 4193 actual 4192$", env)

    doc = oracle_doc()
    doc["events"][1], doc["events"][2] = doc["events"][2], doc["events"][1]
    expect_exit(run, f"ctl-consumer-{opt}-events-swap", [b, "--expect", write_json(cdir / "swap.json", doc)], 2,
                r"^MISMATCH events\[1\]\.kind expected Draw_Instanced actual Vertex$", env)

    doc = oracle_doc()
    doc["pixel"][0] = 1
    expect_exit(run, f"ctl-consumer-{opt}-pixel", [b, "--expect", write_json(cdir / "pixel.json", doc)], 2,
                r"^MISMATCH pixel\(0,0\)\.B expected 1 actual 0$", env)

    (cdir / "malformed.json").write_text('{"vertex_bytes": 4192, "events": [')
    expect_exit(run, f"ctl-consumer-{opt}-malformed", [b, "--expect", cdir / "malformed.json"], 3, r"ITF decode error", env)

    doc = oracle_doc()
    doc["extra"] = 1
    expect_exit(run, f"ctl-consumer-{opt}-extra-field", [b, "--expect", write_json(cdir / "extra.json", doc)], 3,
                r"ITF decode error", env)

    doc = oracle_doc()
    doc["events"][0]["surprise"] = 1
    expect_exit(run, f"ctl-consumer-{opt}-extra-event-field", [b, "--expect", write_json(cdir / "event.json", doc)], 3,
                r"ITF decode error", env)

    doc = oracle_doc()
    doc["events"][0]["kind"] = "Nonsense"
    expect_exit(run, f"ctl-consumer-{opt}-bad-kind", [b, "--expect", write_json(cdir / "kind.json", doc)], 3,
                r"ITF decode error", env)
    expect_exit(run, f"ctl-consumer-{opt}-clean-2", [b, "--expect", clean], 0, r"^MATCH$", env)


FRAME_SWAP = "for i := 0; i < len(bytes); i += 4 {bytes[i], bytes[i + 2] = bytes[i + 2], bytes[i]}"


def frame_channel_control(run, opt):
    root = run.art / f"frame-no-swap-{opt}"
    root.mkdir()
    link_tree(root)
    pkg = root / "gputest/frame"
    src = pkg / "frame.odin"
    swap = FRAME_SWAP
    text = src.read_text()
    if text.count(swap) != 1:
        fail(f"{src}: expected one RGBA swap for the control")
        return
    src.write_text(text.replace(swap, ""))
    code, output, log = run_cmd(run, f"control-frame-no-swap-{opt}", ODIN + [
        "test", pkg, "-vet", f"-o:{opt}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        "-define:ODIN_TEST_THREADS=1", f"-out:{root}/frame-test"],
        env={"MTL_DEBUG_LAYER": "1"}, timeout=1800, expect_nonzero=True)
    if code != 1 or "RGBA channel order" not in output or "Finished 3 tests" not in output:
        fail(f"frame {opt}: swap control did not fail at the channel assertion ({log})")


CANON_COLOR = 'if (t._1 == "begin") t._3 else 0, if (t._1 == "make_color")'
CANON_MUTANT = 'if (t._1 == "begin") 0 else 0, if (t._1 == "make_color")'


def canonical_control(run):
    mutant = run.art / "quint" / "canonical-mutant.qnt"
    baseline = (ROOT / "gputest/lifecycle.qnt").read_text()
    mutant.write_text(baseline.replace(CANON_COLOR, CANON_MUTANT, 1))
    code, text, log = run_cmd(run, "quint-canonical-mutant", [
        "mise", "exec", "--", "quint", "test", mutant, "--backend", "rust", "--seed", str(SEED),
        "--match", "^canonicalCandidatesTest$", "--max-samples", "1"],
        timeout=1800, expect_nonzero=True)
    if (code != 1 or not re.search(r"(?m)^\s*1\) canonicalCandidatesTest failed after 1 test\(s\)$", text)
            or "Error [QNT508]: Expect condition does not hold true" not in text):
        fail(f"canonical candidate mutant did not fail its directed assertion ({log})")


def source_controls(run, vectors, traces, bins):
    canonical_control(run)
    for opt in OPTS:
        for ctrl in CONTROLS:
            source_control(run, opt, ctrl, vectors, traces, bins)
        frame_channel_control(run, opt)
        observer_control(run, opt, bins)


def run_controls(run, vectors, traces, bins):
    for opt in OPTS:
        if opt not in bins:
            fail(f"no baseline binaries for -o:{opt}; controls cannot run")
            continue
        before = {n: sha256(p) for n, p in bins[opt].items()}
        replay_input_controls(run, opt, bins, traces)
        vectors_input_controls(run, opt, bins, vectors)
        consumer_input_controls(run, opt, bins)
        for n, p in bins[opt].items():
            if sha256(p) != before[n] or sha256(p) != hashes[f"{n}-{opt}"]:
                fail(f"baseline binary {n}-{opt} changed during the controls")


def main():
    require_root()
    run = Run()
    status = 1
    try:
        print(f"artifacts: {run.art}\nprobes: {run.probes}\nprivate run: {run.tmp}\nseed: {SEED}", flush=True)
        vers = versions(run)
        if "UNAVAILABLE" in vers.values():
            fail("a tool version probe failed")
        check_imports()
        check_required_tests()
        check_dependencies(run)
        check_production_probes(run)
        vectors = check_lean(run)
        traces = run_quint(run)
        if vectors is None:
            fail("no Lean vectors; comparison cannot be skipped")
        if traces is None:
            fail("no Quint traces; replay cannot be skipped")
        bins = check_build_and_run(run, vectors, traces)
        for opt, group in bins.items():
            for label, b in group.items():
                check_linkage(run, b, f"{label}-{opt}")
        if not failures and vectors is not None and traces is not None:
            run_controls(run, vectors, traces, bins)
            anchors = [fault_controls.Anchor(name, "gputest/" + rel, old) for name, rel, old, *_ in CONTROLS]
            anchors += [fault_controls.Anchor("frame-no-swap", "gputest/frame/frame.odin", FRAME_SWAP),
                        fault_controls.Anchor("observer-undercount", "gputest/observe.odin", OBSERVER_ANCHOR),
                        fault_controls.Anchor("canonical-color", "gputest/lifecycle.qnt", CANON_COLOR)]
            fault_controls.gate("test:gputest", len(bins), anchors,
                                lambda: source_controls(run, vectors, traces, bins), root=ROOT)
            for opt, group in bins.items():
                for name, path in group.items():
                    if sha256(path) != hashes[f"{name}-{opt}"]:
                        fail(f"baseline binary {name}-{opt} changed during source controls")
        else:
            fail("baseline not clean; negative controls were not run")
        (run.art / "summary.json").write_text(json.dumps(
            {"seed": SEED, "versions": vers, "artifacts": str(run.art), "binary_sha256": hashes,
             "guard_rows": state.get("guard_rows"),
             "guard_sha256": sha256(state["guards"]) if state.get("guards") else None,
             "coverage_directed": state.get("coverage_directed"),
             "coverage_random": state.get("coverage_random"),
             "trace_paths": state.get("trace_paths"),
             "source_sha256": {str(p.relative_to(ROOT)): sha256(p) for p in sorted((ROOT / "gputest").rglob("*"))
                               if p.is_file() and p.suffix in (".odin", ".qnt", ".lean", ".py")},
             "checks": records, "failures": failures, "warnings": warnings},
            indent=2))
        print(f"summary: {run.art / 'summary.json'}")
        print("GPUTEST CHECK PASSED" if not failures else f"GPUTEST CHECK FAILED ({len(failures)} failures)")
        status = 0 if not failures else 1
    finally:
        run.cleanup()
    return status


if __name__ == "__main__":
    sys.exit(main())
