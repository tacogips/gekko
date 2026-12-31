#!/usr/bin/env python3
"""Acceptance gate for the images package. Run from the Gekko root:

    python3 -B images/check.py

Fails closed: a missing prerequisite, missing Metal device, skipped or empty suite, bad
memory, timeout or incomplete log is a failure. Every foreground command is recorded with
its argv, environment overrides, exit status and the absolute path of its complete log under
a fresh `images-*` directory under Raven home. Mutation checks run only after a fully passing baseline.
"""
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
SEED = int(os.environ.get("IMAGES_SEED", "1"))
OPT_LEVELS = check_modes.modes()
ALLOWED_PACKAGE_RELATIVE = {"../metal"}
ALLOWED_CONSUMER_RELATIVE = {"..", "../../metal"}
ALLOWED_NONLOCAL = re.compile(r"^(core:|base:|vendor:darwin/Metal$)")
# Every one of these must be listed by the consumer and must PASS; a renamed or deleted case
# is a gate failure, not a silent reduction of coverage.
REQUIRED_CASES = (
    "padded_upload_readback",
    "upload_exact_tail",
    "scaling_clipping_uv",
    "reference_page",
    "alpha_modes",
    "order_interleave",
    "stats_declared",
    "invalid_inputs",
    "noop_bracketing",
    "repeated_frames",
    "outstanding_abandon_cleanup",
    "worker_pool_free",
    "create_destroy_cycles",
    "zero_allocation",
    "device_mismatch",
    "pixel_center_ties",
    "transparent_edges",
    "order_alpha_overlap",
    "random_draws",
)

records = []
failures = []


def fail(message):
    print(f"FAIL: {message}", flush=True)
    failures.append(message)


def require_root():
    needed = [
        "AGENTS.md",
        "images/design.md",
        "images/Decisions.lean",
        "images/images.metal",
        "images/consumer/main.odin",
        "bin/raven",
        "scripts/odin_paths.py",
        ".agents/skills/odin-package-design/scripts/deps.py",
    ]
    missing = [n for n in needed if not (ROOT / n).exists()]
    if missing:
        print("missing prerequisites (run from the Gekko root after mise run build:raven):", missing)
        sys.exit(2)
    if shutil.which("mise") is None:
        print("missing prerequisite: mise")
        sys.exit(2)


class Run:
    """One artifact directory plus one private temporary run directory."""

    def __init__(self):
        raven = raven_output.home()
        raven.mkdir(exist_ok=True)
        self.art = Path(tempfile.mkdtemp(prefix="images-", dir=raven)).resolve()
        root_out = subprocess.run(
            [sys.executable, "-B", "scripts/odin_paths.py"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        self.build_root = Path(root_out).resolve()
        self.tmp = Path(tempfile.mkdtemp(prefix="run.", dir=self.build_root)).resolve()
        self.env = dict(os.environ)
        for key in ("TMPDIR", "TMP", "TEMP"):
            self.env[key] = str(self.tmp)

    def cleanup(self):
        # Only this run's private directory is removed. Artifacts are preserved.
        shutil.rmtree(self.tmp, ignore_errors=True)


def run_cmd(run, name, argv, extra_env=None, timeout=900, cwd=None, expect_nonzero=False):
    """Run one foreground command to termination, writing a complete log. Returns
    (exit status, stdout, log path)."""
    if not expect_nonzero:
        argv = odin_build.shared(argv, cwd or ROOT)
    env = dict(run.env)
    env.update(extra_env or {})
    log = run.art / f"{name}.log"
    started = time.time()
    try:
        proc = subprocess.run(
            argv,
            cwd=cwd or ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        code, out, err = proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired as exc:
        code = 124
        out = (exc.stdout.decode() if isinstance(exc.stdout, bytes) else exc.stdout) or ""
        err = (exc.stderr.decode() if isinstance(exc.stderr, bytes) else exc.stderr) or ""
        err += f"\nTIMEOUT after {timeout}s\n"
    elapsed = time.time() - started
    with open(log, "w") as fh:
        fh.write(f"COMMAND {json.dumps(argv)}\n")
        fh.write(f"CWD {cwd or ROOT}\n")
        fh.write(f"ENV_OVERRIDES {json.dumps(extra_env or {})}\n")
        fh.write("---- STDOUT ----\n" + out + "\n---- STDERR ----\n" + err + "\n")
        fh.write(f"EXIT {code}\nSECONDS {elapsed:.2f}\n")
    complete = log.read_text().rstrip().splitlines()[-2].startswith("EXIT ")
    ok = (code != 0) if expect_nonzero else (code == 0)
    records.append(
        {
            "name": name,
            "argv": argv,
            "exit": code,
            "ok": ok and complete,
            "seconds": round(elapsed, 2),
            "log": str(log),
        }
    )
    print(f"[{'ok' if ok and complete else 'FAILED'}] {name} exit={code} log={log}", flush=True)
    if not complete:
        fail(f"{name}: incomplete log {log}")
    if not ok:
        fail(f"{name}: exit status {code} (see {log})")
    return code, out + "\n" + err, log


def tool_versions(run):
    versions = {}
    for label, argv in (
        ("odin", ["mise", "exec", "--", "odin", "version"]),
        ("lean", ["mise", "exec", "--", "lean", "--version"]),
        ("python", ["mise", "exec", "--", "python", "--version"]),
    ):
        code, text, _ = run_cmd(run, f"version-{label}", argv, timeout=120)
        versions[label] = text.strip().splitlines()[0] if code == 0 and text.strip() else "UNAVAILABLE"
    return versions


def direct_imports(path):
    found = []
    for line in path.read_text().splitlines():
        m = re.match(r'\s*import\s+(?:\w+\s+)?"([^"]+)"', line)
        if m:
            found.append(m.group(1))
    return found


def check_imports():
    """Inspect direct imports: the production package imports only ../metal locally."""
    for source in sorted((ROOT / "images").glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        for imp in direct_imports(source):
            if imp.startswith("."):
                if imp not in ALLOWED_PACKAGE_RELATIVE:
                    fail(f"{source.name}: forbidden local import {imp}")
            elif not ALLOWED_NONLOCAL.match(imp):
                fail(f"{source.name}: unexpected import {imp}")
    for source in sorted((ROOT / "images/consumer").glob("*.odin")):
        for imp in direct_imports(source):
            if imp.startswith("."):
                if imp not in ALLOWED_CONSUMER_RELATIVE:
                    fail(f"consumer {source.name}: forbidden local import {imp}")
            elif not ALLOWED_NONLOCAL.match(imp):
                fail(f"consumer {source.name}: unexpected import {imp}")


def check_dependencies(run):
    deps = ".agents/skills/odin-package-design/scripts/deps.py"
    expectations = (
        ("images", {"images", "metal"}),
        ("images/consumer", {"images", "images/consumer", "metal"}),
    )
    for entry, want in expectations:
        name = "deps-" + entry.replace("/", "-")
        code, text, _ = run_cmd(
            run, name, ["mise", "exec", "--", "python", deps, entry, "--require", "metal"], timeout=600
        )
        if code != 0:
            continue
        lines = [l.strip() for l in text.splitlines() if l.strip() and not l.startswith("COMMAND")]
        printed = {l for l in lines if (ROOT / l).is_dir()}
        if printed != want:
            fail(f"{entry}: closure {sorted(printed)} != {sorted(want)}")
    (run.art / "closure-before.txt").write_text("n/a: neither images nor images/consumer existed at design time\n")


def copy_sources(dst):
    """Copy the production sources only (no tests, no consumer)."""
    dst.mkdir(parents=True)
    for source in (ROOT / "images").iterdir():
        if source.is_file() and source.suffix in (".odin", ".metal") and not source.name.endswith("_test.odin"):
            shutil.copy2(source, dst / source.name)


def check_visibility(run):
    base = run.art / "visibility"
    copy_sources(base / "images")
    (base / "metal").symlink_to(ROOT / "metal")
    ok_dir = base / "importer_ok"
    ok_dir.mkdir()
    (ok_dir / "main.odin").write_text(
        'package main\nimport images "../images"\n\nmain :: proc() {\n\tp: images.Painter\n\timages.painter_destroy(&p)\n}\n'
    )
    run_cmd(
        run,
        "visibility-ok",
        ["mise", "exec", "--", "odin", "build", str(ok_dir), "-vet", "-out:" + str(base / "importer_ok.bin")],
        timeout=600,
    )
    for symbol in (
        "plan_draw",
        "painter_create_impl",
        "upload_layout",
        "SHADER_SOURCE",
        "Image_Constants",
        "MAX_DIM",
        "MAX_PITCH",
    ):
        bad = base / f"importer_{symbol}"
        bad.mkdir()
        use = f"v: images.{symbol}\n\t_ = v" if symbol == "Image_Constants" else f"_ = images.{symbol}"
        (bad / "main.odin").write_text(
            f'package main\nimport images "../images"\n\nmain :: proc() {{\n\t{use}\n}}\n'
        )
        code, text, log = run_cmd(
            run,
            f"visibility-private-{symbol}",
            ["mise", "exec", "--", "odin", "build", str(bad), "-out:" + str(base / f"bad_{symbol}.bin")],
            timeout=600,
            expect_nonzero=True,
        )
        if code == 0:
            continue
        specific = re.search(rf"(?i)(not exported|undeclared name|private)[^\n]*{symbol}|{symbol}[^\n]*(not exported|undeclared|private)", text)
        if not specific:
            fail(f"private {symbol}: diagnostic is not the inaccessible-symbol error ({log})")
        others = [l for l in text.splitlines() if "Error" in l and symbol not in l]
        if others:
            fail(f"private {symbol}: unrelated errors {others[:3]} ({log})")


def check_otool(run, binary):
    code, text, log = run_cmd(run, "otool-consumer", ["otool", "-L", str(binary)], timeout=60)
    if code != 0:
        return
    linked = re.findall(r"^\s+(\S+) \(", text, flags=re.M)
    if not linked:
        fail(f"otool reported no linked libraries ({log})")
    for path in linked:
        if not path.startswith(("/usr/lib/", "/System/Library/")):
            fail(f"consumer links an unexpected library: {path} ({log})")


def parse_lean_vectors(text):
    ins, outs = [], []
    for line in text.splitlines():
        if line.startswith("IN\t"):
            ins.append(line)
        elif line.startswith("OUT\t"):
            outs.append(line)
    return ins, outs


def check_lean(run):
    print("proofs of images/Decisions.lean: verify:formal", flush=True)
    code, text, log = run_cmd(
        run, "lean-vectors", ["mise", "exec", "--", "lean", "--run", "images/Decisions.lean"], timeout=1800
    )
    if code != 0:
        return None
    stdout = text.split("\n---- STDERR")[0]
    ins, outs = parse_lean_vectors(stdout)
    (run.art / "vectors.in").write_text("\n".join(ins) + "\n")
    expected = run.art / "vectors.expected"
    expected.write_text("\n".join(outs) + "\n")
    keys = [l.split("\t")[1] for l in outs]
    if not ins or len(ins) != len(outs):
        fail(f"vector rows: {len(ins)} inputs vs {len(outs)} outputs ({log})")
        return None
    if len(set(keys)) != len(keys):
        fail("duplicate vector keys")
        return None
    kinds = {}
    for l in ins:
        kinds[l.split("\t")[1]] = kinds.get(l.split("\t")[1], 0) + 1
    print(f"vector rows: {len(ins)} kinds={kinds}", flush=True)
    check_geometry_coverage(ins, outs)
    return run.art / "vectors.in", expected, len(ins)


FRACTIONAL_CONFIGS = (("1", "3"), ("3", "5"))
MIN_G_HITS = 2000
MIN_FRACTIONAL_HITS = 200
MIN_G_MISSES = 1000


def check_geometry_coverage(ins, outs):
    """Sparse geometry coverage must fail the gate: a phase-locked pairing once left 19 hits."""
    from collections import Counter

    in_rows = {}
    for line in ins:
        f = line.split("\t")
        if f[1] == "G":
            in_rows[f[2]] = f
    hits_by_pair = Counter()
    valid = hits = 0
    for line in outs:
        f = line.split("\t")
        row = in_rows.get(f[1])
        if row is None or f[2] != "None":
            continue
        valid += 1
        if f[3] == "1":
            hits += 1
            hits_by_pair[((row[4], row[5]), (row[10], row[11]))] += 1
    print(f"geometry coverage: {hits} hits of {valid} valid G rows of {len(in_rows)}", flush=True)
    if hits < MIN_G_HITS or hits * 20 < valid:
        fail(f"geometry vectors are too sparse: {hits} hits of {valid} valid rows (need >= {MIN_G_HITS} and >= 5%)")
    # Hits alone are not enough: a generator that only emits overlapping boxes would never
    # exercise the miss decision, so require plenty of valid misses as well.
    if valid - hits < MIN_G_MISSES:
        fail(f"geometry vectors have only {valid - hits} valid misses (need >= {MIN_G_MISSES})")
    for cfg in FRACTIONAL_CONFIGS:
        n = sum(v for (a, b), v in hits_by_pair.items() if a == cfg or b == cfg)
        print(f"geometry coverage: fractional scale config {cfg}: {n} hits", flush=True)
        if n < MIN_FRACTIONAL_HITS:
            fail(f"fractional scale config {cfg} has only {n} geometry hits (need >= {MIN_FRACTIONAL_HITS})")
    for pair in ((("0", "1"), ("1", "3")), (("1", "3"), ("3", "5")), (("3", "5"), ("8", "64"))):
        if hits_by_pair[pair] == 0:
            fail(f"config pair {pair} has no geometry hits")


def count_tests():
    total = 0
    for source in (ROOT / "images").glob("*_test.odin"):
        total += len(re.findall(r"^@\(test\)", source.read_text(), flags=re.M))
    return total


def check_build_and_tests(run, vectors):
    vec_in, expected, row_count = vectors
    want_tests = count_tests()
    outputs = {}
    consumer_bin = None
    consumer_cases = None
    for opt in OPT_LEVELS:
        art = run.art
        out_file = art / f"vectors-{opt}.out"
        code, _, _ = run_cmd(
            run,
            f"build-objects-{opt}",
            [
                "mise", "exec", "--", "odin", "build", "images", "-vet", f"-o:{opt}",
                "-build-mode:obj", "-no-entry-point", f"-out:{art}/images-{opt}.o",
            ],
            timeout=900,
        )
        code, text, log = run_cmd(
            run,
            f"package-tests-{opt}",
            [
                "mise", "exec", "--", "odin", "test", "images", "-vet", f"-o:{opt}",
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                f"-out:{art}/images-test-{opt}",
            ],
            extra_env={
                "IMAGES_VECTORS_IN": str(vec_in),
                "IMAGES_VECTORS_OUT": str(out_file),
                "MTL_DEBUG_LAYER": "1",
            },
            timeout=1800,
        )
        if code == 0:
            m = re.search(r"Finished (\d+) tests?.*All tests were successful", text, flags=re.S)
            if not m or int(m.group(1)) != want_tests or want_tests == 0:
                fail(f"package tests {opt}: ran {m.group(1) if m else 'none'} of {want_tests} ({log})")
            if "skipped" in text.lower():
                fail(f"package tests {opt}: skipped cases reported ({log})")
        if out_file.exists():
            outputs[opt] = out_file.read_text().splitlines()
        else:
            fail(f"package tests {opt}: no vector output")

        binary = art / f"consumer-{opt}"
        code, _, _ = run_cmd(
            run,
            f"build-consumer-{opt}",
            ["mise", "exec", "--", "odin", "build", "images/consumer", "-vet", f"-o:{opt}", f"-out:{binary}"],
            timeout=900,
        )
        if code != 0:
            continue
        code, listing, _ = run_cmd(run, f"consumer-list-{opt}", [str(binary), "--list"], timeout=60)
        if code != 0:
            continue
        if consumer_cases is None:
            consumer_cases = [l.strip() for l in listing.splitlines() if re.fullmatch(r"[a-z_]+", l.strip())]
            missing_cases = [c for c in REQUIRED_CASES if c not in consumer_cases]
            if missing_cases:
                fail(f"consumer is missing required cases: {missing_cases}")
        code, text, log = run_cmd(
            run,
            f"consumer-run-{opt}",
            [str(binary), f"--seed={SEED}"],
            extra_env={"MTL_DEBUG_LAYER": "1"},
            timeout=1800,
        )
        verify_consumer_output(text, consumer_cases, opt, log)
        # A second, different seed for the randomized draw scripts. Failure lines carry the
        # seed and iteration, so any failure reproduces with --only=random_draws --seed=N.
        reseed = SEED + 7
        code2, text2, log2 = run_cmd(
            run,
            f"consumer-random-{opt}",
            [str(binary), "--only=random_draws", f"--seed={reseed}"],
            extra_env={"MTL_DEBUG_LAYER": "1"},
            timeout=900,
        )
        verify_consumer_output(text2, ["random_draws"], f"{opt} seed {reseed}", log2)
        for line in text.splitlines():
            if line.startswith(("TIMING", "HARDWARE", "NOTE")):
                print(f"  {opt}: {line}", flush=True)
        if opt == OPT_LEVELS[0]:
            consumer_bin = binary
    # Production decisions must match Lean at each selected optimization level.
    want = expected.read_text().splitlines()
    for opt, rows in outputs.items():
        if rows != want:
            first = next((i for i, (a, b) in enumerate(zip(rows, want)) if a != b), min(len(rows), len(want)))
            got_line = rows[first] if first < len(rows) else "<missing>"
            exp_line = want[first] if first < len(want) else "<missing>"
            fail(f"vectors {opt}: {len(rows)} rows vs {len(want)}; first difference at {first}: got {got_line!r} want {exp_line!r}")
        else:
            print(f"vectors {opt}: {len(rows)} rows identical to Lean", flush=True)
    if set(outputs) != set(OPT_LEVELS):
        fail(f"vector outputs exist for {sorted(outputs)} of the planned modes {sorted(OPT_LEVELS)}")
    else:
        for opt in OPT_LEVELS[1:]:
            if outputs[opt] != outputs[OPT_LEVELS[0]]:
                fail(f"production decisions differ between -o:{OPT_LEVELS[0]} and -o:{opt}")
    return consumer_bin, consumer_cases


def verify_consumer_output(text, cases, opt, log):
    summary = re.search(r"SUMMARY cases=(\d+) failed=(\d+) expectations=(\d+) leaks=(\d+)", text)
    if not summary:
        fail(f"consumer {opt}: no SUMMARY line ({log})")
        return
    ran, failed, expectations, leaks = map(int, summary.groups())
    if ran == 0 or not cases or ran != len(cases):
        fail(f"consumer {opt}: ran {ran} of {len(cases or [])} cases ({log})")
    if failed or leaks:
        fail(f"consumer {opt}: failed={failed} leaks={leaks} ({log})")
    if expectations == 0:
        fail(f"consumer {opt}: no expectations ran ({log})")
    for name in cases or []:
        if not re.search(rf"^CASE {name} PASS", text, flags=re.M):
            fail(f"consumer {opt}: case {name} did not pass ({log})")
    print(f"consumer {opt}: cases={ran} expectations={expectations}", flush=True)


MUTANTS = [
    {
        "name": "stride-tight-pitch",
        "file": "upload.odin",
        "old": "created->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, data, NS.UInteger(stride))",
        "new": "created->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, data, NS.UInteger(4 * width))",
        "case": "padded_upload_readback",
        "expect": r"padded: \d+ mismatching pixels|padded row \d+ marker|bottom-right texel",
    },
    {
        "name": "clipped-sampling-box",
        "file": "painter.odin",
        "old": "box  = plan.sample,",
        "new": "box  = {f32(plan.box.left), f32(plan.box.top), f32(plan.box.right - plan.box.left), f32(plan.box.bottom - plan.box.top)},",
        "case": "scaling_clipping_uv",
        "expect": r"differs from unclipped overlap|mismatching pixels",
    },
    {
        "name": "premultiplied-source-alpha",
        "file": "painter.odin",
        "old": "att->setSourceRGBBlendFactor(.One)",
        "new": "att->setSourceRGBBlendFactor(.SourceAlpha)",
        "case": "alpha_modes",
        "expect": r"alpha_(opaque|translucent)_dst: \d+ mismatching pixels|must differ",
    },
    {
        "name": "flipped-v",
        "file": "images.metal",
        "old": "float2 uv = (in.position.xy - in.box.xy) / in.box.zw;",
        "new": "float2 uv = (in.position.xy - in.box.xy) / in.box.zw;\n    uv.y = 1.0 - uv.y;",
        "case": "padded_upload_readback",
        "expect": r"mismatching pixels|top-left texel|row \d+ marker",
    },
    {
        "name": "repeat-address-mode",
        "file": "images.metal",
        "old": "address::clamp_to_edge",
        "new": "address::repeat",
        "case": "scaling_clipping_uv",
        "expect": r"mismatching pixels",
    },
    {
        "name": "destination-factor-one",
        "file": "painter.odin",
        "old": "att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)",
        "new": "att->setDestinationRGBBlendFactor(.One)",
        "case": "alpha_modes",
        "expect": r"alpha_(opaque|translucent)_dst: \d+ mismatching pixels",
    },
    {
        "name": "no-scissor-restore",
        "file": "painter.odin",
        "old": "if scissor != full {",
        "new": "if false && scissor != full {",
        "case": "stats_declared",
        "expect": r"stats [^\n]*want",
    },
    {
        # Drops only the encoder call, keeping the counter: the leaked narrow scissor must
        # clip the interleaved quad that follows, so real pixels (not stats) catch it.
        "name": "scissor-leak",
        "file": "painter.odin",
        "old": "if scissor != full {\n\t\tset_scissor(enc, full)\n\t\tlocal.scissor_sets += 1\n\t}",
        "new": "if scissor != full {\n\t\tlocal.scissor_sets += 1\n\t}",
        "case": "order_interleave",
        "expect": r"order_interleave: \d+ mismatching pixels",
    },
    {
        "name": "nearest-filter",
        "file": "images.metal",
        "old": "filter::linear",
        "new": "filter::nearest",
        "case": "scaling_clipping_uv",
        "expect": r"mismatching pixels",
    },
    {
        "name": "straight-source-factor-one",
        "file": "painter.odin",
        "old": "att->setSourceRGBBlendFactor(.SourceAlpha)",
        "new": "att->setSourceRGBBlendFactor(.One)",
        "case": "alpha_modes",
        "expect": r"alpha_(opaque|translucent)_dst: \d+ mismatching pixels",
    },
    {
        "name": "pipeline-never-rebound",
        "file": "painter.odin",
        "old": "if pipeline != bound_pipeline {",
        "new": "if bound_pipeline == nil {",
        "case": "alpha_modes",
        "expect": r"alpha_(opaque|translucent)_dst: \d+ mismatching pixels",
    },
    {
        "name": "texture-never-rebound",
        "file": "painter.odin",
        "old": "if d.texture != bound_texture {",
        "new": "if bound_texture == nil {",
        "case": "order_interleave",
        "expect": r"order_interleave: \d+ mismatching pixels",
    },
    {
        # Every earlier geometry case uses integer-pixel image origins, so only the fractional
        # scale cases (fractional_1.5x1.75 and fractional_1.625x1.375) can see this.
        "name": "sampling-origin-floored",
        "file": "plan.odin",
        "old": "v := [4]f64{b.x * scale.x,",
        "new": "v := [4]f64{math.floor(b.x * scale.x),",
        "case": "scaling_clipping_uv",
        "expect": r"fractional_[\d.x]+_(unclipped|clipped)[^\n]*mismatching pixels|mismatching pixels",
    },
    {
        # A zero clip extent is a successful miss, not an abort of the whole span.
        "name": "zero-clip-is-error",
        "file": "plan.odin",
        "old": "if d.clip.width == 0 || d.clip.height == 0 {\n\t\treturn plan, .None",
        "new": "if d.clip.width == 0 || d.clip.height == 0 {\n\t\treturn plan, .Bad_Input",
        "case": "invalid_inputs",
        "expect": r"valid hit after zero clip|zero",
    },
    {
        # Requires padding after the last row: a valid exact-tail upload must be rejected.
        "name": "exact-tail-needs-padding",
        "file": "upload.odin",
        "old": "if height - 1 > (length - row) / stride {",
        "new": "if height * stride > length {",
        "case": "upload_exact_tail",
        "expect": r"exact tail upload|padded 3x2 upload",
    },
]


def run_mutants(run):
    for mutant in MUTANTS:
        root = run.art / "mutants" / mutant["name"]
        copy_sources(root / "images")
        shutil.copytree(ROOT / "images/consumer", root / "images/consumer")
        (root / "metal").symlink_to(ROOT / "metal")
        target = root / "images" / mutant["file"]
        text = target.read_text()
        if text.count(mutant["old"]) != 1:
            fail(f"mutant {mutant['name']}: expected exactly one site, found {text.count(mutant['old'])}")
            continue
        target.write_text(text.replace(mutant["old"], mutant["new"]))
        binary = root / "consumer"
        code, _, _ = run_cmd(
            run,
            f"mutant-{mutant['name']}-build",
            ["mise", "exec", "--", "odin", "build", str(root / "images/consumer"), "-vet", "-o:none", f"-out:{binary}"],
            timeout=900,
        )
        if code != 0:
            fail(f"mutant {mutant['name']}: did not rebuild, cannot be counted as killed")
            continue
        code, text, log = run_cmd(
            run,
            f"mutant-{mutant['name']}-run",
            [str(binary), f"--only={mutant['case']}", f"--seed={SEED}"],
            extra_env={"MTL_DEBUG_LAYER": "1"},
            timeout=900,
            expect_nonzero=True,
        )
        failure_lines = [l for l in text.splitlines() if l.startswith(f"FAIL {mutant['case']}:")]
        if code == 0 or not failure_lines or not re.search(mutant["expect"], "\n".join(failure_lines)):
            fail(f"mutant {mutant['name']} survived or failed unrelatedly ({log})")
        else:
            print(f"mutant {mutant['name']} killed by {mutant['case']}: {failure_lines[0][:140]}", flush=True)


def main():
    require_root()
    run = Run()
    status = 1
    try:
        print(f"artifacts: {run.art}\nprivate run: {run.tmp}\nseed: {SEED}", flush=True)
        versions = tool_versions(run)
        print("versions:", versions, flush=True)
        if "UNAVAILABLE" in versions.values():
            fail("a required tool version probe failed")
        check_imports()
        check_dependencies(run)
        check_visibility(run)
        vectors = check_lean(run)
        consumer_bin = None
        if vectors is None:
            fail("no Lean vectors; skipping the Odin comparison is not allowed")
        else:
            consumer_bin, _ = check_build_and_tests(run, vectors)
        if consumer_bin is not None:
            check_otool(run, consumer_bin)
        if not failures:
            fault_controls.gate("test:images", vectors[2],
                                [fault_controls.Anchor(m["name"], "images/" + m["file"], m["old"]) for m in MUTANTS],
                                lambda: run_mutants(run), root=ROOT)
        else:
            fail("baseline did not pass cleanly; mutation checks were not run")
        summary = {
            "seed": SEED,
            "versions": versions,
            "artifacts": str(run.art),
            "checks": records,
            "failures": failures,
        }
        (run.art / "summary.json").write_text(json.dumps(summary, indent=2))
        print(f"summary: {run.art / 'summary.json'}")
        if failures:
            print(f"IMAGES CHECK FAILED ({len(failures)} failures)")
        else:
            print("IMAGES CHECK PASSED")
            status = 0
    finally:
        run.cleanup()
    return status


if __name__ == "__main__":
    sys.exit(main())
