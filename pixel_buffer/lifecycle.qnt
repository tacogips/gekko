// Finite model of the CoreVideo pixel buffer pool lifecycle (pixel_buffer/design.md, "Retirement
// protocol" and "Decision order and storage"). pixel_buffer/replay drives the REAL
// decisions.apply from the action columns alone (act) and compares status, ticket, path,
// effects, cumulative effects and every state field. The Quint reducer is written independently
// of Decisions.lean and decisions.odin; the vector comparison ties all three together.
//
// Encodings (identical to pixel_buffer/decisions/decisions.odin):
//   status 0 Ok 1 Owner 2 Closed 3 Busy 4 Input 5 Format 6 Dimensions 7 Layout 8 Overflow
//          9 Not_Shareable 10 Full 11 Exhausted 12 Allocation 13 Mapping 14 Device 15 Access
//          16 Stale 17 Duplicate 18 Phase 19 Target 20 Encoding 21 Pending 22 GPU_Error
//   phase  0 Vacant 1 Ready 2 Bound 3 In_Flight      path 0 None 1 Direct 2 Copy
//   cmd    0 Not_Enqueued 1 Submitted 2 Completed 3 Error 4 Unknown
//   afail  0 none 1 Allocation 2 Mapping 3 Device 4 Layout 5 Access
//   dfail  0 none 1 Input 2 Device 3 Target 4 Encoding 5 Phase
//   failAt 0 none, else the failed 1-based init obligation (1 storage, 3 cache, 4/5 pipelines)
// Two slots. The Odin reducer scans up to sixteen; its unit tests cover the wider scan.
// Fx counts: epoch reservation, pool acquire/release (pa, pr), input (ia, ir), image (ma, mr),
// command (ca, cr), submit observation, cache flush.
module lifecycle {
  type Fx = { epoch: int, pa: int, pr: int, ia: int, ir: int, ma: int, mr: int, ca: int, cr: int, sub: int, fl: int }
  type Sl = { ph: int, gen: int, path: int }
  type Tk = { o: int, g: int, s: int }
  type S = { last: int, owner: int, cap: int, sl: List[Sl] }
  type A = {
    op: str, ident: bool, reent: bool, capArg: int, ready: bool, failAt: int, srcNil: bool,
    layStatus: int, layPath: int, afail: int, part: bool, dfail: int, cmd: int,
    tOwner: int, tGen: int, tSlot: int
  }
  type R = { s: S, st: int, idx: int, tk: Tk, path: int, fx: Fx }

  var act: A
  var status: int
  var idx: int
  var tk: Tk
  var path: int
  var fx: Fx
  var tot: Fx
  var last: int
  var owner: int
  var cap: int
  var sl: List[Sl]

  pure val MAXU: int = 18446744073709551615
  pure val noFx: Fx = { epoch: 0, pa: 0, pr: 0, ia: 0, ir: 0, ma: 0, mr: 0, ca: 0, cr: 0, sub: 0, fl: 0 }
  pure val vac: Sl = { ph: 0, gen: 0, path: 0 }
  pure val tk0: Tk = { o: 0, g: 0, s: 0 }
  pure val startA: A = {
    op: "start", ident: false, reent: false, capArg: 1, ready: true, failAt: 0, srcNil: false,
    layStatus: 0, layPath: 1, afail: 0, part: false, dfail: 0, cmd: 0, tOwner: 0, tGen: 0, tSlot: 0
  }

  pure def addFx(a: Fx, b: Fx): Fx = {
    epoch: a.epoch + b.epoch, pa: a.pa + b.pa, pr: a.pr + b.pr, ia: a.ia + b.ia, ir: a.ir + b.ir,
    ma: a.ma + b.ma, mr: a.mr + b.mr, ca: a.ca + b.ca, cr: a.cr + b.cr, sub: a.sub + b.sub, fl: a.fl + b.fl
  }

  pure def b2i(b: bool): int = if (b) 1 else 0

  pure def rej(s: S, c: int): R = { s: s, st: c, idx: 0, tk: tk0, path: 0, fx: noFx }

  pure def setSlot(s: S, i: int, v: Sl): S = { ...s, sl: s.sl.replaceAt(i, v) }

  pure def vacOf(x: Sl): Sl = { ph: 0, gen: x.gen, path: 0 }

  pure def relFx(x: Sl, cm: int, sub: int): Fx =
    { ...noFx, ir: 1, mr: 1, cr: cm, sub: sub, fl: if (x.path == 1) 1 else 0 }

  pure def failStatus(at: int): int =
    if (at == 3) 13 else if (at == 6 or at == 7) 12 else if (at >= 4) 20 else 12

  pure def failPrefix(at: int): int = if (at == 6) 2 else if (at == 7) 3 else at - 1

  pure def afStatus(a: int): int =
    if (a == 1) 12 else if (a == 2) 13 else if (a == 3) 14 else if (a == 4) 7 else 15

  pure def dfStatus(d: int): int =
    if (d == 1) 4 else if (d == 2) 14 else if (d == 3) 19 else if (d == 4) 20 else 18

  pure def pick(s: S): int =
    if (s.cap > 0 and s.sl.nth(0).ph == 0 and s.sl.nth(0).gen < MAXU) 0
    else if (s.cap > 1 and s.sl.nth(1).ph == 0 and s.sl.nth(1).gen < MAXU) 1
    else 2

  pure def anyVacant(s: S): bool =
    (s.cap > 0 and s.sl.nth(0).ph == 0) or (s.cap > 1 and s.sl.nth(1).ph == 0)

  pure def gate(s: S, a: A): int =
    if (a.tOwner != s.owner) 1
    else if (a.tSlot >= s.cap) 16
    else if (a.tGen == 0) 16
    else if (a.tGen != s.sl.nth(a.tSlot).gen) 16
    else if (s.sl.nth(a.tSlot).ph == 0) 17
    else 0

  pure def tInit(s: S, a: A): R =
    if (s.owner != 0) rej(s, 3)
    else if (a.capArg < 1 or a.capArg > 16 or not(a.ready)) rej(s, 4)
    else if (s.last == MAXU) rej(s, 11)
    else if (a.failAt != 0)
      { s: { ...s, last: s.last + 1 }, st: failStatus(a.failAt), idx: 0, tk: tk0, path: 0,
        fx: { ...noFx, epoch: 1, pa: failPrefix(a.failAt), pr: failPrefix(a.failAt) } }
    else
      { s: { last: s.last + 1, owner: s.last + 1, cap: a.capArg, sl: [vac, vac] }, st: 0, idx: 0, tk: tk0, path: 0,
        fx: { ...noFx, epoch: 1, pa: 5 } }

  pure def tDestroy(s: S): R =
    if (s.owner == 0) rej(s, 0)
    else if (s.sl.nth(0).ph != 0 or s.sl.nth(1).ph != 0) rej(s, 3)
    else { s: { last: s.last, owner: 0, cap: 0, sl: [vac, vac] }, st: 0, idx: 0, tk: tk0, path: 0, fx: { ...noFx, pr: 5 } }

  pure def tAcquire(s: S, a: A): R = {
    val i = pick(s)
    val j = if (i == 2) 0 else i
    val g = s.sl.nth(j).gen + 1
    if (a.srcNil) rej(s, 4)
    else if (a.layStatus != 0) rej(s, a.layStatus)
    else if (i == 2) rej(s, if (anyVacant(s)) 11 else 10)
    else if (a.afail != 0)
      { s: s, st: afStatus(a.afail), idx: 0, tk: tk0, path: 0,
        fx: { ...noFx, ia: 1, ir: 1, ma: b2i(a.part), mr: b2i(a.part), fl: if (a.layPath == 1) 1 else 0 } }
    else
      { s: setSlot(s, j, { ph: 1, gen: g, path: a.layPath }), st: 0, idx: j, tk: { o: s.owner, g: g, s: j },
        path: a.layPath, fx: { ...noFx, ia: 1, ma: 1 } }
  }

  pure def tDraw(s: S, a: A): R = {
    val gt = gate(s, a)
    if (gt != 0) rej(s, gt)
    else {
      val x = s.sl.nth(a.tSlot)
      if (x.ph != 1) rej(s, 18)
      else if (a.dfail != 0) rej(s, dfStatus(a.dfail))
      else { s: setSlot(s, a.tSlot, { ph: 2, gen: x.gen, path: x.path }), st: 0, idx: 0, tk: tk0, path: x.path,
             fx: { ...noFx, ca: 1 } }
    }
  }

  pure def tCancel(s: S, a: A): R = {
    val gt = gate(s, a)
    if (gt != 0) rej(s, gt)
    else {
      val x = s.sl.nth(a.tSlot)
      if (x.ph == 1)
        { s: setSlot(s, a.tSlot, vacOf(x)), st: 0, idx: 0, tk: tk0, path: 0, fx: relFx(x, 0, 0) }
      else if (x.ph == 2 and a.cmd == 0)
        { s: setSlot(s, a.tSlot, vacOf(x)), st: 0, idx: 0, tk: tk0, path: 0, fx: relFx(x, 1, 0) }
      else rej(s, 18)
    }
  }

  pure def tPoll(s: S, a: A): R = {
    val gt = gate(s, a)
    if (gt != 0) rej(s, gt)
    else {
      val x = s.sl.nth(a.tSlot)
      if (x.ph == 1) rej(s, 18)
      else if (a.cmd == 1)
        (if (x.ph == 2)
          { s: setSlot(s, a.tSlot, { ph: 3, gen: x.gen, path: x.path }), st: 21, idx: 0, tk: tk0, path: 0,
            fx: { ...noFx, sub: 1 } }
         else rej(s, 21))
      else if (a.cmd == 2 or a.cmd == 3)
        { s: setSlot(s, a.tSlot, vacOf(x)), st: if (a.cmd == 2) 0 else 22, idx: 0, tk: tk0, path: 0,
          fx: relFx(x, 1, if (x.ph == 2) 1 else 0) }
      else rej(s, 21)
    }
  }

  pure def trans(s: S, a: A): R =
    if (a.ident) rej(s, 1)
    else if (a.reent) rej(s, 3)
    else if (a.op == "init") tInit(s, a)
    else if (a.op == "destroy") tDestroy(s)
    else if (s.owner == 0) rej(s, 2)
    else if (a.op == "acquire") tAcquire(s, a)
    else if (a.op == "draw") tDraw(s, a)
    else if (a.op == "cancel") tCancel(s, a)
    else tPoll(s, a)

  // ---- actions ----------------------------------------------------------------------
  val cur: S = { last: last, owner: owner, cap: cap, sl: sl }

  action init = all {
    act' = startA,
    status' = 0,
    idx' = 0,
    tk' = tk0,
    path' = 0,
    fx' = noFx,
    tot' = noFx,
    last' = 0,
    owner' = 0,
    cap' = 0,
    sl' = [vac, vac]
  }

  // Directed initial conditions near saturation. The cumulative effects already account for
  // the live obligations so the ledger invariant holds from the first row.
  // The start row's layStatus names the scenario so the replay rebuilds the initial state
  // itself and then compares it with the trace: 0 closed, 1 near the last epoch, 2 saturated.
  action initNearMax = all {
    act' = { ...startA, layStatus: 1 }, status' = 0, idx' = 0, tk' = tk0, path' = 0, fx' = noFx, tot' = noFx,
    last' = MAXU - 1, owner' = 0, cap' = 0, sl' = [vac, vac]
  }

  action initSaturated = all {
    act' = { ...startA, layStatus: 2 }, status' = 0, idx' = 0, tk' = tk0, path' = 0, fx' = noFx,
    tot' = { ...noFx, epoch: 3, pa: 5 },
    last' = 3, owner' = 3, cap' = 2, sl' = [{ ph: 0, gen: MAXU, path: 0 }, { ph: 0, gen: MAXU - 1, path: 0 }]
  }

  action doApply(a: A): bool = {
    val r = trans(cur, a)
    all {
      act' = a,
      status' = r.st,
      idx' = r.idx,
      tk' = r.tk,
      path' = r.path,
      fx' = r.fx,
      tot' = addFx(tot, r.fx),
      last' = r.s.last,
      owner' = r.s.owner,
      cap' = r.s.cap,
      sl' = r.s.sl
    }
  }

  pure def initA(c: int): A = { ...startA, op: "init", capArg: c }
  pure val destroyA: A = { ...startA, op: "destroy" }
  pure def acq(p: int): A = { ...startA, op: "acquire", layPath: p }
  pure def drw(o: int, g: int, s: int): A = { ...startA, op: "draw", tOwner: o, tGen: g, tSlot: s }
  pure def can(o: int, g: int, s: int, c: int): A = { ...startA, op: "cancel", tOwner: o, tGen: g, tSlot: s, cmd: c }
  pure def pol(o: int, g: int, s: int, c: int): A = { ...startA, op: "poll", tOwner: o, tGen: g, tSlot: s, cmd: c }

  // ---- random exploration -----------------------------------------------------------
  // The policy is guided by the phase of one chosen slot so that every protocol edge is reached
  // often in 50 steps: submit observation (poll cmd 1), normal completion (cmd 2 or terminal
  // after Pending), GPU error (cmd 3), abandonment (cancel of a Bound slot, cmd 0), slot reuse,
  // pool pressure (Full), failed imports, stale and wrong-owner tickets, reentry and identity
  // faults. The perturbation q (20 values) injects one fault in about half the steps and
  // leaves the rest valid.
  action step = {
    nondet r = 0.to(99).oneOf()
    nondet ts = 0.to(1).oneOf()
    nondet q = 0.to(39).oneOf()
    nondet lp = 0.to(1).oneOf()
    nondet ca = 0.to(3).oneOf()
    nondet fa = 0.to(5).oneOf()
    val x = sl.nth(ts)
    val initFail = if (q == 10) (if (fa == 0) 1 else if (fa == 1) 3 else if (fa == 2) 4 else if (fa == 3) 5 else if (fa == 4) 6 else 7) else 0
    val initB = { ...initA(if (ca == 0) 1 else 2), failAt: initFail, ready: q != 11, capArg: if (q == 12) 17 else if (ca == 0) 1 else 2 }
    val acqB = { ...acq(lp + 1),
      afail: if (q == 6) 2 else if (q == 7) 3 else if (q == 8) 5 else 0,
      part: q != 8,
      layStatus: if (q == 4) 7 else if (q == 5) 9 else 0,
      srcNil: q == 9 }
    val drwB = { ...drw(owner, x.gen, ts), dfail: if (q == 13) 1 + fa % 5 else 0 }
    val act0 =
      if (owner == 0)
        (if (r < 75) initB else if (r < 85) acqB else if (r < 95) pol(owner, x.gen, ts, 2) else destroyA)
      else if (r < 3) destroyA
      else if (r < 8) initB
      else if (x.ph == 0)
        (if (r < 70) acqB else if (r < 80) pol(owner, x.gen, ts, 2) else if (r < 90) can(owner, x.gen, ts, 0) else drwB)
      else if (x.ph == 1)
        (if (r < 45) drwB else if (r < 70) can(owner, x.gen, ts, 0) else if (r < 85) acqB else pol(owner, x.gen, ts, 2))
      else if (x.ph == 2)
        (if (r < 30) pol(owner, x.gen, ts, 1) else if (r < 45) pol(owner, x.gen, ts, 2)
         else if (r < 50) pol(owner, x.gen, ts, 3) else if (r < 65) can(owner, x.gen, ts, 0)
         else if (r < 75) can(owner, x.gen, ts, 1) else if (r < 85) acqB else drwB)
      else
        (if (r < 45) pol(owner, x.gen, ts, 2) else if (r < 70) pol(owner, x.gen, ts, 1)
         else if (r < 75) pol(owner, x.gen, ts, 3) else if (r < 85) can(owner, x.gen, ts, 0) else acqB)
    val a =
      if (q == 14) { ...act0, tGen: act0.tGen + 1 }
      else if (q == 15) { ...act0, tOwner: act0.tOwner + 1 }
      else if (q == 16) { ...act0, reent: true }
      else if (q == 17) { ...act0, ident: true }
      else if (q == 18) { ...act0, tGen: if (act0.tGen > 1) act0.tGen - 1 else 0 }
      else act0
    doApply(a)
  }

  // ---- invariants -----------------------------------------------------------------------
  val liveIn: int = sl.indices().filter(i => sl.nth(i).ph != 0).size()
  val liveCm: int = sl.indices().filter(i => sl.nth(i).ph >= 2).size()

  val wf: bool = and {
    owner <= last,
    cap >= 0, cap <= 2,
    owner != 0 or (cap == 0 and liveIn == 0),
    owner == 0 or cap > 0,
    sl.indices().forall(i => (i < cap or sl.nth(i) == vac) and
      (sl.nth(i).ph != 0 or sl.nth(i).path == 0) and
      (sl.nth(i).ph == 0 or (sl.nth(i).path != 0 and sl.nth(i).gen > 0)))
  }

  val balanced: bool = and {
    tot.pa - tot.pr == (if (owner == 0) 0 else 5),
    tot.ia - tot.ir == liveIn,
    tot.ma - tot.mr == liveIn,
    tot.ca - tot.cr == liveCm,
    tot.epoch >= 0
  }

  val safe: bool = and { wf, balanced }

  // ---- directed witnesses (replayed in Odin) -------------------------------------------
  // Owner 1 is the first init. Tickets are (owner, generation, slot).

  // Fill A and B, reject C, submit A then B, delay A, reject its cancel and destroy, complete B
  // first, reuse B's slot for C, reject the stale B ticket without touching C, finish A and
  // abandon C after a definitive discard.
  run pressureTest =
    init
      .then(doApply(initA(2))).expect(safe and status == 0 and owner == 1)
      .then(doApply(acq(1))).expect(safe and status == 0 and tk == { o: 1, g: 1, s: 0 })
      .then(doApply(acq(2))).expect(safe and status == 0 and tk == { o: 1, g: 1, s: 1 })
      .then(doApply(acq(1))).expect(safe and status == 10 and fx == noFx)
      .then(doApply(drw(1, 1, 0))).expect(safe and status == 0 and fx.ca == 1)
      .then(doApply(drw(1, 1, 1))).expect(safe and status == 0 and fx.ca == 1)
      .then(doApply(pol(1, 1, 0, 1))).expect(safe and status == 21 and fx.sub == 1 and sl.nth(0).ph == 3)
      .then(doApply(pol(1, 1, 1, 1))).expect(safe and status == 21 and sl.nth(1).ph == 3)
      .then(doApply(pol(1, 1, 0, 1))).expect(safe and status == 21 and fx == noFx)
      .then(doApply(can(1, 1, 0, 0))).expect(safe and status == 18 and fx == noFx)
      .then(doApply(destroyA)).expect(safe and status == 3)
      .then(doApply(pol(1, 1, 1, 2))).expect(safe and status == 0 and sl.nth(1).ph == 0 and fx.cr == 1 and fx.mr == 1 and fx.ir == 1 and fx.fl == 0)
      .then(doApply(acq(1))).expect(safe and status == 0 and tk == { o: 1, g: 2, s: 1 })
      .then(doApply(pol(1, 1, 1, 2))).expect(safe and status == 16 and fx == noFx and sl.nth(1).ph == 1 and sl.nth(1).gen == 2)
      .then(doApply(pol(1, 1, 0, 2))).expect(safe and status == 0 and sl.nth(0).ph == 0)
      .then(doApply(drw(1, 2, 1))).expect(safe and status == 0)
      .then(doApply(can(1, 2, 1, 0))).expect(safe and status == 0 and sl.nth(1).ph == 0 and fx.cr == 1)
      .then(doApply(destroyA)).expect(safe and status == 0 and owner == 0 and tot.pa == tot.pr and tot.ia == tot.ir and tot.ma == tot.mr and tot.ca == tot.cr)

  // A failed import consumes no generation; the retry gets generation one.
  run failedImportTest =
    init
      .then(doApply(initA(1))).expect(safe and status == 0)
      .then(doApply({ ...acq(1), afail: 2, part: true })).expect(safe and status == 13 and fx.ia == 1 and fx.ir == 1 and fx.ma == 1 and fx.mr == 1 and fx.fl == 1 and sl.nth(0).gen == 0)
      .then(doApply({ ...acq(2), afail: 5, part: true })).expect(safe and status == 15 and fx.fl == 0)
      .then(doApply({ ...acq(1), layStatus: 7 })).expect(safe and status == 7 and fx == noFx)
      .then(doApply(acq(1))).expect(safe and status == 0 and tk == { o: 1, g: 1, s: 0 })
      .then(doApply({ ...drw(1, 1, 0), dfail: 4 })).expect(safe and status == 20 and fx == noFx and sl.nth(0).ph == 1)
      .then(doApply({ ...drw(1, 1, 0), dfail: 2 })).expect(safe and status == 14 and sl.nth(0).ph == 1)
      .then(doApply(drw(1, 1, 0))).expect(safe and status == 0 and sl.nth(0).ph == 2)
      .then(doApply(drw(1, 1, 0))).expect(safe and status == 18 and sl.nth(0).ph == 2)

  // Ready cancel, duplicate release, wrong owner and a closed pool.
  run readyCancelTest =
    init
      .then(doApply(acq(1))).expect(safe and status == 2)
      .then(doApply(initA(1))).expect(safe and status == 0)
      .then(doApply(acq(2))).expect(safe and status == 0)
      .then(doApply(can(1, 1, 0, 0))).expect(safe and status == 0 and fx.ir == 1 and fx.mr == 1 and fx.fl == 0)
      .then(doApply(can(1, 1, 0, 0))).expect(safe and status == 17 and fx == noFx)
      .then(doApply(drw(9, 1, 0))).expect(safe and status == 1 and fx == noFx)
      .then(doApply(pol(1, 1, 0, 2))).expect(safe and status == 17)
      .then(doApply(destroyA)).expect(safe and status == 0)
      .then(doApply(destroyA)).expect(safe and status == 0 and fx == noFx)
      .then(doApply(pol(1, 1, 0, 2))).expect(safe and status == 2)

  // The GPU finishes with an error, and a fast terminal completes without an interim poll.
  run terminalErrorTest =
    init
      .then(doApply(initA(2))).expect(safe)
      .then(doApply(acq(1))).expect(safe and status == 0)
      .then(doApply(drw(1, 1, 0))).expect(safe and status == 0)
      .then(doApply(pol(1, 1, 0, 3))).expect(safe and status == 22 and fx.sub == 1 and fx.cr == 1 and sl.nth(0).ph == 0)
      .then(doApply(acq(2))).expect(safe and status == 0 and tk == { o: 1, g: 2, s: 0 })
      .then(doApply(drw(1, 2, 0))).expect(safe and status == 0)
      .then(doApply(pol(1, 2, 0, 2))).expect(safe and status == 0 and fx.sub == 1 and fx.cr == 1 and fx.fl == 0)

  run fastTerminalTest =
    init
      .then(doApply(initA(1))).expect(safe)
      .then(doApply(acq(1))).expect(safe and status == 0)
      .then(doApply(drw(1, 1, 0))).expect(safe and status == 0)
      .then(doApply(pol(1, 1, 0, 4))).expect(safe and status == 21 and fx == noFx and sl.nth(0).ph == 2)
      .then(doApply(pol(1, 1, 0, 0))).expect(safe and status == 21 and sl.nth(0).ph == 2)
      .then(doApply(pol(1, 1, 0, 2))).expect(safe and status == 0 and fx.sub == 1 and fx.fl == 1)

  // A failed init burns its epoch. The next init gets a gap and the old owner is rejected.
  run epochGapTest =
    init
      .then(doApply({ ...initA(1), failAt: 3 })).expect(safe and status == 13 and last == 1 and owner == 0 and fx.pa == 2 and fx.pr == 2 and fx.epoch == 1)
      .then(doApply({ ...initA(1), failAt: 1 })).expect(safe and status == 12 and last == 2 and fx.pa == 0)
      .then(doApply({ ...initA(1), failAt: 5 })).expect(safe and status == 20 and last == 3 and fx.pa == 4)
      .then(doApply({ ...initA(0) })).expect(safe and status == 4 and last == 3 and fx == noFx)
      .then(doApply({ ...initA(1), ready: false })).expect(safe and status == 4 and last == 3)
      .then(doApply(initA(1))).expect(safe and status == 0 and owner == 4 and last == 4)
      .then(doApply(initA(1))).expect(safe and status == 3 and last == 4)
      .then(doApply(acq(1))).expect(safe and status == 0 and tk.o == 4)
      .then(doApply(drw(3, 1, 0))).expect(safe and status == 1)
      .then(doApply({ ...acq(1), reent: true })).expect(safe and status == 3 and fx == noFx)
      .then(doApply({ ...acq(1), ident: true })).expect(safe and status == 1 and fx == noFx)

  // The final epoch is burned and then refused without wrap.
  run exhaustionTest =
    initNearMax
      .then(doApply(initA(1))).expect(safe and status == 0 and owner == MAXU and last == MAXU)
      .then(doApply(destroyA)).expect(safe and status == 0 and last == MAXU and owner == 0)
      .then(doApply(initA(1))).expect(safe and status == 11 and last == MAXU and fx == noFx)

  // Generation saturation: a slot at the maximum generation is never reused for this owner.
  run saturationTest =
    initSaturated
      .then(doApply(acq(1))).expect(safe and status == 0 and tk == { o: 3, g: MAXU, s: 1 })
      .then(doApply(acq(1))).expect(safe and status == 11 and fx == noFx)
      .then(doApply(can(3, MAXU, 1, 0))).expect(safe and status == 0 and sl.nth(1).gen == MAXU)
      .then(doApply(acq(1))).expect(safe and status == 11)
      .then(doApply(acq(1))).expect(safe and status == 11 and sl.nth(0).gen == MAXU and sl.nth(1).ph == 0)
}
