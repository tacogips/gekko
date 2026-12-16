"""Odin package tests (debug/speed), dependency & telemetry-off checks, external consumer, and nested region check."""
import json
from pathlib import Path
import re
import sys

from check_common import (
    ALLOWED_FRAMEWORKS,
    ALLOWED_SYSTEM_LIBS,
    FRAMEWORK_RE,
    MODES,
    NATIVE_ENV,
    OPT,
    OPT_PRIVATE_NAMES,
    PKG,
    REGION,
    REQUIRED_NATIVE_FRAMEWORKS,
    ROOT,
    STAGES,
    check_validation_output,
    require,
    run,
    run_ex,
    sha,
)

PARENT_PRIVATE_NAMES = [
    "CVPixelBufferGetWidth", "CFRelease", "CVMetalTextureCacheCreate", "IOSurfaceGetID",
    "Native", "Lease", "Fault_Plan", "faults", "make_pipelines", "SHADER_SOURCE", "totals",
    "native_of", "enter", "import_direct", "observe_layout", "draw_impl", "Region_Uniforms", "observe_draw",
]

ALL_PRIVATE_NAMES = PARENT_PRIVATE_NAMES + OPT_PRIVATE_NAMES

REQUIRED_DECISIONS_TESTS = (
    "test_plan_copy_staging_invalid_and_bounds",
    "test_staging_mru_lru_eviction_and_cap",
    "test_staging_abort_and_out_of_domain_noops",
    "test_staging_seeded_walk_preserves_invariants",
)

REQUIRED_PIXEL_BUFFER_TESTS = (
    "test_opt_changed_pixels_on_reuse",
    "test_opt_multi_inflight_reverse_retirement",
    "test_opt_alternating_sizes_and_lru_eviction",
    "test_opt_padded_rows_exact_span_linear_and_tiled",
    "test_opt_oversize_and_idle_byte_cap",
    "test_opt_faults_cold_post_evict_and_warm",
    "test_opt_lifecycle_direct_aliasing_and_zero_alloc",
    "test_benchmark_optimization",
)

CONSUMER_CASES = (
    "reused_changed_pixels",
    "multi_inflight_reverse_retire",
    "alternating_sizes_cap2",
    "alternating_sizes_cap1",
    "padded_exact_span_1x1",
    "padded_exact_span_3x2",
    "padded_exact_span_5x3",
    "padded_exact_span_7x5",
    "padded_exact_span_7x5_tight",
    "padded_exact_span_13x11",
    "padded_exact_span_1080p",
    "padded_scaled_7x5",
    "padded_region_8_orientations",
    "oversize_and_idle_cap",
    "non_pointer_caching",
    "discard_and_cancel_reuse",
    "direct_preservation_and_rejections",
    "teardown_accounting",
    "reinit_same_address",
    "odin_allocator_clean",
)

HEADLESS_FORBID = ["gpu", "metal", "gputest", "window", "ui"]

CLOSURES = {
    "decisions": ("pixel_buffer/decisions", {"pixel_buffer/decisions"}, HEADLESS_FORBID),
    "pixel_buffer": (
        "pixel_buffer",
        {"gpu", "metal", "pixel_buffer", "pixel_buffer/decisions"},
        [
            "gputest", "window", "ui",
            "pixel_buffer/replay", "pixel_buffer/vectors", "pixel_buffer/consumer",
            "pixel_buffer/probe", "pixel_buffer/optimization",
        ],
    ),
    "parent-probe": (
        "pixel_buffer/probe",
        {"gpu", "metal", "pixel_buffer", "pixel_buffer/decisions", "pixel_buffer/probe"},
        ["gputest", "window", "ui"],
    ),
    "parent-consumer": (
        "pixel_buffer/consumer",
        {"gpu", "gputest", "gputest/lifecycle", "metal", "pixel_buffer", "pixel_buffer/decisions", "pixel_buffer/consumer"},
        ["window", "ui", "pixel_buffer/replay"],
    ),
    "parent-vectors": (
        "pixel_buffer/vectors",
        {"pixel_buffer/decisions", "pixel_buffer/vectors"},
        HEADLESS_FORBID,
    ),
    "parent-replay": (
        "pixel_buffer/replay",
        {"pixel_buffer/decisions", "pixel_buffer/replay", "vendor/raven/quint-odin"},
        HEADLESS_FORBID,
    ),
    "opt-vectors": (
        "pixel_buffer/optimization/vectors",
        {"pixel_buffer/decisions", "pixel_buffer/optimization/vectors"},
        HEADLESS_FORBID,
    ),
    "opt-replay": (
        "pixel_buffer/optimization/replay",
        {"pixel_buffer/decisions", "pixel_buffer/optimization/replay", "vendor/raven/quint-odin"},
        HEADLESS_FORBID,
    ),
    "opt-consumer": (
        "pixel_buffer/optimization/consumer",
        {
            "gpu", "gputest", "gputest/lifecycle", "metal",
            "pixel_buffer", "pixel_buffer/decisions", "pixel_buffer/optimization/consumer",
        },
        ["window", "ui", "pixel_buffer/replay", "pixel_buffer/optimization/replay"],
    ),
}


def declared_tests(pkg_rel):
    """Count standalone @(test) declarations in the package's own *_test.odin files."""
    return sum(len(re.findall(r"^@\(test\)\s*$", p.read_text(), re.M)) for p in (ROOT / pkg_rel).glob("*_test.odin"))


def static_audit():
    """Verify build tags, required test declarations, and production non-test import boundaries."""
    for path in sorted(PKG.rglob("*.odin")):
        text = path.read_text()
        if "//+build" in text and "darwin" not in text:
            raise ValueError(f"{path}: non-darwin legacy build tag")
        if "#+build" in text and "darwin" not in text:
            raise ValueError(f"{path}: non-darwin build tag")

    for headless in (
        PKG / "decisions/staging.odin",
        OPT / "vectors/main.odin",
        OPT / "replay/main.odin",
    ):
        text = headless.read_text()
        require("#+build" not in text and "//+build" not in text, f"headless file has build tag: {headless}")

    for darwin_only in (
        PKG / "optimization_test.odin",
        OPT / "consumer/main.odin",
        OPT / "consumer/fixture.odin",
    ):
        text = darwin_only.read_text()
        require(re.search(r"^#\+build darwin\s*$", text, re.M) is not None,
                f"darwin file lacks #+build darwin: {darwin_only}")

    dec_tests = "".join(p.read_text() for p in (PKG / "decisions").glob("*_test.odin"))
    for name in REQUIRED_DECISIONS_TESTS:
        require(
            re.search(rf"^@\(test\)\n{name} :: proc\(t: \^testing\.T\)", dec_tests, re.M) is not None,
            f"missing standalone @(test) declaration for {name} in pixel_buffer/decisions",
        )

    pb_tests = "".join(p.read_text() for p in PKG.glob("*_test.odin"))
    for name in REQUIRED_PIXEL_BUFFER_TESTS:
        require(
            re.search(rf"^@\(test\)\n{name} :: proc\(t: \^testing\.T\)", pb_tests, re.M) is not None,
            f"missing standalone @(test) declaration for {name} in pixel_buffer",
        )

    # Non-test production files must never import core:time or core:thread.
    for prod in (
        PKG / "api.odin", PKG / "pool.odin", PKG / "cv.odin", PKG / "draw.odin",
        PKG / "decisions/decisions.odin", PKG / "decisions/region.odin", PKG / "decisions/staging.odin",
    ):
        text = prod.read_text()
        require(
            not re.search(r'import\s+(?:\w+\s+)?"core:(?:time|thread)"', text),
            f"forbidden core:time/core:thread import in production file {prod.relative_to(ROOT)}",
        )


def audit_odin_test_output(text, pkg_rel, mode):
    require(not re.search(r"leaked|bad free|incorrect free", text, re.I),
            f"{pkg_rel}-{mode}: allocation leak or bad free reported")
    m = re.search(r"Finished (\d+) tests?\b", text)
    declared = declared_tests(pkg_rel)
    require(
        m is not None and "All tests were successful" in text and not re.search(r"\b\d+ tests? failed\b", text),
        f"{pkg_rel}-{mode}: missing 'All tests were successful' summary",
    )
    require(int(m.group(1)) == declared,
            f"{pkg_rel}-{mode}: ran {m.group(1)} tests, declared {declared}")
    if pkg_rel == "pixel_buffer":
        check_validation_output(text, f"test-pixel_buffer-{mode}", require_debug=True)
    return int(m.group(1))


def check_packages(evidence):
    """Run pixel_buffer/decisions and pixel_buffer tests in debug and speed under MTL_DEBUG_LAYER=1."""
    static_audit()
    work = evidence / "packages"
    work.mkdir()
    stages = {}
    for mode, flags in MODES.items():
        log_rel = f"packages/{mode}.log"
        with (evidence / log_rel).open("x") as log:
            for pkg_rel in ("pixel_buffer/decisions", "pixel_buffer"):
                out_bin = work / f"test-{pkg_rel.replace('/', '-')}-{mode}"
                text = run(
                    log,
                    [
                        "mise", "exec", "--", "odin", "test", pkg_rel,
                        "-vet", "-strict-style", "-warnings-as-errors", "-collection:gekko=.",
                        *flags, f"-out:{out_bin}",
                        "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FANCY=false",
                        "-define:ODIN_TEST_TRACK_MEMORY=true",
                    ],
                    env=NATIVE_ENV,
                    timeout=1800,
                )
                ran = audit_odin_test_output(text, pkg_rel, mode)
                print(f"VERIFIED pkg={pkg_rel} mode={mode} tests={ran}", file=log, flush=True)
        stages[mode] = log_rel
    return stages


def audit_otool_output(text, name, mode, headless=False):
    libs = [line.split(" (")[0].strip() for line in text.splitlines()[1:] if line.strip()]
    if headless:
        require(libs == ["/usr/lib/libSystem.B.dylib"],
                f"{name}-{mode} must link only libSystem.B.dylib, got {libs}")
        return libs
    frameworks = set()
    for lib in libs:
        m = FRAMEWORK_RE.match(lib)
        if m and m.group(1) in ALLOWED_FRAMEWORKS:
            frameworks.add(m.group(1))
        elif lib not in ALLOWED_SYSTEM_LIBS:
            raise ValueError(f"{name}-{mode} links library outside allowed 8: {lib}")
    require(REQUIRED_NATIVE_FRAMEWORKS <= frameworks,
            f"{name}-{mode} missing required frameworks: got {sorted(frameworks)}")
    return libs


def otool_check(log, name, mode, binary, headless=False):
    text = run(log, ["otool", "-L", binary])
    libs = audit_otool_output(text, name, mode, headless=headless)
    print(f"OTOOL {name}-{mode} libs={json.dumps(libs)}", file=log, flush=True)
    return libs


def check_closure(log, label, entry, expected, forbid):
    argv = [
        sys.executable, "-B",
        ".agents/skills/odin-package-design/scripts/deps.py",
        entry, "--collection", "gekko=.", "--forbid-tests-under", ".",
    ]
    for d in sorted(expected):
        argv += ["--require", d]
    for d in forbid:
        argv += ["--forbid", d]
    text = run(log, argv)
    got = {line.strip() for line in text.splitlines() if line.strip() and (ROOT / line.strip()).is_dir()}
    require(got == expected, f"deps-{label}: closure {sorted(got)} != exact expected {sorted(expected)}")
    print(f"CLOSURE {label} exact={sorted(got)}", file=log, flush=True)


def audit_probe_output(text):
    # The import-only probe creates a device but never creates a command.
    # It must not satisfy the stricter draw-consumer evidence requirement.
    check_validation_output(text, "probe-nocnt", require_debug=True, require_cmd=False)
    records = [line for line in text.splitlines() if line.lstrip().startswith(("VALIDATION", "PROBE"))]
    require(records == ["VALIDATION device_class=MTLDebugDevice command_class=none",
                        "PROBE ok=true cache_made=0"], f"invalid telemetry-off probe: {records}")


def check_deps(evidence):
    """Verify exact closures, otool allowlists, caller purity, negative visibility probes, and telemetry-off builds."""
    work = evidence / "deps"
    work.mkdir()
    log_rel = "deps/deps.log"
    with (evidence / log_rel).open("x") as log:
        for label, (entry, expected, forbid) in CLOSURES.items():
            check_closure(log, label, entry, expected, forbid)

        # Verify otool -L on fresh artifacts from vectors, replay, and native stages.
        for name, rel_bin, headless in (
            ("opt-vectors", "vectors/vectors-{}", True),
            ("opt-replay", "traces/replay-{}", True),
            ("opt-consumer", "native/consumer-{}", False),
        ):
            for mode in ("debug", "speed"):
                bin_path = evidence / rel_bin.format(mode)
                require(bin_path.is_file(), f"missing binary for otool check: {bin_path}")
                otool_check(log, name, mode, bin_path, headless=headless)

        # Caller draw code in optimization/consumer must never import Metal/CoreVideo/ObjC/foreign.
        for path in sorted((OPT / "consumer").glob("*.odin")):
            if path.name != "fixture.odin":
                text = path.read_text()
                require(
                    not re.search(r"(?m)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc|corevideo|corefoundation))", text, re.I),
                    f"native dependency in caller {path.name}",
                )

        # Positive + negative visibility probes on all top-level @(private) declarations.
        pos_dir = work / "visibility-positive"
        pos_dir.mkdir()
        (pos_dir / "main.odin").write_text(
            'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() { _ = pb.Status.Ok; _ = pb.Policy.Direct_Only }\n'
        )
        run(log, ["mise", "exec", "--", "odin", "check", pos_dir, "-collection:gekko=.", "-no-entry-point"])

        for idx, sym in enumerate(ALL_PRIVATE_NAMES):
            neg_dir = work / f"neg-{idx:02d}-{sym}"
            neg_dir.mkdir()
            (neg_dir / "main.odin").write_text(
                f'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() {{ _ = pb.{sym} }}\n'
            )
            code, out = run_ex(
                log,
                ["mise", "exec", "--", "odin", "check", neg_dir, "-collection:gekko=.", "-no-entry-point"],
                expected=(0, 1),
            )
            require(code == 1, f"negative visibility probe compiled: private symbol {sym} leaked")
            require(sym in out, f"negative visibility probe for {sym} failed without naming symbol")
        print(f"VISIBILITY positive=ok negative_rejected={len(ALL_PRIVATE_NAMES)}", file=log, flush=True)

        # Telemetry-off builds (-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors)
        run(
            log,
            [
                "mise", "exec", "--", "odin", "check", "pixel_buffer",
                "-collection:gekko=.", "-no-entry-point",
                "-define:PIXEL_BUFFER_COUNTERS=false",
                "-vet", "-strict-style", "-warnings-as-errors",
            ],
        )
        for name, target in (
            ("probe-nocnt", "pixel_buffer/probe"),
            ("consumer-nocnt", "pixel_buffer/consumer"),
            ("opt-consumer-nocnt", "pixel_buffer/optimization/consumer"),
        ):
            out_bin = work / name
            run(
                log,
                [
                    "mise", "exec", "--", "odin", "build", target,
                    "-collection:gekko=.", "-o:speed",
                    "-define:PIXEL_BUFFER_COUNTERS=false",
                    "-vet", "-strict-style", "-warnings-as-errors",
                    f"-out:{out_bin}",
                ],
            )
            otool_check(log, name, "speed", out_bin, headless=False)
            if name == "probe-nocnt":
                probe_out = run(log, [out_bin], env=NATIVE_ENV, timeout=600)
                audit_probe_output(probe_out)
        print("TELEMETRY_OFF all_builds_and_probe=ok", file=log, flush=True)
    return {"deps": log_rel}


def audit_consumer_output(text, mode):
    """Strictly verify optimization/consumer output under MTL_DEBUG_LAYER=1."""
    check_validation_output(text, f"opt-consumer-{mode}", require_debug=True)
    lines = text.splitlines()
    require(not re.search(r"^CASE \S+ FAIL", text, re.M), f"opt-consumer-{mode}: failing case reported")
    require("MISMATCH" not in text, f"opt-consumer-{mode}: pixel mismatch reported")

    passed_cases = re.findall(r"^CASE (\S+) PASS\b", text, re.M)
    require(len(passed_cases) == len(CONSUMER_CASES) and set(passed_cases) == set(CONSUMER_CASES),
            f"opt-consumer-{mode}: cases mismatch: got {passed_cases}")

    summaries = [line for line in lines if line.startswith("CONSUMER ")]
    want_summary = f"CONSUMER cases={len(CONSUMER_CASES)} passed={len(CONSUMER_CASES)} failed=0 leaks=0 bad_frees=0"
    require(summaries == [want_summary], f"opt-consumer-{mode}: bad summary {summaries!r} != {[want_summary]!r}")

    mem_rows = dict(re.findall(r"^MEM stage=(\S+) device_allocated=(\d+) valid=true$", text, re.M))
    for req_stage in ("high_water", "after_oversize_and_idle_cap", "before", "after_destroy"):
        require(req_stage in mem_rows, f"opt-consumer-{mode}: missing MEM stage={req_stage} valid=true")
    require(
        int(mem_rows["after_oversize_and_idle_cap"]) < int(mem_rows["high_water"]),
        f"opt-consumer-{mode}: device memory did not recede after 64 MiB destroy ({mem_rows})",
    )


def validate_nested_manifest(region_evidence):
    """Fail-closed validation of nested pixel_buffer/region/check.py manifest.json and all 10 stage logs."""
    manifest_path = region_evidence / "manifest.json"
    require(manifest_path.is_file() and not manifest_path.is_symlink(),
            "nested region manifest.json missing or symlink")
    data = json.loads(manifest_path.read_text())
    require(isinstance(data, dict), "nested region manifest is not a JSON object")
    require(data.get("complete") is True, f"nested region manifest complete != True: {data.get('complete')!r}")
    require(data.get("failures") == [], f"nested region manifest has failures: {data.get('failures')!r}")
    require(data.get("skipped") == [], f"nested region manifest has skipped: {data.get('skipped')!r}")
    stages = data.get("stages")
    require(isinstance(stages, dict) and set(stages.keys()) == set(STAGES),
            f"nested region manifest stages mismatch: {sorted(stages.keys()) if isinstance(stages, dict) else stages!r}")

    resolved_root = region_evidence.resolve()
    seen_inodes = set()
    stage_info = {}
    for stage_name, rel_log in stages.items():
        require(isinstance(rel_log, str) and rel_log and not Path(rel_log).is_absolute(),
                f"nested region stage {stage_name} path not relative: {rel_log!r}")
        p = region_evidence / rel_log
        require(p.is_file() and not p.is_symlink(),
                f"nested region stage {stage_name} log missing or symlink: {p}")
        require(p.resolve().is_relative_to(resolved_root),
                f"nested region stage {stage_name} log escapes evidence dir: {p}")
        st = p.stat()
        require(st.st_size > 0, f"nested region stage {stage_name} log is empty: {p}")
        require(st.st_ino not in seen_inodes, f"nested region stage {stage_name} duplicates inode: {p}")
        seen_inodes.add(st.st_ino)
        stage_info[stage_name] = {"path": rel_log, "bytes": st.st_size, "sha256": sha(p)}
    return stage_info


def check_native(evidence):
    """Build & run optimization/consumer (debug & speed) AND run nested pixel_buffer/region/check.py."""
    work = evidence / "native"
    work.mkdir()
    log_rel = "native/native.log"
    with (evidence / log_rel).open("x") as log:
        for mode, flags in MODES.items():
            exe = work / f"consumer-{mode}"
            run(
                log,
                [
                    "mise", "exec", "--", "odin", "build", OPT / "consumer",
                    "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
                    *flags, f"-out:{exe}",
                ],
            )
            text = run(log, [exe], env=NATIVE_ENV, timeout=1800)
            audit_consumer_output(text, mode)
            print(f"CONSUMER_VERIFIED mode={mode} sha256={sha(exe)}", file=log, flush=True)

        # Invoke nested pixel_buffer/region/check.py with its own fresh empty RIELA_VIDEO_EVIDENCE.
        region_evidence = evidence / "region-evidence"
        region_evidence.mkdir()
        region_out = run(
            log,
            ["mise", "exec", "--", "python", "-B", REGION / "check.py"],
            env={"RIELA_VIDEO_EVIDENCE": str(region_evidence)},
            timeout=3600,
        )
        stage_info = validate_nested_manifest(region_evidence)
        print(
            "NESTED_REGION_VERIFIED",
            json.dumps({
                "evidence": str(region_evidence),
                "output_lines": len(region_out.splitlines()),
                "stages": stage_info,
            }, sort_keys=True),
            file=log,
            flush=True,
        )
    return {"native": log_rel}
