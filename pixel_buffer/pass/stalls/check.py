#!/usr/bin/env python3
"""Fail-closed build, execution, audit, and control runner for copy-stalls."""
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE))
import audit  # noqa: E402
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

RAVEN = ROOT / ".raven/raven"
ALLOWED_FRAMEWORKS = ("Metal", "Foundation", "CoreGraphics", "CoreFoundation", "CoreVideo", "IOSurface")
ALLOWED_SYSTEM_LIBS = ("/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib")
FRAMEWORK_RE = re.compile(r"^/System/Library/Frameworks/(\w+)\.framework/Versions/[A-Z]/\1$")
REQUIRED_NATIVE_FRAMEWORKS = {"Metal", "CoreVideo", "IOSurface", "CoreFoundation"}

STRIP_VALIDATION_VARS = (
    "MTL_DEBUG_LAYER",
    "MTL_SHADER_VALIDATION",
    "METAL_DEVICE_WRAPPER_TYPE",
    "MTL_HUD_ENABLED",
    "METAL_ERROR_MODE",
)

WATCHED_INPUTS = (
    "pixel_buffer/api.odin",
    "pixel_buffer/pool.odin",
    "pixel_buffer/decisions/staging.odin",
    "pixel_buffer/pass/benchmark",
    "pixel_buffer/pass/stalls",
)


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def sha256_file(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def snapshot_inputs():
    digests = {}
    for rel in WATCHED_INPUTS:
        p = ROOT / rel
        if p.is_file():
            digests[rel] = sha256_file(p)
        elif p.is_dir():
            for child in sorted(p.rglob("*")):
                if child.is_file() and "__pycache__" not in child.parts and child.suffix != ".pyc":
                    digests[child.relative_to(ROOT).as_posix()] = sha256_file(child)
    return digests


def resolve_raven_home():
    res = subprocess.run([str(RAVEN), "home"], cwd=ROOT, text=True, capture_output=True, timeout=60)
    require(res.returncode == 0 and res.stdout.strip(), f".raven/raven home failed: {res.stderr.strip()}")
    home = Path(res.stdout.strip())
    require(home.is_absolute() and home.is_dir(), "resolved Raven home is not an existing absolute directory")
    return home.resolve(strict=True)


def validate_evidence_dir(raw_arg, raven_home):
    raw = str(raw_arg)
    path = Path(raw)
    require(path.is_absolute(), "evidence directory must be an absolute path")
    require(not any(part in ("", ".", "..") for part in raw.split("/")[1:]),
            "evidence directory path must not contain empty or dot components")

    local_alias = ROOT.resolve(strict=True) / ".raven"
    bases = (local_alias, raven_home) if local_alias.exists() else (raven_home,)
    matched = None
    for base in bases:
        if path.is_relative_to(base) and path != base:
            current = raven_home
            for part in path.relative_to(base).parts:
                current = current / part
                require(not current.is_symlink(), f"symlink escape component in evidence path: {part}")
            matched = current
            break
    require(matched is not None, "evidence directory must reside strictly under Raven home")

    if matched.exists():
        require(matched.is_dir() and not matched.is_symlink(), "evidence target exists and is not a directory")
        require(not any(matched.iterdir()), "evidence directory must be empty")
    else:
        require(matched.parent.is_dir() and not matched.parent.is_symlink(),
                "evidence directory parent must already exist")
        matched.mkdir()
    return matched


def resolve_odin_scratch():
    res = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/odin_paths.py")],
                         cwd=ROOT, text=True, capture_output=True, timeout=60)
    require(res.returncode == 0 and res.stdout.strip(), f"scripts/odin_paths.py failed: {res.stderr.strip()}")
    root = Path(res.stdout.strip())
    require(root.is_dir(), "odin build root missing")
    return Path(tempfile.mkdtemp(dir=root, prefix="run."))


def run_logged(cmd_records, evidence, log_rel, argv, env=None, expected=(0,), timeout=1800,
               stdout_path=None, stderr_path=None, scratch=None):
    ok_codes = (expected,) if isinstance(expected, int) else tuple(expected)
    args = [str(a) for a in argv]
    start = time.monotonic()
    if stdout_path is not None and stderr_path is not None:
        with Path(stdout_path).open("wb") as fout, Path(stderr_path).open("wb") as ferr:
            proc = subprocess.run(args, cwd=ROOT, env=env, stdout=fout, stderr=ferr, timeout=timeout)
        elapsed = round(time.monotonic() - start, 3)
        out_bytes = Path(stdout_path).stat().st_size
        err_bytes = Path(stderr_path).stat().st_size
        with (evidence / log_rel).open("a", encoding="utf-8") as log:
            print(json.dumps({
                "argv": _sanitize_argv(args, evidence, scratch),
                "exit": proc.returncode,
                "expected": list(ok_codes),
                "seconds": elapsed,
                "stdout_bytes": out_bytes,
                "stderr_bytes": err_bytes,
            }), file=log, flush=True)
        cmd_records.append({
            "argv": _sanitize_argv(args, evidence, scratch),
            "exit": proc.returncode,
            "seconds": elapsed,
            "log": log_rel,
            "stdout": Path(stdout_path).relative_to(evidence).as_posix(),
            "stderr": Path(stderr_path).relative_to(evidence).as_posix(),
        })
        require(proc.returncode in ok_codes,
                f"command exited {proc.returncode} (expected {list(ok_codes)}): {args[:4]}")
        return proc.returncode, ""

    proc = subprocess.run(args, cwd=ROOT, env=env, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    elapsed = round(time.monotonic() - start, 3)
    with (evidence / log_rel).open("a", encoding="utf-8") as log:
        print(json.dumps({
            "argv": _sanitize_argv(args, evidence, scratch),
            "exit": proc.returncode,
            "expected": list(ok_codes),
            "seconds": elapsed,
        }), file=log, flush=True)
        if proc.stdout:
            print(proc.stdout, file=log, end="" if proc.stdout.endswith("\n") else "\n")
        print(f"exit {proc.returncode} seconds {elapsed}", file=log, flush=True)
    cmd_records.append({
        "argv": _sanitize_argv(args, evidence, scratch),
        "exit": proc.returncode,
        "seconds": elapsed,
        "log": log_rel,
    })
    require(proc.returncode in ok_codes,
            f"command exited {proc.returncode} (expected {list(ok_codes)}): {args[:4]}")
    return proc.returncode, proc.stdout


def _sanitize_argv(args, evidence, scratch=None):
    out = []
    ev_str = str(evidence)
    root_str = str(ROOT)
    sc_str = str(scratch) if scratch is not None else None
    for a in args:
        if a == sys.executable:
            a = "python3"
        if ev_str in a:
            a = a.replace(ev_str, "<evidence>")
        if sc_str and sc_str in a:
            a = a.replace(sc_str, "<scratch>")
        if root_str in a:
            a = a.replace(root_str, "<repo>")
        out.append(a)
    return out


def audit_otool(text, label):
    libs = [line.split(" (")[0].strip() for line in text.splitlines()[1:] if line.strip()]
    frameworks = set()
    for lib in libs:
        m = FRAMEWORK_RE.match(lib)
        if m and m.group(1) in ALLOWED_FRAMEWORKS:
            frameworks.add(m.group(1))
        elif lib not in ALLOWED_SYSTEM_LIBS:
            raise ValueError(f"{label}: disallowed linked library {lib}")
    require(REQUIRED_NATIVE_FRAMEWORKS <= frameworks,
            f"{label}: missing required frameworks, got {sorted(frameworks)}")
    return libs


def static_hygiene_check():
    for rel in ("pixel_buffer/api.odin", "pixel_buffer/pool.odin"):
        text = (ROOT / rel).read_text(encoding="utf-8")
        require(not re.search(r'import\s+(?:\w+\s+)?"core:(?:time|thread)"', text),
                f"forbidden core:time/core:thread import in {rel}")
    pool_text = (ROOT / "pixel_buffer/pool.odin").read_text(encoding="utf-8")
    for anchor in (
        "copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)",
        "mem.copy(dst_b[y * dst_pitch:], src_b[y * src_pitch:], int(row))",
        "CFRelease(lease.input)\n\t\tbump(&totals.input_released)",
    ):
        require(pool_text.count(anchor) == 1, f"pool.odin anchor count != 1: {anchor!r}")
    for path in sorted((ROOT / "pixel_buffer/pass/benchmark").glob("*.odin")):
        if path.name == "source.odin":
            continue
        require(
            not re.search(r'(?mi)^\s*(?:foreign\b|import .*?(?:metal|darwin|objc))', path.read_text(encoding="utf-8")),
            f"native import outside source.odin: {path.name}",
        )


def _split_lines(text):
    return text.split("\n")[:-1]


def _join_lines(lines):
    return "\n".join(lines) + "\n"


def _find_row_index(lines, scene, phase, pair, slot):
    for i, line in enumerate(lines):
        f = line.split("\t")
        if f[0] == "row" and f[3] == scene and f[4] == phase and f[5] == str(pair) and f[6] == str(slot):
            return i
    raise ValueError(f"row not found: {scene} {phase} {pair} {slot}")


def _find_tag_index(lines, tag, scene=None):
    for i, line in enumerate(lines):
        f = line.split("\t")
        if f[0] == tag and (scene is None or (len(f) > 3 and f[3] == scene)):
            return i
    raise ValueError(f"tag not found: {tag} {scene}")


def run_sandwich_controls(evidence, off_text, on_text, saved_report, run_id, build_ids):
    """Run isolated negative fixtures and positive edge-case fixtures under <evidence>/controls/."""
    ctrl_dir = evidence / "controls"
    ctrl_dir.mkdir()
    ctrl_log = evidence / "logs/controls.log"

    results = {"negative": [], "positive": []}
    off_lines_orig = _split_lines(off_text)
    on_lines_orig = _split_lines(on_text)

    def assert_rejected(name, expected_codes, fn):
        if isinstance(expected_codes, str):
            expected_codes = (expected_codes,)
        try:
            fn()
        except audit.AuditError as exc:
            require(exc.code in expected_codes,
                    f"control {name}: expected code in {expected_codes}, got {exc.code} ({exc.detail})")
            results["negative"].append({"name": name, "rejected_code": exc.code})
            with ctrl_log.open("a", encoding="utf-8") as f:
                print(f"NEGATIVE PASS {name} code={exc.code}", file=f)
            return
        raise ValueError(f"negative control {name} unexpectedly PASSED")

    def assert_accepted(name, fn):
        info = fn()
        results["positive"].append({"name": name, "details": info})
        with ctrl_log.open("a", encoding="utf-8") as f:
            print(f"POSITIVE PASS {name} {json.dumps(info, sort_keys=True)}", file=f)

    def mut_stream(base_lines, mutator, is_on=True):
        lines = list(base_lines)
        mutator(lines)
        text = _join_lines(lines)
        if is_on:
            audit.parse_stream(text, expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        else:
            audit.parse_stream(text, expected_run_id=run_id, expected_build_id=build_ids["probe_off"], expected_probe=False)

    # ---- Negative fixtures (stream parsing & schedule & probe & GPU & validation) ----

    def m_bad_schema(lines):
        f = lines[0].split("\t")
        f[1] = "copy-stalls/v99"
        lines[0] = "\t".join(f)
    assert_rejected("bad_schema_version", "bad_schema", lambda: mut_stream(on_lines_orig, m_bad_schema))

    def m_bad_run_id(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 0, 0)
        f = lines[i].split("\t")
        f[1] = "stale-nonce-000"
        lines[i] = "\t".join(f)
    assert_rejected("bad_run_id_nonce", "run_id_mismatch", lambda: mut_stream(on_lines_orig, m_bad_run_id))

    def m_bad_build_id(lines):
        i = _find_row_index(lines, "Direct-1", "measured", 5, 1)
        f = lines[i].split("\t")
        f[2] = "wrong-build-id"
        lines[i] = "\t".join(f)
    assert_rejected("bad_build_id", "build_id_mismatch", lambda: mut_stream(on_lines_orig, m_bad_build_id))

    def m_bad_validation_env(lines):
        f = lines[0].split("\t")
        f[16] = "dirty"
        lines[0] = "\t".join(f)
    assert_rejected("bad_validation_env", "validation_active", lambda: mut_stream(on_lines_orig, m_bad_validation_env))

    def m_bad_mtldebug_class(lines):
        f = lines[0].split("\t")
        f[14] = "MTLDebugDevice"
        lines[0] = "\t".join(f)
    assert_rejected("bad_mtldebug_device_class", "validation_active", lambda: mut_stream(on_lines_orig, m_bad_mtldebug_class))

    def m_bad_counters_enabled(lines):
        f = lines[0].split("\t")
        f[6] = "true"
        lines[0] = "\t".join(f)
    assert_rejected("bad_counters_enabled", "bad_config", lambda: mut_stream(on_lines_orig, m_bad_counters_enabled))

    def m_bad_opt_bench_enabled(lines):
        f = lines[0].split("\t")
        f[7] = "true"
        lines[0] = "\t".join(f)
    assert_rejected("bad_opt_bench_enabled", "bad_config", lambda: mut_stream(on_lines_orig, m_bad_opt_bench_enabled))

    def m_reordered_slots(lines):
        i0 = _find_row_index(lines, "Copy-1", "measured", 10, 0)
        i1 = _find_row_index(lines, "Copy-1", "measured", 10, 1)
        lines[i0], lines[i1] = lines[i1], lines[i0]
    assert_rejected("bad_schedule_reordered", "schedule_error", lambda: mut_stream(on_lines_orig, m_reordered_slots))

    def m_wrong_mode_for_parity(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 10, 0)
        f = lines[i].split("\t")
        f[7] = "shared"
        lines[i] = "\t".join(f)
    assert_rejected("bad_schedule_mode_parity", "schedule_error", lambda: mut_stream(on_lines_orig, m_wrong_mode_for_parity))

    def m_duplicate_frame_id(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 11, 1)
        f = lines[i].split("\t")
        f[8] = str(int(f[8]) - 1)
        lines[i] = "\t".join(f)
    assert_rejected("bad_duplicate_frame_id", "duplicate_frame_id", lambda: mut_stream(on_lines_orig, m_duplicate_frame_id))

    def m_missing_row(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 99, 1)
        lines.pop(i)
    assert_rejected("bad_schedule_missing_row", "unexpected_record_order", lambda: mut_stream(on_lines_orig, m_missing_row))

    def m_extra_trailing_line(lines):
        lines.append("extra\tline")
    assert_rejected("bad_trailing_extra_line", "trailing_data", lambda: mut_stream(on_lines_orig, m_extra_trailing_line))

    def m_missing_trailer(lines):
        lines.pop()
    assert_rejected("bad_missing_trailer", "truncated_stream", lambda: mut_stream(on_lines_orig, m_missing_trailer))

    def m_unknown_tag(lines):
        i = _find_row_index(lines, "Direct-1", "warmup", -10, 0)
        f = lines[i].split("\t")
        f[0] = "bogus"
        lines[i] = "\t".join(f)
    assert_rejected("bad_unknown_tag", "unknown_tag", lambda: mut_stream(on_lines_orig, m_unknown_tag))

    def m_overflow_timestamp(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 0, 0)
        f = lines[i].split("\t")
        f[15] = str(1 << 63)
        lines[i] = "\t".join(f)
    assert_rejected("bad_overflow_number", "malformed_number", lambda: mut_stream(on_lines_orig, m_overflow_timestamp))

    def m_stale_probe_token(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 12, 0)
        f = lines[i].split("\t")
        f[19] = str(int(f[8]) - 1)
        lines[i] = "\t".join(f)
    assert_rejected("bad_stale_probe_token", "stale_probe_token", lambda: mut_stream(on_lines_orig, m_stale_probe_token))

    def m_wrong_presence_direct(lines):
        i = _find_row_index(lines, "Direct-1", "measured", 0, 0)
        f = lines[i].split("\t")
        f[20] = "true"
        lines[i] = "\t".join(f)
    assert_rejected("bad_wrong_presence_direct", "wrong_presence", lambda: mut_stream(on_lines_orig, m_wrong_presence_direct))

    def m_wrong_presence_probe_off(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 0, 0)
        f = lines[i].split("\t")
        f[21] = "0"
        lines[i] = "\t".join(f)
    assert_rejected("bad_wrong_presence_probe_off", "wrong_presence",
                    lambda: mut_stream(off_lines_orig, m_wrong_presence_probe_off, is_on=False))

    def m_missing_presence_probe_on(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 0, 0)
        f = lines[i].split("\t")
        f[19] = "-"
        f[20] = "false"
        for k in range(21, 38):
            f[k] = "-"
        lines[i] = "\t".join(f)
    assert_rejected("bad_missing_presence_probe_on", "wrong_presence",
                    lambda: mut_stream(on_lines_orig, m_missing_presence_probe_on))

    def m_pitch_mismatch(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 3, 0)
        f = lines[i].split("\t")
        f[35] = "7680"
        lines[i] = "\t".join(f)
    assert_rejected("bad_src_pitch_mismatch", "pitch_mismatch", lambda: mut_stream(on_lines_orig, m_pitch_mismatch))

    def m_dst_pitch_mismatch(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 3, 0)
        f = lines[i].split("\t")
        if f[36] != "-":
            f[36] = str(int(f[36]) + 64)
        else:
            f[36] = "7680"
        lines[i] = "\t".join(f)
    assert_rejected("bad_dst_pitch_mismatch", "pitch_mismatch", lambda: mut_stream(on_lines_orig, m_dst_pitch_mismatch))

    def m_path_bulk_on_padded(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 3, 0)
        f = lines[i].split("\t")
        f[32] = "linear_bulk"
        lines[i] = "\t".join(f)
    assert_rejected("bad_path_bulk_on_padded", "path_mismatch", lambda: mut_stream(on_lines_orig, m_path_bulk_on_padded))

    def m_tiled_with_dst_pitch(lines):
        h = lines[0].split("\t")
        h[11] = "false"
        lines[0] = "\t".join(h)
        for idx, line in enumerate(lines):
            f = line.split("\t")
            if f[0] == "row" and f[3] == "Copy-1":
                f[32] = "tiled"
                f[36] = "7680"
                lines[idx] = "\t".join(f)
                break
    assert_rejected("bad_tiled_with_dst_pitch", "pitch_mismatch", lambda: mut_stream(on_lines_orig, m_tiled_with_dst_pitch))

    def m_payload_bytes_padded(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 4, 0)
        f = lines[i].split("\t")
        f[37] = str(7700 * 1080)
        lines[i] = "\t".join(f)
    assert_rejected("bad_payload_bytes_padded", "bytes_mismatch", lambda: mut_stream(on_lines_orig, m_payload_bytes_padded))

    def m_unexpected_alloc_measured(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 4, 1)
        f = lines[i].split("\t")
        f[30] = "alloc_empty"
        f[31] = "true"
        lines[i] = "\t".join(f)
    assert_rejected("bad_unexpected_alloc_measured", "unexpected_allocation",
                    lambda: mut_stream(on_lines_orig, m_unexpected_alloc_measured))

    def m_fresh_flag_mismatch(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 4, 1)
        f = lines[i].split("\t")
        f[30] = "hit"
        f[31] = "true"
        lines[i] = "\t".join(f)
    assert_rejected("bad_fresh_flag_mismatch", "fresh_flag_mismatch",
                    lambda: mut_stream(on_lines_orig, m_fresh_flag_mismatch))

    def m_outer_nonmonotonic(lines):
        i = _find_row_index(lines, "Direct-1", "measured", 2, 0)
        f = lines[i].split("\t")
        f[11] = f[10]
        lines[i] = "\t".join(f)
    assert_rejected("bad_outer_nonmonotonic", "outer_nonmonotonic", lambda: mut_stream(on_lines_orig, m_outer_nonmonotonic))

    def m_outer_overlap_frames(lines):
        i0 = _find_row_index(lines, "Direct-1", "measured", 2, 0)
        i1 = _find_row_index(lines, "Direct-1", "measured", 2, 1)
        f0 = lines[i0].split("\t")
        f1 = lines[i1].split("\t")
        f1[9] = str(int(f0[15]) - 1)
        lines[i1] = "\t".join(f1)
    assert_rejected("bad_outer_overlap_frames", "outer_overlap", lambda: mut_stream(on_lines_orig, m_outer_overlap_frames))

    def m_span_reversed(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 15, 0)
        f = lines[i].split("\t")
        u0, u1 = int(f[25]), int(f[26])
        if u0 == u1:
            u1 = u0 + 1
        f[25], f[26] = str(u1), str(u0)
        lines[i] = "\t".join(f)
    assert_rejected("bad_span_reversed", "span_reversed", lambda: mut_stream(on_lines_orig, m_span_reversed))

    def m_span_overlapping_plausible_sum(lines):
        # Construct lock and upload overlapping by 10 ns while adjusting residual so charged + residual == acq.
        i = _find_row_index(lines, "Copy-1", "measured", 16, 0)
        f = lines[i].split("\t")
        t1, t2 = int(f[10]), int(f[11])
        acq = t2 - t1
        require(acq >= 200, "unexpectedly tiny acq for overlap fixture")
        r0, r1 = t1 + 10, t1 + 20
        l0, l1 = t1 + 30, t1 + 60
        u0, u1 = t1 + 50, t1 + 90  # overlaps lock [30, 60] by 10 ns!
        k0, k1 = t1 + 100, t1 + 110
        charged = (r1 - r0) + (l1 - l0) + (u1 - u0) + (k1 - k0)
        f[21:29] = list(map(str, (r0, r1, l0, l1, u0, u1, k0, k1)))
        f[29] = str(acq - charged)
        lines[i] = "\t".join(f)
    assert_rejected("bad_span_overlapping_plausible_sum", "span_overlap",
                    lambda: mut_stream(on_lines_orig, m_span_overlapping_plausible_sum))

    def m_span_escaped_before_acq_plausible_sum(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 17, 0)
        f = lines[i].split("\t")
        t1, t2 = int(f[10]), int(f[11])
        acq = t2 - t1
        r0, r1 = t1 - 5, t1 + 5
        l0, l1 = t1 + 10, t1 + 15
        u0, u1 = t1 + 20, t1 + 40
        k0, k1 = t1 + 45, t1 + 50
        charged = (r1 - r0) + (l1 - l0) + (u1 - u0) + (k1 - k0)
        f[21:29] = list(map(str, (r0, r1, l0, l1, u0, u1, k0, k1)))
        f[29] = str(acq - charged)
        lines[i] = "\t".join(f)
    assert_rejected("bad_span_escaped_before_acq_plausible_sum", "span_escaped",
                    lambda: mut_stream(on_lines_orig, m_span_escaped_before_acq_plausible_sum))

    def m_span_escaped_after_acq_plausible_sum(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 18, 0)
        f = lines[i].split("\t")
        t1, t2 = int(f[10]), int(f[11])
        acq = t2 - t1
        r0, r1 = t1 + 5, t1 + 10
        l0, l1 = t1 + 15, t1 + 20
        u0, u1 = t1 + 25, t1 + 45
        k0, k1 = t2 - 5, t2 + 5
        charged = (r1 - r0) + (l1 - l0) + (u1 - u0) + (k1 - k0)
        f[21:29] = list(map(str, (r0, r1, l0, l1, u0, u1, k0, k1)))
        f[29] = str(acq - charged)
        lines[i] = "\t".join(f)
    assert_rejected("bad_span_escaped_after_acq_plausible_sum", "span_escaped",
                    lambda: mut_stream(on_lines_orig, m_span_escaped_after_acq_plausible_sum))

    def m_residual_error(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 19, 0)
        f = lines[i].split("\t")
        f[29] = str(int(f[29]) + 1)
        lines[i] = "\t".join(f)
    assert_rejected("bad_residual_mismatch", "residual_error", lambda: mut_stream(on_lines_orig, m_residual_error))

    def m_gpu_invalid_nonzero(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 20, 0)
        f = lines[i].split("\t")
        f[16:19] = ["false", "1.5", "0"]
        lines[i] = "\t".join(f)
    assert_rejected("bad_gpu_invalid_nonzero", "invalid_gpu", lambda: mut_stream(on_lines_orig, m_gpu_invalid_nonzero))

    def m_gpu_valid_nonincreasing(lines):
        i = _find_row_index(lines, "Copy-1", "measured", 21, 0)
        f = lines[i].split("\t")
        f[16] = "true"
        f[18] = f[17]
        lines[i] = "\t".join(f)
    assert_rejected("bad_gpu_valid_nonincreasing", "invalid_gpu", lambda: mut_stream(on_lines_orig, m_gpu_valid_nonincreasing))

    def m_gpu_overlap_commands(lines):
        i0 = _find_row_index(lines, "Copy-1", "measured", 22, 0)
        i1 = _find_row_index(lines, "Copy-1", "measured", 22, 1)
        f0 = lines[i0].split("\t")
        f1 = lines[i1].split("\t")
        require(f0[16] == "true" and f1[16] == "true", "expected valid GPU intervals at pair 22")
        f1[17] = f0[17]
        lines[i1] = "\t".join(f1)
    assert_rejected("bad_gpu_overlap_commands", "gpu_overlap", lambda: mut_stream(on_lines_orig, m_gpu_overlap_commands))

    def m_gpu_missing_ab(lines):
        for idx, line in enumerate(lines):
            f = line.split("\t")
            if f[0] == "row" and f[3] == "Copy-1" and f[4] == "measured" and int(f[5]) % 2 == 0 and f[6] == "0":
                f[16:19] = ["false", "0", "0"]
                lines[idx] = "\t".join(f)
    assert_rejected("bad_gpu_missing_ab_coverage", "gpu_missing_order_coverage",
                    lambda: mut_stream(on_lines_orig, m_gpu_missing_ab))

    def m_gpu_missing_ba(lines):
        for idx, line in enumerate(lines):
            f = line.split("\t")
            if f[0] == "row" and f[3] == "Copy-1" and f[4] == "measured" and int(f[5]) % 2 == 1 and f[6] == "0":
                f[16:19] = ["false", "0", "0"]
                lines[idx] = "\t".join(f)
    assert_rejected("bad_gpu_missing_ba_coverage", "gpu_missing_order_coverage",
                    lambda: mut_stream(on_lines_orig, m_gpu_missing_ba))

    def m_validation_equal_false(lines):
        i = _find_tag_index(lines, "validation", "Copy-1")
        f = lines[i].split("\t")
        f[10] = "false"
        lines[i] = "\t".join(f)
    assert_rejected("bad_rendered_equality_flag", "rendered_equality_failed",
                    lambda: mut_stream(on_lines_orig, m_validation_equal_false))

    def m_cross_build_sha_mismatch():
        lines = list(on_lines_orig)
        i = _find_tag_index(lines, "validation", "Copy-1")
        f = lines[i].split("\t")
        f[11] = ("0" if f[11][0] != "0" else "1") + f[11][1:]
        lines[i] = "\t".join(f)
        p_off = audit.parse_stream(off_text, expected_run_id=run_id, expected_build_id=build_ids["probe_off"], expected_probe=False)
        p_on = audit.parse_stream(_join_lines(lines), expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        audit.build_report(p_off, p_on)
    assert_rejected("bad_rendered_equality_cross_build", "rendered_equality_failed", m_cross_build_sha_mismatch)

    # Report tampering negative fixtures (forged rank, swapped stage row, omitted max)
    def m_forged_rank():
        bad = copy.deepcopy(saved_report)
        sel = bad["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]
        sel["p95"] = copy.deepcopy(sel["p50"])
        audit.verify_saved_report(bad, off_text, on_text, expected_run_id=run_id, expected_build_ids=build_ids)
    assert_rejected("bad_report_forged_rank", "forged_rank", m_forged_rank)

    def m_swapped_stage_row():
        bad = copy.deepcopy(saved_report)
        sel = bad["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]
        sel["max"]["frame"]["copy_stages"] = copy.deepcopy(sel["p50"]["frame"]["copy_stages"])
        audit.verify_saved_report(bad, off_text, on_text, expected_run_id=run_id, expected_build_ids=build_ids)
    assert_rejected("bad_report_swapped_stage_row", "swapped_stage_row", m_swapped_stage_row)

    def m_omitted_max():
        bad = copy.deepcopy(saved_report)
        sel = bad["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]
        del sel["max"]
        audit.verify_saved_report(bad, off_text, on_text, expected_run_id=run_id, expected_build_ids=build_ids)
    assert_rejected("bad_report_omitted_max", "omitted_max", m_omitted_max)

    # ---- Positive edge-case fixtures (ties, zero spans, unavailable GPU, tiled plan) ----

    def p_tied_max_last_id():
        # Construct two Copy-1 measured shared frames with identical strictly-dominant total_ns and acquisition_ns;
        # shift subsequent rows cleanly so outer timestamps remain monotonic.
        lines = list(on_lines_orig)
        row_a = _find_row_index(lines, "Copy-1", "measured", 10, 1)  # shared (10+1 odd)
        row_b = _find_row_index(lines, "Copy-1", "measured", 20, 1)  # shared (20+1 odd)
        # Find max existing total_ns across all Copy-1 measured rows
        max_tot = max(
            int(l.split("\t")[15]) - int(l.split("\t")[9])
            for l in lines if l.split("\t")[0] == "row" and l.split("\t")[3] == "Copy-1"
        )
        target_acq = max_tot + 5_000_000
        target_tot = target_acq + 1_000_000

        def rewrite_with_shift(start_idx, target_acq_ns, target_tot_ns):
            f = lines[start_idx].split("\t")
            t0 = int(f[9])
            old_t6 = int(f[15])
            new_ts = [
                t0,
                t0 + 100_000,
                t0 + 100_000 + target_acq_ns,
                t0 + 300_000 + target_acq_ns,
                t0 + 500_000 + target_acq_ns,
                t0 + 800_000 + target_acq_ns,
                t0 + target_tot_ns,
            ]
            t1 = new_ts[1]
            r0, r1 = t1 + 100, t1 + 100  # 0 ns resource hit
            l0, l1 = t1 + 200, t1 + 300
            u0, u1 = t1 + 400, t1 + 400 + (target_acq_ns - 1000)
            k0, k1 = u1 + 100, u1 + 200
            charged = (r1 - r0) + (l1 - l0) + (u1 - u0) + (k1 - k0)
            f[9:16] = list(map(str, new_ts))
            f[21:29] = list(map(str, (r0, r1, l0, l1, u0, u1, k0, k1)))
            f[29] = str(target_acq_ns - charged)
            lines[start_idx] = "\t".join(f)
            delta = new_ts[6] - old_t6
            if delta > 0:
                for j in range(start_idx + 1, len(lines)):
                    g = lines[j].split("\t")
                    if g[0] == "row":
                        for col in range(9, 16):
                            g[col] = str(int(g[col]) + delta)
                        if g[20] == "true":
                            for col in range(21, 29):
                                g[col] = str(int(g[col]) + delta)
                        lines[j] = "\t".join(g)

        rewrite_with_shift(row_a, target_acq, target_tot)
        rewrite_with_shift(row_b, target_acq, target_tot)
        fid_a = int(lines[row_a].split("\t")[8])
        fid_b = int(lines[row_b].split("\t")[8])
        require(fid_a < fid_b, "expected fid_a < fid_b")

        p_off = audit.parse_stream(off_text, expected_run_id=run_id, expected_build_id=build_ids["probe_off"], expected_probe=False)
        p_on = audit.parse_stream(_join_lines(lines), expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        rep = audit.build_report(p_off, p_on)
        shr = rep["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]
        require(shr["by_total"]["max"]["frame"]["frame_id"] == fid_b,
                "tied max by_total did not select last frame_id")
        require(shr["by_acquisition"]["max"]["frame"]["frame_id"] == fid_b,
                "tied max by_acquisition did not select last frame_id")
        return {"tied_frame_ids": [fid_a, fid_b], "selected_max": fid_b}
    assert_accepted("pos_tied_max_last_id", p_tied_max_last_id)

    def p_zero_inner_spans():
        lines = list(on_lines_orig)
        idx = _find_row_index(lines, "Copy-1", "measured", 30, 0)
        f = lines[idx].split("\t")
        t1, t2 = int(f[10]), int(f[11])
        acq = t2 - t1
        r0 = r1 = t1
        l0 = l1 = t1
        u0, u1 = t1, t2
        k0 = k1 = t2
        f[21:29] = list(map(str, (r0, r1, l0, l1, u0, u1, k0, k1)))
        f[29] = "0"
        lines[idx] = "\t".join(f)
        p_on = audit.parse_stream(_join_lines(lines), expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        row = [r for r in p_on["scenes"]["Copy-1"]["measured"] if r["pair"] == 30 and r["slot"] == 0][0]
        cs = row["copy_stages"]
        require(cs["resource_ns"] == 0 and cs["lock_ns"] == 0 and cs["unlock_ns"] == 0 and cs["residual_ns"] == 0,
                "zero-span fixture did not preserve zero durations")
        return {"frame_id": row["frame_id"], "acq_ns": acq, "upload_ns": cs["upload_ns"]}
    assert_accepted("pos_zero_inner_spans", p_zero_inner_spans)

    def p_unavailable_gpu_preserves_cpu_tail():
        lines = list(on_lines_orig)
        max_fid = saved_report["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]["max"]["frame"]["frame_id"]
        hit = None
        for idx, line in enumerate(lines):
            f = line.split("\t")
            if f[0] == "row" and int(f[8]) == max_fid:
                f[16:19] = ["false", "0", "0"]
                lines[idx] = "\t".join(f)
                hit = idx
                break
        require(hit is not None, "could not locate max frame_id for unavailable GPU test")
        p_off = audit.parse_stream(off_text, expected_run_id=run_id, expected_build_id=build_ids["probe_off"], expected_probe=False)
        p_on = audit.parse_stream(_join_lines(lines), expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        rep = audit.build_report(p_off, p_on)
        max_f = rep["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]["max"]["frame"]
        require(max_f["frame_id"] == max_fid, "unavailable GPU filtered out CPU max frame")
        require(max_f["gpu_valid"] is False and max_f["gpu_ms"] is None and max_f["gpu_start_s"] is None and max_f["gpu_end_s"] is None,
                "unavailable GPU did not remain absent in report")
        return {"max_frame_id": max_fid, "gpu_ms": max_f["gpu_ms"]}
    assert_accepted("pos_unavailable_gpu_preserves_cpu_tail", p_unavailable_gpu_preserves_cpu_tail)

    def p_tiled_device_plan():
        lines = list(on_lines_orig)
        h = lines[0].split("\t")
        h[11] = "false"  # non-unified device -> tiled staging plan
        lines[0] = "\t".join(h)
        for idx, line in enumerate(lines):
            f = line.split("\t")
            if f[0] == "row" and f[3] == "Copy-1":
                f[32] = "tiled"
                f[36] = "-"
                lines[idx] = "\t".join(f)
        p_on = audit.parse_stream(_join_lines(lines), expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        require(p_on["scenes"]["Copy-1"]["expected_plan"]["kind"] == "tiled", "expected tiled plan")
        return {"plan": p_on["scenes"]["Copy-1"]["expected_plan"]}
    assert_accepted("pos_tiled_device_plan", p_tiled_device_plan)

    (ctrl_dir / "summary.json").write_text(json.dumps(results, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return results


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: python3 -B pixel_buffer/pass/stalls/check.py <fresh-evidence-dir>")

    raven_home = resolve_raven_home()
    evidence = validate_evidence_dir(sys.argv[1], raven_home)
    (evidence / "bin").mkdir()
    (evidence / "logs").mkdir()
    (evidence / "streams").mkdir()

    scratch = resolve_odin_scratch()
    cmd_records = []
    try:
        inputs_before = snapshot_inputs()
        static_hygiene_check()

        base_env = os.environ.copy()
        base_env["TMPDIR"] = str(scratch)
        base_env["TMP"] = str(scratch)
        base_env["TEMP"] = str(scratch)
        base_env["MISE_JOBS"] = "1"

        clean_run_env = dict(base_env)
        for var in STRIP_VALIDATION_VARS:
            clean_run_env.pop(var, None)

        # 1. Record tool and host versions.
        versions = {}
        for key, argv in (
            ("odin", ["mise", "exec", "--", "odin", "version"]),
            ("python", [sys.executable, "--version"]),
            ("os", ["sw_vers", "-productVersion"]),
            ("host_model", ["sysctl", "-n", "hw.model"]),
            ("loadavg", ["sysctl", "-n", "vm.loadavg"]),
        ):
            _, out = run_logged(cmd_records, evidence, "logs/versions.log", argv, env=base_env, timeout=60)
            val = out.strip()
            if key == "odin" and " version " in val:
                val = "odin version " + val.split(" version ", 1)[1]
            versions[key] = val
        require("dev-2026-12" in versions["odin"], f"expected Odin dev-2026-12, got {versions['odin']}")

        # 2. External visibility check: stall_probe_* must not exist when PIXEL_BUFFER_STALL_PROBE=false.
        vis_dir = scratch / "visibility-probe"
        vis_dir.mkdir()
        (vis_dir / "main.odin").write_text(
            'package main\nimport pb "gekko:pixel_buffer"\nmain :: proc() { _ = pb.stall_probe_arm }\n',
            encoding="utf-8",
        )
        code_off, out_off = run_logged(
            cmd_records, evidence, "logs/visibility.log",
            ["mise", "exec", "--", "odin", "check", str(vis_dir), "-collection:gekko=.", "-no-entry-point"],
            env=base_env, expected=(0, 1), scratch=scratch,
        )
        require(code_off == 1 and "'stall_probe_arm' is not declared by 'pb'" in out_off,
                "default build leaked stall_probe_arm declaration")
        run_logged(
            cmd_records, evidence, "logs/visibility.log",
            ["mise", "exec", "--", "odin", "check", str(vis_dir), "-collection:gekko=.",
             "-no-entry-point", "-define:PIXEL_BUFFER_STALL_PROBE=true"],
            env=base_env, expected=0, scratch=scratch,
        )

        # 3. Build probe-off, probe-on, and baseline binaries in the selected mode.
        mode = check_modes.binary_mode()
        baseline = f"baseline_{mode}"
        bin_off = evidence / "bin/stalls-probe-off"
        bin_on = evidence / "bin/stalls-probe-on"
        bin_base = evidence / f"bin/baseline-{mode}"
        build_specs = [
            ("probe_off", bin_off, [
                "-define:PIXEL_BUFFER_COUNTERS=false",
                "-define:PIXEL_BUFFER_OPT_BENCH=false",
                "-define:PIXEL_BUFFER_STALL_DRIVER=true",
                "-define:PIXEL_BUFFER_STALL_PROBE=false",
            ]),
            ("probe_on", bin_on, [
                "-define:PIXEL_BUFFER_COUNTERS=false",
                "-define:PIXEL_BUFFER_OPT_BENCH=false",
                "-define:PIXEL_BUFFER_STALL_DRIVER=true",
                "-define:PIXEL_BUFFER_STALL_PROBE=true",
            ]),
            (baseline, bin_base, [
                "-define:PIXEL_BUFFER_COUNTERS=false",
            ]),
        ]
        build_flags = {}
        for label, out_bin, defines in build_specs:
            argv = [
                "mise", "exec", "--", "odin", "build", "pixel_buffer/pass/benchmark",
                "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
                f"-o:{mode}", *defines, f"-out:{out_bin}",
            ]
            run_logged(cmd_records, evidence, f"logs/build-{label}.log", argv, env=base_env, timeout=600)
            build_flags[label] = ["-vet", "-strict-style", "-warnings-as-errors", f"-o:{mode}", *defines]

        # 4. Verify otool allowlist and nm compile-out controls.
        otool_info = {}
        nm_info = {}
        for label, out_bin in (("probe_off", bin_off), ("probe_on", bin_on), (baseline, bin_base)):
            _, otool_out = run_logged(cmd_records, evidence, f"logs/otool-{label}.log",
                                      ["otool", "-L", str(out_bin)], env=base_env, timeout=60)
            otool_info[label] = audit_otool(otool_out, label)

            _, nm_out = run_logged(cmd_records, evidence, f"logs/nm-{label}.log",
                                   ["nm", str(out_bin)], env=base_env, timeout=60)
            probe_syms = [ln.strip() for ln in nm_out.splitlines() if "stall_probe" in ln.lower()]
            driver_syms = [ln.strip() for ln in nm_out.splitlines() if "stalls_main" in ln.lower()]
            nm_info[label] = {"stall_probe_count": len(probe_syms), "stalls_main_count": len(driver_syms)}
            if label == "probe_on":
                require(len(probe_syms) >= 1, "positive symbol control failed: probe_on missing stall_probe symbol")
            elif label == "probe_off":
                require(len(probe_syms) == 0, f"probe_off leaked stall_probe symbols: {probe_syms[:5]}")
            elif label == baseline:
                require(len(probe_syms) == 0 and len(driver_syms) == 0,
                        f"{baseline} leaked stall symbols: probe={probe_syms[:5]} driver={driver_syms[:5]}")

        # 5. Execute real timed binaries in clean (validation-disabled) environment.
        run_id = secrets.token_hex(12)
        build_ids = {
            "probe_off": f"probe-off-{secrets.token_hex(6)}",
            "probe_on": f"probe-on-{secrets.token_hex(6)}",
        }
        stream_off = evidence / "streams/probe-off.tsv"
        stream_on = evidence / "streams/probe-on.tsv"
        stderr_off = evidence / "logs/probe-off.stderr.log"
        stderr_on = evidence / "logs/probe-on.stderr.log"

        run_logged(
            cmd_records, evidence, "logs/run-probe-off.log",
            [str(bin_off), "--run-id", run_id, "--build-id", build_ids["probe_off"]],
            env=clean_run_env, expected=0, timeout=1800,
            stdout_path=stream_off, stderr_path=stderr_off,
        )
        require(stderr_off.stat().st_size == 0, "probe-off emitted unexpected stderr output")

        run_logged(
            cmd_records, evidence, "logs/run-probe-on.log",
            [str(bin_on), "--run-id", run_id, "--build-id", build_ids["probe_on"]],
            env=clean_run_env, expected=0, timeout=1800,
            stdout_path=stream_on, stderr_path=stderr_on,
        )
        require(stderr_on.stat().st_size == 0, "probe-on emitted unexpected stderr output")

        # 6. Clean baseline audit & report generation.
        off_text = stream_off.read_text(encoding="utf-8")
        on_text = stream_on.read_text(encoding="utf-8")
        parsed_off = audit.parse_stream(off_text, expected_run_id=run_id, expected_build_id=build_ids["probe_off"], expected_probe=False)
        parsed_on = audit.parse_stream(on_text, expected_run_id=run_id, expected_build_id=build_ids["probe_on"], expected_probe=True)
        report_obj = audit.build_report(parsed_off, parsed_on)

        report_path = evidence / "report.json"
        summary_path = evidence / "summary.md"
        report_path.write_text(json.dumps(report_obj, indent=2, allow_nan=False) + "\n", encoding="utf-8")
        summary_path.write_text(audit.format_summary_markdown(report_obj), encoding="utf-8")

        # Immediately re-read saved report and raw streams to verify round-trip fidelity.
        saved_report = json.loads(report_path.read_text(encoding="utf-8"))
        audit.verify_saved_report(saved_report, stream_off.read_text(encoding="utf-8"),
                                  stream_on.read_text(encoding="utf-8"),
                                  expected_run_id=run_id, expected_build_ids=build_ids)

        # Record pre-control digests for byte-for-byte restoration audit.
        pre_control_digests = {
            "bin/stalls-probe-off": sha256_file(bin_off),
            "bin/stalls-probe-on": sha256_file(bin_on),
            f"bin/baseline-{mode}": sha256_file(bin_base),
            "streams/probe-off.tsv": sha256_file(stream_off),
            "streams/probe-on.tsv": sha256_file(stream_on),
            "report.json": sha256_file(report_path),
            "summary.md": sha256_file(summary_path),
        }

        # 7. Isolated negative fixtures and positive edge cases.
        control_results = run_sandwich_controls(evidence, off_text, on_text, saved_report, run_id, build_ids)

        # 7b. Independent synthetic regression and mutation tests (test_audit.py).
        # Fully in-memory streams plus seeded audit.py source mutants; writes
        # only its summary under controls/ and stdout/stderr under logs/.
        regression_summary_path = evidence / "controls/regression-summary.json"
        run_logged(
            cmd_records, evidence, "logs/regression.log",
            [sys.executable, "-B", str(HERE / "test_audit.py"),
             "--summary", str(regression_summary_path)],
            env=base_env, expected=0, timeout=600,
            stdout_path=evidence / "logs/test-audit.stdout.log",
            stderr_path=evidence / "logs/test-audit.stderr.log",
            scratch=scratch,
        )
        require(regression_summary_path.is_file(), "regression summary was not written")
        regression_summary = json.loads(regression_summary_path.read_text(encoding="utf-8"))
        require(regression_summary.get("failed") == 0
                and regression_summary.get("passed", 0) > 0
                and regression_summary.get("passed") == regression_summary.get("total"),
                f"regression tests did not all pass: {regression_summary.get('failed')} failed")
        regression_info = {
            "total": regression_summary["total"],
            "passed": regression_summary["passed"],
            "failed": regression_summary["failed"],
            "summary": "controls/regression-summary.json",
            "stdout": "logs/test-audit.stdout.log",
        }

        # 8. Byte-for-byte restore verification & re-audit of original evidence from disk.
        for rel, want_sha in pre_control_digests.items():
            got_sha = sha256_file(evidence / rel)
            require(got_sha == want_sha, f"evidence artifact mutated during controls: {rel}")

        re_off = stream_off.read_text(encoding="utf-8")
        re_on = stream_on.read_text(encoding="utf-8")
        re_rep = json.loads(report_path.read_text(encoding="utf-8"))
        audit.verify_saved_report(re_rep, re_off, re_on, expected_run_id=run_id, expected_build_ids=build_ids)

        # 9. Verify source inputs unchanged throughout the entire run.
        inputs_after = snapshot_inputs()
        require(inputs_after == inputs_before, "source inputs changed during check.py execution")

        # 10. Write manifest bound to source, binary, stream and report digests.
        manifest = {
            "schema": "copy-stalls-manifest/v1",
            "run_id": run_id,
            "build_ids": build_ids,
            "optimization": mode,
            "execution_order": ["probe_off", "probe_on"],
            "stripped_validation_vars": list(STRIP_VALIDATION_VARS),
            "versions": versions,
            "build_flags": build_flags,
            "otool": otool_info,
            "nm_controls": nm_info,
            "source_digests": inputs_after,
            "artifact_digests": pre_control_digests,
            "controls": {
                "negative_count": len(control_results["negative"]),
                "positive_count": len(control_results["positive"]),
                "summary": "controls/summary.json",
                "regression": regression_info,
            },
            "commands": cmd_records,
            "verified": True,
        }
        (evidence / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    if mode == "none":
        print("built with -o:none: these streams are not a measurement", flush=True)
    print("COPY_STALLS_OK", flush=True)


if __name__ == "__main__":
    main()
