"""Strict fail-closed auditor and report generator for copy-stalls/v1 streams."""
import json
import math
from pathlib import Path
import re

SCHEMA_VERSION = "copy-stalls/v1"
REPORT_SCHEMA = "copy-stalls-report/v1"
EXPECTED_SCENES = ("Direct-1", "Copy-1")
WIDTH = 1920
HEIGHT = 1080
CAPACITY = 1
ROW_BYTES = 4 * WIDTH
LOGICAL_BYTES = ROW_BYTES * HEIGHT
COPY_SRC_PITCH = ROW_BYTES + 20
COPY_PITCH_LIMIT = 65536
WARMUP_START = -10
MEASURED_END = 100
WARMUP_FRAMES = (-WARMUP_START) * 2
MEASURED_FRAMES = MEASURED_END * 2
SCENE_FRAMES = WARMUP_FRAMES + MEASURED_FRAMES
TOTAL_FRAMES = SCENE_FRAMES * len(EXPECTED_SCENES)

I64_MAX = (1 << 63) - 1
U64_MAX = (1 << 64) - 1

INT_RE = re.compile(r"^-?(?:0|[1-9][0-9]*)$")
FLOAT_RE = re.compile(r"^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")

VALID_PREP_MODES = ("hit", "alloc_empty", "alloc_evict")
VALID_UPLOAD_PATHS = ("linear_bulk", "linear_rows", "tiled")


class AuditError(ValueError):
    """Fail-closed audit failure with a stable diagnostic code."""

    def __init__(self, code, detail):
        self.code = code
        self.detail = detail
        super().__init__(f"{code}: {detail}")


def check(condition, code, detail):
    if not condition:
        raise AuditError(code, detail)


def parse_int(text, code="malformed_number", lo=0, hi=I64_MAX, field=""):
    check(INT_RE.match(text) is not None, code, f"invalid integer {field}={text!r}")
    val = int(text)
    check(lo <= val <= hi, code, f"integer out of range {field}={val} not in [{lo}, {hi}]")
    return val


def parse_bool(text, code="malformed_bool", field=""):
    if text == "true":
        return True
    if text == "false":
        return False
    raise AuditError(code, f"invalid bool {field}={text!r}")


def parse_float(text, code="malformed_number", field=""):
    check(FLOAT_RE.match(text) is not None, code, f"invalid float {field}={text!r}")
    val = float(text)
    check(math.isfinite(val), code, f"non-finite float {field}={text!r}")
    return val


def expected_staging_plan(width, height, src_pitch, unified, linear_align, max_buffer_len):
    """Mirror pixel_buffer/decisions/staging.odin:plan_copy_staging exactly."""
    row = 4 * width
    align_ok = (4 <= linear_align <= COPY_PITCH_LIMIT) and ((linear_align & (linear_align - 1)) == 0)
    if unified and align_ok:
        dst_pitch = ((row + linear_align - 1) // linear_align) * linear_align
        backing = dst_pitch * height
        if row <= dst_pitch <= COPY_PITCH_LIMIT and backing <= max_buffer_len:
            upload_path = "linear_bulk" if (src_pitch == row and dst_pitch == row) else "linear_rows"
            return {
                "kind": "linear",
                "dst_pitch": dst_pitch,
                "backing_bytes": backing,
                "upload_path": upload_path,
            }
    return {
        "kind": "tiled",
        "dst_pitch": None,
        "backing_bytes": row * height,
        "upload_path": "tiled",
    }


def nearest_rank_index(n, p):
    """Exact match to CopyStalls.index in pixel_buffer/pass/stalls/Timing.lean."""
    check(n > 0 and 1 <= p <= 100, "invalid_rank_args", f"n={n} p={p}")
    return (n * p + 99) // 100 - 1


def parse_stream(text, expected_run_id=None, expected_build_id=None, expected_probe=None):
    """Parse and fail-closed audit one copy-stalls/v1 stream."""
    check(isinstance(text, str) and len(text) > 0, "empty_stream", "stream is empty")
    check("\r" not in text, "malformed_line_ending", "carriage return found in stream")
    check(text.endswith("\n"), "truncated_stream", "stream does not end with newline")
    raw_lines = text.split("\n")[:-1]
    check(len(raw_lines) > 0, "empty_stream", "stream has no lines")
    for idx, line in enumerate(raw_lines, start=1):
        check(len(line) > 0, "empty_line", f"blank line at line {idx}")

    pos = 0

    def next_fields(expected_tag, expected_len):
        nonlocal pos
        check(pos < len(raw_lines), "truncated_stream", f"expected {expected_tag} at line {pos + 1}")
        fields = raw_lines[pos].split("\t")
        pos += 1
        tag = fields[0]
        if tag != expected_tag:
            known = ("header", "validation", "row", "scene_summary", "done")
            code = "unknown_tag" if tag not in known else "unexpected_record_order"
            raise AuditError(code, f"line {pos}: expected {expected_tag}, got {tag!r}")
        check(len(fields) == expected_len, "wrong_field_count",
              f"line {pos} ({expected_tag}): expected {expected_len} fields, got {len(fields)}")
        return fields

    # 1. Header
    h = next_fields("header", 18)
    check(h[1] == SCHEMA_VERSION, "bad_schema", f"unsupported schema {h[1]!r}")
    run_id = h[2]
    build_id = h[3]
    check(TOKEN_RE.match(run_id) is not None, "bad_identity", f"invalid run_id {run_id!r}")
    check(TOKEN_RE.match(build_id) is not None, "bad_identity", f"invalid build_id {build_id!r}")
    if expected_run_id is not None:
        check(run_id == expected_run_id, "run_id_mismatch", f"header run_id {run_id!r} != {expected_run_id!r}")
    if expected_build_id is not None:
        check(build_id == expected_build_id, "build_id_mismatch",
              f"header build_id {build_id!r} != {expected_build_id!r}")

    driver = parse_bool(h[4], "bad_config", "driver")
    probe = parse_bool(h[5], "bad_config", "probe")
    counters = parse_bool(h[6], "bad_config", "counters")
    opt_bench = parse_bool(h[7], "bad_config", "opt_bench")
    check(driver is True, "bad_config", "driver must be true")
    check(counters is False, "bad_config", "counters must be false")
    check(opt_bench is False, "bad_config", "opt_bench must be false")
    if expected_probe is not None:
        check(probe is expected_probe, "bad_config", f"probe={probe} != expected {expected_probe}")

    width = parse_int(h[8], "bad_config", 1, I64_MAX, "width")
    height = parse_int(h[9], "bad_config", 1, I64_MAX, "height")
    capacity = parse_int(h[10], "bad_config", 1, I64_MAX, "capacity")
    check((width, height, capacity) == (WIDTH, HEIGHT, CAPACITY), "bad_config",
          f"expected {WIDTH}x{HEIGHT} cap={CAPACITY}, got {width}x{height} cap={capacity}")

    unified = parse_bool(h[11], "bad_device", "unified")
    linear_align = parse_int(h[12], "bad_device", 0, U64_MAX, "linear_align")
    max_buffer_len = parse_int(h[13], "bad_device", 1, U64_MAX, "max_buffer_len")
    device_class = h[14]
    command_class = h[15]
    validation_env = h[16]
    device_name = h[17]
    check(len(device_class) > 0 and "mtldebug" not in device_class.lower(),
          "validation_active", f"disallowed device_class {device_class!r}")
    check(len(command_class) > 0 and "mtldebug" not in command_class.lower(),
          "validation_active", f"disallowed command_class {command_class!r}")
    check(validation_env == "clean", "validation_active", f"validation_env={validation_env!r}")
    check(len(device_name.strip()) > 0, "bad_device", "empty device_name")

    header = {
        "schema": h[1],
        "run_id": run_id,
        "build_id": build_id,
        "driver": driver,
        "probe": probe,
        "counters": counters,
        "opt_bench": opt_bench,
        "width": width,
        "height": height,
        "capacity": capacity,
        "unified": unified,
        "linear_align": linear_align,
        "max_buffer_len": max_buffer_len,
        "device_class": device_class,
        "command_class": command_class,
        "validation_env": validation_env,
        "device_name": device_name,
    }

    last_cpu_end = 0
    last_valid_gpu_end = None
    expected_frame_id = 1
    seen_frame_ids = set()
    scenes = {}

    for scene_name in EXPECTED_SCENES:
        expected_path = "Direct" if scene_name == "Direct-1" else "Copy"

        # 2. Validation record
        v = next_fields("validation", 16)
        check(v[1] == run_id, "run_id_mismatch", f"validation run_id {v[1]!r} != {run_id!r}")
        check(v[2] == build_id, "build_id_mismatch", f"validation build_id {v[2]!r} != {build_id!r}")
        check(v[3] == scene_name, "scene_mismatch", f"validation scene {v[3]!r} != {scene_name!r}")
        check(v[4] == expected_path, "path_mismatch", f"validation path {v[4]!r} != {expected_path!r}")
        vw = parse_int(v[5], "bad_validation", 1, I64_MAX, "val_w")
        vh = parse_int(v[6], "bad_validation", 1, I64_MAX, "val_h")
        check((vw, vh) == (WIDTH, HEIGHT), "bad_validation", f"validation dimensions {vw}x{vh}")
        src_pitch = parse_int(v[7], "pitch_mismatch", ROW_BYTES, COPY_PITCH_LIMIT, "src_pitch")
        check(src_pitch % 4 == 0, "pitch_mismatch", f"src_pitch {src_pitch} not 4-byte aligned")
        has_iosurface = parse_bool(v[8], "bad_validation", "has_iosurface")
        check(has_iosurface == (expected_path == "Direct"), "bad_validation",
              f"{scene_name} has_iosurface={has_iosurface}")
        if expected_path == "Copy":
            check(src_pitch == COPY_SRC_PITCH, "pitch_mismatch",
                  f"Copy-1 expected padded src_pitch {COPY_SRC_PITCH}, got {src_pitch}")
        bgra_bytes = parse_int(v[9], "bad_validation", 0, I64_MAX, "bgra_bytes")
        check(bgra_bytes == LOGICAL_BYTES, "bad_validation", f"bgra_bytes={bgra_bytes} != {LOGICAL_BYTES}")
        equal = parse_bool(v[10], "rendered_equality_failed", "equal")
        check(equal is True, "rendered_equality_failed", f"{scene_name} readback equality failed")
        sha256_hex = v[11]
        check(HEX64_RE.match(sha256_hex) is not None, "bad_validation", f"invalid sha256 {sha256_hex!r}")

        sep_prep, sep_fresh, shr_prep, shr_fresh = v[12], v[13], v[14], v[15]
        if probe and expected_path == "Copy":
            check(sep_prep == "alloc_empty" and sep_fresh == "true", "bad_validation_prep",
                  f"Copy-1 validation separate expected alloc_empty/true, got {sep_prep}/{sep_fresh}")
            check(shr_prep == "hit" and shr_fresh == "false", "bad_validation_prep",
                  f"Copy-1 validation shared expected hit/false, got {shr_prep}/{shr_fresh}")
            val_prep = {
                "separate": {"prep_mode": sep_prep, "allocated_fresh": True},
                "shared": {"prep_mode": shr_prep, "allocated_fresh": False},
            }
        else:
            check((sep_prep, sep_fresh, shr_prep, shr_fresh) == ("-", "-", "-", "-"),
                  "wrong_presence", f"{scene_name} unexpected validation probe fields {v[12:16]}")
            val_prep = None

        validation = {
            "scene": scene_name,
            "source_path": expected_path,
            "width": vw,
            "height": vh,
            "src_pitch": src_pitch,
            "has_iosurface": has_iosurface,
            "bgra_bytes": bgra_bytes,
            "equal": equal,
            "sha256": sha256_hex,
            "copy_validation_prep": val_prep,
        }

        plan = None
        if expected_path == "Copy":
            plan = expected_staging_plan(WIDTH, HEIGHT, src_pitch, unified, linear_align, max_buffer_len)

        # 3. Ordered warmup + measured rows
        warmup_rows = []
        measured_rows = []
        observed_plan_sig = None
        expect_probe = probe and (expected_path == "Copy")

        for pair in range(WARMUP_START, MEASURED_END):
            expected_phase = "warmup" if pair < 0 else "measured"
            for slot in (0, 1):
                expected_mode = "shared" if ((pair + slot) % 2 != 0) else "separate"
                r = next_fields("row", 38)
                check(r[1] == run_id, "run_id_mismatch", f"row run_id {r[1]!r} != {run_id!r}")
                check(r[2] == build_id, "build_id_mismatch", f"row build_id {r[2]!r} != {build_id!r}")
                check(r[3] == scene_name, "schedule_error", f"row scene {r[3]!r} != {scene_name!r}")
                check(r[4] == expected_phase, "schedule_error",
                      f"row phase {r[4]!r} != {expected_phase!r} at pair={pair} slot={slot}")
                got_pair = parse_int(r[5], "schedule_error", WARMUP_START, MEASURED_END - 1, "pair")
                got_slot = parse_int(r[6], "schedule_error", 0, 1, "slot")
                check(got_pair == pair and got_slot == slot, "schedule_error",
                      f"expected pair={pair} slot={slot}, got pair={got_pair} slot={got_slot}")
                check(r[7] == expected_mode, "schedule_error",
                      f"expected mode={expected_mode}, got {r[7]!r} at pair={pair} slot={slot}")
                frame_id = parse_int(r[8], "frame_id_error", 1, I64_MAX, "frame_id")
                check(frame_id not in seen_frame_ids, "duplicate_frame_id", f"duplicate frame_id={frame_id}")
                check(frame_id == expected_frame_id, "frame_id_error",
                      f"expected frame_id={expected_frame_id}, got {frame_id}")
                seen_frame_ids.add(frame_id)
                expected_frame_id += 1

                ts = [parse_int(r[9 + i], "malformed_number", 0, I64_MAX, f"t{i}") for i in range(7)]
                check(last_cpu_end <= ts[0], "outer_overlap",
                      f"frame {frame_id}: t0={ts[0]} < prev_t6={last_cpu_end}")
                for i in range(6):
                    check(ts[i] < ts[i + 1], "outer_nonmonotonic",
                          f"frame {frame_id}: t{i}={ts[i]} >= t{i + 1}={ts[i + 1]}")
                last_cpu_end = ts[6]

                gpu_valid = parse_bool(r[16], "invalid_gpu", "gpu_valid")
                g0_raw, g1_raw = r[17], r[18]
                g0 = parse_float(g0_raw, "invalid_gpu", "gpu_start")
                g1 = parse_float(g1_raw, "invalid_gpu", "gpu_end")
                if gpu_valid:
                    check(g0 > 0.0 and g1 > g0, "invalid_gpu",
                          f"frame {frame_id}: invalid GPU interval ({g0}, {g1})")
                    if last_valid_gpu_end is not None:
                        check(last_valid_gpu_end <= g0, "gpu_overlap",
                              f"frame {frame_id}: gpu_start={g0} < prev_gpu_end={last_valid_gpu_end}")
                    last_valid_gpu_end = g1
                    gpu_start_s = g0
                    gpu_end_s = g1
                    gpu_ms = (g1 - g0) * 1000.0
                else:
                    check(g0_raw in ("0", "0.0") and g1_raw in ("0", "0.0") and g0 == 0.0 and g1 == 0.0,
                          "invalid_gpu", f"frame {frame_id}: unavailable GPU must emit zero pair, got ({g0_raw}, {g1_raw})")
                    gpu_start_s = None
                    gpu_end_s = None
                    gpu_ms = None

                acq_token_raw = r[19]
                probe_present = parse_bool(r[20], "wrong_presence", "probe_present")
                check(probe_present is expect_probe, "wrong_presence",
                      f"frame {frame_id}: probe_present={probe_present}, expected {expect_probe}")

                copy_stages = None
                acq_token = None
                if not expect_probe:
                    check(acq_token_raw == "-", "wrong_presence",
                          f"frame {frame_id}: expected absent acq_token '-', got {acq_token_raw!r}")
                    check(all(fld == "-" for fld in r[21:38]), "wrong_presence",
                          f"frame {frame_id}: expected all absent '-' Copy fields, got {r[21:38]}")
                else:
                    acq_token = parse_int(acq_token_raw, "stale_probe_token", 1, I64_MAX, "acq_token")
                    check(acq_token == frame_id, "stale_probe_token",
                          f"frame {frame_id}: acq_token={acq_token} != frame_id={frame_id}")

                    r0 = parse_int(r[21], "malformed_number", 0, I64_MAX, "resource_t0")
                    r1 = parse_int(r[22], "malformed_number", 0, I64_MAX, "resource_t1")
                    l0 = parse_int(r[23], "malformed_number", 0, I64_MAX, "lock_t0")
                    l1 = parse_int(r[24], "malformed_number", 0, I64_MAX, "lock_t1")
                    u0 = parse_int(r[25], "malformed_number", 0, I64_MAX, "upload_t0")
                    u1 = parse_int(r[26], "malformed_number", 0, I64_MAX, "upload_t1")
                    k0 = parse_int(r[27], "malformed_number", 0, I64_MAX, "unlock_t0")
                    k1 = parse_int(r[28], "malformed_number", 0, I64_MAX, "unlock_t1")
                    emitted_residual = parse_int(r[29], "residual_error", 0, I64_MAX, "residual_ns")

                    # Check all 9 inequalities of CopyStalls.Copy.Ordered before subtracting.
                    for span_name, lo, hi in (
                        ("resource", r0, r1),
                        ("lock", l0, l1),
                        ("upload", u0, u1),
                        ("unlock", k0, k1),
                    ):
                        check(lo <= hi, "span_reversed",
                              f"frame {frame_id}: reversed {span_name} span {lo} > {hi}")
                    check(ts[1] <= r0, "span_escaped",
                          f"frame {frame_id}: resource_t0={r0} < acq_start={ts[1]}")
                    check(k1 <= ts[2], "span_escaped",
                          f"frame {frame_id}: unlock_t1={k1} > acq_end={ts[2]}")
                    for left_name, left_hi, right_name, right_lo in (
                        ("resource", r1, "lock", l0),
                        ("lock", l1, "upload", u0),
                        ("upload", u1, "unlock", k0),
                    ):
                        check(left_hi <= right_lo, "span_overlap",
                              f"frame {frame_id}: {left_name}_t1={left_hi} > {right_name}_t0={right_lo}")

                    acq_ns = ts[2] - ts[1]
                    res_ns = r1 - r0
                    lock_ns = l1 - l0
                    upload_ns = u1 - u0
                    unlock_ns = k1 - k0
                    charged_ns = res_ns + lock_ns + upload_ns + unlock_ns
                    gap_entry = r0 - ts[1]
                    gap_res_lock = l0 - r1
                    gap_lock_up = u0 - l1
                    gap_up_unlock = k0 - u1
                    gap_exit = ts[2] - k1
                    gaps_sum = gap_entry + gap_res_lock + gap_lock_up + gap_up_unlock + gap_exit
                    residual_ns = acq_ns - charged_ns
                    check(residual_ns == gaps_sum and charged_ns + residual_ns == acq_ns,
                          "residual_error",
                          f"frame {frame_id}: accounting identity failed residual={residual_ns} gaps={gaps_sum}")
                    check(emitted_residual == residual_ns, "residual_error",
                          f"frame {frame_id}: emitted residual_ns={emitted_residual} != recomputed {residual_ns}")

                    prep_mode = r[30]
                    check(prep_mode in VALID_PREP_MODES, "bad_prep_mode",
                          f"frame {frame_id}: invalid prep_mode={prep_mode!r}")
                    allocated_fresh = parse_bool(r[31], "bad_prep_mode", "allocated_fresh")
                    expected_fresh = prep_mode != "hit"
                    check(allocated_fresh is expected_fresh, "fresh_flag_mismatch",
                          f"frame {frame_id}: prep_mode={prep_mode} disagrees with allocated_fresh={allocated_fresh}")
                    # Fixed single-slot scene after validation draws must hit on every warmup/measured frame.
                    check(prep_mode == "hit" and allocated_fresh is False, "unexpected_allocation",
                          f"frame {frame_id}: expected hit/reuse after validation, got {prep_mode}/fresh={allocated_fresh}")

                    upload_path = r[32]
                    check(upload_path in VALID_UPLOAD_PATHS, "path_mismatch",
                          f"frame {frame_id}: invalid upload_path={upload_path!r}")
                    up_w = parse_int(r[33], "geometry_mismatch", 1, I64_MAX, "upload_w")
                    up_h = parse_int(r[34], "geometry_mismatch", 1, I64_MAX, "upload_h")
                    up_src_pitch = parse_int(r[35], "pitch_mismatch", 1, I64_MAX, "upload_src_pitch")
                    dst_pitch_raw = r[36]
                    payload_bytes = parse_int(r[37], "bytes_mismatch", 0, I64_MAX, "payload_bytes")

                    check((up_w, up_h) == (WIDTH, HEIGHT), "geometry_mismatch",
                          f"frame {frame_id}: upload dimensions {up_w}x{up_h}")
                    check(up_src_pitch == src_pitch, "pitch_mismatch",
                          f"frame {frame_id}: upload src_pitch={up_src_pitch} != validation {src_pitch}")
                    check(payload_bytes == 4 * up_w * up_h == LOGICAL_BYTES, "bytes_mismatch",
                          f"frame {frame_id}: payload_bytes={payload_bytes} != {LOGICAL_BYTES}")
                    if upload_path == "linear_bulk":
                        check(up_src_pitch == ROW_BYTES, "path_mismatch",
                              f"frame {frame_id}: linear_bulk impossible with padded src_pitch={up_src_pitch}")
                    check(upload_path == plan["upload_path"], "path_mismatch",
                          f"frame {frame_id}: upload_path={upload_path!r} != expected plan {plan['upload_path']!r}")
                    if plan["kind"] == "linear":
                        check(dst_pitch_raw != "-", "pitch_mismatch",
                              f"frame {frame_id}: linear upload missing dst_pitch")
                        dst_pitch = parse_int(dst_pitch_raw, "pitch_mismatch", ROW_BYTES, COPY_PITCH_LIMIT, "dst_pitch")
                        check(dst_pitch == plan["dst_pitch"], "pitch_mismatch",
                              f"frame {frame_id}: dst_pitch={dst_pitch} != expected {plan['dst_pitch']}")
                    else:
                        check(dst_pitch_raw == "-", "pitch_mismatch",
                              f"frame {frame_id}: tiled upload must have absent dst_pitch '-', got {dst_pitch_raw!r}")
                        dst_pitch = None

                    plan_sig = (upload_path, up_src_pitch, dst_pitch)
                    if observed_plan_sig is None:
                        observed_plan_sig = plan_sig
                    else:
                        check(plan_sig == observed_plan_sig, "plan_instability",
                              f"frame {frame_id}: plan changed {plan_sig} != {observed_plan_sig}")

                    copy_stages = {
                        "resource_ns": res_ns,
                        "lock_ns": lock_ns,
                        "upload_ns": upload_ns,
                        "unlock_ns": unlock_ns,
                        "charged_ns": charged_ns,
                        "residual_ns": residual_ns,
                        "gaps_ns": {
                            "entry": gap_entry,
                            "resource_to_lock": gap_res_lock,
                            "lock_to_upload": gap_lock_up,
                            "upload_to_unlock": gap_up_unlock,
                            "exit": gap_exit,
                        },
                        "endpoints_ns": {
                            "resource": [r0, r1],
                            "lock": [l0, l1],
                            "upload": [u0, u1],
                            "unlock": [k0, k1],
                        },
                        "prep_mode": prep_mode,
                        "allocated_fresh": allocated_fresh,
                        "upload_path": upload_path,
                        "width": up_w,
                        "height": up_h,
                        "src_pitch": up_src_pitch,
                        "dst_pitch": dst_pitch,
                        "payload_bytes": payload_bytes,
                    }

                row_obj = {
                    "frame_id": frame_id,
                    "scene": scene_name,
                    "phase": expected_phase,
                    "pair": pair,
                    "slot": slot,
                    "order": "AB" if (pair % 2 == 0) else "BA",
                    "mode": expected_mode,
                    "outer_ns": ts,
                    "total_ns": ts[6] - ts[0],
                    "begin_ns": ts[1] - ts[0],
                    "acquisition_ns": ts[2] - ts[1],
                    "encode_ns": ts[3] - ts[2],
                    "commit_ns": ts[4] - ts[3],
                    "wait_ns": ts[5] - ts[4],
                    "cleanup_ns": ts[6] - ts[5],
                    "gpu_valid": gpu_valid,
                    "gpu_start_s": gpu_start_s,
                    "gpu_end_s": gpu_end_s,
                    "gpu_ms": gpu_ms,
                    "acq_token": acq_token,
                    "probe_present": probe_present,
                    "copy_stages": copy_stages,
                }
                # Cross-check Timing.lean frame_budget invariant: acq + wait <= frame.
                check(row_obj["acquisition_ns"] + row_obj["wait_ns"] <= row_obj["total_ns"],
                      "frame_budget_error", f"frame {frame_id}: acq + wait > total")

                if expected_phase == "warmup":
                    warmup_rows.append(row_obj)
                else:
                    measured_rows.append(row_obj)

        # 4. Scene summary
        s = next_fields("scene_summary", 9)
        check(s[1] == run_id, "run_id_mismatch", f"scene_summary run_id {s[1]!r} != {run_id!r}")
        check(s[2] == build_id, "build_id_mismatch", f"scene_summary build_id {s[2]!r} != {build_id!r}")
        check(s[3] == scene_name, "scene_mismatch", f"scene_summary scene {s[3]!r} != {scene_name!r}")
        w_cnt = parse_int(s[4], "count_mismatch", 0, I64_MAX, "warmup_count")
        m_cnt = parse_int(s[5], "count_mismatch", 0, I64_MAX, "measured_count")
        check(w_cnt == WARMUP_FRAMES and len(warmup_rows) == WARMUP_FRAMES, "count_mismatch",
              f"{scene_name}: warmup count {w_cnt}/{len(warmup_rows)} != {WARMUP_FRAMES}")
        check(m_cnt == MEASURED_FRAMES and len(measured_rows) == MEASURED_FRAMES, "count_mismatch",
              f"{scene_name}: measured count {m_cnt}/{len(measured_rows)} != {MEASURED_FRAMES}")
        pool_ok = parse_bool(s[6], "teardown_failed", "pool_destroyed")
        src_rel = parse_bool(s[7], "teardown_failed", "source_released")
        src_pad = parse_bool(s[8], "teardown_failed", "source_padding_ok")
        check(pool_ok and src_rel and src_pad, "teardown_failed",
              f"{scene_name}: teardown flags ({pool_ok}, {src_rel}, {src_pad})")

        # 5. Require paired valid GPU observations in BOTH submission orders (AB and BA)
        by_pair = {}
        for row in measured_rows:
            by_pair.setdefault(row["pair"], {})[row["mode"]] = row
        for offset, order_name in ((0, "AB"), (1, "BA")):
            paired_valid = [
                p for p in range(offset, MEASURED_END, 2)
                if by_pair[p]["separate"]["gpu_valid"] and by_pair[p]["shared"]["gpu_valid"]
            ]
            check(len(paired_valid) > 0, "gpu_missing_order_coverage",
                  f"{scene_name}: missing paired valid GPU intervals for order {order_name}")

        scenes[scene_name] = {
            "validation": validation,
            "expected_plan": plan,
            "warmup": warmup_rows,
            "measured": measured_rows,
        }

    # 6. Trailer followed strictly by EOF
    d = next_fields("done", 6)
    check(d[1] == SCHEMA_VERSION, "bad_schema", f"trailer schema {d[1]!r}")
    check(d[2] == run_id, "run_id_mismatch", f"trailer run_id {d[2]!r} != {run_id!r}")
    check(d[3] == build_id, "build_id_mismatch", f"trailer build_id {d[3]!r} != {build_id!r}")
    tot_scenes = parse_int(d[4], "count_mismatch", 0, I64_MAX, "total_scenes")
    tot_rows = parse_int(d[5], "count_mismatch", 0, I64_MAX, "total_rows")
    check(tot_scenes == len(EXPECTED_SCENES), "count_mismatch",
          f"trailer total_scenes={tot_scenes} != {len(EXPECTED_SCENES)}")
    check(tot_rows == TOTAL_FRAMES, "count_mismatch",
          f"trailer total_rows={tot_rows} != {TOTAL_FRAMES}")
    check(pos == len(raw_lines), "trailing_data",
          f"unexpected trailing data after done trailer ({len(raw_lines) - pos} extra lines)")

    return {"header": header, "scenes": scenes}


def _median_sorted(vals):
    n = len(vals)
    mid = n // 2
    if n % 2 == 1:
        return vals[mid]
    return (vals[mid - 1] + vals[mid]) / 2.0


def summarize_distribution(values, total_count=None):
    """Distribution spread using nearest-rank percentiles and MAD."""
    n = len(values)
    out = {"count": n}
    if total_count is not None:
        out["total_count"] = total_count
        out["absent_count"] = total_count - n
    if n == 0:
        out.update({
            "min": None, "p25": None, "p50": None, "p75": None,
            "p95": None, "max": None, "iqr": None, "mad": None,
        })
        return out
    s = sorted(values)
    p25 = s[nearest_rank_index(n, 25)]
    p50 = s[nearest_rank_index(n, 50)]
    p75 = s[nearest_rank_index(n, 75)]
    p95 = s[nearest_rank_index(n, 95)]
    med = _median_sorted(s)
    abs_devs = sorted(abs(x - med) for x in s)
    mad = _median_sorted(abs_devs)
    out.update({
        "min": s[0],
        "p25": p25,
        "p50": p50,
        "p75": p75,
        "p95": p95,
        "max": s[-1],
        "iqr": p75 - p25,
        "mad": mad,
    })
    return out


def _compact_frame(row):
    """Full whole-frame timing record without derived cross-rank mixing."""
    return {
        "frame_id": row["frame_id"],
        "pair": row["pair"],
        "slot": row["slot"],
        "order": row["order"],
        "mode": row["mode"],
        "total_ns": row["total_ns"],
        "begin_ns": row["begin_ns"],
        "acquisition_ns": row["acquisition_ns"],
        "encode_ns": row["encode_ns"],
        "commit_ns": row["commit_ns"],
        "wait_ns": row["wait_ns"],
        "cleanup_ns": row["cleanup_ns"],
        "gpu_valid": row["gpu_valid"],
        "gpu_start_s": row["gpu_start_s"],
        "gpu_end_s": row["gpu_end_s"],
        "gpu_ms": row["gpu_ms"],
        "copy_stages": row["copy_stages"],
    }


def _select_ranks(rows, pairs_by_id, metric_key):
    """Exact match to Timing.lean: ranked by (metric, frame_id), nearest-rank p50/p95/max."""
    ranked = sorted(rows, key=lambda r: (r[metric_key], r["frame_id"]))
    n = len(ranked)
    selected = {}
    for label, pct in (("p50", 50), ("p95", 95), ("max", 100)):
        idx = nearest_rank_index(n, pct)
        row = ranked[idx]
        other_mode = "separate" if row["mode"] == "shared" else "shared"
        counterpart = pairs_by_id[row["pair"]][other_mode]
        selected[label] = {
            "rank_1based": idx + 1,
            "cohort_size": n,
            "frame": _compact_frame(row),
            "counterpart": _compact_frame(counterpart),
        }
    p95_idx = nearest_rank_index(n, 95)
    selected["tail_from_p95_frame_ids"] = [r["frame_id"] for r in ranked[p95_idx:]]
    return selected


def _metric_value(row, metric):
    if metric == "gpu_ms":
        return row["gpu_ms"] if row["gpu_valid"] else None
    if metric in ("total_ns", "acquisition_ns", "wait_ns"):
        return row[metric]
    if row["copy_stages"] is None:
        return None
    return row["copy_stages"][metric]


def _summarize_scene_cohort(scene_data, is_probe_copy):
    measured = scene_data["measured"]
    pairs_by_id = {}
    for row in measured:
        pairs_by_id.setdefault(row["pair"], {})[row["mode"]] = row

    metrics = ["total_ns", "acquisition_ns", "wait_ns", "gpu_ms"]
    if is_probe_copy:
        metrics += ["resource_ns", "lock_ns", "upload_ns", "unlock_ns", "residual_ns"]

    modes_out = {}
    for mode in ("separate", "shared"):
        cohort = [r for r in measured if r["mode"] == mode]
        check(len(cohort) == MEASURED_END, "count_mismatch",
              f"mode {mode} expected {MEASURED_END} measured rows, got {len(cohort)}")
        dists = {}
        for m in metrics:
            vals = [_metric_value(r, m) for r in cohort]
            present = [v for v in vals if v is not None]
            dists[m] = summarize_distribution(present, total_count=len(cohort))
        gpu_valid_cnt = sum(1 for r in cohort if r["gpu_valid"])
        modes_out[mode] = {
            "count": len(cohort),
            "gpu_coverage": {
                "valid_count": gpu_valid_cnt,
                "absent_count": len(cohort) - gpu_valid_cnt,
                "total_count": len(cohort),
            },
            "by_total": _select_ranks(cohort, pairs_by_id, "total_ns"),
            "by_acquisition": _select_ranks(cohort, pairs_by_id, "acquisition_ns"),
            "distributions": dists,
        }

    # Paired shared - separate differences by submission order (AB, BA, combined).
    paired_deltas = {}
    for m in metrics:
        order_groups = {"AB": [], "BA": [], "combined": []}
        order_totals = {"AB": 0, "BA": 0, "combined": 0}
        for p in range(MEASURED_END):
            order = "AB" if (p % 2 == 0) else "BA"
            order_totals[order] += 1
            order_totals["combined"] += 1
            v_sep = _metric_value(pairs_by_id[p]["separate"], m)
            v_shr = _metric_value(pairs_by_id[p]["shared"], m)
            if v_sep is not None and v_shr is not None:
                diff = v_shr - v_sep
                order_groups[order].append(diff)
                order_groups["combined"].append(diff)
        paired_deltas[m] = {
            grp: summarize_distribution(order_groups[grp], total_count=order_totals[grp])
            for grp in ("AB", "BA", "combined")
        }

    out = {
        "modes": modes_out,
        "paired_deltas_shared_minus_separate": paired_deltas,
    }
    if is_probe_copy:
        all_rows = scene_data["warmup"] + measured
        prep_counts_warmup = {}
        prep_counts_measured = {}
        for r in scene_data["warmup"]:
            pm = r["copy_stages"]["prep_mode"]
            prep_counts_warmup[pm] = prep_counts_warmup.get(pm, 0) + 1
        for r in measured:
            pm = r["copy_stages"]["prep_mode"]
            prep_counts_measured[pm] = prep_counts_measured.get(pm, 0) + 1
        first_cs = all_rows[0]["copy_stages"]
        out["copy_plan_observed"] = {
            "warmup_prep_modes": prep_counts_warmup,
            "measured_prep_modes": prep_counts_measured,
            "measured_fresh_alloc_count": sum(1 for r in measured if r["copy_stages"]["allocated_fresh"]),
            "measured_reuse_count": sum(1 for r in measured if not r["copy_stages"]["allocated_fresh"]),
            "upload_path": first_cs["upload_path"],
            "src_pitch": first_cs["src_pitch"],
            "dst_pitch": first_cs["dst_pitch"],
            "payload_bytes": first_cs["payload_bytes"],
        }
    return out


def build_report(probe_off, probe_on):
    """Cross-check probe-off and probe-on parsed streams and build the structured report."""
    h_off = probe_off["header"]
    h_on = probe_on["header"]
    check(h_off["probe"] is False and h_on["probe"] is True, "bad_config",
          "build_report requires probe_off(probe=false) and probe_on(probe=true)")
    check(h_off["run_id"] == h_on["run_id"], "run_id_mismatch",
          f"cross-build run_id mismatch: {h_off['run_id']!r} != {h_on['run_id']!r}")
    check(h_off["build_id"] != h_on["build_id"], "build_id_mismatch",
          "probe-off and probe-on must have distinct build_ids")
    for k in ("device_name", "unified", "linear_align", "max_buffer_len"):
        check(h_off[k] == h_on[k], "device_mismatch",
              f"cross-build {k} mismatch: {h_off[k]!r} != {h_on[k]!r}")

    validations = {}
    for scene in EXPECTED_SCENES:
        v_off = probe_off["scenes"][scene]["validation"]
        v_on = probe_on["scenes"][scene]["validation"]
        check(v_off["bgra_bytes"] == v_on["bgra_bytes"] == LOGICAL_BYTES,
              "rendered_equality_failed", f"{scene}: cross-build readback length mismatch")
        check(v_off["sha256"] == v_on["sha256"],
              "rendered_equality_failed",
              f"{scene}: cross-build readback SHA-256 mismatch ({v_off['sha256']} != {v_on['sha256']})")
        validations[scene] = {
            "width": WIDTH,
            "height": HEIGHT,
            "bgra_bytes": LOGICAL_BYTES,
            "sha256": v_on["sha256"],
            "cross_build_equal": True,
            "probe_off_src_pitch": v_off["src_pitch"],
            "probe_on_src_pitch": v_on["src_pitch"],
            "copy_validation_prep": v_on["copy_validation_prep"],
        }

    cohorts = {
        "probe_off": {
            scene: _summarize_scene_cohort(probe_off["scenes"][scene], False)
            for scene in EXPECTED_SCENES
        },
        "probe_on": {
            scene: _summarize_scene_cohort(probe_on["scenes"][scene], scene == "Copy-1")
            for scene in EXPECTED_SCENES
        },
    }

    build_comparison = {}
    for scene in EXPECTED_SCENES:
        build_comparison[scene] = {"independent_runs": True, "modes": {}}
        for mode in ("separate", "shared"):
            comp_metrics = {}
            for m in ("total_ns", "acquisition_ns", "wait_ns", "gpu_ms"):
                d_off = cohorts["probe_off"][scene]["modes"][mode]["distributions"][m]
                d_on = cohorts["probe_on"][scene]["modes"][mode]["distributions"][m]
                comp_metrics[m] = {
                    "probe_off": {k: d_off[k] for k in ("count", "p50", "p95", "max", "mad")},
                    "probe_on": {k: d_on[k] for k in ("count", "p50", "p95", "max", "mad")},
                }
            build_comparison[scene]["modes"][mode] = comp_metrics

    return {
        "schema": REPORT_SCHEMA,
        "run_id": h_on["run_id"],
        "builds": {
            "probe_off": {
                "build_id": h_off["build_id"],
                "probe": False,
                "counters": h_off["counters"],
                "opt_bench": h_off["opt_bench"],
                "device_class": h_off["device_class"],
                "command_class": h_off["command_class"],
                "validation_env": h_off["validation_env"],
            },
            "probe_on": {
                "build_id": h_on["build_id"],
                "probe": True,
                "counters": h_on["counters"],
                "opt_bench": h_on["opt_bench"],
                "device_class": h_on["device_class"],
                "command_class": h_on["command_class"],
                "validation_env": h_on["validation_env"],
            },
        },
        "device": {
            "name": h_on["device_name"],
            "unified": h_on["unified"],
            "linear_align": h_on["linear_align"],
            "max_buffer_len": h_on["max_buffer_len"],
            "expected_copy_plan": probe_on["scenes"]["Copy-1"]["expected_plan"],
        },
        "validation": validations,
        "cohorts": cohorts,
        "build_comparison": build_comparison,
        "interpretation_limits": {
            "independent_builds": "probe_off and probe_on execute in separate processes; compare distributions separately, never pair frames across builds.",
            "non_additive_gpu": "GPU interval can overlap host encoding, commit and CPU wait; never subtract GPU time from CPU durations or align GPU timestamps to the CPU epoch.",
            "no_percentile_summation": "Per-stage distribution percentiles come from independent ranks and must never be summed; inspect selected whole-frame records for per-frame attribution.",
            "tail_selection_bias": "Selecting a tail frame on one mode biases its comparison against the paired opposite-mode counterpart.",
            "confounders": [
                "OS thread scheduling and preemption",
                "page faults and memory bandwidth contention",
                "clock tick quantum (~41.67 ns on 24 MHz Apple Silicon)",
                "probe clock-read perturbation (compared against probe_off)",
                "run order between probe_off and probe_on",
            ],
            "no_speedup_claim": True,
            "no_machine_speed_threshold": True,
        },
    }


def verify_saved_report(saved, probe_off_text, probe_on_text, expected_run_id=None, expected_build_ids=None):
    """Re-read raw streams, recompute the full report, and reject any forged/swapped/omitted report field."""
    check(isinstance(saved, dict), "report_invalid", "saved report is not a JSON object")
    b_off = expected_build_ids["probe_off"] if expected_build_ids else None
    b_on = expected_build_ids["probe_on"] if expected_build_ids else None
    parsed_off = parse_stream(probe_off_text, expected_run_id=expected_run_id, expected_build_id=b_off, expected_probe=False)
    parsed_on = parse_stream(probe_on_text, expected_run_id=expected_run_id, expected_build_id=b_on, expected_probe=True)
    recomputed = build_report(parsed_off, parsed_on)

    # Targeted diagnostic checks for rank/stage/max tampering before full equality check.
    cohorts = saved.get("cohorts")
    check(isinstance(cohorts, dict), "report_mismatch", "saved report missing cohorts")
    for build_key in ("probe_off", "probe_on"):
        check(build_key in cohorts and isinstance(cohorts[build_key], dict),
              "report_mismatch", f"missing cohort build {build_key}")
        for scene in EXPECTED_SCENES:
            check(scene in cohorts[build_key], "report_mismatch", f"missing scene {scene} in {build_key}")
            s_modes = cohorts[build_key][scene].get("modes", {})
            r_modes = recomputed["cohorts"][build_key][scene]["modes"]
            for mode in ("separate", "shared"):
                check(mode in s_modes, "report_mismatch", f"missing mode {mode}")
                for sel_key in ("by_total", "by_acquisition"):
                    s_sel = s_modes[mode].get(sel_key)
                    r_sel = r_modes[mode][sel_key]
                    check(isinstance(s_sel, dict), "report_mismatch", f"missing {sel_key}")
                    check("max" in s_sel and s_sel["max"] is not None, "omitted_max",
                          f"{build_key}/{scene}/{mode}/{sel_key}: omitted max entry")
                    for rank_name in ("p50", "p95", "max"):
                        check(rank_name in s_sel, "omitted_max" if rank_name == "max" else "forged_rank",
                              f"{build_key}/{scene}/{mode}/{sel_key}: missing {rank_name}")
                        s_entry = s_sel[rank_name]
                        r_entry = r_sel[rank_name]
                        check(isinstance(s_entry, dict) and isinstance(s_entry.get("frame"), dict),
                              "forged_rank", f"malformed {rank_name} entry")
                        if s_entry["frame"].get("frame_id") != r_entry["frame"]["frame_id"]:
                            code = "omitted_max" if rank_name == "max" else "forged_rank"
                            raise AuditError(
                                code,
                                f"{build_key}/{scene}/{mode}/{sel_key}/{rank_name}: "
                                f"frame_id {s_entry['frame'].get('frame_id')} != {r_entry['frame']['frame_id']}",
                            )
                        if s_entry["frame"].get("copy_stages") != r_entry["frame"]["copy_stages"]:
                            raise AuditError(
                                "swapped_stage_row",
                                f"{build_key}/{scene}/{mode}/{sel_key}/{rank_name}: copy_stages mismatch",
                            )
                        if s_entry != r_entry:
                            raise AuditError(
                                "forged_rank",
                                f"{build_key}/{scene}/{mode}/{sel_key}/{rank_name}: entry mismatch",
                            )
    check(saved == recomputed, "report_mismatch", "saved report disagrees with recomputed report")
    return recomputed


def format_summary_markdown(report):
    """Render a concise, path-free Markdown summary of the audited measurements."""
    lines = [
        "# Copy Acquisition Stalls — Audited Measurement Summary",
        "",
        f"- Schema: `{report['schema']}`",
        f"- Run ID: `{report['run_id']}`",
        f"- Device: `{report['device']['name']}` (`unified={report['device']['unified']}`, "
        f"`linear_align={report['device']['linear_align']}`, `expected_copy_plan={report['device']['expected_copy_plan']['upload_path']}`)",
        f"- Validation (1920x1080 BGRA, 8,294,400 bytes, cross-build equal):",
    ]
    for scene in EXPECTED_SCENES:
        v = report["validation"][scene]
        lines.append(f"  - `{scene}`: sha256 `{v['sha256']}` (src_pitch={v['probe_on_src_pitch']})")

    def fmt_ms(ns):
        return "-" if ns is None else f"{ns / 1e6:.3f}"

    def fmt_gpu(ms):
        return "-" if ms is None else f"{ms:.3f}"

    lines += [
        "",
        "## Selected Whole-Frame Records (`probe_on`, `Copy-1`, sorted by `total_ns` then `frame_id`)",
        "",
        "| Mode | Rank | Frame ID | Pair (Order) | Total (ms) | Acq (ms) | Resource (ms) | Lock (ms) | Upload (ms) | Unlock (ms) | Residual (ms) | Wait (ms) | GPU (ms) | Counterpart Total (ms) |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    copy_on = report["cohorts"]["probe_on"]["Copy-1"]["modes"]
    for mode in ("separate", "shared"):
        sel = copy_on[mode]["by_total"]
        for rank_name in ("p50", "p95", "max"):
            entry = sel[rank_name]
            f = entry["frame"]
            c = entry["counterpart"]
            cs = f["copy_stages"]
            lines.append(
                f"| {mode} | {rank_name} (#{entry['rank_1based']}) | {f['frame_id']} | "
                f"{f['pair']} ({f['order']}) | {fmt_ms(f['total_ns'])} | {fmt_ms(f['acquisition_ns'])} | "
                f"{fmt_ms(cs['resource_ns'])} | {fmt_ms(cs['lock_ns'])} | {fmt_ms(cs['upload_ns'])} | "
                f"{fmt_ms(cs['unlock_ns'])} | {fmt_ms(cs['residual_ns'])} | {fmt_ms(f['wait_ns'])} | "
                f"{fmt_gpu(f['gpu_ms'])} | {fmt_ms(c['total_ns'])} |"
            )

    lines += [
        "",
        "## Selected Whole-Frame Records (`probe_on`, `Copy-1`, sorted by `acquisition_ns` then `frame_id`)",
        "",
        "| Mode | Rank | Frame ID | Pair (Order) | Acq (ms) | Resource (ms) | Lock (ms) | Upload (ms) | Unlock (ms) | Residual (ms) | Total (ms) | Wait (ms) | GPU (ms) | Counterpart Acq (ms) |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for mode in ("separate", "shared"):
        sel = copy_on[mode]["by_acquisition"]
        for rank_name in ("p50", "p95", "max"):
            entry = sel[rank_name]
            f = entry["frame"]
            c = entry["counterpart"]
            cs = f["copy_stages"]
            lines.append(
                f"| {mode} | {rank_name} (#{entry['rank_1based']}) | {f['frame_id']} | "
                f"{f['pair']} ({f['order']}) | {fmt_ms(f['acquisition_ns'])} | {fmt_ms(cs['resource_ns'])} | "
                f"{fmt_ms(cs['lock_ns'])} | {fmt_ms(cs['upload_ns'])} | {fmt_ms(cs['unlock_ns'])} | "
                f"{fmt_ms(cs['residual_ns'])} | {fmt_ms(f['total_ns'])} | {fmt_ms(f['wait_ns'])} | "
                f"{fmt_gpu(f['gpu_ms'])} | {fmt_ms(c['acquisition_ns'])} |"
            )

    lines += [
        "",
        "## Probe-Off vs Probe-On Independent Build Comparison (ms)",
        "",
        "| Scene | Mode | Build | Total p50 | Total p95 | Total max | Acq p50 | Acq p95 | Acq max | Wait p50 | Wait p95 | Wait max | GPU valid/100 |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for scene in EXPECTED_SCENES:
        for mode in ("separate", "shared"):
            comp = report["build_comparison"][scene]["modes"][mode]
            for bkey in ("probe_off", "probe_on"):
                t = comp["total_ns"][bkey]
                a = comp["acquisition_ns"][bkey]
                w = comp["wait_ns"][bkey]
                g = comp["gpu_ms"][bkey]
                lines.append(
                    f"| {scene} | {mode} | {bkey} | {fmt_ms(t['p50'])} | {fmt_ms(t['p95'])} | {fmt_ms(t['max'])} | "
                    f"{fmt_ms(a['p50'])} | {fmt_ms(a['p95'])} | {fmt_ms(a['max'])} | "
                    f"{fmt_ms(w['p50'])} | {fmt_ms(w['p95'])} | {fmt_ms(w['max'])} | {g['count']}/100 |"
                )

    lines += [
        "",
        "## Attribution & Interpretation Limits",
        "",
        "- Independent processes (`probe_off` vs `probe_on`) are compared only as separate distributions.",
        "- GPU intervals can overlap host work and CPU wait and are never subtracted from CPU durations.",
        "- Stage percentiles are never summed; per-frame attribution comes only from complete selected rows.",
        "- Selecting a tail frame on one mode biases its comparison against its paired opposite-mode counterpart.",
        "- No speedup claims or machine-dependent speed thresholds are asserted.",
    ]
    return "\n".join(lines) + "\n"


def audit_files(probe_off_path, probe_on_path, expected_run_id=None, expected_build_ids=None):
    off_text = Path(probe_off_path).read_text(encoding="utf-8")
    on_text = Path(probe_on_path).read_text(encoding="utf-8")
    b_off = expected_build_ids["probe_off"] if expected_build_ids else None
    b_on = expected_build_ids["probe_on"] if expected_build_ids else None
    parsed_off = parse_stream(off_text, expected_run_id=expected_run_id, expected_build_id=b_off, expected_probe=False)
    parsed_on = parse_stream(on_text, expected_run_id=expected_run_id, expected_build_id=b_on, expected_probe=True)
    return build_report(parsed_off, parsed_on)


if __name__ == "__main__":
    import sys
    if len(sys.argv) != 3:
        raise SystemExit("usage: python3 -B audit.py <probe-off.tsv> <probe-on.tsv>")
    rep = audit_files(sys.argv[1], sys.argv[2])
    print(json.dumps(rep, indent=2, allow_nan=False))
