"""Audited Lean 4 proofs and differential Lean/Odin/Python vector verification."""
from hashlib import sha256
from random import Random
import re

from check_common import OPT, RAVEN, ROOT, require, run, run_ex

SEED = 20261216
U64 = (1 << 64) - 1
MAX_AXIS = 16384
COPY_PITCH_LIMIT = 65536
COPY_IDLE_MAX_BYTES = 64 * 1024 * 1024
TWENTY_GIB = 20 * 1024 * 1024 * 1024

LEAN_NS = "Gekko.PixelBuffer.Optimization"
THEOREMS = (
    "plan_invalid_none",
    "plan_linear_bounds",
    "plan_row_safety",
    "plan_contiguous_equiv",
    "plan_fallback_total",
    "prepare_progress",
    "step_preserves_well_formed",
    "no_live_overwrite_or_evict",
    "conservation_and_rollback",
    "trace_preservation",
)
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}

CANON_UINT = re.compile(r"0|[1-9][0-9]*")


def strip_lean_comments(source):
    """Strip Lean 4 nested block comments (/- ... -/) and line comments (-- ...)."""
    out = []
    i = 0
    n = len(source)
    depth = 0
    while i < n:
        if depth > 0:
            if i + 1 < n and source[i:i + 2] == "/-":
                depth += 1
                i += 2
            elif i + 1 < n and source[i:i + 2] == "-/":
                depth -= 1
                i += 2
                out.append(" ")
            else:
                if source[i] == "\n":
                    out.append("\n")
                i += 1
        elif i + 1 < n and source[i:i + 2] == "/-":
            depth = 1
            i += 2
        elif i + 1 < n and source[i:i + 2] == "--":
            while i < n and source[i] != "\n":
                i += 1
        else:
            out.append(source[i])
            i += 1
    return "".join(out)


def audit_lean_source_and_axioms(source, raven_output, axiom_output):
    """Fail-closed audit of Staging.lean source, Raven prove output, and #print axioms output."""
    code_only = strip_lean_comments(source)
    require(
        not re.search(r"\b(?:sorry|admit|axiom|native_decide)\b", code_only),
        "Staging.lean contains forbidden sorry/admit/axiom/native_decide",
    )
    declared = set(re.findall(r"^theorem\s+(\w+)", code_only, re.M))
    missing_decl = [name for name in THEOREMS if name not in declared]
    require(not missing_decl, f"Staging.lean missing theorems: {missing_decl}")
    m = re.search(
        r"^axiom audit ok: (?:.*/)?pixel_buffer/optimization/Staging\.lean "
        r"\(\d+ declarations, (\d+) theorems, only propext/Classical\.choice/Quot\.sound\)$",
        raven_output,
        re.M,
    )
    require(m and int(m.group(1)) >= len(THEOREMS), "missing or incomplete Raven Lean axiom audit")
    require(
        not re.search(r"sorryAx|Lean\.ofReduceBool|Lean\.trustCompiler", axiom_output),
        "forbidden axiom found in #print axioms output",
    )
    for name in THEOREMS:
        fq = f"{LEAN_NS}.{name}"
        match = re.search(
            rf"'{re.escape(fq)}' (?:does not depend on any axioms|depends on axioms: \[([^\]]*)\])",
            axiom_output,
        )
        require(match is not None, f"missing #print axioms entry for {fq}")
        if match.group(1):
            axioms = {tok.strip() for tok in match.group(1).split(",") if tok.strip()}
            require(axioms <= ALLOWED_AXIOMS, f"unapproved axioms for {fq}: {sorted(axioms)}")


def proofs(work, log):
    """Verify Staging.lean via Raven lean prove, strict warnings-as-errors compile, and #print axioms."""
    lean_bin = run(log, ["mise", "where", "github:leanprover/lean4"]).strip() + "/bin/lean"
    ver = run(log, [lean_bin, "--version"])
    require("version 4.36.0," in ver, f"expected Lean 4.36.0, got {ver.strip()}")

    src = OPT / "Staging.lean"
    rel = src.relative_to(ROOT)
    source_text = src.read_text()

    raven_out = run(log, [RAVEN, "lean", "prove", rel], env={"RAVEN_TOOL_LEAN": lean_bin})
    olean = work / "Staging.olean"
    run(log, [lean_bin, "-DwarningAsError=true", "-o", olean, rel])

    audit_file = work / "Audit.lean"
    audit_file.write_text(
        "import Staging\n"
        + "".join(f"#print axioms {LEAN_NS}.{name}\n" for name in THEOREMS)
    )
    axiom_out = run(
        log,
        [lean_bin, "-DwarningAsError=true", audit_file],
        env={"LEAN_PATH": str(work)},
    )
    audit_lean_source_and_axioms(source_text, raven_out, axiom_out)
    print(f"audited {len(THEOREMS)} named theorems in {rel}", file=log, flush=True)
    return lean_bin


# ---- independent Python big-integer oracle for plan_copy_staging ----

def plan_oracle(k):
    """Independent re-derivation of plan_copy_staging from design.md Section 4.2."""
    w, h, src_pitch, unified, linear_align, max_buffer_len, force_tiled = k
    if w < 1 or w > MAX_AXIS or h < 1 or h > MAX_AXIS:
        return (0, 0, 0, 0, 0, 0, 0)
    row = 4 * w
    if src_pitch < row or src_pitch > COPY_PITCH_LIMIT or (src_pitch % 4) != 0:
        return (0, 0, 0, 0, 0, 0, 0)
    align_ok = (
        4 <= linear_align <= COPY_PITCH_LIMIT
        and (linear_align & (linear_align - 1)) == 0
    )
    if force_tiled == 0 and unified != 0 and align_ok:
        dst_pitch = ((row + linear_align - 1) // linear_align) * linear_align
        backing = dst_pitch * h
        if row <= dst_pitch <= COPY_PITCH_LIMIT and backing <= max_buffer_len:
            contig = 1 if (src_pitch == row and dst_pitch == row) else 0
            return (1, w, h, row, dst_pitch, backing, contig)
    return (2, w, h, row, row, row * h, 0)


# ---- key generation ----

EMPTY_E = (0, 0, 0, 0, 0, 0, 0, 0, 0)


def _plan_tuple(w, h, kind=1, dst_pitch=None, contig=0):
    row = 4 * w
    dp = row if dst_pitch is None else dst_pitch
    return (kind, w, h, row, dp, dp * h, contig)


def _entry(phase, kind, w, h, dp, owner_slot=0, owner_gen=0, seq=0):
    if phase == 0:
        return EMPTY_E
    return (phase, kind, w, h, dp, dp * h, owner_slot, owner_gen, seq)


def _state_from_entries(cap, entries, next_seq=0, hw_e=None, hw_b=None):
    es = list(entries) + [EMPTY_E] * (3 - len(entries))
    in_use = sum(1 for i in range(min(cap, 3)) if es[i][0] == 2)
    idle = sum(1 for i in range(min(cap, 3)) if es[i][0] == 1)
    idle_b = sum(es[i][5] for i in range(min(cap, 3)) if es[i][0] == 1)
    live_b = sum(es[i][5] for i in range(min(cap, 3)) if es[i][0] != 0)
    he = max(in_use + idle, hw_e if hw_e is not None else in_use + idle)
    hb = max(live_b, hw_b if hw_b is not None else live_b)
    return (cap, next_seq, in_use, idle, idle_b, live_b, he, hb), es[:3]


def _srow(op, cap_arg=0, plan=(0, 0, 0, 0, 0, 0, 0), prep_in=(0, 0, 0),
          slot=0, gen=1, alloc_fresh=0, inv_reused=0, entry_idx=0,
          state=(0, 0, 0, 0, 0, 0, 0, 0), entries=(EMPTY_E, EMPTY_E, EMPTY_E)):
    cells = [op, cap_arg, *plan, *prep_in, slot, gen, alloc_fresh, inv_reused, entry_idx, *state]
    for i in range(3):
        cells.extend(entries[i])
    return ("S", [int(x) for x in cells])


def gen_keys(seed=SEED):
    """Generate deduplicated input-only P and S TSV key rows covering every design.md axis."""
    rng = Random(seed)
    raw = []

    axes = (0, 1, 2, 3, 5, 7, 1920, 1080, 16383, 16384, 16385)
    aligns = (0, 1, 2, 3, 4, 8, 12, 16, 64, 256, 4096, 65536, 65537)

    # 1. P keys: systematic boundary cross-products + invalid-input axes.
    # 1a. Full w x h x pitch boundary matrix (invalid and valid geometries).
    for w in axes:
        row = 4 * w
        pitches = {max(0, row - 1), row, row + 3, row + 4, row + 64, 65536, 65540}
        for h in (0, 1, 2, 5, 1080, 16384, 16385):
            for sp in sorted(pitches):
                raw.append(("P", [w, h, sp, 1, 16, TWENTY_GIB, 0]))
                raw.append(("P", [w, h, sp, 1, 16, TWENTY_GIB, 1]))
                raw.append(("P", [w, h, sp, 0, 16, TWENTY_GIB, 0]))

    # 1b. Alignment & max_buffer_len boundaries across representative valid widths/heights.
    for w, h in ((1, 1), (2, 2), (3, 2), (5, 3), (7, 5), (1920, 1080), (1080, 1920), (16383, 1), (16384, 1), (16384, 16384)):
        row = 4 * w
        for align in aligns:
            for sp in (row, min(COPY_PITCH_LIMIT, row + 4), min(COPY_PITCH_LIMIT, row + 64)):
                dp = ((row + align - 1) // align) * align if align > 0 else row
                backing = dp * h
                buf_lens = {0, max(0, backing - 1), backing, backing + 1, TWENTY_GIB}
                for bl in sorted(buf_lens):
                    for uni, ft in ((1, 0), (0, 0), (1, 1)):
                        raw.append(("P", [w, h, sp, uni, align, bl, ft]))

    # 1c. Extreme u64 & padded-contiguous edge cases (including mutation 2 anchor: w=7, h=5, src_pitch=32, dst_pitch=32).
    raw.extend([
        ("P", [7, 5, 32, 1, 16, TWENTY_GIB, 0]),     # src_pitch == dst_pitch == 32 > row 28 (contiguous MUST be 0)
        ("P", [5, 3, 32, 1, 16, TWENTY_GIB, 0]),     # src_pitch == 32, dst_pitch == 32 > row 20
        ("P", [3, 2, 16, 1, 16, TWENTY_GIB, 0]),     # src_pitch == dst_pitch == 16 > row 12
        ("P", [7, 5, 28, 1, 16, TWENTY_GIB, 0]),     # src_pitch == row 28 < dst_pitch 32
        ("P", [1920, 1080, 7680, 1, 16, TWENTY_GIB, 0]),  # tight 1080p contiguous == 1
        ("P", [1920, 1080, 7744, 1, 16, TWENTY_GIB, 0]),  # padded 1080p contiguous == 0
        ("P", [U64, 1, 4, 1, 16, TWENTY_GIB, 0]),
        ("P", [1, U64, 4, 1, 16, TWENTY_GIB, 0]),
        ("P", [1, 1, U64, 1, 16, TWENTY_GIB, 0]),
        ("P", [1, 1, 4, 1, U64, TWENTY_GIB, 0]),
        ("P", [1, 1, 4, 1, 16, U64, 0]),
    ])

    # 2. S keys: staging state machine across capacity in {0, 1, 2, 3, 17} and all ops 0..8.
    p_1080 = _plan_tuple(1920, 1080, 1, 7680, 1)
    p_720 = _plan_tuple(1280, 720, 1, 5120, 1)
    p_7x5_lin = _plan_tuple(7, 5, 1, 32, 0)
    p_7x5_tld = _plan_tuple(7, 5, 2, 28, 0)
    p_4k = _plan_tuple(3840, 2160, 1, 15360, 1)
    p_64m = _plan_tuple(4096, 4096, 1, 16384, 1)      # exact 64 MiB
    p_80m = _plan_tuple(5120, 4096, 1, 20480, 1)      # 80 MiB > 64 MiB
    p_invalid_zero = (0, 0, 0, 0, 0, 0, 0)
    p_invalid_tiled_contig = (2, 7, 5, 28, 28, 140, 1)
    p_invalid_pitch = (1, 7, 5, 28, 29, 145, 0)

    e_1080_idle_1 = _entry(1, 1, 1920, 1080, 7680, seq=1)
    e_1080_idle_5 = _entry(1, 1, 1920, 1080, 7680, seq=5)
    e_1080_idle_5b = _entry(1, 1, 1920, 1080, 7680, seq=5)
    e_720_idle_2 = _entry(1, 1, 1280, 720, 5120, seq=2)
    e_720_idle_2b = _entry(1, 1, 1280, 720, 5120, seq=2)
    e_7x5_lin_idle = _entry(1, 1, 7, 5, 32, seq=3)
    e_7x5_tld_idle = _entry(1, 2, 7, 5, 28, seq=4)
    e_1080_use_s0 = _entry(2, 1, 1920, 1080, 7680, owner_slot=0, owner_gen=1)
    e_1080_use_s1 = _entry(2, 1, 1920, 1080, 7680, owner_slot=1, owner_gen=2)
    e_1080_use_s2 = _entry(2, 1, 1920, 1080, 7680, owner_slot=2, owner_gen=3)
    e_4k_idle_1 = _entry(1, 1, 3840, 2160, 15360, seq=1)
    e_4k_idle_2 = _entry(1, 1, 3840, 2160, 15360, seq=2)
    e_4k_idle_eq = _entry(1, 1, 3840, 2160, 15360, seq=2)
    e_64m_use_s2 = _entry(2, 1, 4096, 4096, 16384, owner_slot=2, owner_gen=7)
    e_64m_use_s0 = _entry(2, 1, 4096, 4096, 16384, owner_slot=0, owner_gen=9)
    e_80m_use_s0 = _entry(2, 1, 5120, 4096, 20480, owner_slot=0, owner_gen=4)
    e_64m_idle_10 = _entry(1, 1, 4096, 4096, 16384, seq=10)

    # op=0: open
    for cap_arg in (0, 1, 2, 3, 16, 17, 100):
        raw.append(_srow(0, cap_arg=cap_arg))
        st, es = _state_from_entries(2, [e_1080_idle_1, e_720_idle_2], next_seq=9)
        raw.append(_srow(0, cap_arg=cap_arg, state=st, entries=es))

    # op=1: prepare across capacity {0,1,2,3,17}, MRU/LRU tie-breaks, empty, all-in-use, invalid plan
    prep_states = [
        _state_from_entries(0, []),
        _state_from_entries(17, []),
        _state_from_entries(1, [EMPTY_E]),
        _state_from_entries(1, [e_1080_idle_1]),
        _state_from_entries(1, [e_720_idle_2]),
        _state_from_entries(1, [e_1080_use_s0]),
        _state_from_entries(2, [EMPTY_E, EMPTY_E]),
        _state_from_entries(2, [e_1080_idle_1, e_1080_idle_5]),          # MRU chooses idx 1
        _state_from_entries(2, [e_1080_idle_5, e_1080_idle_5b]),         # equal seq MRU tie -> idx 0
        _state_from_entries(2, [e_720_idle_2, e_720_idle_2b]),           # equal seq LRU tie -> idx 0
        _state_from_entries(2, [e_1080_idle_5, e_720_idle_2]),           # LRU chooses idx 1
        _state_from_entries(2, [e_1080_use_s0, EMPTY_E]),                # Empty idx 1
        _state_from_entries(2, [e_1080_use_s0, e_1080_use_s1]),          # all In_Use -> Unavailable
        _state_from_entries(3, [e_1080_use_s0, e_1080_idle_1, e_1080_idle_5]),  # MRU hit idx 2
        _state_from_entries(3, [e_7x5_lin_idle, e_7x5_tld_idle, EMPTY_E]),      # Linear vs Tiled hit
        _state_from_entries(3, [e_1080_idle_5, e_720_idle_2, e_7x5_lin_idle]),  # LRU evict idx 1
        _state_from_entries(3, [e_1080_use_s0, e_1080_use_s1, e_1080_use_s2]),  # Unavailable
    ]
    for st, es in prep_states:
        for plan in (p_1080, p_720, p_7x5_lin, p_7x5_tld, p_4k, p_invalid_zero, p_invalid_tiled_contig, p_invalid_pitch):
            raw.append(_srow(1, plan=plan, state=st, entries=es))

    # op=2: evict_for_miss (valid + out-of-domain)
    st_ev, es_ev = _state_from_entries(3, [e_1080_idle_5, e_720_idle_2, e_1080_use_s0], next_seq=5)
    for mode in (0, 1, 2, 3):
        for idx in (0, 1, 2, 3):
            raw.append(_srow(2, prep_in=(mode, idx, 0), state=st_ev, entries=es_ev))
    raw.append(_srow(2, prep_in=(3, 0, 0), state=_state_from_entries(0, [])[0]))

    # op=3: commit (valid Hit / Alloc_Empty / post-evict Alloc_Evict + all out-of-domain no-ops)
    st_c1, es_c1 = _state_from_entries(3, [EMPTY_E, e_1080_idle_1, e_1080_use_s0], next_seq=5)
    for mode in (0, 1, 2, 3):
        for idx in (0, 1, 2, 3):
            for slot in (0, 1, 3):
                for gen in (0, 1):
                    for plan in (p_1080, p_720, p_invalid_zero):
                        raw.append(_srow(3, plan=plan, prep_in=(mode, idx, 0), slot=slot, gen=gen, state=st_c1, entries=es_c1))
    # Hit with mismatched backing_bytes (corrupt pre-state -> rejected no-op)
    bad_e = (1, 1, 1920, 1080, 7680, 1234, 0, 0, 1)
    st_bad, es_bad = _state_from_entries(2, [bad_e, EMPTY_E])
    raw.append(_srow(3, plan=p_1080, prep_in=(1, 0, 0), slot=0, gen=1, state=st_bad, entries=es_bad))

    # op=4: abort (allocated_fresh, invalid_reused, neither, both-true, wrong phase/mode, invalid plan)
    st_ab, es_ab = _state_from_entries(3, [EMPTY_E, e_1080_idle_1, e_1080_use_s0], next_seq=4)
    for mode in (0, 1, 2, 3):
        for idx in (0, 1, 2, 3):
            for af, ir in ((0, 0), (1, 0), (0, 1), (1, 1)):
                for plan in (p_1080, p_invalid_zero):
                    raw.append(_srow(4, plan=plan, prep_in=(mode, idx, 0), alloc_fresh=af, inv_reused=ir, state=st_ab, entries=es_ab))

    # op=5: retire (0-victim park, 1-victim evict, 2-victim 64 MiB evict, oversize 80 MiB, U64 next_seq, tie-break, OOD)
    retire_cases = [
        # 0-victim park
        (_state_from_entries(2, [e_1080_use_s0, EMPTY_E], next_seq=0), 0, 0, 1),
        # U64 saturation on next_seq
        (_state_from_entries(2, [e_1080_use_s0, EMPTY_E], next_seq=U64), 0, 0, 1),
        (_state_from_entries(2, [e_1080_use_s0, EMPTY_E], next_seq=U64 - 1), 0, 0, 1),
        # 1-victim budget evict (64 MiB idle + retiring 1080p -> evicts 64 MiB)
        (_state_from_entries(2, [e_64m_idle_10, e_1080_use_s1], next_seq=10), 1, 1, 2),
        # 2-victim LRU evict at capacity=3: retiring exact 64 MiB with two 4K idle entries -> release_mask == 3!
        (_state_from_entries(3, [e_4k_idle_1, e_4k_idle_2, e_64m_use_s2], next_seq=2), 2, 2, 7),
        # 2-victim LRU evict at capacity=3 with entry 0 retiring -> release_mask == 6 (bits 1 and 2)!
        (_state_from_entries(3, [e_64m_use_s0, e_4k_idle_1, e_4k_idle_eq], next_seq=2), 0, 0, 9),
        # Equal-seq tie break during 1-victim budget evict (two 4K idle with seq=2, retiring 1080p -> evicts idx 0!)
        (_state_from_entries(3, [e_4k_idle_2, e_4k_idle_eq, e_1080_use_s2], next_seq=2), 2, 2, 3),
        # Oversize 80 MiB immediate release (parked=0, released=1, evicted=0, release_mask=1)
        (_state_from_entries(3, [e_80m_use_s0, e_4k_idle_1, e_4k_idle_2], next_seq=2), 0, 0, 4),
        # Out-of-domain: wrong slot, wrong gen, gen=0, phase!=In_Use, idx>=cap, cap=0
        (_state_from_entries(2, [e_1080_use_s0, e_1080_idle_1], next_seq=5), 0, 1, 1),
        (_state_from_entries(2, [e_1080_use_s0, e_1080_idle_1], next_seq=5), 0, 0, 99),
        (_state_from_entries(2, [e_1080_use_s0, e_1080_idle_1], next_seq=5), 0, 0, 0),
        (_state_from_entries(2, [e_1080_use_s0, e_1080_idle_1], next_seq=5), 1, 0, 1),
        (_state_from_entries(2, [e_1080_use_s0, e_1080_idle_1], next_seq=5), 2, 0, 1),
        (_state_from_entries(0, []), 0, 0, 1),
    ]
    for (st, es), eidx, sl, g in retire_cases:
        raw.append(_srow(5, entry_idx=eidx, slot=sl, gen=g, state=st, entries=es))

    # op=6: close across all 8 bitmask patterns of Idle entries + in_use!=0 OOD + cap=0 + cap=17
    for mask in range(8):
        es = [
            e_1080_idle_1 if (mask & 1) else EMPTY_E,
            e_720_idle_2 if (mask & 2) else EMPTY_E,
            e_7x5_lin_idle if (mask & 4) else EMPTY_E,
        ]
        st, es3 = _state_from_entries(3, es, next_seq=12)
        raw.append(_srow(6, state=st, entries=es3))
    st_busy, es_busy = _state_from_entries(3, [e_1080_use_s0, e_720_idle_2, EMPTY_E], next_seq=4)
    raw.append(_srow(6, state=st_busy, entries=es_busy))
    raw.append(_srow(6, state=_state_from_entries(0, [])[0]))
    raw.append(_srow(6, state=_state_from_entries(17, [])[0]))

    # op=7 (prepare_evict_commit) & op=8 (prepare_evict_abort_fresh)
    for op in (7, 8):
        for st, es in (
            _state_from_entries(2, [EMPTY_E, EMPTY_E]),
            _state_from_entries(2, [e_1080_idle_1, EMPTY_E]),
            _state_from_entries(2, [e_1080_idle_5, e_720_idle_2]),
            _state_from_entries(2, [e_1080_use_s0, e_720_idle_2]),
            _state_from_entries(2, [e_1080_use_s0, e_1080_use_s1]),
            _state_from_entries(3, [e_1080_idle_5, e_720_idle_2, e_7x5_lin_idle]),
        ):
            for plan in (p_1080, p_7x5_tld, p_4k, p_invalid_zero):
                raw.append(_srow(op, plan=plan, slot=1, gen=5, state=st, entries=es))

    # Seeded random S pre-states across capacity in {0, 1, 2, 3}
    plans_pool = (p_1080, p_720, p_7x5_lin, p_7x5_tld, p_4k, p_64m, p_80m, p_invalid_zero)
    for _ in range(500):
        cap = rng.choice([0, 1, 2, 3])
        es = [EMPTY_E, EMPTY_E, EMPTY_E]
        used_slots = set()
        for i in range(cap):
            ph = rng.choice([0, 1, 2])
            if ph == 0:
                es[i] = EMPTY_E
            elif ph == 1:
                p = rng.choice([p_1080, p_720, p_7x5_lin, p_7x5_tld, p_4k])
                es[i] = _entry(1, p[0], p[1], p[2], p[4], seq=rng.choice([0, 1, 2, 5, U64]))
            else:
                avail = [s for s in range(cap) if s not in used_slots]
                if not avail:
                    es[i] = EMPTY_E
                else:
                    sl = rng.choice(avail)
                    used_slots.add(sl)
                    p = rng.choice([p_1080, p_720, p_4k, p_64m, p_80m])
                    es[i] = _entry(2, p[0], p[1], p[2], p[4], owner_slot=sl, owner_gen=rng.choice([1, 2, 7]))
        st, es3 = _state_from_entries(cap, es, next_seq=rng.choice([0, 3, U64 - 1, U64]))
        op = rng.randrange(9)
        raw.append(_srow(
            op,
            cap_arg=rng.choice([0, 1, 2, 3, 17]),
            plan=rng.choice(plans_pool),
            prep_in=(rng.randrange(4), rng.randrange(4), 0),
            slot=rng.randrange(4),
            gen=rng.choice([0, 1, 2, 7]),
            alloc_fresh=rng.randrange(2),
            inv_reused=rng.randrange(2),
            entry_idx=rng.randrange(4),
            state=st,
            entries=es3,
        ))

    # Deduplicate preserving order.
    seen = set()
    unique = []
    for tag, cells in raw:
        key = (tag, tuple(cells))
        if key not in seen:
            seen.add(key)
            unique.append((tag, cells))
    return unique


def format_keys(rows):
    return "".join("\t".join([tag] + [str(c) for c in cells]) + "\n" for tag, cells in rows)


def parse_vector_output(text, expected_rows):
    """Strictly parse and validate canonical TSV output against expected input keys."""
    require(text.endswith("\n"), "vector output truncated (missing trailing LF)")
    lines = text[:-1].split("\n")
    require(len(lines) == len(expected_rows), f"row count mismatch: got {len(lines)} want {len(expected_rows)}")
    parsed = {}
    for i, (line, (want_tag, want_key)) in enumerate(zip(lines, expected_rows)):
        parts = line.split("\t")
        tag = parts[0]
        require(tag == want_tag, f"row {i}: tag {tag!r} != {want_tag!r}")
        if tag == "P":
            require(len(parts) == 1 + 7 + 7, f"row {i}: wrong P width {len(parts)}")
            klen = 7
        else:
            require(len(parts) == 1 + 52 + 46, f"row {i}: wrong S width {len(parts)}")
            klen = 52
        nums = []
        for j, tok in enumerate(parts[1:]):
            require(len(tok) <= 20 and CANON_UINT.fullmatch(tok) is not None,
                    f"row {i} col {j+1}: noncanonical uint {tok!r}")
            v = int(tok)
            require(0 <= v <= U64, f"row {i} col {j+1}: out of u64 range")
            nums.append(v)
        require(nums[:klen] == want_key, f"row {i}: key columns mutated")
        key_id = (tag, tuple(want_key))
        require(key_id not in parsed, f"row {i}: duplicate key")
        parsed[key_id] = nums[klen:]
    return parsed


def compare_outputs(expected_rows, ref_map, cand_map, ref_name="lean", cand_name="odin"):
    """Compare two parsed vector maps and raise an exact first-divergence error on mismatch."""
    require(len(ref_map) == len(cand_map) == len(expected_rows), "vector map size mismatch")
    for i, (tag, key) in enumerate(expected_rows):
        kid = (tag, tuple(key))
        a = ref_map[kid]
        b = cand_map[kid]
        if a != b:
            for col, (av, bv) in enumerate(zip(a, b)):
                if av != bv:
                    raise ValueError(
                        f"row {i} ({tag} key={key[:7]}) out_col={col}: "
                        f"{ref_name}={av} != {cand_name}={bv}"
                    )


def audit_vector_coverage(expected_rows, parsed):
    """Verify P rows match independent Python big-int oracle and all S/P outcome classes are covered."""
    p_kinds = set()
    p_contig = set()
    p_padded_linear = False
    s_ops = set()
    prep_modes = set()
    release_masks = set()
    saw_two_victim = False
    saw_oversize = False
    saw_u64_sat = False
    saw_abort_fresh = False
    saw_abort_invalid = False
    saw_ood_noop = False

    for i, (tag, key) in enumerate(expected_rows):
        out = parsed[(tag, tuple(key))]
        if tag == "P":
            want = list(plan_oracle(key))
            require(out == want, f"P row {i} key={key}: oracle {want} != output {out}")
            p_kinds.add(out[0])
            if out[0] == 1:
                p_contig.add(out[6])
                if key[2] == out[4] and out[4] > out[3]:
                    p_padded_linear = True
        else:
            op = key[0]
            s_ops.add(op)
            prep_out = out[0:3]
            fx_out = out[3:11]
            st_in = key[17:25]
            st_out = out[11:19]
            if op in (1, 7, 8):
                prep_modes.add(prep_out[0])
            mask = fx_out[7]
            release_masks.add(mask)
            if op == 5 and fx_out[3] >= 2:
                saw_two_victim = True
            if op == 5 and fx_out[1] == 1 and fx_out[3] == 0 and fx_out[4] == 0:
                saw_oversize = True
            if op == 5 and st_in[1] == U64 and st_out[1] == U64 and fx_out[4] == 1:
                saw_u64_sat = True
            if op == 4 and fx_out[0] == 1 and fx_out[1] == 1 and mask == 0:
                saw_abort_fresh = True
            if op == 4 and fx_out[0] == 0 and fx_out[1] == 1 and mask != 0:
                saw_abort_invalid = True
            if op in (2, 3, 4, 5, 6) and fx_out == [0] * 8 and st_out == st_in:
                saw_ood_noop = True

    require(p_kinds == {0, 1, 2}, f"P vectors missing kinds: {p_kinds}")
    require(p_contig == {0, 1}, f"P linear vectors missing contiguous coverage: {p_contig}")
    require(p_padded_linear, "P vectors missing padded src_pitch==dst_pitch>row case")
    require(s_ops == set(range(9)), f"S vectors missing ops: {set(range(9)) - s_ops}")
    require(prep_modes == {0, 1, 2, 3}, f"S vectors missing prep modes: {prep_modes}")
    require({0, 1, 2, 3, 4, 6, 7} <= release_masks, f"S vectors missing release_mask patterns: {sorted(release_masks)}")
    require(saw_two_victim, "S vectors missing 2-victim retire eviction")
    require(saw_oversize, "S vectors missing oversize immediate release")
    require(saw_u64_sat, "S vectors missing u64 next_seq saturation")
    require(saw_abort_fresh, "S vectors missing allocated_fresh abort")
    require(saw_abort_invalid, "S vectors missing invalid_reused abort")
    require(saw_ood_noop, "S vectors missing out-of-domain no-op")


def vector_decode_controls(work, exe, log):
    """Negative controls: malformed key files must exit 3 on the vector binary."""
    bad_inputs = {
        "empty": "",
        "unknown-tag": "X\t1\t2\n",
        "bad-arity": "P\t1\t2\t3\n",
        "leading-zero": "P\t01\t1\t4\t1\t16\t100\t0\n",
        "negative": "P\t-1\t1\t4\t1\t16\t100\t0\n",
    }
    for name, content in bad_inputs.items():
        path = work / f"{exe.name}-{name}.tsv"
        path.write_text(content)
        code, out = run_ex(log, [exe, "--keys", path], expected=(3,))
        require(code == 3 and "vector decode error" in out, f"decode control {name} failed unexpectedly: {out}")


def run_vectors(work, log, lean_bin):
    rows = gen_keys(SEED)
    p_count = sum(1 for tag, _ in rows if tag == "P")
    s_count = sum(1 for tag, _ in rows if tag == "S")
    keys_path = work / "keys.tsv"
    keys_path.write_text(format_keys(rows))
    key_sha = sha256(keys_path.read_bytes()).hexdigest()
    print(f"seed={SEED} total={len(rows)} P={p_count} S={s_count} sha256={key_sha}", file=log, flush=True)

    lean_text = run(log, [lean_bin, "--run", OPT / "Staging.lean", keys_path], timeout=1800)
    require(sha256(keys_path.read_bytes()).hexdigest() == key_sha, "keys.tsv modified during lean --run")
    (work / "lean.tsv").write_text(lean_text)
    lean_map = parse_vector_output(lean_text, rows)
    audit_vector_coverage(rows, lean_map)

    for mode in ("debug", "speed"):
        exe = work / f"vectors-{mode}"
        run(
            log,
            [
                "mise", "exec", "--", "odin", "build", OPT / "vectors",
                "-collection:gekko=.", "-vet", "-strict-style", "-warnings-as-errors",
                "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}",
            ],
        )
        odin_text = run(log, [exe, "--keys", keys_path])
        require(sha256(keys_path.read_bytes()).hexdigest() == key_sha, f"keys.tsv modified during {mode}")
        (work / f"{mode}.tsv").write_text(odin_text)
        odin_map = parse_vector_output(odin_text, rows)
        compare_outputs(rows, lean_map, odin_map, "lean", mode)
        vector_decode_controls(work, exe, log)
        print(f"{mode} rows={len(odin_map)} sha256={sha256(odin_text.encode()).hexdigest()}", file=log, flush=True)


def check_vectors(evidence):
    work = evidence / "vectors"
    work.mkdir()
    with (work / "lean.log").open("x") as log:
        lean_bin = proofs(work, log)
    with (work / "vectors.log").open("x") as log:
        run_vectors(work, log, lean_bin)
    return {"lean": "vectors/lean.log", "vectors": "vectors/vectors.log"}
