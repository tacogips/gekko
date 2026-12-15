"""Independent reference oracle for the Gekko layout package (standard library only).

Nothing here imports the Odin sources, the Lean definitions, the Odin tree builders or recorded
actual outputs. Everything is evaluated directly from dimensions and constants:

  * water-filling by exact rational arithmetic (fractions.Fraction): repeatedly remove the active
    children whose capacity is at most the remaining budget times weight over the active weight,
    then take differences of floored cumulative exact shares in source order;
  * a recursive generic tree layout (a different traversal from the production index loops);
  * the Emaki and Bukko formulas straight from the frozen references' constants, in integer ticks
    (1/256 point) for the quantized inputs, and in floats for the raw divergence report;
  * the expected rows of the Lean manifest.

check.py imports this module, writes case files, runs the Odin programs and compares.
"""

import json
import math
from fractions import Fraction

TICK = 256
LIMIT = 1 << 32
PIXEL = 1 << 24


class Rng:
    """Deterministic xorshift32 so seeds are reportable."""

    def __init__(self, seed):
        self.s = seed & 0xFFFFFFFF or 1

    def next(self):
        s = self.s
        s ^= (s << 13) & 0xFFFFFFFF
        s ^= s >> 17
        s ^= (s << 5) & 0xFFFFFFFF
        self.s = s & 0xFFFFFFFF
        return self.s

    def below(self, n):
        return self.next() % n

    def chance(self, num, den):
        return self.below(den) < num


def quantize(v):
    """Nearest tick, ties toward +infinity, of an exact binary64 value."""
    x = Fraction(v) * TICK
    return math.floor(x + Fraction(1, 2))


def snap(scale, t):
    return (scale * t + 128) // 256


# ---- water filling -----------------------------------------------------------------------------


def waterfill(children, gap, inner):
    """children: list of (base, cap, weight) in ticks. Returns the share of each child."""
    n = len(children)
    total_base = sum(c[0] for c in children) + (gap * (n - 1) if n else 0)
    caps = [c[1] if c[2] > 0 else 0 for c in children]
    sumcap = sum(caps)
    free = max(0, inner - total_base)
    spend = min(free, sumcap)
    if spend == 0:
        return [0] * n, "zero"
    if spend == sumcap:
        return caps[:], "all"
    active = [i for i, c in enumerate(children) if c[2] > 0 and caps[i] > 0]
    budget = Fraction(spend)
    saturated = set()
    ties = False
    while True:
        weight = sum(children[i][2] for i in active if i not in saturated)
        if weight == 0:
            break
        level = budget / weight
        hit = [i for i in active if i not in saturated and caps[i] <= level * children[i][2]]
        if not hit:
            break
        if len({Fraction(caps[i], children[i][2]) for i in hit}) < len(hit):
            ties = True
        for i in hit:
            budget -= caps[i]
            saturated.add(i)
    weight = sum(children[i][2] for i in active if i not in saturated)
    exact = []
    for i in range(n):
        if i in saturated:
            exact.append(Fraction(caps[i]))
        elif i in active and weight:
            exact.append(budget * children[i][2] / weight)
        else:
            exact.append(Fraction(0))
    shares, cum, prev = [], Fraction(0), 0
    for e in exact:
        cum += e
        f = math.floor(cum)
        shares.append(f - prev)
        prev = f
    kind = "partial-sat" if saturated else "partial"
    if ties:
        kind = "partial-tie"
    return shares, kind


# ---- Lean manifest -----------------------------------------------------------------------------


def lean_cases():
    """Ordered manifest rows as (kind, [ints]). Ids are the list positions."""
    rows = []
    # fit: exhaustive small domain, then boundary witnesses
    for n in range(1, 4):
        for gap in (0, 1, 2):
            for inner in range(0, 9):
                for wrap in (0, 1):
                    for code in range(4 ** n):
                        bases = [(code // 4 ** k) % 4 for k in range(n)]
                        rows.append(("fit", [wrap, gap, inner, n] + bases))
    rows.append(("fit", [1, 256, 2560, 2, 1024, 1280]))  # 4 and 5 points, gap 1, exact fit
    rows.append(("fit", [1, 256, 2559, 2, 1024, 1280]))  # one tick short: wraps
    rows.append(("fit", [1, 0, 0, 3, 0, 0, 0]))  # zero-size children never wrap
    rows.append(("fit", [1, 0, 5, 3, 9, 1, 1]))  # oversized first child, no empty line
    rows.append(("fit", [1, 3, 1 << 31, 3, 1 << 30, 1 << 30, 1]))
    rows.append(("fit", [0, 7, 3, 3, 40, 40, 40]))
    # grow: exhaustive for one and two children, sampled for three, plus witnesses
    unb = lambda base: LIMIT - base
    for n in (1, 2):
        space = [(b, c, w) for b in (0, 2) for c in (0, 1, 3, "u") for w in (0, 1, 2, 5)]
        count = len(space) ** n
        for code in range(count):
            ch, rest = [], code
            for _ in range(n):
                b, c, w = space[rest % len(space)]
                rest //= len(space)
                ch.append((b, unb(b) if c == "u" else c, w))
            for gap in (0, 1):
                for inner in (0, 3, 7, 12, 40):
                    flat = [v for c in ch for v in c]
                    rows.append(("grow", [gap, inner, n] + flat))
    rng = Rng(20260101)
    space3 = [(b, c, w) for b in (0, 2) for c in (0, 1, 3, 9, "u") for w in (0, 1, 2, 3, 5, 255)]
    for _ in range(3000):
        ch = []
        for _ in range(3):
            b, c, w = space3[rng.below(len(space3))]
            ch.append((b, unb(b) if c == "u" else c, w))
        flat = [v for c in ch for v in c]
        rows.append(("grow", [rng.below(3), rng.below(60), 3] + flat))
    for t in (14, 15, 16):  # [100, 200] against capacities [1000, 10]
        rows.append(("grow", [0, t, 2, 0, 1000, 100, 0, 10, 200]))
    rows.append(("grow", [0, 100, 3, 0, 10, 1, 0, 20, 2, 0, 1000, 1]))  # duplicate breakpoints
    rows.append(("grow", [0, 70, 3, 0, 10, 1, 0, 20, 2, 0, 1000, 1]))
    rows.append(("grow", [0, 1, 3, 0, unb(0), 1, 0, unb(0), 1, 0, unb(0), 1]))  # one tick, three equals
    rows.append(("grow", [0, 2, 3, 0, unb(0), 1, 0, unb(0), 1, 0, unb(0), 1]))
    rows.append(("grow", [0, 12, 2, 2, unb(2), 1, 2, unb(2), 3]))  # 4, 8
    rows.append(("grow", [0, 12, 2, 2, unb(2), 1, 2, 3, 3]))  # 7, 5
    rows.append(("grow", [0, 3, 2, 2, unb(2), 1, 2, unb(2), 3]))  # shortage
    rows.append(("grow", [0, 1 << 32, 2, 0, unb(0), 255, 0, unb(0), 254]))  # level on the grid scale
    rows.append(("grow", [0, (1 << 32) - 1, 3, 1, 1 << 20, 255, 7, 1 << 31, 1, 0, unb(0), 3]))
    rows.append(("grow", [0, 65536, 2, 0, 65536, 1, 0, 65536, 1]))  # exact grid breakpoint
    rows.append(("grow", [0, 65537, 2, 0, 65536, 1, 0, 65537, 1]))
    rows.append(("grow", [0, 131072, 3, 0, 65536, 1, 0, 131072, 2, 0, 5, 3]))
    # snap
    widths = (0, 1, 2, 63, 64, 65, 127, 128, 129, 255, 256, 257, 383, 384, 385, 511, 512)
    for scale in (1, 2):
        for left in range(-140, 141):
            for width in widths:
                rows.append(("snap", [scale, left, width]))
    for left, width in ((-LIMIT, 0), (-LIMIT, 1), (0, LIMIT), (LIMIT, 0), (-LIMIT, LIMIT)):
        rows.append(("snap", [1, left, width]))
    for left, width in ((-(1 << 31), 0), (1 << 31, 0), (-(1 << 31), 1 << 31), (1 << 31, 1)):
        rows.append(("snap", [2, left, width]))
    # align
    for mode in range(4):
        for inner in range(0, 10):
            for size in range(0, 10):
                rows.append(("align", [mode, inner, size]))
    rows.append(("align", [1, LIMIT, 1]))
    rows.append(("align", [2, LIMIT, 0]))
    rows.append(("align", [3, 12345, 678]))
    return rows


def manifest_text(rows):
    return "".join(f"{i} {kind} {' '.join(str(v) for v in ints)}\n" for i, (kind, ints) in enumerate(rows))


def canon(row):
    return json.dumps(row, separators=(",", ":"))


def lean_expected(i, kind, a):
    base = {"v": 1, "id": i, "kind": kind}
    if kind == "fit":
        wrap, gap, inner, n = a[0], a[1], a[2], a[3]
        bases = a[4:4 + n]
        lines, xs, line, count, used, cursor = [], [], 0, 0, 0, 0
        for b in bases:
            if wrap and count > 0 and used + gap + b > inner:
                line += 1
                count, used, cursor = 0, 0, 0
            used = b if count == 0 else used + gap + b
            count += 1
            lines.append(line)
            xs.append(cursor)
            cursor += b + gap
        return canon({**base, "lines": lines, "x": xs}), None
    if kind == "grow":
        gap, inner, n = a[0], a[1], a[2]
        ch = [(a[3 + 3 * k], a[4 + 3 * k], a[5 + 3 * k]) for k in range(n)]
        shares, cls = waterfill(ch, gap, inner)
        return canon({**base, "shares": shares}), cls
    if kind == "snap":
        scale, left, width = a
        s0 = snap(scale, left)
        return canon({**base, "start": s0, "span": snap(scale, left + width) - s0}), None
    if kind == "align":
        mode, inner, size = a
        if mode == 3:
            return canon({**base, "off": 0, "w": inner}), None
        slack = max(0, inner - size)
        off = slack // 2 if mode == 1 else slack if mode == 2 else 0
        return canon({**base, "off": off, "w": size}), None
    raise ValueError(kind)


# ---- generic trees -----------------------------------------------------------------------------

KIND_LEAF, KIND_ROW, KIND_COL = 0, 1, 2


def rule(mode=0, intr=0, expl=0, mn=0, mx=0, has_max=False):
    return {"mode": mode, "intr": intr, "expl": expl, "min": mn, "max": mx, "has": has_max}


def clampr(v, r):
    if r["has"]:
        v = min(v, r["max"])
    return max(v, r["min"])


def gen_rule(rng, leaf, main_auto_needed):
    explicit = (not main_auto_needed) and rng.chance(1, 4)
    r = rule()
    if leaf:
        r["intr"] = rng.below(40) * TICK + rng.below(4) * 64 * rng.below(2)
    if explicit:
        r["mode"] = 1
        r["expl"] = rng.below(50) * TICK + rng.below(3) * 64
    if rng.chance(1, 5):
        r["min"] = rng.below(20) * TICK
    if rng.chance(1, 5):
        r["has"] = True
        r["max"] = r["min"] + rng.below(30) * TICK
    return r


def gen_generic(rng, ident):
    n = 2 + rng.below(13)
    primary = rng.below(2)
    nodes = []
    root_kind = KIND_ROW if rng.chance(1, 2) else KIND_COL
    root_main = 0 if root_kind == KIND_ROW else 1
    root = {
        "kind": root_kind, "parent": -1, "x": rule(), "y": rule(),
        "ins": [rng.below(4) * 64 for _ in range(4)], "gap": rng.below(3) * 128,
        "wrap": 1 if root_main == primary and rng.chance(1, 2) else 0, "align": rng.below(4), "grow": 0,
    }
    nodes.append(root)
    for i in range(1, n):
        while True:
            p = rng.below(i)
            if nodes[p]["kind"] != KIND_LEAF:
                break
        pmain = 0 if nodes[p]["kind"] == KIND_ROW else 1
        leaf = rng.chance(3, 5)
        kind = KIND_LEAF if leaf else (KIND_ROW if rng.chance(1, 2) else KIND_COL)
        grow = rng.below(4) if rng.chance(1, 3) else 0
        rules = [gen_rule(rng, leaf, grow > 0 and pmain == a) for a in (0, 1)]
        if grow > 0 and rules[pmain]["mode"] != 0:
            grow = 0
        main = 0 if kind == KIND_ROW else 1
        nd = {
            "kind": kind, "parent": p, "x": rules[0], "y": rules[1],
            "ins": [0, 0, 0, 0], "gap": 0, "wrap": 0, "align": 0, "grow": grow,
        }
        if not leaf:
            nd["ins"] = [rng.below(3) * 128 for _ in range(4)]
            nd["gap"] = rng.below(4) * 64
            nd["wrap"] = 1 if main == primary and rng.chance(1, 2) else 0
            nd["align"] = rng.below(4)
        nodes.append(nd)
    scale = 1 + rng.below(2)
    vp = [(-rng.below(3) * 77 if rng.chance(1, 3) else rng.below(5) * 33), rng.below(3) * 51,
          rng.below(120) * TICK + rng.below(4) * 64, rng.below(120) * TICK + rng.below(4) * 64]
    return {"k": "generic", "id": ident, "primary": primary, "scale": scale, "vp": vp, "nodes": nodes}


def generic_json(case):
    """The case with every length in points (exact binary64), as the Odin consumer reads it."""
    def pts(t):
        return t / TICK

    def rj(r):
        return [r["mode"], pts(r["intr"]), pts(r["expl"]), pts(r["min"]), pts(r["max"]), 1 if r["has"] else 0]

    nodes = [{
        "kind": n["kind"], "parent": n["parent"], "x": rj(n["x"]), "y": rj(n["y"]),
        "ins": [pts(v) for v in n["ins"]], "gap": pts(n["gap"]), "wrap": n["wrap"], "align": n["align"],
        "grow": n["grow"],
    } for n in case["nodes"]]
    return {"k": "generic", "id": case["id"], "primary": case["primary"], "scale": case["scale"],
            "vp": [pts(v) for v in case["vp"]], "nodes": nodes}


def ref_generic(case):
    """Recursive reference layout in ticks. Returns [[mw,mh,L,T,W,H,line,pl,pt,pw,ph]...]."""
    nodes, scale = case["nodes"], case["scale"]
    n = len(nodes)
    P = case["primary"]
    Q = 1 - P
    kids = [[] for _ in range(n)]
    for i in range(1, n):
        kids[nodes[i]["parent"]].append(i)
    pref = [[0, 0] for _ in range(n)]
    pos = [[0, 0] for _ in range(n)]
    size = [[0, 0] for _ in range(n)]
    line = [0] * n
    lines_of = {}

    def main(i):
        return 0 if nodes[i]["kind"] == KIND_ROW else 1

    def rl(i, a):
        return nodes[i]["x"] if a == 0 else nodes[i]["y"]

    def ins(i, a):
        v = nodes[i]["ins"]
        return (v[0], v[2]) if a == 0 else (v[1], v[3])

    def measure(i, a):
        for c in kids[i]:
            measure(c, a)
        nd, r = nodes[i], rl(i, a)
        if nd["kind"] == KIND_LEAF:
            pref[i][a] = clampr(r["expl"] if r["mode"] else r["intr"], r)
            return
        gap = nd["gap"]
        cs = [pref[c][a] for c in kids[i]]
        if main(i) == a:
            content = sum(cs) + (gap * (len(cs) - 1) if cs else 0)
        elif a == P:
            content = max(cs, default=0)
        else:
            ls = lines_of.get(i, [])
            maxima = [max(pref[c][a] for c in ln) for ln in ls]
            content = sum(maxima) + (gap * (len(maxima) - 1) if maxima else 0)
        if r["mode"]:
            pref[i][a] = clampr(r["expl"], r)
        else:
            lead, trail = ins(i, a)
            pref[i][a] = clampr(content + lead + trail, r)

    def cross(i, c, a, start, avail):
        r = rl(c, a)
        s = pref[c][a]
        al = nodes[i]["align"]
        if al == 3 and r["mode"] == 0:
            s = clampr(avail, r)
        slack = max(0, avail - s)
        off = slack // 2 if al == 1 else slack if al == 2 else 0
        pos[c][a] = start + off
        size[c][a] = s

    def place(i, a):
        nd = nodes[i]
        if nd["kind"] != KIND_LEAF and kids[i]:
            lead, trail = ins(i, a)
            start = pos[i][a] + lead
            inner = max(0, size[i][a] - lead - trail)
            if main(i) == a:
                wrap = nd["wrap"] and a == P
                lines, cur = [], []
                used = 0
                for c in kids[i]:
                    b = pref[c][a]
                    if wrap and cur and used + nd["gap"] + b > inner:
                        lines.append(cur)
                        cur, used = [], 0
                    used = b if not cur else used + nd["gap"] + b
                    cur.append(c)
                lines.append(cur)
                for ln_no, ln in enumerate(lines):
                    chs = []
                    for c in ln:
                        r = rl(c, a)
                        g = nodes[c]["grow"]
                        limit = r["max"] if r["has"] else LIMIT
                        chs.append((pref[c][a], max(0, limit - pref[c][a]) if g > 0 else 0, g))
                    shares, _ = waterfill(chs, nd["gap"], inner)
                    x = start
                    for k, c in enumerate(ln):
                        pos[c][a] = x
                        size[c][a] = chs[k][0] + shares[k]
                        x += size[c][a] + nd["gap"]
                        if a == P:
                            line[c] = ln_no
                if a == P:
                    lines_of[i] = lines
            elif a == P:
                for c in kids[i]:
                    cross(i, c, a, start, inner)
            else:
                if nd["wrap"]:
                    top = start
                    for k, ln in enumerate(lines_of[i]):
                        h = max(pref[c][a] for c in ln)
                        for c in ln:
                            cross(i, c, a, top, h)
                        top += h + nd["gap"]
                else:
                    for c in kids[i]:
                        cross(i, c, a, start, inner)
        for c in kids[i]:
            place(c, a)

    vp = case["vp"]
    pos[0] = [vp[0], vp[1]]
    size[0] = [vp[2], vp[3]]
    measure(0, P)
    place(0, P)
    measure(0, Q)
    place(0, Q)
    out = []
    for i in range(n):
        px = []
        for a in (0, 1):
            s0 = snap(scale, pos[i][a])
            s1 = snap(scale, pos[i][a] + size[i][a])
            px += [s0, s1 - s0]
        out.append([pref[i][0], pref[i][1], pos[i][0], pos[i][1], size[i][0], size[i][1], line[i],
                    px[0], px[2], px[1], px[3]])
    return out


# ---- Emaki -------------------------------------------------------------------------------------

EM_WIDTHS = [56] * 6 + [74] * 3 + [68] * 4 + [54] * 3


def emaki_raw_valid(w, h):
    return all(isinstance(v, (int, float)) and math.isfinite(v) and 0 < v <= 1.0e7 for v in (w, h))


def emaki_ref_ticks(Wt, Ht):
    """The reference formulas in integer ticks."""
    M, G, CH, SH = 8 * TICK, 6 * TICK, 30 * TICK, 24 * TICK
    x, y, rows = M, M, 1
    cells = []
    for cw in EM_WIDTHS:
        cw *= TICK
        if x > M and x + cw > Wt - M:
            x = M
            y += CH + G
            rows += 1
        cells.append([x, y, cw, CH, 1 if x + cw <= Wt else 0])
        x += cw + G
    status_y = y + CH + G
    status = [M, status_y, max(Wt - 2 * M, 0), SH]
    toolbar_h = status_y + SH + M
    canvas_h = Ht - toolbar_h
    canvas = [0, toolbar_h, Wt, max(canvas_h, 0)]
    return rows, cells, status, toolbar_h, canvas, 1 if (canvas_h > 0 and Wt > 0) else 0


def emaki_expected(case):
    w, h, scale = case["w"], case["h"], case["scale"]
    if not emaki_raw_valid(w, h):
        return {"id": case["id"], "k": "emaki", "raw": 0, "err": -1}
    Wt, Ht = quantize(w), quantize(h)
    # the only reachable layout failure is the pixel bound of the root's far edges
    for t in (Wt, Ht):
        if snap(scale, t) > PIXEL:
            return {"id": case["id"], "k": "emaki", "raw": 1, "err": 19}
    rows, cells, status, toolbar_h, canvas, cv = emaki_ref_ticks(Wt, Ht)

    def px(r):
        x0, y0 = snap(scale, r[0]), snap(scale, r[1])
        return [x0, y0, snap(scale, r[0] + r[2]) - x0, snap(scale, r[1] + r[3]) - y0]

    shots = [px(c[:4]) for c in cells] + [px(status), px(canvas)]
    return {"id": case["id"], "k": "emaki", "raw": 1, "err": 0, "rows": rows, "cells": cells, "status": status,
            "toolbar_h": toolbar_h, "canvas": canvas, "cv": cv, "snap": shots}


def emaki_raw_float_ref(w, h):
    """The unquantized float reference, for the divergence report only."""
    M, G, CH, SH = 8.0, 6.0, 30.0, 24.0
    x, y, rows = M, M, 1
    visible = []
    for cw in EM_WIDTHS:
        if x > M and x + cw > w - M:
            x, y, rows = M, y + CH + G, rows + 1
        visible.append(1 if x + cw <= w else 0)
        x += cw + G
    toolbar_h = y + CH + G + SH + M
    canvas_h = h - toolbar_h
    return {"rows": rows, "toolbar_h": toolbar_h, "canvas_h": max(canvas_h, 0.0),
            "canvas_valid": 1 if (canvas_h > 0 and w > 0) else 0, "visible": visible}


def emaki_quantized_summary(w, h):
    """The same observables from the quantized (tick) reference, for the divergence report."""
    rows, cells, _status, toolbar_h, canvas, cv = emaki_ref_ticks(quantize(w), quantize(h))
    return {"rows": rows, "toolbar_h": toolbar_h / TICK, "canvas_h": canvas[3] / TICK, "canvas_valid": cv,
            "visible": [c[4] for c in cells]}


def emaki_cases():
    cases = []
    ident = [0]

    def add(w, h, scale):
        cases.append({"k": "emaki", "id": ident[0], "w": w, "h": h, "scale": scale})
        ident[0] += 1

    # exact sizes from the design, every cumulative fit threshold and the ticks either side
    thresholds = set()
    x = 8
    # a threshold is a width at which one more control still fits on its row (any row start)
    for start in range(len(EM_WIDTHS)):
        run = 8
        for cw in EM_WIDTHS[start:]:
            thresholds.add(run + cw + 8)
            run += cw + 6
    base_w = {1, 61, 62, 63, 64, 71, 72, 75, 76, 81, 82, 360, 1098, 1100, 1.0e-6, 1 / 512, 1 / 1024, 0.5, 8.0, 16.0}
    for t in sorted(thresholds):
        base_w |= {float(t), t - 1 / 256, t + 1 / 256, t - 0.5, t + 0.5}
        # off-grid widths straddling the threshold: they quantize onto a neighbouring tick, so the
        # raw f64 reference and the quantized geometry may legitimately disagree here
        base_w |= {t - 1 / 512, t - 1 / 1024, t + 1 / 1024, t + 1 / 512, t - 3 / 1024, t + 3 / 1024}
        # visibility threshold (x + w <= W) sits eight points below the fit threshold
        base_w |= {t - 8 - 1 / 512, t - 8 - 1 / 1024, t - 8 + 1 / 1024, t - 8 + 1 / 512}
    for scale in (1, 2):
        for w in sorted(base_w):
            for h in (240, 720):
                add(w, h, scale)
        for w in range(1, 701):
            add(float(w), 240.0, scale)
        for w in (360, 1100):
            r = emaki_ref_ticks(quantize(w), 0)
            tb = r[3] / TICK
            for h in (1, tb - 1, tb - 1 / 256, tb, tb + 1 / 256, tb + 1, tb + 56, 720):
                add(float(w), float(h), scale)
        # raw validation, sub-tick sizes and the pixel boundary
        for w, h in ((0, 240), (-1, 240), (360, 0), (1.0e7 + 1, 240), (360, 1.0e7 + 1), (1.0e-6, 720), (1 / 513, 720),
                     (360, 1 / 512), (360, 1 / 513)):
            add(float(w), float(h), scale)
        for w, h in ((8388608.0, 720.0), (8388608.5, 720.0), (8388607.5, 720.0), (1.0e7, 720.0), (720.0, 8388608.0),
                     (720.0, 8388608.5), (720.0, 1.0e7), (1.0e7, 1.0e7)):
            add(w, h, scale)
    return cases


# ---- Bukko -------------------------------------------------------------------------------------

BK_REGIONS = {"none": 0, "input": 1, "clear": 2, "cards": 3, "list": 4, "toolbar": 5, "body": 6, "preview": 7}


def bukko_raw(w, h):
    if not (isinstance(w, (int, float)) and isinstance(h, (int, float))):
        return None
    if not (math.isfinite(w) and math.isfinite(h)) or not (w >= 1 and h >= 1) or w > (1 << 20) or h > (1 << 20):
        return None
    return math.floor(w), math.floor(h)


def bk_raw_boxes(W, H):
    """Unclipped layout boxes in points, in the order toolbar, input, clear, cards, list, count,
    body, preview. Omitted controls are the zero box. Derived from the reference formulas only."""
    empty = [0, 0, 0, 0]
    compact = W < 480
    fixed = 8 + 4 + 28 + 8 + 2 * 64 + 8
    room = W - fixed
    count_w = 150 if room - 150 - 8 >= 60 else 0
    input_w = room - count_w - 8 if count_w > 0 else room
    inp = clear = cards = lst = count = empty
    x, cy = 8, (44 - 28) // 2
    if input_w >= 60:
        inp = [x, cy, input_w, 28]
        x += input_w + 4
        clear = [x, cy, 28, 28]
        x += 28 + 8
        cards = [x, cy, 64, 28]
        x += 64
        lst = [x, cy, 64, 28]
        x += 64
        if count_w > 0:
            x += 8
            count = [x, cy, count_w, 28]
    ph = 44 if compact else 112
    body_h = max(H - 44 - ph, 0)
    return compact, [[0, 0, W, 44], inp, clear, cards, lst, count, [0, 44, W, body_h], [0, 44 + body_h, W, ph]]


def bk_ref(W, H):
    def clip(r):
        x0, y0 = max(r[0], 0), max(r[1], 0)
        x1, y1 = min(r[0] + r[2], W), min(r[1] + r[3], H)
        if x0 >= x1 or y0 >= y1:
            return [0, 0, 0, 0]
        return [x0, y0, x1 - x0, y1 - y0]

    empty = [0, 0, 0, 0]
    compact, raw = bk_raw_boxes(W, H)
    shown = [clip(r) if r[2] > 0 else empty for r in raw[:6]]
    body = preview = empty
    if H > 44:
        body = raw[6] if raw[6][3] > 0 else empty
        preview = clip(raw[7])
    return compact, shown + [body, preview]


def bk_classify(rects, W, H, x, y):
    if x < 0 or y < 0 or x >= W or y >= H:
        return 0
    toolbar, inp, clear, cards, lst, _count, body, preview = rects

    def inside(r):
        return r[0] <= x < r[0] + r[2] and r[1] <= y < r[1] + r[3]

    for r, code in ((inp, 1), (clear, 2), (cards, 3), (lst, 4), (toolbar, 5), (body, 6), (preview, 7)):
        if inside(r):
            return code
    return 0


def bukko_expected(case):
    w, h = case["w"], case["h"]
    dims = bukko_raw(w, h)
    if dims is None:
        return {"id": case["id"], "k": "bukko", "raw": 0, "err": -1}
    W, H = dims
    scale = case["scale"]
    if snap(scale, W * TICK) > PIXEL or snap(scale, H * TICK) > PIXEL:
        return {"id": case["id"], "k": "bukko", "raw": 1, "err": 19}
    compact, rects = bk_ref(W, H)
    cls = [bk_classify(rects, W, H, math.floor(px), math.floor(py)) for px, py in case["pts"]]
    # unclipped layout boxes in device pixels: every tick is a whole point, so scale * point
    shots = [[scale * v for v in r] for r in bk_raw_boxes(W, H)[1]]
    return {"id": case["id"], "k": "bukko", "raw": 1, "err": 0, "compact": 1 if compact else 0, "rects": rects,
            "cls": cls, "snap": shots}


def bukko_cases():
    cases = []
    ident = [0]

    def add(w, h, scale):
        W = bukko_raw(w, h)
        pts = []
        if W is not None:
            _, rects = bk_ref(*W)
            for r in rects:
                for dx in (-1, 0, 1):
                    for dy in (-1, 0, 1):
                        pts.append([r[0] + dx, r[1] + dy])
                        pts.append([r[0] + r[2] - 1 + dx, r[1] + r[3] - 1 + dy])
                pts.append([r[0] + r[2] // 2, r[1] + r[3] // 2])
            pts += [[W[0] - 1, W[1] - 1], [W[0], W[1] - 1], [-1, 0], [0, -1], [W[0] // 2, 20], [W[0] // 2, 60]]
        cases.append({"k": "bukko", "id": ident[0], "w": w, "h": h, "scale": scale, "pts": pts})
        ident[0] += 1

    heights = (1, 43, 44, 45, 87, 88, 89, 155, 156, 157, 300, 1000)
    widths = (1, 59, 243, 243.999, 244, 245, 401, 401.5, 402, 403, 479, 479.99999, 480, 481, 1000)
    for scale in (1, 2):
        for w in widths:
            for h in heights:
                add(float(w), float(h), scale)
        for w in range(1, 640):
            add(float(w), 300.0, scale)
            add(float(w), 90.0, scale)
        for w, h in ((0.5, 300), (300, 0.5), (0, 300), (-1, 300), (300, -1), ((1 << 20) + 1, 300),
                     (300, (1 << 20) + 1), (1 << 20, 1 << 20), (1 << 20, 300), (300, 1 << 20),
                     ((1 << 20) + 0.5, 300), (1.0e-300, 300)):
            add(float(w), float(h), scale)
    return cases
