// Finite independent model of the Gekko scene and input contract.
// Mirrors ui/design.md "Quint specification and Odin replay". The Odin replay
// (ui/replay/main.odin) drives the real builder and dispatch procedures from
// `op` and `arg` only and compares every column below on every row.
//
// Geometry (closed viewport [0,6]^2; probes lie on the diagonal (c,c)):
//   A  id 1, ordinary [0,4)^2, focusable
//   B  id 2, overlay [1,5]^2, clipped first to [2,5]^2 then [1,4]^2, so B hits [2,4]^2
//   X  blocker, ordinary [3,4)^2, transparent, above everything else
// Scene variants:
//   0 empty            1 A then B            2 B then A (B's clips popped before A)
//   3 A only           4 A, B nonfocusable   5 A, B disjointly clipped (registered, never hit)
//   6 A, B, blocker X
// Odin fixtures also place a decoration above all targets; the model omits it
// from the winner calculation on purpose.
//
// Effect kinds: 0 none, 1 Down, 2 Move, 3 Up, 4 Cancel, 5 Focus, 6 Blur.
// Operations (applied op, canonical arg): init 0 | down p | move p | up p |
// cancel 0 | focus id | deactivate 0 | activate 0 | commit v | commit_dup 0 (rejected).
// `active` is 0 from deactivate until activate. Pointer and focus input delivered while it
// is 0 emits nothing and owns nothing; commits still apply.
module scene {
  type Eff = (int, int)
  type Effs = List[Eff]
  type Res = { v: int, c: int, f: int, es: Effs }

  var op: str
  var arg: int
  var frameKind: int
  var cap: int
  var foc: int
  var hit: int
  var n: int
  var k0: int
  var i0: int
  var k1: int
  var i1: int
  var k2: int
  var i2: int
  var pcap: int
  var pfoc: int
  var pvariant: int
  var active: int
  var pactive: int

  pure val NONE: Effs = []
  pure val COORD: List[int] = [0, 1, 2, 3, 4, 5, 7]

  pure def coord(i: int): int = COORD.nth(i)

  // ---- scene membership, written directly from the sets above -------------
  pure def inView(c: int): bool = c >= 0 and c <= 6
  pure def inA(c: int): bool = inView(c) and c >= 0 and c < 4
  pure def inB(c: int): bool = inView(c) and c >= 2 and c <= 4
  pure def inX(c: int): bool = inView(c) and c >= 3 and c < 4

  // Highest eligible target, as a chain over the frameKind.
  pure def hitAt(v: int, c: int): int =
    if (v == 0) 0
    else if (v == 3 or v == 5) (if (inA(c)) 1 else 0)
    else if (v == 2) (if (inA(c)) 1 else if (inB(c)) 2 else 0)
    else if (v == 6) (if (inX(c)) 0 else if (inB(c)) 2 else if (inA(c)) 1 else 0)
    else (if (inB(c)) 2 else if (inA(c)) 1 else 0)

  // Triangle is a clipped decoration and does not participate in picking.
  pure def hitWithTriangle(v: int, c: int): int = hitAt(v, c)

  pure def reg(v: int, id: int): bool =
    if (id == 1) v >= 1 and v <= 6
    else if (id == 2) v == 1 or v == 2 or v == 4 or v == 5 or v == 6
    else false

  pure def focusableId(v: int, id: int): bool = reg(v, id) and not(id == 2 and v == 4)

  // ---- transitions ---------------------------------------------------------
  pure def focusEffs(oldF: int, newF: int): Effs =
    if (oldF == newF) NONE
    else if (oldF != 0 and newF != 0) [(6, oldF), (5, newF)]
    else if (oldF != 0) [(6, oldF)]
    else [(5, newF)]

  pure def doDown(v: int, c: int, f: int, p: int): Res = {
    val h = hitAt(v, coord(p))
    val nf = if (h != 0 and focusableId(v, h)) h else 0
    if (c != 0) { v: v, c: c, f: f, es: NONE }
    else { v: v, c: h, f: nf, es: focusEffs(f, nf).concat(if (h != 0) [(1, h)] else NONE) }
  }

  pure def doMove(v: int, c: int, f: int, p: int): Res = {
    val h = hitAt(v, coord(p))
    { v: v, c: c, f: f, es: if (c != 0) [(2, c)] else if (h != 0) [(2, h)] else NONE }
  }

  pure def doUp(v: int, c: int, f: int): Res =
    { v: v, c: 0, f: f, es: if (c != 0) [(3, c)] else NONE }

  pure def doCancel(v: int, c: int, f: int): Res =
    { v: v, c: 0, f: f, es: if (c != 0) [(4, c)] else NONE }

  pure def doFocus(v: int, c: int, f: int, id: int): Res = {
    val nf = if (id == 0 or focusableId(v, id)) id else f
    { v: v, c: c, f: nf, es: focusEffs(f, nf) }
  }

  pure def doDeactivate(v: int, c: int, f: int): Res =
    { v: v, c: 0, f: 0, es: (if (c != 0) [(4, c)] else NONE).concat(if (f != 0) [(6, f)] else NONE) }

  pure def doCommit(v: int, c: int, f: int, nv: int): Res = {
    val lostC = c != 0 and not(reg(nv, c))
    val lostF = f != 0 and not(focusableId(nv, f))
    {
      v: nv,
      c: if (lostC) 0 else c,
      f: if (lostF) 0 else f,
      es: (if (lostC) [(4, c)] else NONE).concat(if (lostF) [(6, f)] else NONE)
    }
  }

  pure def slot(es: Effs, i: int): Eff = if (i < es.length()) es.nth(i) else (0, 0)

  pure def probeIdx(o: str, a: int): int = if (o == "down" or o == "move" or o == "up") a else 3

  // Input that is ignored: inactive pointer and focus input, and activate.
  pure def doNothing(v: int, c: int, f: int): Res = { v: v, c: c, f: f, es: NONE }

  // Records the applied op and the pre-state history; effects are rebuilt on every step.
  action publish(o: str, a: int, r: Res, on: int): bool = all {
    op' = o,
    arg' = a,
    frameKind' = r.v,
    cap' = r.c,
    foc' = r.f,
    hit' = hitWithTriangle(r.v, coord(probeIdx(o, a))),
    n' = r.es.length(),
    k0' = slot(r.es, 0)._1,
    i0' = slot(r.es, 0)._2,
    k1' = slot(r.es, 1)._1,
    i1' = slot(r.es, 1)._2,
    k2' = slot(r.es, 2)._1,
    i2' = slot(r.es, 2)._2,
    pcap' = cap,
    pfoc' = foc,
    pvariant' = frameKind,
    active' = on,
    pactive' = active
  }

  action init = all {
    op' = "init",
    arg' = 0,
    frameKind' = 0,
    cap' = 0,
    foc' = 0,
    hit' = 0,
    n' = 0,
    k0' = 0,
    i0' = 0,
    k1' = 0,
    i1' = 0,
    k2' = 0,
    i2' = 0,
    pcap' = 0,
    pfoc' = 0,
    pvariant' = 0,
    active' = 1,
    pactive' = 1
  }

  action step = {
    nondet p = 0.to(6).oneOf()
    nondet v = 0.to(6).oneOf()
    nondet id = 0.to(3).oneOf()
    val idle = doNothing(frameKind, cap, foc)
    val off = active == 0
    any {
      publish("down", p, if (off) idle else doDown(frameKind, cap, foc, p), active),
      publish("move", p, if (off) idle else doMove(frameKind, cap, foc, p), active),
      publish("up", p, if (off) idle else doUp(frameKind, cap, foc), active),
      publish("cancel", 0, if (off) idle else doCancel(frameKind, cap, foc), active),
      publish("focus", id, if (off) idle else doFocus(frameKind, cap, foc, id), active),
      publish("deactivate", 0, doDeactivate(frameKind, cap, foc), 0),
      publish("activate", 0, idle, 1),
      publish("commit", v, doCommit(frameKind, cap, foc, v), active),
      publish("commit_dup", 0, idle, active)
    }
  }

  // ---- independent oracle: scene as ordered (shape, id) items --------------
  // Shapes: 1 = A, 2 = B, 3 = blocker X, 4 = fully clipped B (empty region).
  pure def sceneItems(v: int): List[(int, int)] =
    if (v == 0) []
    else if (v == 3) [(1, 1)]
    else if (v == 2) [(2, 2), (1, 1)]
    else if (v == 5) [(1, 1), (4, 2)]
    else if (v == 6) [(1, 1), (2, 2), (3, 0)]
    else [(1, 1), (2, 2)]

  pure def shapeHas(s: int, c: int): bool =
    if (s == 1) inA(c) else if (s == 2) inB(c) else if (s == 3) inX(c) else false

  // Later items paint above earlier ones, so the last containing item wins and a
  // blocker (id 0) occludes.
  pure def foldHit(v: int, c: int): int =
    sceneItems(v).foldl(0, (acc, it) => if (shapeHas(it._1, c)) it._2 else acc)

  pure def uniqueIds(v: int): bool = {
    val items = sceneItems(v)
    items.indices().forall(i =>
      items.indices().forall(j => i == j or items.nth(i)._2 == 0 or items.nth(i)._2 != items.nth(j)._2)
    )
  }

  pure def termCount(es: Effs): int =
    es.foldl(0, (acc, e) => if (e._1 == 3 or e._1 == 4) acc + 1 else acc)

  pure def kindCount(es: Effs, k: int): int =
    es.foldl(0, (acc, e) => if (e._1 == k) acc + 1 else acc)

  pure def has(es: Effs, k: int, id: int): bool =
    es.foldl(false, (acc, e) => acc or e == (k, id))

  pure def pos(es: Effs, k: int, id: int): int =
    es.indices().fold(-1, (acc, j) => if (es.nth(j) == (k, id)) j else acc)

  // Blur precedes replacement focus; unchanged focus emits nothing.
  pure def focusTrace(oldF: int, newF: int): Effs =
    (if (oldF != 0 and newF != oldF) [(6, oldF)] else NONE).concat(
      if (newF != 0 and newF != oldF) [(5, newF)] else NONE
    )

  val effs: Effs = [(k0, i0), (k1, i1), (k2, i2)]
  val live: Effs =
    if (n <= 0) NONE else if (n == 1) [(k0, i0)] else if (n == 2) [(k0, i0), (k1, i1)] else effs
  val probeC: int = coord(probeIdx(op, arg))

  // 1. C and F are absent or registered (F also focusable); neither names a blocker.
  val registry: bool = and {
    frameKind >= 0,
    frameKind <= 6,
    cap >= 0,
    cap <= 2,
    foc >= 0,
    foc <= 2,
    cap == 0 or reg(frameKind, cap),
    foc == 0 or focusableId(frameKind, foc),
    uniqueIds(frameKind),
    active == 0 or active == 1,
    active == 0 implies (cap == 0 and foc == 0)
  }

  // 2. Hit is the highest eligible target unless occluded, inside every clip.
  val hitRule: bool = and {
    hit == foldHit(frameKind, probeC),
    frameKind == 5 implies hit != 2,
    (frameKind == 0 or not(inView(probeC))) implies hit == 0,
    hit == 2 implies (probeC >= 2 and probeC <= 4),
    hit == 1 implies (probeC >= 0 and probeC < 4)
  }

  // 3. Capture.
  val captureRule: bool = and {
    (pcap == 0 and cap != 0) implies op == "down",
    (pcap != 0 and cap != 0) implies cap == pcap,
    pcap == 0 implies termCount(live) == 0,
    termCount(live) <= 1,
    (pcap != 0 and (op == "up" or op == "cancel" or op == "deactivate")) implies
      (cap == 0 and termCount(live) == 1 and has(live, if (op == "up") 3 else 4, pcap)),
    (pcap != 0 and op == "move") implies (cap == pcap and live == [(2, pcap)]),
    (op == "commit" and pcap != 0 and not(reg(frameKind, pcap))) implies (cap == 0 and has(live, 4, pcap)),
    (op == "commit" and pcap != 0 and reg(frameKind, pcap)) implies (cap == pcap and termCount(live) == 0)
  }

  // 4. Focus.
  val focusRule: bool = and {
    (op == "cancel" or op == "move" or op == "up" or op == "commit_dup") implies foc == pfoc,
    (foc != pfoc) implies (op == "down" or op == "focus" or op == "deactivate" or op == "commit"),
    op == "deactivate" implies (foc == 0 and cap == 0),
    (foc != pfoc and pfoc != 0 and foc != 0) implies
      (pos(live, 6, pfoc) >= 0 and pos(live, 6, pfoc) < pos(live, 5, foc)),
    (foc != pfoc and pfoc != 0) implies has(live, 6, pfoc),
    (foc != pfoc and foc != 0) implies has(live, 5, foc),
    (op == "commit" and pfoc != 0 and not(focusableId(frameKind, pfoc))) implies
      (foc == 0 and has(live, 6, pfoc)),
    op == "commit_dup" implies (frameKind == pvariant and cap == pcap and n == 0)
  }

  val inputOp: bool =
    op == "down" or op == "move" or op == "up" or op == "cancel" or op == "focus"

  // Activation changes only the flag; inactive input does nothing at all.
  val activeRule: bool = and {
    op == "deactivate" implies active == 0,
    op == "activate" implies (active == 1 and n == 0 and cap == pcap and foc == pfoc and frameKind == pvariant),
    (op != "deactivate" and op != "activate" and op != "init") implies active == pactive,
    (pactive == 0 and inputOp) implies (n == 0 and cap == 0 and foc == 0 and frameKind == pvariant)
  }

  // Per-operation table, restated from the previous state and the input.
  val tableRule: bool = {
    val h = foldHit(pvariant, coord(arg))
    if (op == "init") (n == 0 and cap == 0 and foc == 0 and frameKind == 0)
    else if (pactive == 0 and inputOp) (n == 0 and cap == pcap and foc == pfoc and frameKind == pvariant)
    else if (op == "activate") (n == 0 and cap == pcap and foc == pfoc and frameKind == pvariant)
    else if (op == "down") {
      if (pcap != 0) (n == 0 and cap == pcap and foc == pfoc and frameKind == pvariant)
      else {
        val nf = if (h != 0 and focusableId(pvariant, h)) h else 0
        and {
          cap == h,
          foc == nf,
          frameKind == pvariant,
          live == focusTrace(pfoc, nf).concat(if (h != 0) [(1, h)] else NONE)
        }
      }
    }
    else if (op == "move") {
      val target = if (pcap != 0) pcap else h
      and {
        cap == pcap,
        foc == pfoc,
        frameKind == pvariant,
        live == (if (target != 0) [(2, target)] else NONE)
      }
    }
    else if (op == "up") {
      and { cap == 0, foc == pfoc, frameKind == pvariant, live == (if (pcap != 0) [(3, pcap)] else NONE) }
    }
    else if (op == "cancel") {
      and { cap == 0, foc == pfoc, frameKind == pvariant, live == (if (pcap != 0) [(4, pcap)] else NONE) }
    }
    else if (op == "focus") {
      val ok = arg == 0 or focusableId(pvariant, arg)
      val nf = if (ok) arg else pfoc
      and { cap == pcap, foc == nf, frameKind == pvariant, live == focusTrace(pfoc, nf) }
    }
    else if (op == "deactivate") {
      and {
        cap == 0,
        foc == 0,
        frameKind == pvariant,
        live == (if (pcap != 0) [(4, pcap)] else NONE).concat(if (pfoc != 0) [(6, pfoc)] else NONE)
      }
    }
    else if (op == "commit") {
      val lostC = pcap != 0 and not(reg(arg, pcap))
      val lostF = pfoc != 0 and not(focusableId(arg, pfoc))
      and {
        frameKind == arg,
        cap == (if (lostC) 0 else pcap),
        foc == (if (lostF) 0 else pfoc),
        live == (if (lostC) [(4, pcap)] else NONE).concat(if (lostF) [(6, pfoc)] else NONE)
      }
    }
    else if (op == "commit_dup") (n == 0 and cap == pcap and foc == pfoc and frameKind == pvariant)
    else false
  }

  // 5. Effects fit three padded slots, never repeat a notification, and follow the table.
  val effectRule: bool = and {
    n >= 0,
    n <= 3,
    effs.indices().forall(j =>
      if (j < n) (effs.nth(j)._1 >= 1 and effs.nth(j)._1 <= 6 and effs.nth(j)._2 != 0)
      else effs.nth(j) == (0, 0)
    ),
    kindCount(live, 5) <= 1,
    kindCount(live, 6) <= 1,
    kindCount(live, 1) <= 1,
    tableRule
  }

  val safe: bool = and { registry, hitRule, captureRule, focusRule, effectRule, activeRule }
}
