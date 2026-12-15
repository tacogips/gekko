// Finite model of the stateful behavior of layout.update (layout/design.md, "Proof and replay
// correspondence"). The Odin replay (layout/replay/main.odin) drives the REAL public update from
// the action columns alone and compares every column below on every row, including init.
//
// Domain. A root Row (primary axis X, optionally wrapping, no insets, Start alignment) with up
// to three leaf children. A child has an intrinsic width `w*` (ticks), a fixed height of 10, 14 or
// 18 points, a grow weight `g*` in 0..3 and no maximum. Lengths are ticks of 1/256 point and the
// replay converts them to exact binary64 points. Origins are zero, so every quantity is
// nonnegative and integer division is floor division.
//
// The model computes the expected geometry independently of the Odin code: lines by the strict
// fit rule, growth shares by prefix differences of the line residual over the weights (capacities
// are 2^32 minus the base and never bind in this domain), sequential origins, line packing for
// the cross axis and signed snapping. Pixel columns hold floor((scale * t + 128) / 256).
//
// Attempted input (`inp`) is separate from the published state (`n`, `pub`) and the last error
// (`err`). `pn` and `pv` record what was published before the step, so that preservation on every
// failed transition is itself a state invariant.
//
// Error codes follow layout.Code: 0 None, 5 Negative_Extent, 10 Work_Capacity, 11 Output_Capacity,
// 16 Leaf_Parent, 19 Precision_Range. Capacities: the publication backing holds 3 results and the
// work slice holds `wcap` entries. `mal` = 1 makes node 2 a child of a leaf (a raw malformed tree).
module model {
  type Cfg = {
    cnt: int, w0: int, w1: int, w2: int, g0: int, g1: int, g2: int,
    gap: int, wrap: int, vw: int, vh: int, scale: int, wcap: int, mal: int
  }
  type Row = { mw: int, mh: int, l: int, t: int, w: int, h: int, line: int, pl: int, pt: int, pw: int, ph: int }
  type Acc = { ls: List[int], cur: int, used: int, k: int }

  var op: str
  var inp: Cfg
  var n: int
  var pub: List[Row]
  var err: int
  var pc: int
  var pn: int
  var pv: List[Row]

  pure def cfg(cnt: int, w0: int, w1: int, w2: int, g0: int, g1: int, g2: int,
               gap: int, wrap: int, vw: int, vh: int, scale: int, wcap: int, mal: int): Cfg =
    { cnt: cnt, w0: w0, w1: w1, w2: w2, g0: g0, g1: g1, g2: g2,
      gap: gap, wrap: wrap, vw: vw, vh: vh, scale: scale, wcap: wcap, mal: mal }

  pure val zeroCfg: Cfg = cfg(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 4, 0)

  pure def imax(a: int, b: int): int = if (a > b) a else b

  pure def ws(c: Cfg): List[int] = [c.w0, c.w1, c.w2].slice(0, c.cnt)
  pure def gs(c: Cfg): List[int] = [c.g0, c.g1, c.g2].slice(0, c.cnt)
  pure def hs(c: Cfg): List[int] = [2560, 3584, 4608].slice(0, c.cnt)

  pure def sn(s: int, t: int): int = (s * t + 128) / 256

  pure def lineStep(c: Cfg, a: Acc, i: int): Acc = {
    val base = ws(c)[i]
    val brk = c.wrap == 1 and a.k > 0 and a.used + c.gap + base > c.vw
    val cur2 = if (brk) a.cur + 1 else a.cur
    val used2 = if (brk) base else if (a.k > 0) a.used + c.gap + base else base
    val k2 = if (brk) 1 else a.k + 1
    { ls: a.ls.append(cur2), cur: cur2, used: used2, k: k2 }
  }

  pure def lines(c: Cfg): List[int] =
    range(0, c.cnt).foldl({ ls: [], cur: 0, used: 0, k: 0 }, (a, i) => lineStep(c, a, i)).ls

  pure def members(c: Cfg, ls: List[int], l: int): List[int] =
    range(0, c.cnt).select(j => ls[j] == l)

  pure def lineUsed(c: Cfg, ls: List[int], l: int): int =
    members(c, ls, l).foldl(0, (s, j) => s + ws(c)[j]) + c.gap * (members(c, ls, l).length() - 1)

  pure def weightSum(c: Cfg, ls: List[int], l: int): int =
    members(c, ls, l).foldl(0, (s, j) => s + gs(c)[j])

  pure def spend(c: Cfg, ls: List[int], l: int): int =
    if (weightSum(c, ls, l) > 0) imax(0, c.vw - lineUsed(c, ls, l)) else 0

  pure def prefW(c: Cfg, ls: List[int], i: int): int =
    range(0, i).select(j => ls[j] == ls[i]).foldl(0, (s, j) => s + gs(c)[j])

  pure def shareOf(c: Cfg, ls: List[int], i: int): int = {
    val w = weightSum(c, ls, ls[i])
    val t = spend(c, ls, ls[i])
    if (gs(c)[i] > 0 and w > 0)
      t * (prefW(c, ls, i) + gs(c)[i]) / w - t * prefW(c, ls, i) / w
    else 0
  }

  pure def sizeOf(c: Cfg, ls: List[int], i: int): int = ws(c)[i] + shareOf(c, ls, i)

  pure def xOf(c: Cfg, ls: List[int], i: int): int =
    range(0, i).select(j => ls[j] == ls[i]).foldl(0, (s, j) => s + sizeOf(c, ls, j) + c.gap)

  pure def lineH(c: Cfg, ls: List[int], l: int): int =
    members(c, ls, l).foldl(0, (s, j) => imax(s, hs(c)[j]))

  pure def yOf(c: Cfg, ls: List[int], i: int): int =
    range(0, ls[i]).foldl(0, (s, l) => s + lineH(c, ls, l) + c.gap)

  pure def lineCount(c: Cfg, ls: List[int]): int =
    if (c.cnt == 0) 0 else ls.foldl(0, (s, l) => imax(s, l)) + 1

  pure def rootRow(c: Cfg, ls: List[int]): Row = {
    val nl = lineCount(c, ls)
    val mw = ws(c).foldl(0, (s, b) => s + b) + (if (c.cnt > 0) c.gap * (c.cnt - 1) else 0)
    val mh = range(0, nl).foldl(0, (s, l) => s + lineH(c, ls, l)) + (if (nl > 0) c.gap * (nl - 1) else 0)
    { mw: mw, mh: mh, l: 0, t: 0, w: c.vw, h: c.vh, line: 0,
      pl: sn(c.scale, 0), pt: sn(c.scale, 0),
      pw: sn(c.scale, c.vw) - sn(c.scale, 0), ph: sn(c.scale, c.vh) - sn(c.scale, 0) }
  }

  pure def childRow(c: Cfg, ls: List[int], i: int): Row = {
    val b = ws(c)[i]
    val sz = sizeOf(c, ls, i)
    val x = xOf(c, ls, i)
    val y = yOf(c, ls, i)
    val h = hs(c)[i]
    { mw: b, mh: h, l: x, t: y, w: sz, h: h, line: ls[i],
      pl: sn(c.scale, x), pt: sn(c.scale, y),
      pw: sn(c.scale, x + sz) - sn(c.scale, x), ph: sn(c.scale, y + h) - sn(c.scale, y) }
  }

  pure def rowsWith(c: Cfg, ls: List[int]): List[Row] =
    [rootRow(c, ls)].concat(range(0, c.cnt).foldl([], (acc, i) => acc.append(childRow(c, ls, i))))

  pure def rowsOf(c: Cfg): List[Row] = rowsWith(c, lines(c))

  // Pixel bound 2^24 on every snapped start, end and span, in index order (the first offender
  // decides the code, and every code in this domain is 19).
  pure def pixelBad(r: Row): bool =
    r.pl > 16777216 or r.pl + r.pw > 16777216 or r.pw > 16777216 or
    r.pt > 16777216 or r.pt + r.ph > 16777216 or r.ph > 16777216

  pure def failCode(c: Cfg): int =
    if (c.vw < 0 or c.vh < 0) 5
    else if (1 + c.cnt > c.wcap) 10
    else if (1 + c.cnt > 3) 11
    else if (c.mal == 1) 16
    else if (rowsOf(c).foldl(false, (b, r) => b or pixelBad(r))) 19
    else 0

  // The configurations both entry modules draw from.
  pure val table: List[Cfg] = [
    cfg(2, 2560, 5120, 1280, 0, 1, 0, 256, 0, 20480, 5120, 1, 4, 0),    //  0 grow in the middle, no wrap
    cfg(1, 3000, 0, 0, 0, 0, 0, 0, 0, 4000, 1000, 1, 4, 0),             //  1 one child, no growth
    cfg(2, 2000, 2000, 2000, 1, 1, 1, 100, 1, 3000, 3000, 2, 4, 0),      //  2 wrapping, equal growth
    cfg(2, 100, 100, 0, 0, 0, 0, 0, 0, -1, 10, 1, 4, 0),                 //  3 invalid geometry (width)
    cfg(2, 100, 100, 0, 0, 0, 0, 0, 0, 1000, -5, 1, 4, 0),               //  4 invalid geometry (height)
    cfg(2, 100, 100, 0, 1, 1, 0, 0, 0, 1000, 100, 1, 2, 0),              //  5 insufficient workspace
    cfg(3, 100, 100, 100, 0, 0, 0, 0, 0, 1000, 100, 1, 4, 0),            //  6 insufficient output
    cfg(2, 100, 100, 0, 0, 0, 0, 0, 0, 1000, 100, 1, 4, 1),              //  7 malformed tree
    cfg(2, 1000, 2147483648, 0, 0, 0, 0, 0, 0, 4096, 100, 2, 4, 0),      //  8 late precision failure
    cfg(2, 1000, 2147483648, 0, 0, 0, 0, 0, 0, 4096, 100, 1, 4, 0),      //  9 same sizes at scale 1
    cfg(2, 1024, 1280, 0, 0, 0, 0, 256, 1, 2560, 600, 1, 4, 0),         // 10 exact fit
    cfg(2, 1024, 1280, 0, 0, 0, 0, 256, 1, 2559, 600, 1, 4, 0),         // 11 one tick short: wraps
    cfg(0, 0, 0, 0, 0, 0, 0, 0, 0, 500, 500, 2, 4, 0),                  // 12 empty root
    cfg(2, 3, 5, 0, 1, 3, 0, 1, 0, 12, 40, 2, 4, 0),                    // 13 sub-pixel shares at 2x
    cfg(2, 3, 5, 0, 1, 3, 0, 1, 0, 12, 40, 1, 4, 0),                    // 14 same at 1x
    cfg(2, 700, 900, 0, 2, 1, 0, 50, 1, 1500, 100, 2, 4, 0)             // 15 wrapping with unequal weights
  ]

  action m_init: bool = all {
    op' = "init",
    inp' = zeroCfg,
    n' = 0,
    pub' = [],
    err' = 0,
    pc' = 0,
    pn' = 0,
    pv' = [],
  }

  action m_update(c: Cfg): bool = all {
    op' = "update",
    inp' = c,
    err' = failCode(c),
    n' = if (failCode(c) == 0) 1 + c.cnt else n,
    pub' = if (failCode(c) == 0) rowsOf(c) else pub,
    pc' = pc + 1,
    pn' = n,
    pv' = pub,
  }

  val m_safe: bool = and {
    n == pub.length(),
    n >= 0,
    n <= 3,
    err == 0 or n == pn,
    err == 0 or pub == pv,
    err != 0 or op == "init" or n == 1 + inp.cnt,
  }
}
