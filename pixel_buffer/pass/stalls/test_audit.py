#!/usr/bin/env python3
"""Independent regression and mutation tests for the copy-stalls auditor.

Fully synthetic: builds valid copy-stalls/v1 streams in memory (no real
binaries, no Metal, no evidence directory) and checks audit.py against
known-value oracles, field-level input mutations, whole-report tampering,
and seeded source mutants of audit.py itself.

Run standalone:  python3 -B pixel_buffer/pass/stalls/test_audit.py [--summary PATH]
check.py runs this file in a subprocess and binds its summary into the
evidence manifest. Exits 0 only when every named test passes.
"""
import copy
import importlib.util
import json
import math
import shutil
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "scripts"))
import fault_controls
import audit  # noqa: E402

SCHEMA = "copy-stalls/v1"
ROW_BYTES = 4 * 1920
LOGICAL = ROW_BYTES * 1080
TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def check(cond, detail):
    if not cond:
        raise AssertionError(detail)


def expect_error(code_or_codes, fn, detail=""):
    codes = (code_or_codes,) if isinstance(code_or_codes, str) else tuple(code_or_codes)
    try:
        fn()
    except audit.AuditError as exc:
        check(exc.code in codes, f"{detail} expected code in {codes}, got {exc.code}: {exc.detail}")
        return exc
    raise AssertionError(f"{detail} expected AuditError {codes}, but call succeeded")


# ---------------------------------------------------------------------------
# Synthetic stream generator (independent oracle data kept in meta).
# ---------------------------------------------------------------------------

def _plan(unified, linear_align, max_buffer_len, src_pitch):
    """Test-side staging plan, mirroring decisions/staging.odin."""
    row = ROW_BYTES
    align_ok = (4 <= linear_align <= 65536) and ((linear_align & (linear_align - 1)) == 0)
    if unified and align_ok:
        dst = ((row + linear_align - 1) // linear_align) * linear_align
        if row <= dst <= 65536 and dst * 1080 <= max_buffer_len:
            return ("linear_bulk" if (src_pitch == row and dst == row) else "linear_rows", dst)
    return ("tiled", None)


def make_stream(probe=True, run_id="run-synthetic-1", build_id=None, unified=True,
                linear_align=16, max_buffer_len=1 << 30, device_name="SyntheticDevice",
                sha_direct="a" * 64, sha_copy="b" * 64, gpu_invalid=frozenset(),
                acq_override=None, total_override=None):
    if build_id is None:
        build_id = "build-probe-on" if probe else "build-probe-off"
    lines = [
        "\t".join(["header", SCHEMA, run_id, build_id, "true", str(probe).lower(),
                   "false", "false", "1920", "1080", "1", str(unified).lower(),
                   str(linear_align), str(max_buffer_len),
                   "MTLDevice", "MTLCommandBuffer", "clean", device_name])
    ]
    meta_rows = []
    cursor = 1_000_000
    gpu_cursor = 500.0
    frame_id = 1
    for scene, path, src_pitch, sha in (
            ("Direct-1", "Direct", ROW_BYTES, sha_direct),
            ("Copy-1", "Copy", ROW_BYTES + 20, sha_copy)):
        if probe and path == "Copy":
            prep = ["alloc_empty", "true", "hit", "false"]
        else:
            prep = ["-", "-", "-", "-"]
        lines.append("\t".join(
            ["validation", run_id, build_id, scene, path, "1920", "1080", str(src_pitch),
             str(path == "Direct").lower(), str(LOGICAL), "true", sha] + prep))
        scene_plan_path, scene_plan_dst = _plan(unified, linear_align, max_buffer_len, src_pitch)
        for pair in range(-10, 100):
            for slot in (0, 1):
                mode = "shared" if ((pair + slot) % 2 != 0) else "separate"
                phase = "warmup" if pair < 0 else "measured"
                key = (scene, pair, slot)
                acq = 20_000 + (pair + 10) * 100 + slot * 37 + (5_000 if mode == "shared" else 0)
                if acq_override and key in acq_override:
                    acq = acq_override[key]
                total = acq + 30_000 + ((pair + 10) * 211) % 5_000
                if total_override and key in total_override:
                    total = total_override[key]
                wait = total - acq - 4_000
                check(wait > 0, "generator: non-positive wait")
                t0 = cursor
                ts = [t0, t0 + 1_000, t0 + 1_000 + acq, t0 + 2_000 + acq,
                      t0 + 3_000 + acq, t0 + 3_000 + acq + wait, t0 + total]
                cursor = ts[6]  # next frame starts exactly at prev end (allowed)
                if key in gpu_invalid:
                    gpu_fields = ["false", "0", "0"]
                    gpu_valid, gpu_ms = False, None
                else:
                    g0, g1 = gpu_cursor, gpu_cursor + 0.001
                    gpu_cursor = g1  # next start == prev end (allowed)
                    gpu_fields = ["true", f"{g0:.6f}", f"{g1:.6f}"]
                    gpu_valid, gpu_ms = True, (g1 - g0) * 1000.0
                fields = (["row", run_id, build_id, scene, phase, str(pair), str(slot),
                           mode, str(frame_id)] + [str(x) for x in ts] + gpu_fields)
                stage = None
                if probe and path == "Copy":
                    t1 = ts[1]
                    r0, r1 = t1 + 10, t1 + 110
                    l0, l1 = r1 + 10, r1 + 60
                    u0, u1 = l1 + 10, l1 + 10 + acq // 2
                    k0, k1 = u1 + 10, u1 + 60
                    charged = (r1 - r0) + (l1 - l0) + (u1 - u0) + (k1 - k0)
                    residual = acq - charged
                    check(residual >= 0, "generator: negative residual")
                    dst_str = "-" if scene_plan_dst is None else str(scene_plan_dst)
                    fields += [str(frame_id), "true", str(r0), str(r1), str(l0), str(l1),
                               str(u0), str(u1), str(k0), str(k1), str(residual),
                               "hit", "false", scene_plan_path, "1920", "1080",
                               str(src_pitch), dst_str, str(LOGICAL)]
                    stage = {"resource_ns": 100, "lock_ns": 50, "upload_ns": acq // 2,
                             "unlock_ns": 50, "residual_ns": residual}
                else:
                    fields += ["-", "false"] + ["-"] * 17
                check(len(fields) == 38, f"generator: {len(fields)} fields")
                lines.append("\t".join(fields))
                meta_rows.append({
                    "scene": scene, "phase": phase, "pair": pair, "slot": slot,
                    "mode": mode, "frame_id": frame_id, "total_ns": total,
                    "acquisition_ns": acq, "wait_ns": wait, "gpu_valid": gpu_valid,
                    "gpu_ms": gpu_ms, "copy_stages": stage,
                })
                frame_id += 1
        lines.append("\t".join(["scene_summary", run_id, build_id, scene, "20", "200",
                                "true", "true", "true"]))
    lines.append("\t".join(["done", SCHEMA, run_id, build_id, "2", str(frame_id - 1)]))
    return "\n".join(lines) + "\n", meta_rows


def base_pair(**kw):
    off_text, off_meta = make_stream(probe=False, **kw)
    on_text, on_meta = make_stream(probe=True, **kw)
    return off_text, off_meta, on_text, on_meta


def _lines(text):
    return text.split("\n")[:-1]


def _join(lines):
    return "\n".join(lines) + "\n"


def find_row(lines, scene, pair, slot):
    for i, line in enumerate(lines):
        f = line.split("\t")
        if f[0] == "row" and f[3] == scene and f[5] == str(pair) and f[6] == str(slot):
            return i
    raise AssertionError(f"row not found {scene} pair={pair} slot={slot}")


def find_tag(lines, tag, scene=None):
    for i, line in enumerate(lines):
        f = line.split("\t")
        if f[0] == tag and (scene is None or f[3] == scene):
            return i
    raise AssertionError(f"tag not found {tag} {scene}")


def set_field(lines, idx, col, value):
    f = lines[idx].split("\t")
    f[col] = value
    lines[idx] = "\t".join(f)


def parse_on(text):
    return audit.parse_stream(text, expected_run_id="run-synthetic-1",
                              expected_build_id="build-probe-on", expected_probe=True)


def parse_off(text):
    return audit.parse_stream(text, expected_run_id="run-synthetic-1",
                              expected_build_id="build-probe-off", expected_probe=False)


def mutate_on(mutator, base=None):
    if base is None:
        base, _ = make_stream(probe=True)
    lines = _lines(base)
    mutator(lines)
    return _join(lines)


def expect_reject(code, mutator, base=None, off=False, detail=""):
    text = mutate_on(mutator, base)
    expect_error(code, lambda: (parse_off(text) if off else parse_on(text)),
                 detail or f"mutation {mutator.__name__}")


# Column indices in a row record.
(RUN, BUILD, SCENE, PHASE, PAIR, SLOT, MODE, FID, T0, T1, T2, T3, T4, T5, T6,
 GPU_OK, G0, G1, TOKEN, PRESENT, R0, R1, L0, L1, U0, U1, K0, K1, RESID,
 PREP, FRESH, UPATH, UW, UH, USRC, UDST, UBYTES) = (
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    30, 31, 32, 33, 34, 35, 36, 37)


# ---------------------------------------------------------------------------
# Unit regressions: staging plan, ranks, scalar parsers, distributions.
# ---------------------------------------------------------------------------

@test
def test_staging_plan_table():
    cases = [
        # (kwargs, expected dict)
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=16,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 7680, "backing_bytes": 8294400, "upload_path": "linear_rows"}),
        (dict(width=1920, height=1080, src_pitch=7680, unified=True, linear_align=16,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 7680, "backing_bytes": 8294400, "upload_path": "linear_bulk"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=256,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 7680, "backing_bytes": 8294400, "upload_path": "linear_rows"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=4,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 7680, "backing_bytes": 8294400, "upload_path": "linear_rows"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=65536,
              max_buffer_len=1 << 40),
         {"kind": "linear", "dst_pitch": 65536, "backing_bytes": 65536 * 1080, "upload_path": "linear_rows"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=False, linear_align=16,
              max_buffer_len=1 << 30),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=3,
              max_buffer_len=1 << 30),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=2,
              max_buffer_len=1 << 30),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=0,
              max_buffer_len=1 << 30),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=131072,
              max_buffer_len=1 << 40),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=1920, height=1080, src_pitch=7700, unified=True, linear_align=16,
              max_buffer_len=8294399),
         {"kind": "tiled", "dst_pitch": None, "backing_bytes": 8294400, "upload_path": "tiled"}),
        (dict(width=100, height=10, src_pitch=400, unified=True, linear_align=16,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 400, "backing_bytes": 4000, "upload_path": "linear_bulk"}),
        (dict(width=100, height=10, src_pitch=404, unified=True, linear_align=16,
              max_buffer_len=1 << 30),
         {"kind": "linear", "dst_pitch": 400, "backing_bytes": 4000, "upload_path": "linear_rows"}),
    ]
    for kw, want in cases:
        got = audit.expected_staging_plan(**kw)
        check(got == want, f"plan {kw}: got {got}, want {want}")


@test
def test_nearest_rank_oracle_and_bounds():
    for n in (1, 2, 3, 7, 20, 100, 101, 200, 999):
        for p in (1, 25, 50, 95, 99, 100):
            # Independent oracle: smallest 1-based rank reaching p percent, minus 1.
            want = math.ceil(n * p / 100) - 1
            got = audit.nearest_rank_index(n, p)
            check(got == want, f"nearest_rank({n},{p})={got}, want {want}")
            check(0 <= got < n, f"nearest_rank({n},{p}) out of bounds")
    for n, p in ((0, 50), (100, 0), (100, 101), (100, -1)):
        expect_error("invalid_rank_args",
                     lambda n=n, p=p: audit.nearest_rank_index(n, p),
                     f"nearest_rank({n},{p})")


@test
def test_scalar_parsers():
    good_ints = {"0": 0, "42": 42, str((1 << 63) - 1): (1 << 63) - 1}
    for text, want in good_ints.items():
        check(audit.parse_int(text) == want, f"parse_int({text!r}) != {want}")
    check(audit.parse_int(str((1 << 64) - 1), hi=(1 << 64) - 1) == (1 << 64) - 1,
          "u64 max rejected")
    for bad in ("", "007", "+5", " 5", "5 ", "5.0", "abc", "0x10", str(1 << 63), "-1"):
        expect_error("malformed_number", lambda t=bad: audit.parse_int(t),
                     f"parse_int({bad!r})")
    check(audit.parse_int("-10", lo=-10, hi=99) == -10, "negative pair bound rejected")
    for bad in ("inf", "-inf", "nan", "+1.0", ".5", "1.", "01.0", "", "1e999", "0x1p4"):
        expect_error("malformed_number", lambda t=bad: audit.parse_float(t),
                     f"parse_float({bad!r})")
    for good in ("0", "0.0", "1.5", "500.000001", "1e3", "2.5E-2"):
        audit.parse_float(good)
    for bad in ("True", "1", "yes", ""):
        expect_error("malformed_bool", lambda t=bad: audit.parse_bool(t),
                     f"parse_bool({bad!r})")
    check(audit.parse_bool("true") is True and audit.parse_bool("false") is False,
          "bool round trip")


@test
def test_summarize_distribution_known_values():
    empty = audit.summarize_distribution([], total_count=5)
    check(empty["count"] == 0 and empty["absent_count"] == 5
          and all(empty[k] is None for k in ("min", "p25", "p50", "p75", "p95", "max", "iqr", "mad")),
          f"empty distribution wrong: {empty}")
    one = audit.summarize_distribution([10])
    check((one["min"], one["p50"], one["p95"], one["max"], one["iqr"], one["mad"])
          == (10, 10, 10, 10, 0, 0), f"singleton distribution wrong: {one}")
    hundred = audit.summarize_distribution(list(range(1, 101)))
    check((hundred["min"], hundred["p25"], hundred["p50"], hundred["p75"],
           hundred["p95"], hundred["max"], hundred["iqr"], hundred["mad"])
          == (1, 25, 50, 75, 95, 100, 50, 25.0), f"1..100 distribution wrong: {hundred}")
    odd = audit.summarize_distribution([3, 1, 2])
    check((odd["p25"], odd["p50"], odd["p75"], odd["mad"], odd["iqr"]) == (1, 2, 3, 1, 2),
          f"[3,1,2] wrong: {odd}")


# ---------------------------------------------------------------------------
# Stream structure, header, validation, and summary/trailer mutations.
# ---------------------------------------------------------------------------

@test
def test_synthetic_base_streams_are_accepted():
    off_text, _, on_text, _ = base_pair()
    parse_off(off_text)
    parsed = parse_on(on_text)
    check(parsed["header"]["probe"] is True, "probe_on header probe flag")
    check(len(parsed["scenes"]["Copy-1"]["measured"]) == 200, "measured count")
    check(len(parsed["scenes"]["Copy-1"]["warmup"]) == 20, "warmup count")
    # Generator uses t0 == prev t6 and gpu_start == prev gpu_end throughout:
    # acceptance proves both boundaries are inclusive, per design.md.


@test
def test_stream_structure_mutations():
    on_text, _ = make_stream(probe=True)
    expect_error("empty_stream", lambda: parse_on(""), "empty stream")
    expect_error("truncated_stream", lambda: parse_on(on_text[:-1]), "no final newline")
    expect_error("malformed_line_ending", lambda: parse_on(on_text.replace("\n", "\r\n")),
                 "CRLF stream")
    lines = _lines(on_text)
    blank = list(lines)
    blank.insert(5, "")
    expect_error("empty_line", lambda: parse_on(_join(blank)), "blank line")
    dropped = list(lines)
    dropped.pop()
    expect_error("truncated_stream", lambda: parse_on(_join(dropped)), "missing trailer")
    expect_error("trailing_data", lambda: parse_on(on_text + "extra\tline\n"), "trailing line")

    def drop_field(ls):
        f = ls[0].split("\t")
        ls[0] = "\t".join(f[:-1])
    expect_reject("wrong_field_count", drop_field)

    def bogus_summary_tag(ls):
        i = find_tag(ls, "scene_summary", "Direct-1")
        set_field(ls, i, 0, "bogus")
    expect_reject("unknown_tag", bogus_summary_tag)

    def swapped_records(ls):
        i = find_tag(ls, "scene_summary", "Direct-1")
        ls[i], ls[i + 1] = ls[i + 1], ls[i]
    expect_reject("unexpected_record_order", swapped_records)


@test
def test_header_mutations():
    cases = [
        (1, "copy-stalls/v99", "bad_schema"),
        (2, "bad/id", "bad_identity"),
        (2, "x" * 129, "bad_identity"),
        (4, "false", "bad_config"),          # driver
        (6, "true", "bad_config"),           # counters
        (7, "true", "bad_config"),           # opt_bench
        (4, "yes", "bad_config"),            # driver bool
        (8, "1919", "bad_config"),           # width
        (9, "1079", "bad_config"),           # height
        (10, "2", "bad_config"),             # capacity
        (14, "", "validation_active"),       # device_class empty
        (14, "mtldebugdevice", "validation_active"),
        (15, "MTLDebugCommandBuffer", "validation_active"),
        (16, "dirty", "validation_active"),
        (17, "", "bad_device"),              # device_name empty
    ]
    for col, value, code in cases:
        def mut(ls, col=col, value=value):
            set_field(ls, 0, col, value)
        expect_reject(code, mut, detail=f"header col {col}={value!r}")
    # probe flag disagrees with expected build kind (both directions).
    expect_error("bad_config", lambda: parse_on(mutate_on(lambda ls: set_field(ls, 0, 5, "false"))),
                 "probe_on stream claiming probe=false")
    off_text, _ = make_stream(probe=False)
    expect_error("bad_config",
                 lambda: parse_off(mutate_on(lambda ls: set_field(ls, 0, 5, "true"), base=off_text)),
                 "probe_off stream claiming probe=true")
    # Fresh run/build binding.
    expect_error("run_id_mismatch",
                 lambda: audit.parse_stream(on_text_of(), expected_run_id="other-run",
                                            expected_build_id="build-probe-on", expected_probe=True),
                 "expected_run_id binding")
    expect_error("build_id_mismatch",
                 lambda: audit.parse_stream(on_text_of(), expected_run_id="run-synthetic-1",
                                            expected_build_id="other-build", expected_probe=True),
                 "expected_build_id binding")


def on_text_of():
    return make_stream(probe=True)[0]


@test
def test_validation_mutations():
    # validation columns: 1 run 2 build 3 scene 4 path 5 w 6 h 7 src_pitch
    # 8 iosurface 9 bytes 10 equal 11 sha 12..15 prep fields
    cases = [
        (3, "Copy-9", "scene_mismatch"),
        (4, "Direct", "path_mismatch"),
        (5, "1919", "bad_validation"),
        (6, "1079", "bad_validation"),
        (7, "7702", "pitch_mismatch"),       # not 4-byte aligned
        (7, "7680", "pitch_mismatch"),       # Copy expects padded pitch
        (8, "true", "bad_validation"),       # Copy must not have IOSurface
        (9, str(LOGICAL - 1), "bad_validation"),
        (10, "false", "rendered_equality_failed"),
        (11, "A" * 64, "bad_validation"),    # uppercase hex
        (11, "a" * 63, "bad_validation"),    # short sha
        (12, "hit", "bad_validation_prep"),  # separate must be alloc_empty
        (13, "false", "bad_validation_prep"),
        (14, "alloc_empty", "bad_validation_prep"),  # shared must be hit
        (15, "true", "bad_validation_prep"),
    ]
    for col, value, code in cases:
        def mut(ls, col=col, value=value):
            set_field(ls, find_tag(ls, "validation", "Copy-1"), col, value)
        expect_reject(code, mut, detail=f"validation col {col}={value!r}")
    # Direct-1 iosurface must be true.
    def mut_direct(ls):
        set_field(ls, find_tag(ls, "validation", "Direct-1"), 8, "false")
    expect_reject("bad_validation", mut_direct, detail="Direct iosurface false")
    # Probe-off Copy validation must carry absent prep fields.
    off_text, _ = make_stream(probe=False)

    def mut_off_prep(ls):
        set_field(ls, find_tag(ls, "validation", "Copy-1"), 12, "hit")
    expect_reject("wrong_presence", mut_off_prep, base=off_text, off=True,
                  detail="probe-off validation prep present")
    # Probe-off Direct validation prep present.
    def mut_off_direct_prep(ls):
        set_field(ls, find_tag(ls, "validation", "Direct-1"), 14, "hit")
    expect_reject("wrong_presence", mut_off_direct_prep, base=off_text, off=True,
                  detail="probe-off Direct validation prep present")


@test
def test_scene_summary_and_trailer_mutations():
    cases = [
        (1, "stale-run", "run_id_mismatch"),
        (4, "19", "count_mismatch"),         # warmup count
        (5, "199", "count_mismatch"),        # measured count
        (6, "false", "teardown_failed"),     # pool destroyed
        (7, "false", "teardown_failed"),     # source released
        (8, "false", "teardown_failed"),     # source padding
    ]
    for col, value, code in cases:
        def mut(ls, col=col, value=value):
            set_field(ls, find_tag(ls, "scene_summary", "Copy-1"), col, value)
        expect_reject(code, mut, detail=f"scene_summary col {col}={value!r}")

    def trailer(col, value):
        def mut(ls):
            set_field(ls, find_tag(ls, "done"), col, value)
        return mut
    expect_reject("bad_schema", trailer(1, "copy-stalls/v99"), detail="trailer schema")
    expect_reject("run_id_mismatch", trailer(2, "stale-run"), detail="trailer run")
    expect_reject("build_id_mismatch", trailer(3, "stale-build"), detail="trailer build")
    expect_reject("count_mismatch", trailer(4, "3"), detail="trailer scenes")
    expect_reject("count_mismatch", trailer(5, "439"), detail="trailer rows")


# ---------------------------------------------------------------------------
# Row schedule, outer stamps, GPU intervals, and Copy span mutations.
# ---------------------------------------------------------------------------

def row_mut(col, value, scene="Copy-1", pair=10, slot=0):
    def mut(ls):
        set_field(ls, find_row(ls, scene, pair, slot), col, value)
    return mut


@test
def test_row_schedule_and_identity_mutations():
    expect_reject("schedule_error", row_mut(PHASE, "warmup"), detail="measured labeled warmup")
    expect_reject("schedule_error", row_mut(PAIR, "100"), detail="pair out of range")
    expect_reject("schedule_error", row_mut(SLOT, "2"), detail="slot out of range")
    expect_reject("schedule_error", row_mut(SCENE, "Direct-1"), detail="scene mismatch")
    # BA-order pair: pair 11 slot 0 must be shared.
    expect_reject("schedule_error", row_mut(MODE, "separate", pair=11, slot=0),
                  detail="BA parity mode flip")
    expect_reject("run_id_mismatch", row_mut(RUN, "stale-run"), detail="row run id")
    expect_reject("build_id_mismatch", row_mut(BUILD, "stale-build"), detail="row build id")

    def gap_fid(ls):
        i = find_row(ls, "Copy-1", 10, 0)
        f = ls[i].split("\t")
        set_field(ls, i, FID, str(int(f[FID]) + 1))
    expect_reject("frame_id_error", gap_fid, detail="frame_id gap")

    def dup_fid(ls):
        i = find_row(ls, "Copy-1", 10, 1)
        f = ls[i].split("\t")
        set_field(ls, i, FID, str(int(f[FID]) - 1))
    expect_reject("duplicate_frame_id", dup_fid, detail="duplicate frame_id")

    def zero_fid(ls):
        set_field(ls, find_row(ls, "Direct-1", -10, 0), FID, "0")
    expect_reject("frame_id_error", zero_fid, detail="frame_id zero")

    def drop_row(ls):
        ls.pop(find_row(ls, "Copy-1", 50, 0))
    expect_reject("schedule_error", drop_row, detail="dropped middle row")


@test
def test_outer_timestamp_mutations():
    def set_t(col, fn):
        def mut(ls):
            i = find_row(ls, "Copy-1", 10, 0)
            f = ls[i].split("\t")
            set_field(ls, i, col, fn(f))
        return mut
    expect_reject("malformed_number", set_t(T0, lambda f: "-1"), detail="negative t0")
    expect_reject("malformed_number", set_t(T1, lambda f: "007"), detail="leading zero t1")
    expect_reject("malformed_number", set_t(T6, lambda f: str(1 << 63)), detail="t6 overflow")
    expect_reject("outer_nonmonotonic", set_t(T3, lambda f: f[T2]), detail="t3 == t2")
    expect_reject("outer_nonmonotonic", set_t(T4, lambda f: str(int(f[T3]) - 1)),
                  detail="t4 < t3")

    def overlap_prev(ls):
        i0 = find_row(ls, "Copy-1", 10, 0)
        i1 = find_row(ls, "Copy-1", 10, 1)
        prev_t6 = int(ls[i0].split("\t")[T6])
        set_field(ls, i1, T0, str(prev_t6 - 1))
    expect_reject("outer_overlap", overlap_prev, detail="t0 before prev t6")
    # Boundary: t0 == prev t6 is the generator default and must stay accepted
    # (asserted in test_synthetic_base_streams_are_accepted).


def rewrite_spans(ls, scene, pair, slot, spans, residual_delta=0):
    """Replace the 8 span endpoints; residual recomputed (+delta) so sums look plausible."""
    i = find_row(ls, scene, pair, slot)
    f = ls[i].split("\t")
    acq = int(f[T2]) - int(f[T1])
    charged = sum(spans[k + 1] - spans[k] for k in (0, 2, 4, 6))
    for k, value in enumerate(spans):
        f[R0 + k] = str(value)
    f[RESID] = str(acq - charged + residual_delta)
    ls[i] = "\t".join(f)
    return acq


@test
def test_span_ordering_mutations():
    # Each span reversed individually, with a signed-plausible residual.
    def reversed_span(which):
        def mut(ls):
            i = find_row(ls, "Copy-1", 15, 0)
            f = ls[i].split("\t")
            spans = [int(f[R0 + k]) for k in range(8)]
            lo, hi = 2 * which, 2 * which + 1
            spans[lo], spans[hi] = spans[hi] + 5, spans[lo]
            rewrite_spans(ls, "Copy-1", 15, 0, spans)
        return mut
    for which, name in enumerate(("resource", "lock", "upload", "unlock")):
        expect_reject("span_reversed", reversed_span(which), detail=f"{name} reversed")
    # Each adjacency overlapped by 1 ns, residual adjusted to plausible sum.
    adjacencies = [
        ("resource/lock", lambda t1: [t1 + 10, t1 + 110, t1 + 109, t1 + 159,
                                      t1 + 200, t1 + 400, t1 + 410, t1 + 460]),
        ("lock/upload", lambda t1: [t1 + 10, t1 + 110, t1 + 120, t1 + 220,
                                    t1 + 219, t1 + 419, t1 + 430, t1 + 480]),
        ("upload/unlock", lambda t1: [t1 + 10, t1 + 110, t1 + 120, t1 + 170,
                                      t1 + 200, t1 + 400, t1 + 399, t1 + 449]),
    ]
    for name, shape in adjacencies:
        def mut(ls, shape=shape):
            i = find_row(ls, "Copy-1", 16, 0)
            t1 = int(ls[i].split("\t")[T1])
            rewrite_spans(ls, "Copy-1", 16, 0, shape(t1))
        expect_reject("span_overlap", mut, detail=f"{name} overlap by 1ns")
    # Escapes outside the acquisition interval, plausible residuals.
    def escape_entry(ls):
        i = find_row(ls, "Copy-1", 17, 0)
        t1 = int(ls[i].split("\t")[T1])
        rewrite_spans(ls, "Copy-1", 17, 0,
                      [t1 - 1, t1 + 9, t1 + 19, t1 + 29, t1 + 39, t1 + 59, t1 + 69, t1 + 79])
    expect_reject("span_escaped", escape_entry, detail="resource starts before acq")

    def escape_exit(ls):
        i = find_row(ls, "Copy-1", 18, 0)
        f = ls[i].split("\t")
        t1, t2 = int(f[T1]), int(f[T2])
        rewrite_spans(ls, "Copy-1", 18, 0,
                      [t1 + 10, t1 + 60, t1 + 70, t1 + 120, t1 + 130, t2 - 50, t2 - 40, t2 + 1])
    expect_reject("span_escaped", escape_exit, detail="unlock ends after acq")


@test
def test_residual_mutations_and_zero_span_positive():
    expect_reject("residual_error", row_mut(RESID, "999999999", pair=19),
                  detail="residual far off")

    def resid_plus_one(ls):
        i = find_row(ls, "Copy-1", 19, 0)
        f = ls[i].split("\t")
        set_field(ls, i, RESID, str(int(f[RESID]) + 1))
    expect_reject("residual_error", resid_plus_one, detail="residual off by one")

    def resid_minus_one(ls):
        i = find_row(ls, "Copy-1", 19, 1)
        f = ls[i].split("\t")
        set_field(ls, i, RESID, str(int(f[RESID]) - 1))
    expect_reject("residual_error", resid_minus_one, detail="residual under by one")
    expect_reject("residual_error", row_mut(RESID, "007", pair=20),
                  detail="residual leading zero")

    # Positive: zero-duration resource/lock/unlock at the boundaries; upload
    # spans the acquisition, every gap is zero, and residual is exactly 0.
    def zero_spans(ls):
        i = find_row(ls, "Copy-1", 30, 0)
        f = ls[i].split("\t")
        t1, t2 = int(f[T1]), int(f[T2])
        rewrite_spans(ls, "Copy-1", 30, 0, [t1, t1, t1, t1, t1, t2, t2, t2])
    parsed = parse_on(mutate_on(zero_spans))
    row = [r for r in parsed["scenes"]["Copy-1"]["measured"]
           if r["pair"] == 30 and r["slot"] == 0][0]
    cs = row["copy_stages"]
    check((cs["resource_ns"], cs["lock_ns"], cs["unlock_ns"]) == (0, 0, 0),
          f"zero spans not preserved: {cs}")
    check(cs["upload_ns"] == row["acquisition_ns"]
          and cs["charged_ns"] == row["acquisition_ns"]
          and cs["residual_ns"] == 0,
          f"zero-span accounting wrong: {cs}")
    check(all(v == 0 for v in cs["gaps_ns"].values()), f"zero-span gaps wrong: {cs['gaps_ns']}")

    # Positive: spans partition acquisition exactly (all gaps zero, residual 0).
    def partition(ls):
        i = find_row(ls, "Copy-1", 31, 0)
        f = ls[i].split("\t")
        t1, t2 = int(f[T1]), int(f[T2])
        mid = (t1 + t2) // 2
        rewrite_spans(ls, "Copy-1", 31, 0, [t1, t1, t1, mid, mid, t2, t2, t2])
    parsed = parse_on(mutate_on(partition))
    row = [r for r in parsed["scenes"]["Copy-1"]["measured"]
           if r["pair"] == 31 and r["slot"] == 0][0]
    check(row["copy_stages"]["residual_ns"] == 0 and
          all(v == 0 for v in row["copy_stages"]["gaps_ns"].values()),
          f"exact partition wrong: {row['copy_stages']}")


@test
def test_gpu_mutations():
    expect_reject("invalid_gpu", row_mut(GPU_OK, "yes", pair=20), detail="gpu bool garbage")
    expect_reject("invalid_gpu", row_mut(G0, "0", pair=20), detail="valid gpu start zero")
    expect_reject("invalid_gpu", row_mut(G0, "inf", pair=20), detail="gpu start inf")
    expect_reject("invalid_gpu", row_mut(G1, "nan", pair=20), detail="gpu end nan")

    def equal_endpoints(ls):
        i = find_row(ls, "Copy-1", 21, 0)
        f = ls[i].split("\t")
        set_field(ls, i, G1, f[G0])
    expect_reject("invalid_gpu", equal_endpoints, detail="gpu end == start")

    def reversed_endpoints(ls):
        i = find_row(ls, "Copy-1", 21, 1)
        f = ls[i].split("\t")
        set_field(ls, i, G1, str(float(f[G0]) - 0.5))
    expect_reject("invalid_gpu", reversed_endpoints, detail="gpu end < start")

    def invalid_nonzero(ls):
        i = find_row(ls, "Copy-1", 22, 0)
        f = ls[i].split("\t")
        f[GPU_OK:G1 + 1] = ["false", "1.5", "0"]
        ls[i] = "\t".join(f)
    expect_reject("invalid_gpu", invalid_nonzero, detail="invalid gpu nonzero start")

    def invalid_half_zero(ls):
        i = find_row(ls, "Copy-1", 22, 1)
        f = ls[i].split("\t")
        f[GPU_OK:G1 + 1] = ["false", "0", "0.5"]
        ls[i] = "\t".join(f)
    expect_reject("invalid_gpu", invalid_half_zero, detail="invalid gpu half zero pair")

    def overlap(ls):
        i0 = find_row(ls, "Copy-1", 23, 0)
        i1 = find_row(ls, "Copy-1", 23, 1)
        g0 = float(ls[i0].split("\t")[G0])
        set_field(ls, i1, G0, f"{g0:.6f}")
    expect_reject("gpu_overlap", overlap, detail="gpu overlap with prev")

    # Positive: unavailable GPU spelled with 0.0 zeroes stays absent.
    def invalid_zero_float(ls):
        i = find_row(ls, "Copy-1", 24, 0)
        f = ls[i].split("\t")
        f[GPU_OK:G1 + 1] = ["false", "0.0", "0"]
        ls[i] = "\t".join(f)
    parsed = parse_on(mutate_on(invalid_zero_float))
    row = [r for r in parsed["scenes"]["Copy-1"]["measured"]
           if r["pair"] == 24 and r["slot"] == 0][0]
    check(row["gpu_valid"] is False and row["gpu_ms"] is None
          and row["gpu_start_s"] is None and row["gpu_end_s"] is None,
          f"unavailable gpu not absent: {row}")


@test
def test_gpu_coverage_rules():
    all_invalid = {(s, p, sl) for s in ("Direct-1", "Copy-1")
                   for p in range(100) for sl in (0, 1)}
    text, _ = make_stream(probe=True, gpu_invalid=frozenset(all_invalid))
    expect_error("gpu_missing_order_coverage", lambda: parse_on(text), "no valid gpu")

    # Only separate frames valid: never a paired observation in either order.
    sep_only = {(s, p, sl) for s in ("Direct-1", "Copy-1") for p in range(100)
                for sl in (0, 1) if ((p + sl) % 2 != 0)}
    text, _ = make_stream(probe=True, gpu_invalid=frozenset(sep_only))
    expect_error("gpu_missing_order_coverage", lambda: parse_on(text), "separate-only gpu")

    # Exactly one paired AB (pair 0) and one paired BA (pair 1) per scene: accepted.
    keep = {("Direct-1", 0, 0), ("Direct-1", 0, 1), ("Direct-1", 1, 0), ("Direct-1", 1, 1),
            ("Copy-1", 0, 0), ("Copy-1", 0, 1), ("Copy-1", 1, 0), ("Copy-1", 1, 1)}
    invalid = {(s, p, sl) for s in ("Direct-1", "Copy-1") for p in range(100)
               for sl in (0, 1)} - keep
    text, _ = make_stream(probe=True, gpu_invalid=frozenset(invalid))
    parse_on(text)  # must not raise


@test
def test_prep_path_pitch_bytes_mutations():
    expect_reject("bad_prep_mode", row_mut(PREP, "bogus", pair=40), detail="prep bogus")
    expect_reject("bad_prep_mode", row_mut(FRESH, "yes", pair=40), detail="fresh not bool")

    def evict(ls):
        i = find_row(ls, "Copy-1", 40, 1)
        f = ls[i].split("\t")
        f[PREP], f[FRESH] = "alloc_evict", "true"
        ls[i] = "\t".join(f)
    expect_reject("unexpected_allocation", evict, detail="measured alloc_evict")

    def warmup_alloc(ls):
        i = find_row(ls, "Copy-1", -5, 0)
        f = ls[i].split("\t")
        f[PREP], f[FRESH] = "alloc_empty", "true"
        ls[i] = "\t".join(f)
    expect_reject("unexpected_allocation", warmup_alloc, detail="warmup alloc_empty")

    expect_reject("fresh_flag_mismatch", row_mut(FRESH, "true", pair=40),
                  detail="hit with fresh=true")
    expect_reject("geometry_mismatch", row_mut(UW, "1919", pair=41), detail="upload width")
    expect_reject("geometry_mismatch", row_mut(UH, "1079", pair=41), detail="upload height")
    expect_reject("path_mismatch", row_mut(UPATH, "bogus", pair=41), detail="upload path bogus")
    expect_reject("path_mismatch", row_mut(UPATH, "tiled", pair=41),
                  detail="tiled on linear device")
    expect_reject("path_mismatch", row_mut(UPATH, "linear_bulk", pair=41),
                  detail="bulk on padded pitch")
    expect_reject("pitch_mismatch", row_mut(USRC, "7680", pair=41), detail="row src pitch")
    expect_reject("pitch_mismatch", row_mut(UDST, "7744", pair=41), detail="row dst pitch")
    expect_reject("pitch_mismatch", row_mut(UDST, "-", pair=41), detail="linear dst absent")
    expect_reject("bytes_mismatch", row_mut(UBYTES, "0", pair=42), detail="payload zero")
    expect_reject("bytes_mismatch", row_mut(UBYTES, str(7700 * 1080), pair=42),
                  detail="payload padded bytes")

    # Tiled synthetic device: dst present and linear path are both rejected.
    tiled_text, _ = make_stream(probe=True, unified=False)
    parse_on(tiled_text)  # synthetic tiled stream must be accepted

    def tiled_dst(ls):
        set_field(ls, find_row(ls, "Copy-1", 10, 0), UDST, "7680")
    expect_reject("pitch_mismatch", tiled_dst, base=tiled_text, detail="tiled with dst pitch")

    def tiled_path(ls):
        set_field(ls, find_row(ls, "Copy-1", 10, 0), UPATH, "linear_rows")
    expect_reject("path_mismatch", tiled_path, base=tiled_text, detail="linear on tiled device")


@test
def test_presence_and_token_mutations():
    # Direct rows in a probe-on stream must stay absent.
    expect_reject("wrong_presence", row_mut(PRESENT, "true", scene="Direct-1", pair=10),
                  detail="Direct probe_present true")
    expect_reject("wrong_presence", row_mut(TOKEN, "12345", scene="Direct-1", pair=10),
                  detail="Direct token numeric")
    expect_reject("wrong_presence", row_mut(R0, "0", scene="Direct-1", pair=10),
                  detail="Direct span numeric")
    # Probe-off Copy rows must stay absent.
    off_text, _ = make_stream(probe=False)
    expect_reject("wrong_presence", row_mut(PRESENT, "true", pair=10), base=off_text, off=True,
                  detail="probe-off present true")
    expect_reject("wrong_presence", row_mut(TOKEN, "7", pair=10), base=off_text, off=True,
                  detail="probe-off token numeric")
    expect_reject("wrong_presence", row_mut(RESID, "0", pair=10), base=off_text, off=True,
                  detail="probe-off residual numeric")
    # Probe-on Copy token binding.
    expect_reject("stale_probe_token", row_mut(TOKEN, "-", pair=10), detail="token absent")
    expect_reject("stale_probe_token", row_mut(TOKEN, "0", pair=10), detail="token zero")

    def token_plus_one(ls):
        i = find_row(ls, "Copy-1", 10, 0)
        f = ls[i].split("\t")
        set_field(ls, i, TOKEN, str(int(f[FID]) + 1))
    expect_reject("stale_probe_token", token_plus_one, detail="token = frame_id + 1")


def build_pair(**kw):
    off_text, off_meta, on_text, on_meta = base_pair(**kw)
    report = audit.build_report(parse_off(off_text), parse_on(on_text))
    return report, off_text, on_text, off_meta, on_meta


def oracle_selection(meta, scene, mode, metric):
    cohort = [r for r in meta if r["scene"] == scene and r["phase"] == "measured"
              and r["mode"] == mode]
    ranked = sorted(cohort, key=lambda r: (r[metric], r["frame_id"]))
    n = len(ranked)
    out = {}
    for label, pct in (("p50", 50), ("p95", 95), ("max", 100)):
        idx = math.ceil(n * pct / 100) - 1
        out[label] = ranked[idx]
    return out


@test
def test_build_report_selection_oracle():
    report, _, _, off_meta, on_meta = build_pair()
    check(report["schema"] == audit.REPORT_SCHEMA, "report schema")
    check(report["validation"]["Copy-1"]["cross_build_equal"] is True, "cross-build equality")
    check(report["validation"]["Copy-1"]["sha256"] == "b" * 64, "copy sha in report")
    check(report["validation"]["Direct-1"]["sha256"] == "a" * 64, "direct sha in report")
    plan = report["cohorts"]["probe_on"]["Copy-1"]["copy_plan_observed"]
    check(plan["warmup_prep_modes"] == {"hit": 20}, f"warmup prep counts {plan}")
    check(plan["measured_prep_modes"] == {"hit": 200} and plan["measured_fresh_alloc_count"] == 0
          and plan["measured_reuse_count"] == 200, f"measured prep counts {plan}")
    check(plan["upload_path"] == "linear_rows" and plan["src_pitch"] == 7700
          and plan["dst_pitch"] == 7680 and plan["payload_bytes"] == LOGICAL, f"plan {plan}")
    for build_key, meta in (("probe_off", off_meta), ("probe_on", on_meta)):
        for scene in ("Direct-1", "Copy-1"):
            for mode in ("separate", "shared"):
                modes = report["cohorts"][build_key][scene]["modes"]
                check(modes[mode]["count"] == 100, f"{build_key}/{scene}/{mode} count")
                for metric, sel_key in (("total_ns", "by_total"),
                                        ("acquisition_ns", "by_acquisition")):
                    want = oracle_selection(meta, scene, mode, metric)
                    for label in ("p50", "p95", "max"):
                        entry = modes[mode][sel_key][label]
                        check(entry["frame"]["frame_id"] == want[label]["frame_id"],
                              f"{build_key}/{scene}/{mode}/{sel_key}/{label}: "
                              f"got {entry['frame']['frame_id']}, want {want[label]['frame_id']}")
                        check(entry["frame"]["total_ns"] == want[label]["total_ns"]
                              and entry["frame"]["acquisition_ns"] == want[label]["acquisition_ns"],
                              f"{build_key}/{scene}/{mode}/{sel_key}/{label} stage values")
                        twin_modes = {"separate": "shared", "shared": "separate"}
                        twin = [r for r in meta if r["scene"] == scene and r["phase"] == "measured"
                                and r["pair"] == want[label]["pair"]
                                and r["mode"] == twin_modes[mode]][0]
                        check(entry["counterpart"]["frame_id"] == twin["frame_id"],
                              f"{build_key}/{scene}/{mode}/{sel_key}/{label} counterpart")
                        if build_key == "probe_on" and scene == "Copy-1":
                            check(entry["frame"]["copy_stages"] is not None
                                  and entry["frame"]["copy_stages"]["residual_ns"]
                                  == want[label]["copy_stages"]["residual_ns"],
                                  f"{build_key}/{scene}/{mode}/{sel_key}/{label} copy stages")
                        else:
                            check(entry["frame"]["copy_stages"] is None,
                                  f"{build_key}/{scene}/{mode}/{sel_key}/{label} stages absent")
    # Paired deltas vs independent oracle computed from generator meta.
    # Generator acq: base(pair) + slot*37 + (5000 if shared), so AB pairs
    # (even) delta = 5037 and BA pairs (odd) delta = 4963.
    deltas = report["cohorts"]["probe_on"]["Copy-1"]["paired_deltas_shared_minus_separate"]["acquisition_ns"]
    by_pair = {}
    for r in on_meta:
        if r["scene"] == "Copy-1" and r["phase"] == "measured":
            by_pair.setdefault(r["pair"], {})[r["mode"]] = r["acquisition_ns"]
    oracle = sorted(v["shared"] - v["separate"] for v in by_pair.values())
    check(set(oracle) == {5037, 4963} and len(oracle) == 100, f"oracle deltas {set(oracle)}")
    check(deltas["combined"]["count"] == 100
          and deltas["combined"]["p50"] == oracle[math.ceil(100 * 50 / 100) - 1]
          and deltas["combined"]["min"] == oracle[0] and deltas["combined"]["max"] == oracle[-1]
          and deltas["AB"]["p50"] == 5037 and deltas["BA"]["p50"] == 4963,
          f"paired acq deltas wrong: {deltas}")
    check(deltas["AB"]["count"] == 50 and deltas["BA"]["count"] == 50,
          f"paired delta order counts: {deltas}")


@test
def test_tied_max_and_unavailable_gpu_selection():
    # Two shared Copy-1 frames tied on dominant total and acquisition; last ID wins.
    big_acq = 5_000_000
    overrides_acq = {("Copy-1", 10, 1): big_acq, ("Copy-1", 20, 1): big_acq}
    overrides_tot = {("Copy-1", 10, 1): big_acq + 1_000_000,
                     ("Copy-1", 20, 1): big_acq + 1_000_000}
    _, _, on_text, on_meta = base_pair(acq_override=overrides_acq,
                                       total_override=overrides_tot)
    report = audit.build_report(parse_off(base_pair()[0]), parse_on(on_text))
    want = oracle_selection(on_meta, "Copy-1", "shared", "total_ns")["max"]
    earlier = [r for r in on_meta if r["scene"] == "Copy-1" and r["pair"] == 10
               and r["slot"] == 1][0]
    check(want["frame_id"] > earlier["frame_id"], "oracle tie setup")
    shr = report["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]
    check(shr["by_total"]["max"]["frame"]["frame_id"] == want["frame_id"],
          "tied total max did not select last frame_id")
    check(shr["by_acquisition"]["max"]["frame"]["frame_id"] == want["frame_id"],
          "tied acquisition max did not select last frame_id")

    # Slowest CPU frame with unavailable GPU stays selected, GPU absent.
    max_fid = shr["by_total"]["max"]["frame"]["frame_id"]
    max_meta = [r for r in on_meta if r["frame_id"] == max_fid][0]
    invalid = frozenset({(max_meta["scene"], max_meta["pair"], max_meta["slot"])})
    _, _, on_text2, _ = base_pair(acq_override=overrides_acq, total_override=overrides_tot,
                                  gpu_invalid=invalid)
    report2 = audit.build_report(parse_off(base_pair()[0]), parse_on(on_text2))
    frame = report2["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]["max"]["frame"]
    check(frame["frame_id"] == max_fid and frame["gpu_valid"] is False
          and frame["gpu_ms"] is None, f"unavailable-gpu max wrong: {frame['frame_id']}")
    cov = report2["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["gpu_coverage"]
    check(cov["valid_count"] == 99 and cov["absent_count"] == 1, f"gpu coverage {cov}")


@test
def test_cross_build_rejections():
    off_text, _ = make_stream(probe=False)
    on_text, _ = make_stream(probe=True)
    p_off, p_on = parse_off(off_text), parse_on(on_text)

    def sha_changed(**kw):
        t, _ = make_stream(probe=True, sha_copy="c" * 64)
        return audit.build_report(p_off, parse_on(t))
    expect_error("rendered_equality_failed", sha_changed, detail="cross-build sha mismatch")

    def direct_sha_changed():
        t, _ = make_stream(probe=True, sha_direct="d" * 64)
        return audit.build_report(p_off, parse_on(t))
    expect_error("rendered_equality_failed", direct_sha_changed, detail="direct sha mismatch")

    other_run, _ = make_stream(probe=True, run_id="run-other-9")
    # parse_on binds run id, so use unbound parse for the cross-build check.
    parsed_other = audit.parse_stream(other_run, expected_probe=True)
    expect_error("run_id_mismatch", lambda: audit.build_report(p_off, parsed_other),
                 detail="cross-build run mismatch")

    same_build, _ = make_stream(probe=True, build_id="build-probe-off")
    parsed_same = audit.parse_stream(same_build, expected_probe=True)
    expect_error("build_id_mismatch", lambda: audit.build_report(p_off, parsed_same),
                 detail="identical build ids")

    for kw, label in ((dict(device_name="OtherDevice"), "device name"),
                      (dict(linear_align=32), "linear align"),
                      (dict(max_buffer_len=1 << 31), "max buffer"),
                      (dict(unified=False), "unified flag")):
        t, _ = make_stream(probe=True, **kw)
        parsed = audit.parse_stream(t, expected_probe=True)
        expect_error("device_mismatch", lambda p=parsed: audit.build_report(p_off, p),
                     f"cross-build {label} mismatch")
    expect_error("bad_config", lambda: audit.build_report(p_on, p_off),
                 detail="swapped build_report arguments")


@test
def test_verify_saved_report_tampering():
    report, off_text, on_text, _, _ = build_pair()
    build_ids = {"probe_off": "build-probe-off", "probe_on": "build-probe-on"}

    def verify(saved):
        return audit.verify_saved_report(saved, off_text, on_text,
                                         expected_run_id="run-synthetic-1",
                                         expected_build_ids=build_ids)
    check(verify(copy.deepcopy(report)) == report, "clean report must verify")

    def tamper(code, mutate, detail):
        bad = copy.deepcopy(report)
        mutate(bad)
        expect_error(code, lambda: verify(bad), detail)

    def sel(bad):
        return bad["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]["by_total"]
    tamper("forged_rank", lambda b: sel(b)["p50"]["frame"].update(
        total_ns=sel(b)["p50"]["frame"]["total_ns"] + 1), "frame total tamper")
    tamper("forged_rank", lambda b: sel(b)["max"]["counterpart"].update(frame_id=999999),
           "counterpart tamper")
    tamper("forged_rank", lambda b: sel(b).pop("p50"), "p50 removed")
    tamper("omitted_max", lambda b: sel(b).pop("max"), "max removed")

    def swap_stages(b):
        s = sel(b)
        s["max"]["frame"]["copy_stages"] = copy.deepcopy(s["p50"]["frame"]["copy_stages"])
    tamper("swapped_stage_row", swap_stages, "stage row swapped")
    tamper("report_mismatch", lambda b: b["cohorts"]["probe_on"]["Copy-1"]["modes"]
           ["shared"]["distributions"]["total_ns"].update(p50=1), "distribution tamper")
    tamper("report_mismatch", lambda b: b["cohorts"]["probe_on"]["Copy-1"]
           ["paired_deltas_shared_minus_separate"]["total_ns"]["combined"].update(p95=1),
           "paired delta tamper")
    tamper("report_mismatch", lambda b: b["build_comparison"]["Copy-1"]["modes"]
           ["shared"]["total_ns"]["probe_on"].update(max=1), "build comparison tamper")
    tamper("report_mismatch", lambda b: b.update(extra_key=True), "extra top-level key")
    tamper("report_mismatch", lambda b: b["interpretation_limits"].update(no_speedup_claim=False),
           "interpretation limit tamper")
    tamper("report_mismatch", lambda b: b["validation"]["Copy-1"].update(sha256="e" * 64),
           "validation sha tamper")
    expect_error("report_invalid", lambda: verify(["not", "a", "dict"]), "non-dict report")


@test
def test_summary_markdown_hygiene():
    report, _, _, _, _ = build_pair()
    text = audit.format_summary_markdown(report)
    max_fid = str(report["cohorts"]["probe_on"]["Copy-1"]["modes"]["shared"]
                  ["by_total"]["max"]["frame"]["frame_id"])
    check(max_fid in text, "summary missing max frame id")
    check("probe_off" in text and "probe_on" in text, "summary missing build sections")
    check(str(ROOT) not in text, "summary embeds checkout path")
    check("NaN" not in text and "Infinity" not in text, "summary has non-finite values")
    check(text.endswith("\n"), "summary must end with newline")


# ---------------------------------------------------------------------------
# Seeded source mutants: prove the tests kill auditor logic mutations.
# ---------------------------------------------------------------------------

def _load_mutant(source, name):
    tmp = Path(tempfile.mkdtemp(prefix="audit-mutant."))
    try:
        path = tmp / "audit_mutant.py"
        path.write_text(source, encoding="utf-8")
        spec = importlib.util.spec_from_file_location(name, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


MUTANTS = {
    "rank-off-by-one": ("(n * p + 99)", "(n * p + 100)"),
    "residual-check-removed": ('check(emitted_residual == residual_ns, "residual_error",',
                               'check(True, "residual_error",'),
    "span-overlap-removed": ('check(left_hi <= right_lo, "span_overlap",', 'check(True, "span_overlap",'),
    "presence-removed": ('check(probe_present is expect_probe, "wrong_presence",', 'check(True, "wrong_presence",'),
}


def test_source_mutants_are_killed():
    source = (HERE / "audit.py").read_text(encoding="utf-8")
    on_text, _ = make_stream(probe=True)

    def mutant(label):
        old, new = MUTANTS[label]
        check(source.count(old) == 1, f"mutant {label}: anchor not unique: {old!r}")
        return _load_mutant(source.replace(old, new), "audit_mutant_" + label.replace("-", "_"))

    # Rank off-by-one mutant changes known selections.
    m = mutant("rank-off-by-one")
    check(m.nearest_rank_index(100, 50) != 49, "rank mutant survived")

    # Residual-check removal mutant accepts a corrupted residual stream that
    # the real auditor rejects (see test_residual_mutations_and_zero_span_positive).
    lines = _lines(on_text)
    i = find_row(lines, "Copy-1", 19, 0)
    f = lines[i].split("\t")
    set_field(lines, i, RESID, str(int(f[RESID]) + 1))
    bad_residual = _join(lines)
    expect_error("residual_error", lambda: parse_on(bad_residual), "real auditor residual")
    m = mutant("residual-check-removed")
    m.parse_stream(bad_residual, expected_run_id="run-synthetic-1",
                   expected_build_id="build-probe-on", expected_probe=True)  # mutant accepts

    # Span-adjacency removal mutant accepts an overlapping-spans stream.
    def overlap(ls):
        j = find_row(ls, "Copy-1", 16, 0)
        t1 = int(ls[j].split("\t")[T1])
        rewrite_spans(ls, "Copy-1", 16, 0,
                      [t1 + 10, t1 + 110, t1 + 120, t1 + 220,
                       t1 + 219, t1 + 419, t1 + 430, t1 + 480])
    bad_overlap = mutate_on(overlap)
    expect_error("span_overlap", lambda: parse_on(bad_overlap), "real auditor overlap")
    m = mutant("span-overlap-removed")
    m.parse_stream(bad_overlap, expected_run_id="run-synthetic-1",
                   expected_build_id="build-probe-on", expected_probe=True)  # mutant accepts

    # Presence-check removal mutant accepts a Direct row claiming probes.
    def direct_present(ls):
        set_field(ls, find_row(ls, "Direct-1", 10, 0), PRESENT, "true")
    bad_presence = mutate_on(direct_present)
    expect_error("wrong_presence", lambda: parse_on(bad_presence), "real auditor presence")
    m = mutant("presence-removed")
    m.parse_stream(bad_presence, expected_run_id="run-synthetic-1",
                   expected_build_id="build-probe-on", expected_probe=True)  # mutant accepts


# ---------------------------------------------------------------------------
# Runner.
# ---------------------------------------------------------------------------

def _sanitize(text):
    return text.replace(str(ROOT), "<repo>").replace(tempfile.gettempdir(), "<tmp>")


def main(argv):
    summary_path = None
    if len(argv) == 3 and argv[1] == "--summary":
        summary_path = Path(argv[2])
    elif len(argv) != 1:
        raise SystemExit("usage: test_audit.py [--summary PATH]")
    results = []
    failures = []
    def record(fn):
        try:
            fn()
        except Exception as exc:  # noqa: BLE001 - record and continue
            failures.append({"name": fn.__name__,
                             "error": _sanitize(f"{type(exc).__name__}: {exc}")})
            print(f"FAIL {fn.__name__}: {failures[-1]['error']}", flush=True)
        else:
            results.append(fn.__name__)
            print(f"PASS {fn.__name__}", flush=True)
    for fn in TESTS:
        record(fn)
    if not failures:
        fault_controls.gate("verify:copy-stalls", len(results), [
            fault_controls.Anchor(name, (HERE / "audit.py").relative_to(ROOT), old)
            for name, (old, _) in MUTANTS.items()
        ], lambda: record(test_source_mutants_are_killed), root=ROOT)
    total = len(results) + len(failures)
    summary = {"schema": "copy-stalls-regression/v1", "total": total,
               "passed": len(results), "failed": len(failures),
               "passed_names": results, "failures": failures}
    if summary_path is not None:
        summary_path.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n",
                                encoding="utf-8")
    print(f"REGRESSION_SUMMARY passed={len(results)} failed={len(failures)} "
          f"total={total}", flush=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
