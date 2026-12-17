"""Audit Batch.lean proofs and run keyed Lean/Odin/Python differential vectors."""
from hashlib import sha256
from random import Random
import re
import sys

from check_traces import ROOT, BATCH, RAVEN, require, run

SEED = 20261216
MAX_SLOTS = 16
MAX_AXIS = 16384
U64 = (1 << 64) - 1
LO, HI = -(1 << 63), (1 << 63) - 1

THEOREMS = (
    "batch_closed_rejected",
    "batch_count_bounds",
    "batch_frame_precedence",
    "batch_target_extent_precedence",
    "batch_prepare_ok_iff_eligible",
    "batch_first_failure_precedence",
    "batch_duplicate_slot_rejected",
    "batch_all_hidden_noop",
    "batch_encoder_rollback",
    "batch_commit_transition_and_conservation",
    "batch_pipeline_binds_exact",
    "batch_rejection_preserves_state",
)

# ---- Independent Python reference oracle (big integers, no Odin code shared) ----

def py_draw_fail_status(f):
    return {0: 0, 1: 4, 2: 14, 3: 19, 4: 20, 5: 18}.get(f, 4)


def py_plan_region(tw, th, d, c, ori):
    if tw < 1 or tw > MAX_AXIS or th < 1 or th > MAX_AXIS:
        return (19, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    if ori > 7:
        return (4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    dx, dy, dw, dh = d
    cx, cy, cw, ch = c
    if dw <= 0 or dh <= 0 or cw < 0 or ch < 0:
        return (6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    if dx + dw > HI or dy + dh > HI or cx + cw > HI or cy + ch > HI:
        return (8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    lx = max(0, dx, cx)
    ly = max(0, dy, cy)
    hx = min(tw, dx + dw, cx + cw)
    hy = min(th, dy + dh, cy + ch)
    if hx <= lx or hy <= ly:
        return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    xf = (1, lx - dx, dw)
    xr = (-1, dx + dw - lx - 1, dw)
    yf = (2, ly - dy, dh)
    yr = (-2, dy + dh - ly - 1, dh)
    mapping = {
        0: (xf, yf), 1: (yf, xr), 2: (xr, yr), 3: (yr, xf),
        4: (xr, yf), 5: (yr, xr), 6: (xf, yr), 7: (yf, xf),
    }
    u, v = mapping[ori]
    return (0, 1, lx, ly, hx - lx, hy - ly, *u, *v)


def py_eval_line(line):
    cols = line.split("\t")
    owner, cap, ff, tw, th, ef, n_layers = map(int, cols[:7])
    slots = [list(map(int, cols[7 + 3 * i:10 + 3 * i])) for i in range(MAX_SLOTS)]
    layers = [tuple(map(int, cols[55 + 14 * i:69 + 14 * i])) for i in range(n_layers)]

    # prepare_batch
    req_status = 0
    entries = []
    vis_count = 0
    binds = 0
    if owner == 0:
        req_status = 2
    elif cap < 1 or cap > MAX_SLOTS or n_layers == 0 or n_layers > cap or n_layers > MAX_SLOTS:
        req_status = 4
    elif ff != 0:
        req_status = py_draw_fail_status(ff)
    elif tw < 1 or tw > MAX_AXIS or th < 1 or th > MAX_AXIS:
        req_status = 19
    else:
        seen = set()
        last_alpha = None
        for l in layers:
            to, tg, ts, alpha, dx, dy, dw, dh, cx, cy, cw, ch, ori, sf = l
            if to != owner:
                req_status = 1
                break
            if ts >= cap or tg == 0 or tg != slots[ts][1]:
                req_status = 16
                break
            if slots[ts][0] == 0:
                req_status = 17
                break
            if slots[ts][0] != 1:
                req_status = 18
                break
            if ts in seen:
                req_status = 17
                break
            if alpha > 1:
                req_status = 4
                break
            if sf != 0:
                req_status = py_draw_fail_status(sf)
                break
            plan = py_plan_region(tw, th, (dx, dy, dw, dh), (cx, cy, cw, ch), ori)
            if plan[0] != 0:
                req_status = plan[0]
                break
            seen.add(ts)
            entries.append((ts, alpha, plan))
            if plan[1] == 1:
                vis_count += 1
                if last_alpha != alpha:
                    binds += 1
                    last_alpha = alpha

    if req_status != 0:
        req_count, vis_count, binds, entries = 0, 0, 0, []
    else:
        req_count = len(entries)

    # finish_batch
    post_slots = [sl[:] for sl in slots]
    res_vis = [0] * req_count
    if req_status != 0:
        res_status, encoded, cmd_acq = req_status, 0, 0
    elif vis_count == 0:
        res_status, encoded, cmd_acq = 0, 0, 0
    elif ef != 0:
        res_status, encoded, cmd_acq = py_draw_fail_status(ef), 0, 0
    else:
        res_status = 0
        encoded = 0
        for i, (ts, _, plan) in enumerate(entries):
            if plan[1] == 1:
                post_slots[ts][0] = 2
                res_vis[i] = 1
                encoded += 1
        cmd_acq = encoded

    out = [req_status, req_count, vis_count, binds, res_status, encoded, cmd_acq]
    for sl in post_slots:
        out.extend(sl)
    for i, (ts, _, plan) in enumerate(entries):
        out.extend([res_vis[i], ts, *plan])
    return line + "\t|\t" + "\t".join(map(str, out))


# ---- Deterministic TSV key generator (design.md §5.2) ----

def make_slots(cap, ready_n=None, overrides=None):
    if ready_n is None:
        ready_n = cap
    slots = []
    for i in range(MAX_SLOTS):
        if i < ready_n and i < cap:
            slots.append((1, i + 1, 1 if i % 2 == 0 else 2))
        else:
            slots.append((0, 0, 0))
    if overrides:
        for idx, val in overrides.items():
            slots[idx] = val
    return slots


def fmt_key(owner, cap, ff, tw, th, ef, slots, layers):
    row = [owner, cap, ff, tw, th, ef, len(layers)]
    for ph, gen, pa in slots:
        row.extend((ph, gen, pa))
    for l in layers:
        row.extend(l)
    return "\t".join(map(str, row))


def v_layer(owner, slot, gen=None, alpha=0, dest=(0, 0, 8, 8), clip=(0, 0, 8, 8), ori=0, sf=0):
    if gen is None:
        gen = slot + 1
    return (owner, gen, slot, alpha, *dest, *clip, ori, sf)


def h_layer(owner, slot, gen=None, alpha=0, ori=0, sf=0):
    return v_layer(owner, slot, gen=gen, alpha=alpha, dest=(0, 0, 8, 8), clip=(8, 0, 4, 4), ori=ori, sf=sf)


def generate_keys():
    cases = set()
    add = cases.add

    # 1. Closed pool (various counts, frame_fails, target extents)
    s0 = make_slots(0, 0)
    add(fmt_key(0, 0, 0, 8, 8, 0, s0, []))
    add(fmt_key(0, 0, 2, 0, 0, 4, s0, [v_layer(1, 0)]))
    add(fmt_key(0, 4, 0, 8, 8, 0, make_slots(4), [v_layer(0, 0)]))

    # 2. Capacities 1, 2, 4, 8, 16 and counts 0, 1, 2, 3, 4, 8, 16, cap+1, 17
    for cap in (1, 2, 4, 8, 16):
        sl = make_slots(cap)
        add(fmt_key(1, cap, 0, 16, 16, 0, sl, []))
        for cnt in (1, 2, 3, 4, 8, 16, cap + 1):
            if cnt <= 17:
                ls = [v_layer(1, i % cap, gen=(i % cap) + 1, alpha=i % 2, ori=i % 8) for i in range(cnt)]
                add(fmt_key(1, cap, 0, 16, 16, 0, sl, ls))
    # Explicit 17 layers on cap=16 and invalid cap 0 / 17
    s16 = make_slots(16)
    add(fmt_key(1, 16, 0, 16, 16, 0, s16, [v_layer(1, i % 16) for i in range(17)]))
    add(fmt_key(1, 0, 0, 16, 16, 0, s0, [v_layer(1, 0)]))
    add(fmt_key(1, 17, 0, 16, 16, 0, s16, [v_layer(1, 0)]))

    # 3. Every frame_fail (0..5, 9) x valid/invalid extents x valid/invalid layers
    s4 = make_slots(4)
    for ff in (0, 1, 2, 3, 4, 5, 9):
        for tw, th in ((8, 8), (0, 8), (16385, 8)):
            add(fmt_key(1, 4, ff, tw, th, 0, s4, [v_layer(1, 0)]))
            add(fmt_key(1, 4, ff, tw, th, 0, s4, [v_layer(99, 0, gen=0, alpha=2, dest=(HI, 0, 0, 0), ori=8, sf=2)]))

    # 4. Priority 8 > Priority 9: frame_fail=0, bad tw/th paired with EVERY invalid layer-0 class
    s_mix = make_slots(4, overrides={1: (2, 2, 1), 2: (0, 3, 0)})
    bad_l0s = [
        v_layer(99, 0),                                         # Owner
        v_layer(1, 0, gen=0),                                   # Stale gen=0
        v_layer(1, 0, gen=99),                                  # Stale mismatch
        v_layer(1, 4, gen=1),                                   # Stale slot>=cap
        v_layer(1, 2, gen=3),                                   # Vacant Duplicate
        v_layer(1, 1, gen=2),                                   # Bound Phase
        v_layer(1, 0, alpha=2),                                 # Invalid alpha
        v_layer(1, 0, sf=2),                                    # Source Device
        v_layer(1, 0, sf=3),                                    # Source Target
        v_layer(1, 0, ori=8),                                   # Invalid orient
        v_layer(1, 0, dest=(0, 0, 0, 4)),                       # Invalid dims
        v_layer(1, 0, dest=(HI, 0, 1, 1)),                      # Overflow
    ]
    for tw, th in ((0, 8), (8, 0), (16385, 8), (8, 16385), (U64, 1), (1, U64)):
        for bl in bad_l0s:
            add(fmt_key(1, 4, 0, tw, th, 0, s_mix, [bl]))

    # 5. Multi-layer alpha patterns & hidden-interleaved elision
    s5 = make_slots(5)
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, i, alpha=0) for i in range(4)]))
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, i, alpha=1) for i in range(4)]))
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, i, alpha=i % 2) for i in range(4)]))
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, 0, alpha=0), v_layer(1, 1, alpha=0), v_layer(1, 2, alpha=1), v_layer(1, 3, alpha=1), v_layer(1, 4, alpha=0)]))
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, 0, alpha=0), h_layer(1, 1, alpha=1), v_layer(1, 2, alpha=0)]))
    add(fmt_key(1, 5, 0, 8, 8, 0, s5, [v_layer(1, 0, alpha=0), h_layer(1, 1, alpha=0), v_layer(1, 2, alpha=1)]))

    # 6. All-hidden batches with enc_fail in {0, 4, 2}
    for ef in (0, 4, 2):
        add(fmt_key(1, 4, 0, 8, 8, ef, s4, [h_layer(1, 0, alpha=0), h_layer(1, 1, alpha=1)]))

    # 7. Duplicates: adjacent, non-adjacent, vis+vis, hid+vis, vis+hid, hid+hid
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [v_layer(1, 0), v_layer(1, 0)]))
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [h_layer(1, 0), v_layer(1, 0)]))
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [v_layer(1, 0), h_layer(1, 0)]))
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [h_layer(1, 0), h_layer(1, 0)]))
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [h_layer(1, 0), v_layer(1, 1), v_layer(1, 0)]))
    add(fmt_key(1, 4, 0, 8, 8, 0, s4, [v_layer(1, 0), h_layer(1, 1), h_layer(1, 0)]))

    # 8. Every per-layer rejection at first (0), middle (1), and last (2) index + simultaneous faults
    s_rej = make_slots(6, overrides={3: (2, 4, 1), 4: (3, 5, 2), 5: (0, 6, 0)})
    rej_layers = [
        v_layer(2, 2, gen=3),                                           # Owner
        v_layer(1, 6, gen=1),                                           # Stale slot>=cap
        v_layer(1, 2, gen=0),                                           # Stale gen=0
        v_layer(1, 2, gen=2),                                           # Stale gen-1
        v_layer(1, 2, gen=4),                                           # Stale gen+1
        v_layer(1, 2, gen=U64),                                         # Stale U64
        v_layer(1, 5, gen=6),                                           # Vacant Duplicate
        v_layer(1, 3, gen=4),                                           # Bound Phase
        v_layer(1, 4, gen=5),                                           # In_Flight Phase
        v_layer(1, 2, gen=3, alpha=2),                                  # Invalid alpha 2
        v_layer(1, 2, gen=3, alpha=255),                                # Invalid alpha 255
        v_layer(1, 2, gen=3, sf=2),                                     # Source Device
        v_layer(1, 2, gen=3, sf=3),                                     # Source Target
        v_layer(1, 2, gen=3, ori=8),                                    # Invalid orient 8
        v_layer(1, 2, gen=3, ori=255),                                  # Invalid orient 255
        v_layer(1, 2, gen=3, dest=(0, 0, 0, 4)),                        # dw <= 0
        v_layer(1, 2, gen=3, dest=(0, 0, 4, -1)),                       # dh <= 0
        v_layer(1, 2, gen=3, clip=(0, 0, -1, 4)),                       # cw < 0
        v_layer(1, 2, gen=3, clip=(0, 0, 4, -2)),                       # ch < 0
        v_layer(1, 2, gen=3, dest=(HI, 0, 1, 1)),                       # dest x overflow
        v_layer(1, 2, gen=3, clip=(0, HI, 1, 1)),                       # clip y overflow
        # Simultaneous faults locking exact precedence
        v_layer(99, 2, gen=0, alpha=2, dest=(HI, 0, 0, 0), ori=8, sf=2),
        v_layer(1, 2, gen=3, alpha=2, dest=(HI, 0, 0, 0), ori=8, sf=2),
        v_layer(1, 2, gen=3, alpha=0, dest=(HI, 0, 0, 0), ori=8, sf=3),
        v_layer(1, 2, gen=3, alpha=0, dest=(HI, 0, 0, 0), ori=8, sf=0),
        v_layer(1, 2, gen=3, alpha=0, dest=(HI, 0, 0, 1), ori=0, sf=0),
    ]
    for rl in rej_layers:
        add(fmt_key(1, 6, 0, 8, 8, 0, s_rej, [rl, v_layer(1, 0), v_layer(1, 1)]))
        add(fmt_key(1, 6, 0, 8, 8, 0, s_rej, [v_layer(1, 0), rl, v_layer(1, 1)]))
        add(fmt_key(1, 6, 0, 8, 8, 0, s_rej, [v_layer(1, 0), v_layer(1, 1), rl]))

    # 9. All 8 orientations, touching edges, negative origins, 1x1 & 16384x16384 targets, encoder rollback
    s8 = make_slots(8)
    add(fmt_key(1, 8, 0, 16, 16, 0, s8, [
        v_layer(1, i, alpha=i % 2, dest=(-2 + i, -1 + i, 7, 5), clip=(0, 0, 16, 16), ori=i)
        for i in range(8)
    ]))
    add(fmt_key(1, 4, 0, 1, 1, 0, s4, [v_layer(1, 0, dest=(0, 0, 1, 1), clip=(0, 0, 1, 1), ori=7)]))
    add(fmt_key(1, 4, 0, MAX_AXIS, MAX_AXIS, 0, s4, [
        v_layer(1, 0, dest=(-100, -100, MAX_AXIS + 200, MAX_AXIS + 200), clip=(0, 0, MAX_AXIS, MAX_AXIS), ori=5),
        v_layer(1, 1, dest=(MAX_AXIS, 0, 10, 10), clip=(0, 0, MAX_AXIS, MAX_AXIS), ori=0),  # touching edge
    ]))
    for ef in (4, 2):
        add(fmt_key(1, 4, 0, 8, 8, ef, s4, [v_layer(1, 0, alpha=0), v_layer(1, 1, alpha=1)]))
    # Max u64 owner & generation
    s_u64 = make_slots(2, overrides={0: (1, U64, 1), 1: (1, U64 - 1, 2)})
    add(fmt_key(U64, 2, 0, 8, 8, 0, s_u64, [v_layer(U64, 0, gen=U64), v_layer(U64, 1, gen=U64 - 1)]))

    # 10. Fixed-seed randomized multi-layer vectors
    rng = Random(SEED)
    for _ in range(320):
        cap = rng.choice((1, 2, 4, 8, 16))
        owner = rng.choice((1, 2, 7))
        sl = []
        for i in range(MAX_SLOTS):
            if i < cap:
                ph = rng.choices((0, 1, 2, 3), weights=(1, 8, 1, 1))[0]
                gen = rng.randint(1, 5) if ph != 0 else rng.randint(0, 2)
                pa = rng.choice((1, 2)) if ph != 0 else 0
                sl.append((ph, gen, pa))
            else:
                sl.append((0, 0, 0))
        n_layers = rng.randint(1, min(cap, 6))
        ff = rng.choices((0, 1, 2, 3, 5), weights=(18, 1, 1, 1, 1))[0]
        ef = rng.choices((0, 4, 2), weights=(14, 1, 1))[0]
        tw = rng.choices((8, 16, 1, MAX_AXIS, 0, MAX_AXIS + 1), weights=(10, 10, 2, 2, 1, 1))[0]
        th = rng.choices((8, 16, 1, MAX_AXIS, 0, MAX_AXIS + 1), weights=(10, 10, 2, 2, 1, 1))[0]
        ls = []
        for _j in range(n_layers):
            slot = rng.randrange(cap)
            t_own = owner if rng.random() > 0.04 else owner + 1
            t_gen = sl[slot][1] if rng.random() > 0.05 else sl[slot][1] + 1
            alpha = rng.choices((0, 1, 2), weights=(10, 10, 1))[0]
            dx = rng.randint(-6, 10)
            dy = rng.randint(-6, 10)
            dw = rng.randint(1, 12) if rng.random() > 0.04 else 0
            dh = rng.randint(1, 12)
            cx = rng.randint(-4, 14)
            cy = rng.randint(-4, 14)
            cw = rng.randint(0, 12) if rng.random() > 0.04 else -1
            ch = rng.randint(0, 12)
            ori = rng.randrange(8) if rng.random() > 0.03 else 8
            sf = rng.choices((0, 2, 3), weights=(20, 1, 1))[0]
            ls.append((t_own, t_gen, slot, alpha, dx, dy, dw, dh, cx, cy, cw, ch, ori, sf))
        add(fmt_key(owner, cap, ff, tw, th, ef, sl, ls))

    return sorted(cases)


CANON_INT = re.compile(r"0|-?[1-9][0-9]*")


def parse_output(text, inputs_set):
    require(text.endswith("\n"), "truncated output (missing trailing newline)")
    result = {}
    for row in text[:-1].split("\n"):
        key, sep, values = row.partition("\t|\t")
        require(sep and key in inputs_set and key not in result, f"duplicate or unknown key: {key[:80]}")
        fields = values.split("\t")
        require(len(fields) >= 55, f"short output width {len(fields)}")
        for idx, val in enumerate(fields):
            require(len(val) <= 20 and CANON_INT.fullmatch(val) is not None,
                    f"noncanonical integer {val!r} at field {idx}")
        req_count = int(fields[1])
        require(0 <= req_count <= MAX_SLOTS and len(fields) == 55 + 14 * req_count,
                f"wrong output width {len(fields)} for req_count={req_count}")
        result[key] = fields
    require(result.keys() == inputs_set, f"missing keys: {len(inputs_set) - len(result)}")
    return result


def compare_outputs(expected, actual, label="actual"):
    require(actual.keys() == expected.keys(), f"{label}: key set changed")
    for key, exp in expected.items():
        got = actual[key]
        for idx, (a, b) in enumerate(zip(exp, got)):
            require(a == b, f"{label} key={key[:60]} field={idx} expected={a} actual={b}")
        require(len(exp) == len(got), f"{label} {key[:60]}: width expected {len(exp)} actual {len(got)}")


def audit_lean_source(src_text, label="Batch.lean"):
    require(not re.search(r"\b(sorry|admit|axiom|native_decide|unsafe|partial|implemented_by|extern|csimp)\b", src_text),
            f"forbidden proof construct in {label}")
    require(not re.search(r"\bset_option\s+(?:linter\.|warningAsError\b)", src_text),
            f"linter or warning suppression in {label}")


def audit_lean_axioms(out):
    for name in THEOREMS:
        full = f"Gekko.PixelBuffer.Batch.{name}"
        matches = list(re.finditer(
            rf"'{re.escape(full)}'\s+(?:does not depend on any axioms|depends on axioms:\s*\[([^\]]*)\])",
            out,
        ))
        require(len(matches) == 1, f"expected 1 axiom report for {full}, got {len(matches)}")
        m = matches[0]
        axioms = {tok.strip() for tok in re.split(r",\s*", m[1].strip()) if tok.strip()} if m[1] else set()
        require(axioms <= {"propext", "Classical.choice", "Quot.sound"},
                f"unapproved axioms for {full}: {axioms}")


def prove_lean(work, log):
    lean = run(log, ["mise", "where", "github:leanprover/lean4"]).strip() + "/bin/lean"
    ver = run(log, [lean, "--version"])
    require("version 4." in ver, f"unexpected Lean version: {ver}")
    lean_file = (BATCH / "Batch.lean").relative_to(ROOT)
    src_text = (ROOT / lean_file).read_text()
    audit_lean_source(src_text, lean_file)
    lean_sha = sha256((ROOT / lean_file).read_bytes()).hexdigest()
    print(f"source={lean_file} sha256={lean_sha}", file=log)

    prove_out = run(log, ["env", f"RAVEN_TOOL_LEAN={lean}", RAVEN, "lean", "prove", lean_file])
    require(f"axiom audit ok: {lean_file} " in prove_out, "missing Raven axiom audit confirmation")

    run(log, [lean, "-DwarningAsError=true", "-o", work / "Batch.olean", lean_file])
    audit_file = work / "Audit.lean"
    audit_file.write_text(
        "import Batch\n"
        + "".join(f"#print axioms Gekko.PixelBuffer.Batch.{name}\n" for name in THEOREMS)
    )
    cmd = ["env", f"LEAN_PATH={work}", lean, "-DwarningAsError=true"]
    out = run(log, [*cmd, audit_file])
    audit_lean_axioms(out)
    print(f"audited {len(THEOREMS)} named theorems", file=log, flush=True)
    return lean, lean_sha


def run_vectors(work, log, lean, lean_sha):
    keys = generate_keys()
    inputs_set = set(keys)
    require(len(keys) == len(inputs_set) and len(keys) >= 450, f"unexpected key count {len(keys)}")
    table = work / "keys.tsv"
    table.write_text("".join(k + "\n" for k in keys))
    digest = sha256(table.read_bytes()).hexdigest()
    print(f"seed={SEED} rows={len(keys)} keys_sha256={digest}", file=log, flush=True)

    # Independent Python oracle
    py_text = "".join(py_eval_line(k) + "\n" for k in keys)
    (work / "python.tsv").write_text(py_text)
    py_parsed = parse_output(py_text, inputs_set)
    print("python", len(py_parsed), sha256(py_text.encode()).hexdigest(), file=log, flush=True)

    # Verify Batch.lean SHA-256 identical before running --run
    lean_file = (BATCH / "Batch.lean").relative_to(ROOT)
    require(sha256((ROOT / lean_file).read_bytes()).hexdigest() == lean_sha, "Batch.lean changed before --run")

    lean_text = run(log, [lean, "--run", lean_file, table])
    require(sha256(table.read_bytes()).hexdigest() == digest, "keys.tsv changed after lean --run")
    (work / "lean.tsv").write_text(lean_text)
    lean_parsed = parse_output(lean_text, inputs_set)
    compare_outputs(py_parsed, lean_parsed, "lean-vs-python")
    print("lean", len(lean_parsed), sha256(lean_text.encode()).hexdigest(), file=log, flush=True)

    for mode in ("debug", "speed"):
        exe = work / f"vectors-{mode}"
        run(log, ["mise", "exec", "--", "odin", "build", BATCH / "vectors",
                  "-vet", "-strict-style", "-warnings-as-errors",
                  "-debug" if mode == "debug" else "-o:speed", f"-out:{exe}"])
        odin_text = run(log, [exe, table])
        require(sha256(table.read_bytes()).hexdigest() == digest, f"keys.tsv changed after vectors-{mode}")
        (work / f"odin-{mode}.tsv").write_text(odin_text)
        odin_parsed = parse_output(odin_text, inputs_set)
        compare_outputs(lean_parsed, odin_parsed, f"odin-{mode}-vs-lean")
        compare_outputs(py_parsed, odin_parsed, f"odin-{mode}-vs-python")
        print(f"odin-{mode}", len(odin_parsed), sha256(odin_text.encode()).hexdigest(), file=log, flush=True)


def check_vectors(evidence):
    work = evidence / "vectors"
    work.mkdir()
    with (evidence / "lean.log").open("x") as log:
        lean, lean_sha = prove_lean(work, log)
    with (evidence / "vectors.log").open("x") as log:
        run_vectors(work, log, lean, lean_sha)
    return {"lean": "lean.log", "vectors": "vectors.log"}
