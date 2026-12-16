"""Verdict-parser negative unit tests and 6 exact Pristine->Mutated->Restored mutation controls."""
import re
import shutil
import sys

from check_common import NATIVE_ENV, OPT, PKG, RAVEN, ROOT, check_validation_output, require, run, sha
from check_native import audit_consumer_output
from check_vectors import TWENTY_GIB, compare_outputs, format_keys, parse_vector_output, plan_oracle

PARENT_ANCHORS = (
    ("parent-pool-retire-input", PKG / "pool.odin", "CFRelease(lease.input)\n\t\tbump(&totals.input_released)"),
    ("parent-region-scissor", PKG / "pool.odin", "NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)"),
)

LEAN_ANCHOR = "def alignPitch (row align : Nat) : Nat :=\n  ((row + align - 1) / align) * align"
LEAN_MUTANT = "def alignPitch (row align : Nat) : Nat :=\n  (row / align) * align"

VEC_ANCHOR = "contiguous    = src_pitch == row && dst_pitch == row,"
VEC_MUTANT = "contiguous    = src_pitch == dst_pitch,"

REPLAY_ANCHOR = (
    "if e.phase == .Idle && e.kind == plan.kind && e.width == plan.width "
    "&& e.height == plan.height && e.dst_pitch == plan.dst_pitch {"
)
REPLAY_MUTANT = (
    "if (e.phase == .Idle || e.phase == .In_Use) && e.kind == plan.kind && e.width == plan.width "
    "&& e.height == plan.height && e.dst_pitch == plan.dst_pitch {"
)

STALE_ANCHOR = "copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)"
STALE_MUTANT = "if prep.mode != .Hit {copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)}"

STRIDE_ANCHOR = "mem.copy(dst_b[y * dst_pitch:], src_b[y * src_pitch:], int(row))"
STRIDE_MUTANT = "mem.copy(dst_b[y * row:], src_b[y * src_pitch:], int(row))"

TEARDOWN_ANCHOR = (
    "\t\tclose_fx := dec.staging_close(&n.staging)\n"
    "\t\trelease_staging_mask(n, close_fx.release_mask)\n"
    "\t\tapply_staging_counters(n, close_fx)"
)
TEARDOWN_MUTANT = "\t\t// mutant: skip staging teardown release and accounting"


def extract_theorem_span(lean_source, theorem_name):
    """Return inclusive (start_line, end_line) 1-based span of a theorem in Staging.lean."""
    lines = lean_source.splitlines()
    start = None
    for idx, line in enumerate(lines, start=1):
        if re.match(rf"^theorem\s+{re.escape(theorem_name)}\b", line):
            start = idx
            break
    require(start is not None, f"theorem {theorem_name} not found in Staging.lean")
    end = len(lines)
    for idx in range(start + 1, len(lines) + 1):
        line = lines[idx - 1]
        if re.match(r"^(?:theorem|def|structure|abbrev|inductive|/--|/-!|end\s)", line):
            end = idx - 1
            break
    require(end >= start, f"invalid line span for theorem {theorem_name}")
    return start, end


def audit_lean_mutant(output, span):
    """Require a Lean diagnostic whose Staging.lean:<line>:<col> falls strictly inside theorem plan_linear_bounds."""
    lo, hi = span
    hits = [
        (int(m.group(1)), int(m.group(2)))
        for m in re.finditer(r"Staging\.lean:(\d+):(\d+):\s*error:", output)
    ]
    require(bool(hits), f"lean mutant did not report a Staging.lean error:\n{output[-600:]}")
    in_span = [h for h in hits if lo <= h[0] <= hi]
    require(
        bool(in_span),
        f"lean mutant errors {hits} outside theorem plan_linear_bounds span [{lo}, {hi}]",
    )
    return in_span


def audit_vector_mutant(error_msg):
    """Require vector comparator to report exact first diverging padded row (contiguous 0 -> 1)."""
    require(
        "P key=[7, 5, 32, 1, 16," in error_msg
        and "out_col=6: oracle=0 != mutant=1" in error_msg,
        f"vector mutant failed for unexpected reason: {error_msg}",
    )


def audit_replay_mutant(output):
    """Require replay mutant to fail at step 3 acquire with STATE_MISMATCH on prep.mode and prep.index."""
    lines = output.splitlines()
    require(
        bool(lines) and re.fullmatch(r".+ step 3 action acquire kind STATE_MISMATCH", lines[0]) is not None,
        f"replay mutant wrong step/kind: {lines[:3]}",
    )
    fields = {line.strip() for line in lines if line.strip().startswith("field ")}
    require(
        "field prep.mode: expected Alloc_Empty actual Hit" in fields
        and "field prep.index: expected 1 actual 0" in fields,
        f"replay mutant missing expected prep diffs: {sorted(fields)}",
    )


def audit_stale_pixel_mutant(output):
    """Require stale-pixel mutant to fail reused_changed_pixels at (0,0) with frame 1's pixel."""
    check_validation_output(output, "mutant-stale-pixel", require_debug=True)
    require(
        "MISMATCH case=reused_changed_pixels (0,0) got=[26,48,70,255] want=[49,89,129,255]" in output
        and re.search(r"^CASE reused_changed_pixels FAIL\b", output, re.M) is not None,
        f"stale-pixel mutant did not produce predicted (0,0) mismatch:\n{output}",
    )


def audit_padded_stride_mutant(output):
    """Require padded-stride mutant to fail padded_exact_span_7x5 on row y=1."""
    check_validation_output(output, "mutant-padded-stride", require_debug=True)
    require(
        "MISMATCH case=padded_exact_span_7x5 (0,1) got=[143,237,111,255] want=[106,224,20,255]" in output
        and re.search(r"^CASE padded_exact_span_7x5 FAIL\b", output, re.M) is not None,
        f"padded-stride mutant did not produce predicted y=1 mismatch:\n{output}",
    )


def audit_teardown_leak_mutant(output):
    """Require teardown-leak mutant to fail teardown_accounting with staging_alloc > staging_release."""
    check_validation_output(output, "mutant-teardown-leak", require_debug=True)
    m = re.search(
        r"^CASE teardown_accounting FAIL .*?staging_alloc=(\d+) staging_release=(\d+)",
        output,
        re.M,
    )
    require(m is not None, f"teardown-leak mutant missing teardown_accounting FAIL line:\n{output}")
    alloc_n, rel_n = int(m.group(1)), int(m.group(2))
    require(alloc_n > rel_n, f"teardown-leak mutant expected staging_alloc > staging_release, got {alloc_n} vs {rel_n}")


def _verify_parent_anchors(log):
    for name, path, anchor in PARENT_ANCHORS:
        count = path.read_text().count(anchor)
        require(count == 1, f"{name}: anchor count={count} in {path.relative_to(ROOT)} (want 1)")
        print(f"PARENT_ANCHOR {name} unique=1", file=log, flush=True)


def _run_lean_mutation(work, log):
    tree = work / "m1-lean-align"
    tree.mkdir()
    src = tree / "Staging.lean"
    shutil.copy2(OPT / "Staging.lean", src)
    clean = src.read_text()
    require(clean.count(LEAN_ANCHOR) == 1, "ambiguous lean alignPitch anchor")
    span = extract_theorem_span(clean, "plan_linear_bounds")
    lean_bin = run(log, ["mise", "where", "github:leanprover/lean4"]).strip() + "/bin/lean"
    pristine_sha = sha(src)

    for phase in ("pristine", "mutated", "restored"):
        if phase == "mutated":
            src.write_text(clean.replace(LEAN_ANCHOR, LEAN_MUTANT, 1))
            require(sha(src) != pristine_sha, "lean mutant did not modify file")
        elif phase == "restored":
            src.write_text(clean)
            require(sha(src) == pristine_sha, "lean restore SHA mismatch")
        print(f"MUTATION lean_align_pitch phase={phase} sha256={sha(src)} span={span}", file=log, flush=True)
        expected = 1 if phase == "mutated" else 0
        out = run(
            log,
            [RAVEN, "lean", "prove", src],
            cwd=ROOT,
            expected=expected,
            env={"RAVEN_TOOL_LEAN": lean_bin},
        )
        if phase == "mutated":
            in_span = audit_lean_mutant(out, span)
            print(f"MUTATION lean_align_pitch detected_in_span={in_span}", file=log, flush=True)
        else:
            require(
                f"axiom audit ok: {src} (" in out,
                f"lean {phase} control missing axiom audit ok for {src}",
            )


def _run_vector_mutation(work, log):
    tree = work / "m2-vector-contiguous"
    tree.mkdir()
    shutil.copytree(PKG / "decisions", tree / "pixel_buffer/decisions")
    shutil.copytree(OPT / "vectors", tree / "pixel_buffer/optimization/vectors")
    src = tree / "pixel_buffer/decisions/staging.odin"
    clean = src.read_text()
    require(clean.count(VEC_ANCHOR) == 1, "ambiguous vector contiguous anchor")
    pristine_sha = sha(src)

    # First row is tight (unaffected), second row is padded src_pitch==dst_pitch==32 > row 28 (exact predicted divergence).
    rows = [
        ("P", [1920, 1080, 7680, 1, 16, TWENTY_GIB, 0]),
        ("P", [7, 5, 32, 1, 16, TWENTY_GIB, 0]),
        ("P", [5, 3, 32, 1, 16, TWENTY_GIB, 0]),
        ("P", [1920, 1080, 7744, 1, 16, TWENTY_GIB, 0]),
    ]
    keys_path = tree / "keys.tsv"
    keys_path.write_text(format_keys(rows))
    oracle_map = {(tag, tuple(k)): list(plan_oracle(k)) for tag, k in rows}

    for phase in ("pristine", "mutated", "restored"):
        if phase == "mutated":
            src.write_text(clean.replace(VEC_ANCHOR, VEC_MUTANT, 1))
            require(sha(src) != pristine_sha, "vector mutant did not modify file")
        elif phase == "restored":
            src.write_text(clean)
            require(sha(src) == pristine_sha, "vector restore SHA mismatch")
        print(f"MUTATION vector_contiguous phase={phase} sha256={sha(src)}", file=log, flush=True)
        exe = tree / f"vectors-{phase}"
        run(
            log,
            [
                "mise", "exec", "--", "odin", "build", "pixel_buffer/optimization/vectors",
                "-collection:gekko=.", "-debug", "-vet", "-strict-style", "-warnings-as-errors",
                f"-out:{exe}",
            ],
            cwd=tree,
        )
        out = run(log, [exe, "--keys", keys_path], cwd=tree)
        got_map = parse_vector_output(out, rows)
        if phase == "mutated":
            caught = None
            try:
                compare_outputs(rows, oracle_map, got_map, "oracle", "mutant")
            except ValueError as exc:
                caught = str(exc)
            require(caught is not None, "vector_contiguous mutant survived comparator!")
            audit_vector_mutant(caught)
            print(f"MUTATION vector_contiguous detected={caught}", file=log, flush=True)
        else:
            compare_outputs(rows, oracle_map, got_map, "oracle", phase)


def _run_replay_mutation(evidence, work, log):
    traces = sorted((evidence / "traces/directed").glob("multiInFlightReverseRetireTest*.itf.json"))
    require(len(traces) == 1, f"expected fresh multiInFlightReverseRetireTest trace, found {traces}")
    trace = traces[0]

    tree = work / "m3-replay-in-use-hit"
    tree.mkdir()
    shutil.copytree(PKG / "decisions", tree / "pixel_buffer/decisions")
    shutil.copytree(OPT / "replay", tree / "pixel_buffer/optimization/replay")
    shutil.copytree(ROOT / "vendor/raven/quint-odin", tree / "vendor/raven/quint-odin")
    src = tree / "pixel_buffer/decisions/staging.odin"
    clean = src.read_text()
    require(clean.count(REPLAY_ANCHOR) == 1, "ambiguous replay hit anchor")
    pristine_sha = sha(src)

    for phase in ("pristine", "mutated", "restored"):
        if phase == "mutated":
            src.write_text(clean.replace(REPLAY_ANCHOR, REPLAY_MUTANT, 1))
            require(sha(src) != pristine_sha, "replay mutant did not modify file")
        elif phase == "restored":
            src.write_text(clean)
            require(sha(src) == pristine_sha, "replay restore SHA mismatch")
        print(f"MUTATION replay_in_use_hit phase={phase} sha256={sha(src)}", file=log, flush=True)
        exe = tree / f"replay-{phase}"
        run(
            log,
            [
                "mise", "exec", "--", "odin", "build", "pixel_buffer/optimization/replay",
                "-collection:gekko=.", "-debug", "-vet", "-strict-style", "-warnings-as-errors",
                f"-out:{exe}",
            ],
            cwd=tree,
        )
        expected = 1 if phase == "mutated" else 0
        out = run(log, [exe, trace], cwd=tree, expected=expected)
        if phase == "mutated":
            audit_replay_mutant(out)
        else:
            require("Replayed 1 traces (pixel-buffer-staging) leaks=0 bad_frees=0" in out,
                    f"replay {phase} control failed")


def _run_native_mutation(work, log, name, anchor, mutant, auditor):
    tree = work / name
    tree.mkdir()
    for d in ("gpu", "metal", "gputest", "pixel_buffer"):
        shutil.copytree(ROOT / d, tree / d)
    src = tree / "pixel_buffer/pool.odin"
    clean = src.read_text()
    require(clean.count(anchor) == 1, f"ambiguous {name} anchor in pool.odin")
    pristine_sha = sha(src)

    for phase in ("pristine", "mutated", "restored"):
        if phase == "mutated":
            src.write_text(clean.replace(anchor, mutant, 1))
            require(sha(src) != pristine_sha, f"{name} mutant did not modify file")
        elif phase == "restored":
            src.write_text(clean)
            require(sha(src) == pristine_sha, f"{name} restore SHA mismatch")
        print(f"MUTATION {name} phase={phase} sha256={sha(src)}", file=log, flush=True)
        exe = tree / f"consumer-{phase}"
        run(
            log,
            [
                "mise", "exec", "--", "odin", "build", "pixel_buffer/optimization/consumer",
                "-collection:gekko=.", "-debug", "-vet", "-strict-style", "-warnings-as-errors",
                f"-out:{exe}",
            ],
            cwd=tree,
        )
        expected = 1 if phase == "mutated" else 0
        out = run(log, [exe], cwd=tree, expected=expected, env=NATIVE_ENV, timeout=1800)
        if phase == "mutated":
            auditor(out)
        else:
            audit_consumer_output(out, f"{name}-{phase}")


def check_mutations(evidence):
    """Run verdict-parser unit tests and all 6 Pristine->Mutated->Restored mutation controls."""
    work = evidence / "mutations-work"
    work.mkdir()
    log_rel = "mutations.log"
    with (evidence / log_rel).open("x") as log:
        # Run verdict-parser negative unit tests first.
        ut_out = run(
            log,
            [sys.executable, "-B", "-m", "unittest", "discover", "-s", OPT, "-p", "test_*.py", "-v"],
            cwd=OPT,
        )
        require(re.search(r"^OK$", ut_out, re.M) is not None, "verdict-parser unit tests did not report OK")

        _verify_parent_anchors(log)
        _run_lean_mutation(work, log)
        _run_vector_mutation(work, log)
        _run_replay_mutation(evidence, work, log)
        _run_native_mutation(work, log, "m4-native-stale-pixels", STALE_ANCHOR, STALE_MUTANT, audit_stale_pixel_mutant)
        _run_native_mutation(work, log, "m5-native-padded-stride", STRIDE_ANCHOR, STRIDE_MUTANT, audit_padded_stride_mutant)
        _run_native_mutation(work, log, "m6-native-teardown-leak", TEARDOWN_ANCHOR, TEARDOWN_MUTANT, audit_teardown_leak_mutant)
        print("MUTATIONS all_6_pristine_mutated_restored=ok", file=log, flush=True)
    return {"mutations": log_rel}
