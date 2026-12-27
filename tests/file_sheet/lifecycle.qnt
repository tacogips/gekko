// Finite model of the file sheet lifecycle (dialogs/file_sheet/state, design.md "Production
// invariants") for two record slots and three parents (1 to 3). tests/file_sheet/replay drives
// the REAL production state procedures from `op`, `a`, `b`, `c`, `d` alone and compares every
// column below on every row; tests/file_sheet/Contract.lean defines the same decisions.
//
// A slot between operations is free (ph 0), pending (ph 2: observer and sheet live) or done
// (ph 3: observer live, sheet released, result unread). st: 0 none 1 cancelled 2 failed
// 3 chosen. The directed split scripts also stop between the host's claim, publish and unpin: a
// record is then pinned (pins 1, claimed cl 1), may be published with its sheet still live, or
// be revoked and Dying (ph 4) until the unpin releases it. Random steps stay settled. Handles h1 to h3 are what the application last received for each parent and are
// kept after consumption, so reusing one exercises a stale handle.
//
// Operations (a b c d):
//   begin parent valid main mode   parent 0..3 (0 invalid) valid/main 0|1; mode 0 normal,
//                                  1 inline completion, 2 failure before the sheet start,
//                                  3 parent closed during setup
//                                  code 0 admitted 1 worker 2 invalid 3 busy 4 no record left
//                                  aux (admitted) 1 pending 2 done 3 revoked, 0 rolled back
//   complete tok status len        tok 0..2 handle, 3 the future id, 4 zero; status 1..3
//                                  code 1 claimed and published
//   poll tok cap                   code 0 stale 1 pending 2 cancelled 3 failed 4 chosen; aux bytes
//   cancel tok                     code 1 revoked, aux 1 when the sheet had to be ended
//   close parent                   the parent closes: same as cancel for its record
//   claim tok                      code 1 claimed and pinned
//   publish tok status len         code 1 published (false after a revocation)
//   unpin tok                      code 1 unpinned; releases whatever nothing holds any more
module lifecycle {
  type R = { ph: int, st: int, ln: int, ob: int, sh: int, id: int, ow: int, pins: int, cl: int }
  type T = { a: R, b: R, last: int, accS: int, relS: int, accO: int, relO: int }
  type Res = { t: T, code: int, aux: int }
  type Op = { o: str, w: int, x: int, y: int, z: int }

  pure val R0: R = { ph: 0, st: 0, ln: 0, ob: 0, sh: 0, id: 0, ow: 0, pins: 0, cl: 0 }

  var op: str
  var a: int
  var b: int
  var c: int
  var d: int
  var ph0: int
  var st0: int
  var ln0: int
  var ob0: int
  var sh0: int
  var id0: int
  var ow0: int
  var ph1: int
  var st1: int
  var ln1: int
  var ob1: int
  var sh1: int
  var id1: int
  var ow1: int
  var pins0: int
  var cl0: int
  var pins1: int
  var cl1: int
  var last: int
  var accS: int
  var relS: int
  var accO: int
  var relO: int
  var h1: int
  var h2: int
  var h3: int
  var code: int
  var aux: int
  var unch: int
  var pc: int

  def cur: T = {
    a: { ph: ph0, st: st0, ln: ln0, ob: ob0, sh: sh0, id: id0, ow: ow0, pins: pins0, cl: cl0 },
    b: { ph: ph1, st: st1, ln: ln1, ob: ob1, sh: sh1, id: id1, ow: ow1, pins: pins1, cl: cl1 },
    last: last, accS: accS, relS: relS, accO: accO, relO: relO
  }

  pure def getR(t: T, k: int): R = if (k == 1) t.a else t.b
  pure def setR(t: T, k: int, r: R): T = if (k == 1) { ...t, a: r } else { ...t, b: r }

  pure def busy(t: T, o: int): bool =
    (t.a.ph != 0 and t.a.ow == o) or (t.b.ph != 0 and t.b.ow == o)

  pure def admitC(t: T, main: int, valid: int, o: int): int =
    if (main == 0) 1
    else if (valid == 0 or o == 0) 2
    else if (busy(t, o)) 3
    else if (t.a.ph != 0 and t.b.ph != 0) 4
    else 0

  pure def newR(mode: int, id: int, o: int): R =
    if (mode == 0) { ph: 2, st: 0, ln: 0, ob: 1, sh: 1, id: id, ow: o, pins: 0, cl: 0 }
    else if (mode == 1) { ph: 3, st: 3, ln: 5, ob: 1, sh: 0, id: id, ow: o, pins: 0, cl: 1 }
    else R0

  pure def bAux(mode: int): int =
    if (mode == 0) 1 else if (mode == 1) 2 else if (mode == 2) 0 else 3

  pure def beginT(t: T, main: int, valid: int, o: int, mode: int): Res = {
    val c0 = admitC(t, main, valid, o)
    val rs = if (mode == 0) 0 else 1
    val ro = if (mode >= 2) 1 else 0
    val t1 = { ...t, last: t.last + 1, accS: t.accS + 1, relS: t.relS + rs, accO: t.accO + 1, relO: t.relO + ro }
    val slot = if (t.a.ph == 0) 1 else 2
    if (c0 != 0) { t: t, code: c0, aux: 0 }
    else { t: setR(t1, slot, newR(mode, t.last + 1, o)), code: 0, aux: bAux(mode) }
  }

  pure def findId(t: T, id: int): int =
    if (id == 0) 0
    else if (t.a.ph != 0 and t.a.id == id) 1
    else if (t.b.ph != 0 and t.b.id == id) 2
    else 0

  pure def normSt(s: int, n: int): int =
    if (s == 3) (if (n == 0 or n >= 4096) 2 else 3) else if (s == 1) 1 else 2
  pure def normLn(s: int, n: int): int = if (normSt(s, n) == 3) n else 0

  pure def completeT(t: T, id: int, s: int, n: int): Res = {
    val k = findId(t, id)
    val r = getR(t, k)
    val done = { ...r, ph: 3, st: normSt(s, n), ln: normLn(s, n), sh: 0, cl: 1 }
    val t1 = { ...setR(t, k, done), relS: t.relS + 1 }
    if (k == 0 or r.ph != 2 or r.cl != 0) { t: t, code: 0, aux: 0 } else { t: t1, code: 1, aux: 1 }
  }

  // the host's completion in its three parts: it claims and pins, extracts, publishes, unpins
  pure def claimT(t: T, id: int): Res = {
    val k = findId(t, id)
    val r = getR(t, k)
    if (k == 0 or r.ph != 2 or r.cl != 0) { t: t, code: 0, aux: 0 }
    else { t: setR(t, k, { ...r, cl: 1, pins: 1 }), code: 1, aux: 0 }
  }

  pure def publishT(t: T, id: int, s: int, n: int): Res = {
    val k = findId(t, id)
    val r = getR(t, k)
    if (k == 0 or r.cl != 1 or r.ph != 2) { t: t, code: 0, aux: 0 }
    else { t: setR(t, k, { ...r, ph: 3, st: normSt(s, n), ln: normLn(s, n) }), code: 1, aux: 0 }
  }

  pure def unpinT(t: T, id: int): Res = {
    val k = findId(t, id)
    val r = getR(t, k)
    val sheet = if ((r.ph == 3 or r.ph == 4) and r.sh == 1) 1 else 0
    val obs = if (r.ph == 4) r.ob else 0
    val left = if (r.ph == 4) R0 else { ...r, pins: 0, sh: r.sh - sheet }
    if (k == 0 or r.pins == 0) { t: t, code: 0, aux: 0 }
    else { t: { ...setR(t, k, left), relS: t.relS + sheet, relO: t.relO + obs }, code: 1, aux: 0 }
  }

  pure def pollT(t: T, id: int, cap: int): Res = {
    val k = findId(t, id)
    val r = getR(t, k)
    // a pinned record stays, Dying, with its resources until the unpin
    val t1 = if (r.pins > 0) setR(t, k, { ...r, ph: 4 }) else { ...setR(t, k, R0), relO: t.relO + 1 }
    if (k == 0 or r.ph == 4) { t: t, code: 0, aux: 0 }
    else if (r.ph == 2) { t: t, code: 1, aux: 0 }
    else if (r.st == 3) (if (cap < r.ln) { t: t1, code: 3, aux: 0 } else { t: t1, code: 4, aux: r.ln })
    else if (r.st == 1) { t: t1, code: 2, aux: 0 }
    else { t: t1, code: 3, aux: 0 }
  }

  pure def revokeK(t: T, k: int): Res = {
    val r = getR(t, k)
    val gone = { ...setR(t, k, R0), relS: t.relS + r.sh, relO: t.relO + r.ob }
    { t: if (r.pins > 0) setR(t, k, { ...r, ph: 4 }) else gone, code: 1, aux: if (r.ph == 2) 1 else 0 }
  }

  pure def cancelT(t: T, id: int): Res = {
    val k = findId(t, id)
    if (k == 0 or getR(t, k).ph == 4) { t: t, code: 0, aux: 0 } else revokeK(t, k)
  }

  pure def ownerSlot(t: T, o: int): int =
    if (o != 0 and t.a.ph != 0 and t.a.ph != 4 and t.a.ow == o) 1
    else if (o != 0 and t.b.ph != 0 and t.b.ph != 4 and t.b.ow == o) 2
    else 0

  pure def closeT(t: T, o: int): Res = {
    val k = ownerSlot(t, o)
    if (k == 0) { t: t, code: 0, aux: 0 } else revokeK(t, k)
  }

  pure def tokOf(m: int, x1: int, x2: int, x3: int, lst: int): int =
    if (m == 0) x1 else if (m == 1) x2 else if (m == 2) x3 else if (m == 3) lst + 1 else 0

  action record(o: str, x: int, y: int, z: int, w: int, r: Res, n1: int, n2: int, n3: int): bool = all {
    op' = o, a' = x, b' = y, c' = z, d' = w,
    ph0' = r.t.a.ph, st0' = r.t.a.st, ln0' = r.t.a.ln, ob0' = r.t.a.ob, sh0' = r.t.a.sh, id0' = r.t.a.id, ow0' = r.t.a.ow,
    ph1' = r.t.b.ph, st1' = r.t.b.st, ln1' = r.t.b.ln, ob1' = r.t.b.ob, sh1' = r.t.b.sh, id1' = r.t.b.id, ow1' = r.t.b.ow,
    pins0' = r.t.a.pins, cl0' = r.t.a.cl, pins1' = r.t.b.pins, cl1' = r.t.b.cl,
    last' = r.t.last, accS' = r.t.accS, relS' = r.t.relS, accO' = r.t.accO, relO' = r.t.relO,
    h1' = n1, h2' = n2, h3' = n3,
    code' = r.code, aux' = r.aux,
    unch' = if (r.t == cur) 1 else 0
  }

  action init = all {
    op' = "init", a' = 0, b' = 0, c' = 0, d' = 0,
    ph0' = 0, st0' = 0, ln0' = 0, ob0' = 0, sh0' = 0, id0' = 0, ow0' = 0,
    ph1' = 0, st1' = 0, ln1' = 0, ob1' = 0, sh1' = 0, id1' = 0, ow1' = 0,
    pins0' = 0, cl0' = 0, pins1' = 0, cl1' = 0,
    last' = 0, accS' = 0, relS' = 0, accO' = 0, relO' = 0,
    h1' = 0, h2' = 0, h3' = 0, code' = 0, aux' = 0, unch' = 1, pc' = 0
  }

  action doBegin(o: int, v: int, m: int, md: int): bool = {
    val r = beginT(cur, m, v, o, md)
    val fresh = r.code == 0 and md <= 1
    record("begin", o, v, m, md, r,
      if (fresh and o == 1) last + 1 else h1,
      if (fresh and o == 2) last + 1 else h2,
      if (fresh and o == 3) last + 1 else h3)
  }
  action doComplete(tm: int, s: int, n: int): bool =
    record("complete", tm, s, n, 0, completeT(cur, tokOf(tm, h1, h2, h3, last), s, n), h1, h2, h3)
  action doPoll(tm: int, cap: int): bool =
    record("poll", tm, cap, 0, 0, pollT(cur, tokOf(tm, h1, h2, h3, last), cap), h1, h2, h3)
  action doCancel(tm: int): bool =
    record("cancel", tm, 0, 0, 0, cancelT(cur, tokOf(tm, h1, h2, h3, last)), h1, h2, h3)
  action doClose(o: int): bool =
    record("close", o, 0, 0, 0, closeT(cur, o), h1, h2, h3)

  action doClaim(tm: int): bool =
    record("claim", tm, 0, 0, 0, claimT(cur, tokOf(tm, h1, h2, h3, last)), h1, h2, h3)
  action doPublish(tm: int, s: int, n: int): bool =
    record("publish", tm, s, n, 0, publishT(cur, tokOf(tm, h1, h2, h3, last), s, n), h1, h2, h3)
  action doUnpin(tm: int): bool =
    record("unpin", tm, 0, 0, 0, unpinT(cur, tokOf(tm, h1, h2, h3, last)), h1, h2, h3)

  // ---- random steps ------------------------------------------------------------------------
  action sBegin = {
    nondet o = 0.to(3).oneOf()
    nondet v = 0.to(1).oneOf()
    nondet m = 0.to(1).oneOf()
    nondet md = 0.to(3).oneOf()
    doBegin(o, v, m, md)
  }
  // a well-formed request on the main thread (the interesting transitions)
  action sBeginGood = {
    nondet o = 1.to(3).oneOf()
    nondet md = 0.to(3).oneOf()
    doBegin(o, 1, 1, md)
  }
  action sComplete = {
    nondet tm = 0.to(4).oneOf()
    nondet s = 1.to(3).oneOf()
    nondet n = Set(0, 1, 5, 4095, 4096).oneOf()
    doComplete(tm, s, n)
  }
  action sPoll = {
    nondet tm = 0.to(4).oneOf()
    nondet cap = Set(0, 3, 5, 4096).oneOf()
    doPoll(tm, cap)
  }
  action sCancel = {
    nondet tm = 0.to(4).oneOf()
    doCancel(tm)
  }
  action sClose = {
    nondet o = 0.to(3).oneOf()
    doClose(o)
  }

  action step = all {
    any { sBegin, sBeginGood, sBeginGood, sComplete, sComplete, sPoll, sPoll, sCancel, sClose },
    pc' = pc
  }

  // ---- invariants -------------------------------------------------------------------------------
  def slotOk(ph: int, st: int, ln: int, ob: int, sh: int, id: int, ow: int, pins: int, cl: int): bool = and {
    ph == 0 or ph == 2 or ph == 3 or ph == 4,
    pins == 0 or (pins == 1 and cl == 1),
    (ph == 0) implies (pins == 0 and cl == 0),
    // revoked but pinned: nothing is released before the unpin
    (ph == 4) implies (pins == 1 and ob == 1 and id > 0 and ow >= 1 and ow <= 3),
    // a free slot is empty: nothing is held and no user bytes remain
    (ph == 0) implies (st == 0 and ln == 0 and ob == 0 and sh == 0 and id == 0 and ow == 0),
    // pending: observer and sheet live, no result
    (ph == 2) implies (ob == 1 and sh == 1 and st == 0 and ln == 0 and id > 0 and ow >= 1 and ow <= 3),
    // done: the sheet is already released, the observer waits for the poll or the close
    (ph == 3) implies (ob == 1 and sh == pins and st >= 1 and st <= 3 and id > 0 and ow >= 1 and ow <= 3),
    // only a chosen result carries bytes, between 1 and 4095
    (st == 3) implies (ln >= 1 and ln <= 4095),
    (st != 3) implies (ln == 0)
  }

  val safe: bool = and {
    slotOk(ph0, st0, ln0, ob0, sh0, id0, ow0, pins0, cl0),
    slotOk(ph1, st1, ln1, ob1, sh1, id1, ow1, pins1, cl1),
    // every native resource is accounted for: acquired minus released equals what is live
    accS == relS + sh0 + sh1,
    accO == relO + ob0 + ob1,
    accS == accO,
    // one parent never holds two requests; ids are unique, positive and never reused
    (ph0 != 0 and ph1 != 0) implies (ow0 != ow1 and id0 != id1),
    id0 <= last, id1 <= last,
    // refused or ignored operations change nothing
    (op == "begin" and code != 0) implies unch == 1,
    (op == "complete" and code == 0) implies unch == 1,
    (op == "poll" and (code == 0 or code == 1)) implies unch == 1,
    (op == "cancel" and code == 0) implies unch == 1,
    (op == "close" and code == 0) implies unch == 1,
    (op == "claim" and code == 0) implies unch == 1,
    (op == "publish" and code == 0) implies unch == 1,
    (op == "unpin" and code == 0) implies unch == 1
  }

  // ---- directed witnesses ---------------------------------------------------------------------------
  pure def mk(n: str, w: int, x: int, y: int, z: int): Op = { o: n, w: w, x: x, y: y, z: z }

  action runScript(script: List[Op]): bool = {
    val s = nth(script, pc)
    all {
      pc < length(script),
      if (s.o == "begin") doBegin(s.w, s.x, s.y, s.z)
      else if (s.o == "complete") doComplete(s.w, s.x, s.y)
      else if (s.o == "poll") doPoll(s.w, s.x)
      else if (s.o == "cancel") doCancel(s.w)
      else if (s.o == "claim") doClaim(s.w)
      else if (s.o == "publish") doPublish(s.w, s.x, s.y)
      else if (s.o == "unpin") doUnpin(s.w)
      else doClose(s.w),
      pc' = pc + 1
    }
  }

  // two parents: independent requests, the same parent refused, a third refused for lack of
  // records, cancelling one leaves the other, which then completes and is delivered once
  pure val twoOwnersScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("begin", 2, 1, 1, 0), mk("begin", 1, 1, 1, 0), mk("begin", 3, 1, 1, 0),
    mk("cancel", 0, 0, 0, 0), mk("poll", 1, 64, 0, 0), mk("complete", 1, 3, 5, 0), mk("poll", 1, 64, 0, 0)
  ]
  action twoOwners = runScript(twoOwnersScript)
  val twoOwnersDone: bool = and { pc == 8, op == "poll", code == 4, aux == 5, ph0 == 0, ph1 == 0, ow1 == 0, accS == relS, accO == relO }

  // reuse: a consumed parent starts again; the old handle is stale, the new one pending
  pure val reuseScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("cancel", 0, 0, 0, 0), mk("poll", 0, 64, 0, 0), mk("begin", 1, 1, 1, 0), mk("poll", 0, 64, 0, 0)
  ]
  action reuse = runScript(reuseScript)
  val reuseDone: bool = and { pc == 5, op == "poll", code == 1, ph0 == 2, id0 == 2, h1 == 2 }

  // duplicate: the second completion is refused, the result is delivered once, then stale
  pure val duplicateScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("complete", 0, 3, 5, 0), mk("complete", 0, 1, 0, 0), mk("poll", 0, 64, 0, 0), mk("poll", 0, 64, 0, 0)
  ]
  action duplicate = runScript(duplicateScript)
  val duplicateDone: bool = and { pc == 5, op == "poll", code == 0, ph0 == 0, ph1 == 0, accS == relS, accO == relO }

  // rollback: a failure before the sheet start and a parent closed during setup leave no
  // record; a normal request is admitted, then closed with its sheet ended once
  pure val rollbackScript: List[Op] = [
    mk("begin", 1, 1, 1, 2), mk("begin", 1, 1, 1, 3), mk("begin", 1, 1, 1, 0), mk("close", 1, 0, 0, 0), mk("close", 1, 0, 0, 0)
  ]
  action rollback = runScript(rollbackScript)
  val rollbackDone: bool = and { pc == 5, op == "close", code == 0, ph0 == 0, ph1 == 0, last == 3, accS == 3, relS == 3 }

  // stale completion: a completion after cancel and a future id find no record; an inline
  // result is revoked by a short poll that still consumes it
  pure val staleScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("cancel", 0, 0, 0, 0), mk("complete", 0, 3, 5, 0), mk("begin", 2, 1, 1, 1),
    mk("poll", 1, 3, 0, 0), mk("poll", 1, 64, 0, 0), mk("complete", 3, 3, 5, 0)
  ]
  action stale = runScript(staleScript)
  val staleDone: bool = and { pc == 7, op == "complete", code == 0, ph0 == 0, ph1 == 0, accO == relO }

  // close: an unread choice is revoked by the parent's close, once
  pure val closeScript: List[Op] = [
    mk("begin", 1, 1, 1, 1), mk("close", 1, 0, 0, 0), mk("poll", 0, 64, 0, 0), mk("begin", 0, 1, 0, 0)
  ]
  action closeUnread = runScript(closeScript)
  val closeUnreadDone: bool = and { pc == 4, op == "begin", code == 1, ph0 == 0, ph1 == 0, accO == relO }

  // revoked during extraction: the parent stays busy and nothing is released until the unpin,
  // the stale publish is refused, and only then does a fresh request get a new id
  pure val revokeCancelScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("claim", 0, 0, 0, 0), mk("cancel", 0, 0, 0, 0), mk("begin", 1, 1, 1, 0),
    mk("publish", 0, 3, 5, 0), mk("unpin", 0, 0, 0, 0), mk("begin", 1, 1, 1, 0)
  ]
  action revokeCancel = runScript(revokeCancelScript)
  val revokeCancelDone: bool = and { pc == 7, op == "begin", code == 0, ph0 == 2, id0 == 2 }

  pure val revokeCloseScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("claim", 0, 0, 0, 0), mk("close", 1, 0, 0, 0), mk("begin", 1, 1, 1, 0),
    mk("publish", 0, 3, 5, 0), mk("unpin", 0, 0, 0, 0), mk("begin", 1, 1, 1, 0)
  ]
  action revokeClose = runScript(revokeCloseScript)
  val revokeCloseDone: bool = and { pc == 7, op == "begin", code == 0, ph0 == 2, id0 == 2 }

  // the same three parts without a revocation deliver the choice
  pure val splitSuccessScript: List[Op] = [
    mk("begin", 1, 1, 1, 0), mk("claim", 0, 0, 0, 0), mk("publish", 0, 3, 5, 0), mk("unpin", 0, 0, 0, 0),
    mk("poll", 0, 64, 0, 0)
  ]
  action splitSuccess = runScript(splitSuccessScript)
  val splitSuccessDone: bool = and { pc == 5, op == "poll", code == 4, aux == 5, ph0 == 0, accO == relO }
}
