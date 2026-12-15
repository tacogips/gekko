// Finite model of the status item registry (status_item/design.md, "Quint and replay").
// status_item/replay drives the REAL production transitions of status_item/state from
// `op`, `a`, `b`, `c` alone and compares every column below on every row, including init.
// Native identity resolution is abstracted as the `recv` and `row` inputs of a send.
//
// Slots are 16 parallel lists. Serial exhaustion is covered by Odin and oracle fixtures
// (the model's integers would have to reach 2^64).
//
// Spec kinds k (rendered action ids / enabled bits, 0 id = separator):
//   0 [7]/[1]   1 [1,2]/[1,0]   2 [1,0,3]/[1,0,1] (two sections)   3 invalid (duplicate id)
//   4 [] (zero sections)   5 [1..8]/[1,1,1,1,1,1,1,0]   6 [1,2]/[1,1]
//   7 valid strip pair and two imaged actions [1,2]/[1,0]
//   8 same routes, invalid second row pair (invalid)
//   9 valid, changed pair contents, same ids [1,2]/[1,1]
//   10 over the image budget: thirteen maximal menu pairs (invalid)
// Handle mode hm: 0 the slot's current lifetime, 1 a wrong lifetime.
// Send token mode tm: 0 current token, 1 captured token, 2 foreign receiver, 3 sender not found.
//
// Operations (a b c): attach k | update slot k hm | prepfail slot k hm | detach slot hm |
//   poll slot hm | take slot hm | dbegin slot hm | dend | send slot row tm | capture slot |
//   pump | hold guard | release guard   (guard 0 mutation, 1 pump, 2 action)
//
// Result codes: 0 ok, 1 invalid handle, 2 bad input, 3 capacity, 5 empty, 6 busy,
//   8 injected preparation failure, 10 + send outcome (0 busy, 1 stale, 2 foreign,
//   3 invalid row, 4 disabled, 5 full, 6 accepted).
module lifecycle {
  type S = {
    live: List[int], life: List[int], ser: List[int], rev: List[int],
    rid: List[List[int]], ren: List[List[int]], q: List[List[int]], ovf: List[int],
    mut: int, dsp: int, pmp: int, act: int, cs: int, cl: int, cr: int
  }
  type Out = { n: S, r: int, d: int, ac: int }
  type Op = { o: str, x: int, y: int, z: int }

  var op: str
  var a: int
  var b: int
  var c: int
  var live: List[int]
  var life: List[int]
  var ser: List[int]
  var rev: List[int]
  var rid: List[List[int]]
  var ren: List[List[int]]
  var q: List[List[int]]
  var ovf: List[int]
  var mut: int
  var dsp: int
  var pmp: int
  var act: int
  var cs: int
  var cl: int
  var cr: int
  var res: int
  var dlv: int
  var acc: int
  var unch: int
  var pc: int

  pure val N = 16
  pure val CAP = 32
  pure val zeros: List[int] = range(0, 16).foldl([], (l, _) => l.append(0))
  pure val emptyLists: List[List[int]] = range(0, 16).foldl([], (l, _) => l.append([]))

  // Valid kinds only: 3 (duplicate id), 8 (invalid second row pair) and 10 (over the
  // 16 MiB image budget) are rejected by production validation as bad input.
  pure def specOk(k: int): bool = k != 3 and k != 8 and k != 10
  pure def specIds(k: int): List[int] =
    if (k == 0) [7]
    else if (k == 1) [1, 2]
    else if (k == 2) [1, 0, 3]
    else if (k == 5) [1, 2, 3, 4, 5, 6, 7, 8]
    else if (k == 6) [1, 2]
    else if (k == 7 or k == 9) [1, 2]
    else []
  pure def specEns(k: int): List[int] =
    if (k == 0) [1]
    else if (k == 1) [1, 0]
    else if (k == 2) [1, 0, 1]
    else if (k == 5) [1, 1, 1, 1, 1, 1, 1, 0]
    else if (k == 6) [1, 1]
    else if (k == 7) [1, 0]
    else if (k == 9) [1, 1]
    else []

  def cur: S = {
    live: live, life: life, ser: ser, rev: rev, rid: rid, ren: ren, q: q, ovf: ovf,
    mut: mut, dsp: dsp, pmp: pmp, act: act, cs: cs, cl: cl, cr: cr
  }
  def same(r: int): Out = { n: cur, r: r, d: 0, ac: 0 }

  def busyM: bool = mut == 1 or act == 1
  def busyD: bool = mut == 1 or dsp == 1 or act == 1
  def busyP: bool = mut == 1 or dsp == 1 or pmp == 1 or act == 1
  def okH(s: int, hm: int): bool = hm == 0 and nth(live, s) == 1

  // lowest vacant slot, or -1 when every slot is live
  def lowVacant: int =
    range(0, 16).foldl(-1, (acc_, i) => if (acc_ < 0 and nth(live, i) == 0) i else acc_)

  // ---- transitions --------------------------------------------------------------------
  def attachOk(s: int, k: int): Out = {
    val nv = nth(ser, s) + 1
    {
      n: { ...cur, live: replaceAt(live, s, 1), life: replaceAt(life, s, nv), ser: replaceAt(ser, s, nv),
           rev: replaceAt(rev, s, nv), rid: replaceAt(rid, s, specIds(k)), ren: replaceAt(ren, s, specEns(k)),
           q: replaceAt(q, s, []), ovf: replaceAt(ovf, s, 0) },
      r: 0, d: 0, ac: 0
    }
  }
  def trAttach(k: int): Out =
    if (busyM) same(6)
    else if (lowVacant < 0) same(3)
    else if (not(specOk(k))) same(2)
    else attachOk(lowVacant, k)

  def updOk(s: int, k: int): Out = {
    val nv = nth(ser, s) + 1
    {
      n: { ...cur, ser: replaceAt(ser, s, nv), rev: replaceAt(rev, s, nv),
           rid: replaceAt(rid, s, specIds(k)), ren: replaceAt(ren, s, specEns(k)),
           q: replaceAt(q, s, []), ovf: replaceAt(ovf, s, 0) },
      r: 0, d: 0, ac: 0
    }
  }
  def trUpdate(s: int, k: int, hm: int): Out =
    if (busyM) same(6)
    else if (not(okH(s, hm))) same(1)
    else if (not(specOk(k))) same(2)
    else updOk(s, k)
  def trPrepfail(s: int, k: int, hm: int): Out =
    if (busyM) same(6)
    else if (not(okH(s, hm))) same(1)
    else if (not(specOk(k))) same(2)
    else same(8)

  def trDetach(s: int, hm: int): Out =
    if (busyM) same(6)
    else if (not(okH(s, hm))) same(1)
    else {
      n: { ...cur, live: replaceAt(live, s, 0), rid: replaceAt(rid, s, []), ren: replaceAt(ren, s, []),
           q: replaceAt(q, s, []), ovf: replaceAt(ovf, s, 0) },
      r: 0, d: 0, ac: 0
    }

  def trPoll(s: int, hm: int): Out =
    if (busyM) same(6)
    else if (not(okH(s, hm))) same(1)
    else if (length(nth(q, s)) == 0) same(5)
    else { n: { ...cur, q: replaceAt(q, s, tail(nth(q, s))) }, r: 0, d: head(nth(q, s)), ac: 0 }

  def trTake(s: int, hm: int): Out =
    if (busyM) same(6)
    else if (not(okH(s, hm))) same(1)
    else { n: { ...cur, ovf: replaceAt(ovf, s, 0) }, r: 0, d: nth(ovf, s), ac: 0 }

  def trDbegin(s: int, hm: int): Out =
    if (busyD) same(6)
    else if (not(okH(s, hm))) same(1)
    else if (length(nth(q, s)) == 0) same(5)
    else { n: { ...cur, dsp: 1, q: replaceAt(q, s, tail(nth(q, s))) }, r: 0, d: head(nth(q, s)), ac: 0 }

  def trHold(g: int): Out =
    if (g == 1) (if (busyP) same(6) else { n: { ...cur, pmp: 1 }, r: 0, d: 0, ac: 0 })
    else if (busyM) same(6)
    else if (g == 0) { n: { ...cur, mut: 1 }, r: 0, d: 0, ac: 0 }
    else { n: { ...cur, act: 1 }, r: 0, d: 0, ac: 0 }

  def trRelease(g: int): Out =
    if (g == 0) { n: { ...cur, mut: 0 }, r: 0, d: 0, ac: 0 }
    else if (g == 1) { n: { ...cur, pmp: 0 }, r: 0, d: 0, ac: 0 }
    else { n: { ...cur, act: 0 }, r: 0, d: 0, ac: 0 }

  def sendRow(ts: int, row: int): Out = {
    val id = nth(nth(rid, ts), row)
    if (id == 0) same(13)
    else if (nth(nth(ren, ts), row) == 0) same(14)
    else if (length(nth(q, ts)) >= 32) { n: { ...cur, ovf: replaceAt(ovf, ts, 1) }, r: 15, d: 0, ac: 0 }
    else { n: { ...cur, q: replaceAt(q, ts, append(nth(q, ts), id)) }, r: 16, d: 0, ac: id }
  }
  def sendDecide(ts: int, tl: int, tv: int, row: int, recv: bool): Out =
    if (not(nth(live, ts) == 1 and nth(life, ts) == tl and nth(rev, ts) == tv)) same(11)
    else if (not(recv) or row < 0 or row >= length(nth(rid, ts))) same(12)
    else sendRow(ts, row)
  def trSend(s: int, row: int, tm: int): Out =
    if (busyM) same(10)
    else if (tm == 1) sendDecide(cs, cl, cr, row, true)
    else sendDecide(s, nth(life, s), nth(rev, s), if (tm == 3) -1 else row, tm != 2)

  def tr(o: str, x: int, y: int, z: int): Out =
    if (o == "attach") trAttach(x)
    else if (o == "update") trUpdate(x, y, z)
    else if (o == "prepfail") trPrepfail(x, y, z)
    else if (o == "detach") trDetach(x, y)
    else if (o == "poll") trPoll(x, y)
    else if (o == "take") trTake(x, y)
    else if (o == "dbegin") trDbegin(x, y)
    else if (o == "dend") { n: { ...cur, dsp: 0 }, r: 0, d: 0, ac: 0 }
    else if (o == "send") trSend(x, y, z)
    else if (o == "capture") { n: { ...cur, cs: x, cl: nth(life, x), cr: nth(rev, x) }, r: 0, d: 0, ac: 0 }
    else if (o == "pump") (if (busyP) same(6) else same(0))
    else if (o == "hold") trHold(x)
    else trRelease(x)

  action record_op(o: str, x: int, y: int, z: int): bool = {
    val t = tr(o, x, y, z)
    all {
      op' = o, a' = x, b' = y, c' = z,
      live' = t.n.live, life' = t.n.life, ser' = t.n.ser, rev' = t.n.rev,
      rid' = t.n.rid, ren' = t.n.ren, q' = t.n.q, ovf' = t.n.ovf,
      mut' = t.n.mut, dsp' = t.n.dsp, pmp' = t.n.pmp, act' = t.n.act,
      cs' = t.n.cs, cl' = t.n.cl, cr' = t.n.cr,
      res' = t.r, dlv' = t.d, acc' = t.ac, unch' = if (t.n == cur) 1 else 0
    }
  }

  action init = all {
    op' = "init", a' = 0, b' = 0, c' = 0,
    live' = zeros, life' = zeros, ser' = zeros, rev' = zeros,
    rid' = emptyLists, ren' = emptyLists, q' = emptyLists, ovf' = zeros,
    mut' = 0, dsp' = 0, pmp' = 0, act' = 0, cs' = 0, cl' = 0, cr' = 0,
    res' = 0, dlv' = 0, acc' = 0, unch' = 1, pc' = 0
  }

  // ---- random steps -------------------------------------------------------------------
  action sAttach = { nondet k = 0.to(10).oneOf()
    record_op("attach", k, 0, 0) }
  action sUpdate = { nondet s = 0.to(15).oneOf()
    nondet k = 0.to(10).oneOf()
    nondet hm = 0.to(1).oneOf()
    record_op("update", s, k, hm) }
  action sPrepfail = { nondet s = 0.to(15).oneOf()
    nondet k = 0.to(10).oneOf()
    nondet hm = 0.to(1).oneOf()
    record_op("prepfail", s, k, hm) }
  action sSlot(o: str): bool = { nondet s = 0.to(15).oneOf()
    nondet hm = 0.to(1).oneOf()
    record_op(o, s, hm, 0) }
  action sSend = { nondet s = 0.to(15).oneOf()
    nondet row = 0.to(8).oneOf()
    nondet tm = 0.to(3).oneOf()
    record_op("send", s, row, tm) }
  action sCapture = { nondet s = 0.to(15).oneOf()
    record_op("capture", s, 0, 0) }
  action sGuard(o: str): bool = { nondet g = 0.to(2).oneOf()
    record_op(o, g, 0, 0) }

  action step = all {
    any {
      sAttach, sAttach, sUpdate, sPrepfail,
      sSlot("detach"), sSlot("poll"), sSlot("take"), sSlot("dbegin"),
      record_op("dend", 0, 0, 0), sSend, sSend, sSend, sSend, sCapture, record_op("pump", 0, 0, 0),
      sGuard("hold"), sGuard("release")
    },
    pc' = pc
  }

  // ---- invariant ------------------------------------------------------------------------
  def distinct(l: List[int]): bool =
    0.to(length(l) - 1).forall(i => (i + 1).to(length(l) - 1).forall(j => nth(l, i) == 0 or nth(l, i) != nth(l, j)))

  def queued(i: int): bool =
    nth(q, i).foldl(true, (ok, id) =>
      ok and id != 0 and 0.to(length(nth(rid, i)) - 1).exists(j => nth(nth(rid, i), j) == id and nth(nth(ren, i), j) == 1))

  val safe: bool = and {
    length(live) == 16, length(life) == 16, length(rid) == 16, length(q) == 16,
    0.to(15).forall(i => and {
      nth(live, i) == 0 or nth(live, i) == 1,
      distinct(nth(rid, i)),
      length(nth(rid, i)) == length(nth(ren, i)),
      length(nth(rid, i)) <= 128,
      length(nth(q, i)) <= CAP,
      queued(i),
      nth(live, i) == 1 or (length(nth(rid, i)) == 0 and length(nth(q, i)) == 0 and nth(ovf, i) == 0),
      nth(ovf, i) == 0 or nth(ovf, i) == 1,
      nth(live, i) == 0 or nth(life, i) <= nth(ser, i)
    }),
    // a failed replacement or refused call preserves every column
    (res >= 1 and res <= 14) implies unch == 1,
    // an accepted send appended exactly the routed, enabled id of a current token
    (acc != 0) implies (op == "send" and res == 16),
    (op == "send" and c == 1 and res == 16) implies
      (nth(live, cs) == 1 and nth(life, cs) == cl and nth(rev, cs) == cr),
    // a refused guard entry never changes the guards
    (op == "dbegin" and res == 6) implies unch == 1
  }

  // ---- directed scenarios -----------------------------------------------------------------
  pure def mk(name: str, x: int, y: int, z: int): Op = { o: name, x: x, y: y, z: z }
  pure def repeatOp(n: int, f: (int) => Op): List[Op] = range(0, n).foldl([], (l, i) => l.append(f(i)))

  action runScript(script: List[Op]): bool = all {
    pc < length(script),
    record_op(nth(script, pc).o, nth(script, pc).x, nth(script, pc).y, nth(script, pc).z),
    pc' = pc + 1
  }

  // capacity: 16 attaches, the 17th refused, free slots 9 then 4, reuse 4 first then 9
  pure val capScript: List[Op] =
    repeatOp(16, i => mk("attach", 0, 0, 0))
      .append(mk("attach", 0, 0, 0)).append(mk("detach", 9, 0, 0)).append(mk("detach", 4, 0, 0))
      .append(mk("attach", 0, 0, 0)).append(mk("attach", 0, 0, 0))
  action capacity = runScript(capScript)
  val capacityDone: bool = and {
    pc == 21, res == 0, nth(live, 4) == 1, nth(live, 9) == 1,
    nth(life, 4) == 2, nth(life, 9) == 2, nth(life, 0) == 1
  }

  // rollback: detached send and update, bad spec, queued event surviving a failed
  // preparation and delivered exactly once
  pure val rollbackScript: List[Op] = [
    mk("attach", 1, 0, 0), mk("send", 0, 0, 0), mk("update", 0, 3, 0), mk("prepfail", 0, 0, 0),
    mk("dbegin", 0, 0, 0), mk("dend", 0, 0, 0), mk("poll", 0, 0, 0), mk("detach", 0, 1, 0),
    mk("detach", 0, 0, 0), mk("send", 0, 0, 0), mk("update", 0, 0, 0)
  ]
  action rollback = runScript(rollbackScript)
  val rollbackDone: bool = and { pc == 11, res == 1, nth(live, 0) == 0, op == "update", dsp == 0 }

  // routes: disabled, unknown, foreign and cross-slot sends, a stale revision after a
  // same-ID update, a destroyed route and detach/reuse with a stale lifetime
  pure val routesScript: List[Op] = [
    mk("attach", 1, 0, 0), mk("attach", 0, 0, 0), mk("send", 0, 1, 0), mk("send", 0, 4, 0),
    mk("send", 0, 0, 2), mk("send", 0, 0, 3), mk("capture", 0, 0, 0), mk("update", 0, 1, 0),
    mk("send", 0, 0, 1), mk("capture", 1, 0, 0), mk("detach", 1, 0, 0), mk("send", 1, 0, 0),
    mk("attach", 0, 0, 0), mk("send", 1, 0, 1), mk("send", 1, 0, 0)
  ]
  action routes = runScript(routesScript)
  val routesDone: bool = and { pc == 15, res == 16, nth(life, 1) == 2, nth(rev, 0) == 2, acc == 7 }

  // fifo: fill 32 in a distinguishable pattern, refuse the newest and a disabled row,
  // acknowledge overflow twice, pop one, append across the wrap, drain, poll empty, once more
  pure val fifoScript: List[Op] =
    [mk("attach", 5, 0, 0)]
      .concat(repeatOp(32, i => mk("send", 0, (i * 3) % 7, 0)))
      .append(mk("send", 0, 0, 0)).append(mk("send", 0, 7, 0))
      .append(mk("take", 0, 0, 0)).append(mk("take", 0, 0, 0)).append(mk("poll", 0, 0, 0))
      .append(mk("send", 0, 2, 0))
      .concat(repeatOp(32, i => mk("poll", 0, 0, 0)))
      .append(mk("poll", 0, 0, 0)).append(mk("send", 0, 2, 0)).append(mk("poll", 0, 0, 0))
  action fifo = runScript(fifoScript)
  val fifoDone: bool = and {
    pc == 74, res == 0, dlv == 3, length(nth(q, 0)) == 0, nth(ovf, 0) == 0, nth(live, 0) == 1
  }

  // callback: nested dispatch and pump refused, replacement and detach/reuse inside the
  // callback, mutation and action recursion refused, later dispatch succeeds
  pure val callbackScript: List[Op] = [
    mk("attach", 1, 0, 0), mk("send", 0, 0, 0), mk("dbegin", 0, 0, 0), mk("dbegin", 0, 0, 0),
    mk("pump", 0, 0, 0), mk("poll", 0, 0, 0), mk("update", 0, 1, 0), mk("send", 0, 0, 0),
    mk("hold", 2, 0, 0), mk("update", 0, 0, 0), mk("send", 0, 0, 0), mk("release", 2, 0, 0),
    mk("hold", 0, 0, 0), mk("attach", 0, 0, 0), mk("dbegin", 0, 0, 0), mk("release", 0, 0, 0),
    mk("detach", 0, 0, 0), mk("attach", 0, 0, 0), mk("dend", 0, 0, 0), mk("dbegin", 0, 0, 0),
    mk("send", 0, 0, 0), mk("dbegin", 0, 0, 0), mk("dend", 0, 0, 0)
  ]
  action callback = runScript(callbackScript)
  val callbackDone: bool = and {
    pc == 23, res == 0, dsp == 0, mut == 0, act == 0, nth(life, 0) == 3, length(nth(q, 0)) == 0
  }

  // reset: fill and overflow, a failed replacement preserves both, a successful update
  // clears both, then an empty poll and a false acknowledgement
  pure val resetScript: List[Op] =
    [mk("attach", 5, 0, 0)]
      .concat(repeatOp(32, i => mk("send", 0, (i * 3) % 7, 0)))
      .append(mk("send", 0, 0, 0)).append(mk("update", 0, 3, 0)).append(mk("prepfail", 0, 0, 0))
      .append(mk("update", 0, 5, 0)).append(mk("poll", 0, 0, 0)).append(mk("take", 0, 0, 0))
  action reset = runScript(resetScript)
  val resetDone: bool = and {
    pc == 39, res == 0, dlv == 0, nth(rev, 0) == 2, nth(ovf, 0) == 0, length(nth(q, 0)) == 0
  }

  // media: strip and imaged actions (kind 7). A disabled row, invalid pair (8) and over-budget
  // (10) replacements and an aborted valid one (9) leave the queued event; the original
  // event is delivered once. Then fill the queue (captured token first), overflow once and
  // repeat the three failures with a full queue and sticky overflow. Commit 9, the captured
  // token is stale, queue and overflow are clear, route 2 is enabled and delivered, kind 4
  // clears everything and detach ends. 9 + 33 sends + 3 failures + 8 = 53 operations.
  pure val mediaScript: List[Op] =
    [
      mk("attach", 7, 0, 0), mk("capture", 0, 0, 0), mk("send", 0, 0, 0), mk("send", 0, 1, 0),
      mk("update", 0, 8, 0), mk("update", 0, 10, 0), mk("prepfail", 0, 9, 0),
      mk("poll", 0, 0, 0), mk("poll", 0, 0, 0)
    ]
      .append(mk("send", 0, 0, 1))
      .concat(repeatOp(31, i => mk("send", 0, 0, 0)))
      .append(mk("send", 0, 0, 0))
      .append(mk("update", 0, 8, 0)).append(mk("update", 0, 10, 0)).append(mk("prepfail", 0, 9, 0))
      .append(mk("update", 0, 9, 0)).append(mk("send", 0, 0, 1)).append(mk("poll", 0, 0, 0))
      .append(mk("take", 0, 0, 0)).append(mk("send", 0, 1, 0)).append(mk("poll", 0, 0, 0))
      .append(mk("update", 0, 4, 0)).append(mk("detach", 0, 0, 0))
  action media = runScript(mediaScript)
  val mediaDone: bool = and {
    pc == 53, res == 0, op == "detach", nth(live, 0) == 0, nth(ser, 0) == 3,
    length(nth(q, 0)) == 0, nth(ovf, 0) == 0
  }
}
