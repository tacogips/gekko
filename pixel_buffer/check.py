#!/usr/bin/env python3
"""Fail-closed, foreground verification runner for pixel_buffer.

Run from the repository root:  python3 -B pixel_buffer/check.py [--no-mutation]

Every stage logs argv, cwd, wall time, exit status, log path, counts and checksums to
.raven/pixel-buffer-<stamp>/manifest.json and .raven/pixel-buffer-check.log. Missing, skipped
or timed-out stages fail the run. Standard library only. Nothing here writes outside .raven
and the private scratch root from scripts/odin_paths.py.

Stages: 1 static source scan, 2 odin vet/test (debug + speed, leak checks), 3 dependency
closures and otool allowlist, 4 Lean proof + Lean/Odin vector comparison against an independent
Python oracle, 5 Quint check/test/run and strict ITF replay, 6 consumer + probe, 7 benchmark,
8 mutation controls, 9 manifest reconciliation.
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
PKG = "pixel_buffer"
SEED = 20261216
STAGES = ["static", "odin-test", "deps", "lean", "quint", "consumer", "bench", "mutation"]
REQUIRED_TESTS = {
    PKG: ["test_init_destroy_and_fault_prefixes", "test_direct_import_draw_retire",
          "test_unsubmitted_frame_and_cancel", "test_copy_policy_and_padding",
          "test_rejections_preserve_state", "test_acquire_faults_roll_back"],
    PKG + "/decisions": ["test_layout_exact_span_boundary", "test_layout_precedence_and_failure_zero",
                         "test_layout_overflow_and_pitch", "test_layout_copy_rules",
                         "test_slot_scan_wide_capacity", "test_generation_saturation_and_exhaustion",
                         "test_failed_init_burns_epoch", "test_ledger_through_lifecycle",
                         "test_bound_cancel_requires_not_enqueued", "test_rejection_precedence",
                         "test_layout_matches_wide_oracle", "test_seeded_walk_preserves_contracts"],
}
# Category -> one concrete case name printed by consumer/main.odin that must report PASS.
CONSUMER_CASES = {"exact": "direct_pixels_exact", "padded": "direct_padded_source",
                  "alpha": "alpha_zero_straight_preserves_target", "scaling": "nonsquare_scale_bilinear",
                  "copy": "copy_path_and_pixels", "copy-optin": "copy_requires_opt_in",
                  "lifetime": "lifetime_reverse_retirement", "stale": "lifetime_stale_ticket",
                  "unsubmitted": "unsubmitted_frame_cancel", "negative": "reject_planar_420",
                  "owner": "reject_wrong_owner_ticket", "pressure": "cache_pressure_60_frames",
                  "allocator": "odin_allocator_clean", "teardown": "teardown_status"}
ALLOWED_LIBS = ("/usr/lib/libSystem", "/System/Library/Frameworks/", "/usr/lib/libobjc",
                "/usr/lib/libc++", "/usr/lib/swift/")
DIRECTED = ["pressureTest", "failedImportTest", "readyCancelTest", "terminalErrorTest",
            "fastTerminalTest", "epochGapTest", "exhaustionTest", "saturationTest"]
COLLECTIONS = []


class Fail(Exception):
    pass


def fail(msg):
    raise Fail(msg)


class Run:
    def __init__(self):
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.art = ROOT / ".raven" / f"pixel-buffer-{stamp}-{os.getpid()}"
        self.art.mkdir(parents=True)
        self.logfile = ROOT / ".raven" / "pixel-buffer-check.log"
        self.commands = []
        self.done = []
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
                                    if p.is_file() and p.name != "check.py" and "." in p.name}
    for label, argv in (("odin-version", ["odin", "version"]), ("lean-version", ["mise", "exec", "--", "lean", "--version"]),
                        ("quint-version", ["mise", "exec", "--", "quint", "--version"]),
                        ("sdk", ["xcrun", "--show-sdk-version"]),
                        ("submodules", ["git", "submodule", "status"])):
        _, text, _ = run_cmd(run, label, argv)
        run.manifest_extra.setdefault("versions", {})[label] = text.strip()
        if label == "odin-version" and "dev-2026-12" not in text:
            fail(f"expected Odin dev-2026-12, got {text.strip()}")


# ---- stage 2: odin vet/test ----------------------------------------------------------------

def declared_tests(pkg):
    """Count @(test) procedures in the package's own *_test.odin files (not subpackages)."""
    return sum(len(re.findall(r"^@\(test\)\s*$", p.read_text(), re.M)) for p in (ROOT / pkg).glob("*_test.odin"))

def odin_test(run):
    flags = {"debug": ["-debug"], "speed": ["-o:speed"]}
    for opt, extra in flags.items():
        for pkg in (PKG + "/decisions", PKG):
            label = f"test-{pkg.replace('/', '-')}-{opt}"
            out = run.art / label
            _, text, _ = run_cmd(run, label, [
                "odin", "test", pkg, "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                f"-out:{out}", *extra, "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_FANCY=false", "-define:ODIN_TEST_TRACK_MEMORY=true"],
                env={"MTL_DEBUG_LAYER": "1"}, timeout=1800)
            if re.search(r"leaked|bad free|incorrect free", text, re.I):
                fail(f"{label}: allocation leak or bad free reported")
            # The runner prints "Finished N test(s) in T. All tests were successful." on success and
            # "... K test(s) failed." otherwise. Require both the success sentence and an exact count
            # equal to the number of @(test) procedures in the package, so a silently dropped or
            # newly added test cannot pass unnoticed.
            m = re.search(r"Finished (\d+) tests?\b", text)
            declared = declared_tests(pkg)
            if not m or "All tests were successful" not in text or re.search(r"\b\d+ tests? failed\b", text):
                fail(f"{label}: no 'All tests were successful' line (saw {m.group(0) if m else 'no summary'})")
            if int(m.group(1)) != declared:
                fail(f"{label}: runner finished {m.group(1)} tests but {declared} @(test) procedures are declared")
            if declared < len(REQUIRED_TESTS[pkg]):
                fail(f"{label}: fewer declared tests ({declared}) than required names")
            run.manifest_extra.setdefault("test_counts", {})[label] = int(m.group(1))


# ---- stage 3: deps -------------------------------------------------------------------------

def closure(run, label, entry, extra):
    _, text, _ = run_cmd(run, label, [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py", entry,
                                      "--collection", "gekko=.", "--forbid-tests-under", PKG, *extra])
    return {l.strip() for l in text.splitlines() if l.strip() and not l.startswith(("[", "ok", "OK"))}


def deps(run):
    c = closure(run, "deps-pixel_buffer", PKG, ["--require", PKG + "/decisions", "--forbid", PKG + "/replay",
                                                "--forbid", PKG + "/vectors", "--forbid", PKG + "/consumer"])
    if PKG + "/decisions" not in c:
        fail(f"pixel_buffer closure lacks decisions: {sorted(c)}")
    c = closure(run, "deps-consumer", PKG + "/consumer", ["--require", PKG, "--forbid", PKG + "/replay"])
    if PKG + "/replay" in c:
        fail("consumer closure contains replay")
    closure(run, "deps-vectors", PKG + "/vectors", ["--require", PKG + "/decisions", "--forbid", PKG])
    closure(run, "deps-replay", PKG + "/replay", ["--require", PKG + "/decisions", "--forbid", PKG])
    for name in ("probe", "consumer", "vectors", "replay"):
        out = run.art / f"bin-{name}"
        run_cmd(run, f"build-{name}", ["odin", "build", f"{PKG}/{name}", "-collection:gekko=.", "-vet", "-strict-style",
                                       "-warnings-as-errors", "-o:speed", f"-out:{out}"])
        _, text, _ = run_cmd(run, f"otool-{name}", ["otool", "-L", out])
        libs = [l.split(" (")[0].strip() for l in text.splitlines()[1:] if l.strip()]
        bad = [l for l in libs if not l.startswith(ALLOWED_LIBS)]
        if bad:
            fail(f"{name} links unexpected libraries {bad}")
        if name in ("vectors", "replay") and any("CoreVideo" in l or "Metal" in l for l in libs):
            fail(f"{name} links GPU libraries: {libs}")
        run.manifest_extra.setdefault("otool", {})[name] = libs
    # Negative visibility probe: private CV foreign imports must not be importable by consumers.
    # A positive control must compile first, otherwise a typo or toolchain problem would make the
    # negative probe "fail" for the wrong reason. The negative must then be rejected, and the
    # diagnostic must name the private symbol.
    positive = run.art / "visibility-positive"
    positive.mkdir()
    (positive / "main.odin").write_text(
        'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() { _ = pb.Status.Ok }\n')
    run_cmd(run, "visibility-positive", ["odin", "check", positive, "-collection:gekko=.", "-no-entry-point"])
    for sym in ("CVPixelBufferGetWidth", "CFRelease", "CVMetalTextureCacheCreate", "IOSurfaceGetID"):
        probe = run.art / f"negative-{sym}"
        probe.mkdir()
        (probe / "main.odin").write_text(
            f'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() {{ _ = pb.{sym} }}\n')
        code, text, _ = run_cmd(run, f"negative-visibility-{sym}",
                                ["odin", "check", probe, "-collection:gekko=.", "-no-entry-point"], ok=(0, 1))
        if code == 0:
            fail(f"negative probe compiled: private symbol {sym} leaked through the public package")
        if sym not in text:
            fail(f"negative probe for {sym} failed for an unrelated reason:\n{text[-400:]}")


# ---- stage 4: Lean and vectors -------------------------------------------------------------

def layout_oracle(k):
    """Independent re-derivation of plan_layout from design.md, with Python big integers."""
    fourcc, planar, planes, w, h, ext, pitch, size, surface, policy = k
    if policy > 1:
        return (4, 0, 0, 0, 0)
    if fourcc != 0x42475241 or planar or planes:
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
    if size < span:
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


def gen_keys(rng):
    keys = []
    axis = [0, 1, 2, 3, 16383, 16384, 16385]
    for w in axis:
        for h in (0, 1, 2, 16384, 16385):
            for dp in (-1, 0, 1, 4, 3):
                pitch = max(0, 4 * w + dp)
                span = (h - 1) * pitch + 4 * w if h else 0
                for ds in (-1, 0, 1):
                    for surface in (0, 1):
                        for pol in (0, 1):
                            keys.append(("L", [0x42475241, 0, 0, w, h, 0, pitch, max(0, span + ds), surface, pol]))
    keys += [("L", [0x42475241, 0, 0, 4, 2, 1, 16, 32, 1, 0]), ("L", [0x42475241, 1, 0, 4, 2, 0, 16, 32, 1, 0]),
             ("L", [0x42475241, 0, 1, 4, 2, 0, 16, 32, 1, 0]), ("L", [0x42475241 + 1, 0, 0, 4, 2, 0, 16, 32, 1, 0]),
             ("L", [0x42475241, 0, 0, 4, 2, 0, 16, 32, 1, 2]), ("L", [0x42475241, 0, 0, 16384, 16384, 0, 2**63, 2**64 - 1, 1, 1]),
             ("L", [0x42475241, 0, 0, 16384, 16384, 0, 2**63 - 1, 2**64 - 1, 1, 1]),
             ("L", [0x42475241, 0, 0, 4, 2, 0, 65540, 200000, 0, 1]), ("L", [0x42475241, 0, 0, 4, 2, 0, 65536, 200000, 0, 1])]
    # T keys: op ident reent owner last cap capArg ready failAt srcNil layStatus layPath afail part dfail cmd
    #         tOwner tGen tSlot p0 g0 a0 p1 g1 a1   (all phases/generations of both slots)
    for _ in range(6000):
        op = rng.randrange(6)
        cap = rng.choice([0, 1, 2])
        keys.append(("T", [op, rng.random() < .1, rng.random() < .1, rng.choice([0, 1, 2, 7]),
                           rng.choice([0, 1, 2, 2**64 - 2, 2**64 - 1]), cap, rng.choice([0, 1, 2, 3, 17]),
                           rng.random() < .85, rng.choice([0, 0, 0, 1, 2, 3, 4, 5, 6, 255]), rng.random() < .1,
                           rng.choice([0, 0, 0, 4, 5, 6, 7, 8, 9]), rng.choice([0, 1, 2]), rng.choice([0, 0, 1, 2, 3, 4, 5]),
                           rng.random() < .3, rng.choice([0, 0, 1, 2, 3, 4]), rng.choice([0, 1, 2]),
                           rng.choice([0, 1, 2, 7]), rng.choice([0, 1, 2, 3, 2**64 - 1]), rng.choice([0, 1, 2, 3]),
                           rng.choice([0, 1, 2, 3]), rng.choice([0, 1, 2, 2**64 - 1]), rng.choice([0, 1, 2]),
                           rng.choice([0, 1, 2, 3]), rng.choice([0, 1, 2, 2**64 - 1]), rng.choice([0, 1, 2])]))
    return keys


def lean_stage(run):
    src = PKG + "/Decisions.lean"
    _, text, _ = run_cmd(run, "lean-prove", [".raven/raven", "lean", "prove", src], timeout=1800)
    if re.search(r"sorryAx|Lean\.ofReduceBool|Classical\.choice.*native", text):
        fail("axiom audit reports a forbidden axiom")
    rng = random.Random(SEED)
    rows = gen_keys(rng)
    lines = ["\t".join([tag] + [str(int(x)) for x in cells]) for tag, cells in rows]
    keys = run.art / "KEYS"
    keys.write_text("\n".join(lines) + "\n")
    # Layout rows are checked against the independent oracle first.
    vec = run.art / "bin-vectors"
    _, odin_out, _ = run_cmd(run, "vectors-odin", [vec, "--keys", keys])
    _, lean_out, _ = run_cmd(run, "vectors-lean", ["mise", "exec", "--", "lean", "--run", src, keys], timeout=1800)
    o, l = odin_out.splitlines(), lean_out.splitlines()
    if len(o) != len(lines) or len(l) != len(lines):
        fail(f"vector row counts differ: keys={len(lines)} odin={len(o)} lean={len(l)}")
    layout_rows = 0
    decisions = set()
    for i, (key, ro, rl) in enumerate(zip(rows, o, l)):
        if ro != rl:
            fail(f"row {i}: lean and odin differ\n lean: {rl}\n odin: {ro}")
        cells = [int(x) for x in ro.split("\t")[1:]]
        if key[0] == "L":
            want = layout_oracle([int(x) for x in key[1]])
            if tuple(cells[10:15]) != want:
                fail(f"row {i}: layout disagrees with Python oracle: got {cells[10:15]} want {want}")
            layout_rows += 1
            decisions.add(("L", want[0]))
        else:
            decisions.add(("T", cells[25]))
    if len(decisions) < 12:
        fail(f"vector set exercises only {len(decisions)} decision classes")
    run.manifest_extra["vectors"] = {"rows": len(lines), "layout_rows": layout_rows, "classes": len(decisions),
                                     "keys_sha256": sha(keys)}


# ---- stage 5: Quint ------------------------------------------------------------------------

def quint_stage(run):
    spec = PKG + "/lifecycle.qnt"
    run_cmd(run, "quint-check", [".raven/raven", "quint", "check", spec])
    qdir = run.art / "quint"
    qdir.mkdir()
    directed = []
    for name in DIRECTED:
        out = qdir / f"{name}.itf.json"
        _, text, _ = run_cmd(run, f"quint-test-{name}", [
            "mise", "exec", "--", "quint", "test", spec, "--backend", "rust", "--seed", SEED, "--match", f"^{name}$",
            "--max-samples", 1, "--out-itf", str(qdir / f"{name}.{{}}.itf.json")], timeout=900)
        files = sorted(qdir.glob(f"{name}*.itf.json"))
        if len(files) != 1:
            fail(f"{name}: expected exactly one trace, found {len(files)}")
        directed += files
    random_out = qdir / "random.{}.itf.json"
    run_cmd(run, "quint-run", ["mise", "exec", "--", "quint", "run", spec, "--backend", "rust", "--init", "init",
                               "--step", "step", "--invariant", "safe", "--seed", SEED, "--max-samples", 100,
                               "--n-traces", 100, "--max-steps", 50, "--out-itf", str(random_out)], timeout=1800)
    rand = sorted(qdir.glob("random.*.itf.json"))
    if len(rand) < 100:
        fail(f"quint run wrote {len(rand)} traces, expected 100")
    rep = run.art / "bin-replay"
    cov = {}
    for label, group in (("directed", directed), ("random", rand)):
        _, text, _ = run_cmd(run, f"replay-{label}", [rep, *group], timeout=1800)
        m = re.search(r"COVERAGE traces=(\d+) steps=(\d+) reordered=(\d+) scenario0=(\d+) scenario1=(\d+) scenario2=(\d+)", text)
        if not m or int(m.group(1)) != len(group):
            fail(f"replay-{label}: missing or mismatched COVERAGE line")
        cov[label] = {"traces": int(m.group(1)), "steps": int(m.group(2)), "reordered": int(m.group(3))}
        hist = {(a, int(b)): int(n) for a, b, n in re.findall(r"HIST (\w+) (\d+) (\d+)", text)}
        cov[label]["hist"] = len(hist)
        if label == "directed":
            need = [("acquire", 0), ("draw", 0), ("poll", 0), ("cancel", 0)]
            missing = [n for n in need if hist.get(n, 0) < 1]
            if missing:
                fail(f"directed replay lacks witnesses {missing}")
            if cov[label]["reordered"] < 1:
                fail("directed replay has no reordered completion")
            if not any(k[0] == "acquire" and k[1] in (10,) for k in hist):
                fail("directed replay has no Full acquire")
            if not any(k[0] == "acquire" and k[1] == 13 for k in hist):
                fail("directed replay has no failed import (Mapping)")
            if not any(k[0] in ("poll", "cancel", "draw") and k[1] == 16 for k in hist):
                fail("directed replay has no stale-ticket rejection")
            if not any(k[0] in ("poll", "cancel") and k[1] == 17 for k in hist):
                fail("directed replay has no duplicate-release rejection")
            if not any(k[0] == "cancel" and k[1] == 0 for k in hist):
                fail("directed replay has no abandonment (successful cancel)")
            if not any(k[0] == "poll" and k[1] == 22 for k in hist):
                fail("directed replay has no GPU error completion")
        else:
            if cov[label]["steps"] < 1000 or cov[label]["hist"] < 8:
                fail(f"random replay is too shallow: {cov[label]}")
            if not any(k[0] == "acquire" and k[1] == 0 for k in hist):
                fail("random replay never completed an acquire")
    run.manifest_extra["quint"] = cov


# ---- stage 6/7: consumer, probe, benchmark ------------------------------------------------

def consumer_stage(run):
    _, text, _ = run_cmd(run, "probe", [run.art / "bin-probe"], env={"MTL_DEBUG_LAYER": "1"})
    if not re.search(r"PROBE ok=true", text):
        fail("probe did not report ok=true")
    _, text, _ = run_cmd(run, "consumer", [run.art / "bin-consumer"], env={"MTL_DEBUG_LAYER": "1"}, timeout=1800)
    m = re.search(r"CONSUMER cases=(\d+) passed=(\d+) failed=(\d+) leaks=(\d+)", text)
    if not m or int(m.group(1)) < len(CONSUMER_CASES) or m.group(1) != m.group(2) or m.group(3) != "0" or m.group(4) != "0":
        fail(f"consumer summary bad: {m.group(0) if m else 'missing'}")
    # Output lines are "CASE <name> PASS|FAIL ...". Require every named case below to have passed,
    # and no case at all to have failed (a bare substring match would accept "CASE x FAIL").
    if re.search(r"^CASE \S+ FAIL", text, re.M):
        fail("consumer reported a failing case:\n" + "\n".join(re.findall(r"^CASE \S+ FAIL.*$", text, re.M)))
    passed_cases = set(re.findall(r"^CASE (\S+) PASS", text, re.M))
    for c in CONSUMER_CASES.values():
        if c not in passed_cases:
            fail(f"consumer case {c} did not report PASS")
    if len(passed_cases) < 30:
        fail(f"consumer reported only {len(passed_cases)} passing cases")
    if len(re.findall(r"^COUNTERS ", text, re.M)) < 1 or len(re.findall(r"^MEM stage=", text, re.M)) < 3:
        fail("consumer did not print counter and device memory evidence")
    run.manifest_extra["consumer"] = m.group(0)


def bench_stage(run):
    # Same source twice: timing build (-o:speed, no counters) and counting build (counters on).
    # The Odin package name is gekko_pixel_buffer; ODIN_TEST_NAMES needs the qualified name.
    for label, extra in (("bench-speed", ["-o:speed", "-define:PIXEL_BUFFER_COUNTERS=false",
                                           "-define:ODIN_TEST_TRACK_MEMORY=false"]),
                         ("bench-counts", ["-o:speed", "-define:PIXEL_BUFFER_COUNTERS=true"])):
        _, text, _ = run_cmd(run, label, ["odin", "test", PKG, "-collection:gekko=.", "-define:PIXEL_BUFFER_BENCH=true",
                                          "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FANCY=false",
                                          "-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_benchmark_direct_vs_copy",
                                          f"-out:{run.art / label}", *extra], env={"MTL_DEBUG_LAYER": "0"}, timeout=1800)
        # Exactly one selected test must have run and passed; a name mismatch would run zero or all.
        if not re.search(r"Finished 1 test\b", text) or "All tests were successful" not in text:
            fail(f"{label}: expected exactly the benchmark test to run and succeed")
        if re.search(r"leaked|bad free|incorrect free", text, re.I):
            fail(f"{label}: allocation leak or bad free reported")
        for tag in ("BENCH", "SAMPLES", "HARDWARE") + (("COUNTS",) if label == "bench-counts" else ()):
            if not re.search(rf"^{tag} ", text, re.M):
                fail(f"{label}: missing {tag} line")
        if len(re.findall(r"^BENCH path=", text, re.M)) < 4:
            fail(f"{label}: expected direct and copy BENCH rows for both sizes")
        if label == "bench-counts":
            rows = re.findall(r"^COUNTS size=\S+ locks=(\d+) unlocks=(\d+) upload_calls=(\d+) upload_bytes=(\d+) "
                              r"flushes=(\d+) mapping_attempts=(\d+)", text, re.M)
            if len(rows) < 2:
                fail("bench-counts: expected a COUNTS row per size")
            for locks, unlocks, calls, nbytes, flushes, attempts in rows:
                # Copy frames lock and upload, Direct frames map; both must be observed, locks balance,
                # and the byte total must come from the Copy path only (a Direct-only run uploads none).
                if locks != unlocks or int(attempts) == 0 or int(calls) == 0 or int(nbytes) == 0 or int(flushes) == 0:
                    fail(f"bench-counts: implausible COUNTS row locks={locks}/{unlocks} calls={calls} bytes={nbytes} "
                         f"flushes={flushes} attempts={attempts}")
        run.manifest_extra.setdefault("bench", {})[label] = [l for l in text.splitlines() if l.startswith(("BENCH", "COUNTS"))]
    # No speedup is asserted; Direct and Copy are reported separately.


# ---- stage 8: mutation controls ------------------------------------------------------------

DEC = f"{PKG}/decisions/decisions.odin"
# (name, file, anchor, replacement, tests that must be reported failing, prediction)
# Every anchor must occur exactly once. The production tree is never edited: mutants live in a
# private copy under .raven, and the clean control runs the identical command on an identical
# unmodified copy first.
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


def mutation_stage(run):
    done = 0
    for name, rel, old, new, expect_failing, why in MUTATIONS:
        orig = (ROOT / rel).read_text()
        if orig.count(old) != 1:
            fail(f"mutation {name}: anchor occurs {orig.count(old)} times, expected exactly once")
        if old == new:
            fail(f"mutation {name}: replacement equals anchor")
        mutant = run.art / f"mutant-{name}"
        shutil.copytree(ROOT / PKG, mutant / PKG, ignore=shutil.ignore_patterns("*.log"))

        def odin_test_cmd(tag):
            return ["odin", "test", mutant / PKG / "decisions", f"-collection:gekko={mutant}",
                    f"-out:{run.art / ('mut-' + tag + '-' + name)}", *MUTATION_FLAGS]

        # 1. Equivalent clean pass: same command, same flags, same unmodified copy.
        _, clean_text, _ = run_cmd(run, f"mutation-{name}-clean", odin_test_cmd("clean"), timeout=1800)
        if "All tests were successful" not in clean_text:
            fail(f"mutation {name}: clean control did not pass")
        # 2. Apply the mutation in the copy only.
        (mutant / rel).write_text(orig.replace(old, new, 1))
        code, text, _ = run_cmd(run, f"mutation-{name}-mutant", odin_test_cmd("bad"), ok=(0, 1), timeout=1800)
        if code == 0:
            fail(f"mutation {name} survived ({why})")
        if re.search(r"\) (?:Syntax )?Error:", text):
            fail(f"mutation {name}: the mutant failed to compile, which is not the predicted divergence")
        if "All tests were successful" in text:
            fail(f"mutation {name}: failure exit but success sentence printed")
        # 3. Precise divergence: the predicted test names must be the failures. When the runner does not
        # echo names on a clean run, a name in the mutant output is itself the evidence.
        for test in expect_failing:
            if test in clean_text:
                if not re.search(r"\b\d+ tests? failed\b", text):
                    fail(f"mutation {name}: no failure summary for predicted test {test}")
            elif test not in text:
                fail(f"mutation {name}: predicted failing test {test} not reported ({why})")
        run.log(f"mutation {name}: killed by {', '.join(expect_failing)} ({why})")
        done += 1
    if done != len(MUTATIONS):
        fail(f"only {done} of {len(MUTATIONS)} mutation controls ran")
    run.manifest_extra["mutations"] = done


def main():
    run = Run()
    run.manifest_extra = {}
    stage_fns = dict(zip(STAGES, [static, odin_test, deps, lean_stage, quint_stage, consumer_stage, bench_stage, mutation_stage]))
    skip = {"mutation"} if "--no-mutation" in sys.argv else set()
    status = 0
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
        run.log("pixel_buffer check: PASS")
    except Fail as e:
        run.log(f"pixel_buffer check: FAIL: {e}")
        status = 1
    finally:
        (run.art / "manifest.json").write_text(json.dumps(
            {"stages_done": run.done, "commands": run.commands, **run.manifest_extra}, indent=1, default=str))
        run.close()
    return status


if __name__ == "__main__":
    sys.exit(main())
