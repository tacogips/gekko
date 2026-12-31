// Finite model of the gputest fixture lifecycle (gputest/design.md, "Shared transition
// contract", extended by gputest/scopes/design.md). gputest/replay drives the REAL
// lifecycle.transition from the action columns alone (act) and compares status, effects,
// cumulative effects and every snapshot field.
//
// Encodings (identical to gputest/lifecycle/lifecycle.odin):
//   phase   0 Empty 1 Recording 2 Encoding 3 Observing 4 Sealed 5 Submitted 6 Completed
//           7 Failed 8 Discard_Required
//   storage 0 None 1 Shared 2 Private
//   scope   0 None 1 Absent 2 Completed_Borrow
//   status  0 Ok 1 Owner 2 Phase 3 Busy 4 Bad_Input 5 Overflow 6 Device_Mismatch 7 Unavailable
//           8 Allocation 9 Observation 10 Pending 11 GPU_Error 12 Not_Staged 13 Unsupported
//   outcome 0 Success 1 Bad_Input 2 Device_Mismatch 3 Overflow 4 Unavailable 5 Allocation
//           6 Observation 7 Pending 8 GPU_Error 9 Unsupported (make_diag only)
// Two colors (slot 0, 1), two commands, one diagnostic pass. Absent color index is -1.
// The expected generation columns select the current binding (good) or a stale one (+3).
// Generation exhaustion at max(u64) is exercised by the directed Odin tests, not here.
//
// Guard order (identical to lifecycle.odin): identity (imm) -> malformed Unsupported outcome
// (status 4 for every op but make_diag) -> inactive-slot shortcuts -> expected generations and
// links (1) -> inactive fixture (2) -> scope exits -> reservation (3) -> operation guards.
module lifecycle {
  type Fx = { acq: int, rel: int, pin: int, unp: int, opn: int, end: int, blt: int, sub: int, wt: int, cp: int }
  type F = { live: bool, gen: int, next: int, children: int, scope: int, scope_cmd_gen: int, observing_count: int }
  type C = { live: bool, gen: int, fgen: int, stor: int, pin: int }
  type D = { live: bool, gen: int, fgen: int, has_target: bool }
  type K = { ph: int, gen: int, fgen: int, ci: int, cgen: int, staged: bool, consumed: bool }
  type S = { f: F, c: List[C], d: D, k: List[K] }
  type A = {
    op: str, slot: int, cidx: int, stor: int, egen: int, epgen: int, imm: bool, outcome: int,
    opens: int, cbok: bool, fault: bool, imb: bool,
    has_target: bool, pipeline_absent: bool, callback_nil: bool
  }
  type R = { s: S, st: int, fx: Fx }

  var act: A
  var status: int
  var fx: Fx
  var tot: Fx
  var f: F
  var c: List[C]
  var d: D
  var k: List[K]

  pure val noFx: Fx = { acq: 0, rel: 0, pin: 0, unp: 0, opn: 0, end: 0, blt: 0, sub: 0, wt: 0, cp: 0 }
  pure val c0: C = { live: false, gen: 0, fgen: 0, stor: 0, pin: 0 }
  pure val k0: K = { ph: 0, gen: 0, fgen: 0, ci: -1, cgen: 0, staged: false, consumed: false }
  pure val f0: F = { live: false, gen: 0, next: 1, children: 0, scope: 0, scope_cmd_gen: 0, observing_count: 0 }
  pure val d0: D = { live: false, gen: 0, fgen: 0, has_target: false }
  pure val startA: A = {
    op: "start", slot: 0, cidx: 0, stor: 0, egen: 0, epgen: 0, imm: false, outcome: 0,
    opens: 0, cbok: true, fault: false, imb: false,
    has_target: false, pipeline_absent: false, callback_nil: false
  }

  pure def addFx(a: Fx, b: Fx): Fx = {
    acq: a.acq + b.acq, rel: a.rel + b.rel, pin: a.pin + b.pin, unp: a.unp + b.unp, opn: a.opn + b.opn,
    end: a.end + b.end, blt: a.blt + b.blt, sub: a.sub + b.sub, wt: a.wt + b.wt, cp: a.cp + b.cp
  }

  // Outcome code -> status code.
  pure def outS(o: int): int = [0, 4, 6, 5, 7, 8, 9, 10, 11, 13].nth(o)

  pure def rej(s: S, st: int): R = { s: s, st: st, fx: noFx }

  pure def ok(s: S, e: Fx): R = { s: s, st: 0, fx: e }

  // ---- fixture ---------------------------------------------------------------------
  pure def tFixture(s: S, a: A): R = {
    val g = s.f
    if (a.op == "init") {
      if (g.live) (if (g.scope != 0) rej(s, 3) else rej(s, 2))
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else ok({ ...s, f: { ...g, live: true, gen: g.next, next: g.next + 1, children: 0 } }, { ...noFx, acq: 1 })
    } else if (a.op == "destroy") {
      if (not(g.live)) rej(s, 0)
      else if (a.egen != g.gen) rej(s, 1)
      else if (g.scope != 0) rej(s, 3)
      else if (g.children != 0) rej(s, 3)
      else ok({ ...s, f: { ...g, live: false } }, { ...noFx, rel: 1 })
    } else {
      // renderer
      if (a.egen != g.gen) rej(s, 1)
      else if (not(g.live)) rej(s, 2)
      else rej(s, 0)
    }
  }

  // ---- colors ----------------------------------------------------------------------
  pure def tColor(s: S, a: A): R = {
    val g = s.f
    val col = s.c.nth(a.slot)
    if (a.op == "release_color" and not(col.live)) rej(s, 0)
    else if (a.epgen != g.gen) rej(s, 1)
    else if (a.op == "make_color") {
      if (g.scope != 0) rej(s, 3)
      else if (not(g.live) or col.live) rej(s, 2)
      else if (a.stor != 1 and a.stor != 2) rej(s, 4)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else ok(
        {
          ...s,
          f: { ...g, next: g.next + 1, children: g.children + 1 },
          c: s.c.replaceAt(a.slot, { live: true, gen: g.next, fgen: g.gen, stor: a.stor, pin: 0 })
        },
        { ...noFx, acq: 1 }
      )
    } else if (a.op == "release_color") {
      if (a.egen != col.gen or col.fgen != g.gen) rej(s, 1)
      else if (g.scope != 0) rej(s, 3)
      else if (col.pin != 0) rej(s, 3)
      else ok(
        {
          ...s,
          f: { ...g, children: g.children - 1 },
          c: s.c.replaceAt(a.slot, { ...col, live: false, stor: 0, fgen: 0 })
        },
        { ...noFx, rel: 1 }
      )
    } else {
      // target
      if (a.egen != col.gen or col.fgen != g.gen) rej(s, 1)
      else if (not(col.live)) rej(s, 2)
      else rej(s, 0)
    }
  }

  // ---- diagnostic pass ---------------------------------------------------------------
  pure def tDiag(s: S, a: A): R = {
    val g = s.f
    val dd = s.d
    val cmd = s.k.nth(a.slot)
    if (a.op == "make_diag") {
      if (a.epgen != g.gen) rej(s, 1)
      else if (g.scope != 0) rej(s, 3)
      else if (not(g.live) or dd.live) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else ok(
        {
          ...s,
          f: { ...g, next: g.next + 1, children: g.children + 1 },
          d: { live: true, gen: g.next, fgen: g.gen, has_target: a.has_target }
        },
        { ...noFx, acq: 1 }
      )
    } else if (a.op == "release_diag") {
      if (not(dd.live)) rej(s, 0)
      else if (a.epgen != g.gen) rej(s, 1)
      else if (a.egen != dd.gen or dd.fgen != g.gen) rej(s, 1)
      else if (g.scope != 0) rej(s, 3)
      else ok(
        { ...s, f: { ...g, children: g.children - 1 }, d: { ...dd, live: false, fgen: 0, has_target: false } },
        { ...noFx, rel: 1 }
      )
    } else if (a.op == "diag_pass") {
      if (not(dd.live) or cmd.ph == 0) rej(s, 2)
      else if (a.epgen != g.gen) rej(s, 1)
      else if (a.egen != dd.gen or dd.fgen != g.gen or cmd.fgen != g.gen) rej(s, 1)
      else if (not(g.live)) rej(s, 2)
      else if (g.scope != 0) rej(s, 3)
      else if (cmd.ph != 1) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else rej(s, 0)
    } else {
      // diag_target: read-only, needs only F and D, allowed during any reservation.
      if (not(dd.live)) rej(s, 2)
      else if (a.epgen != g.gen) rej(s, 1)
      else if (a.egen != dd.gen or dd.fgen != g.gen) rej(s, 1)
      else if (dd.gen == 0 or dd.gen >= g.next or g.gen == 0 or g.gen >= g.next) rej(s, 1)
      else if (not(g.live)) rej(s, 2)
      else if (not(dd.has_target)) rej(s, 2)
      else rej(s, 0)
    }
  }

  // ---- begin ------------------------------------------------------------------------
  pure def tBegin(s: S, a: A): R = {
    val g = s.f
    val col = s.c.nth(a.cidx)
    val cmd = s.k.nth(a.slot)
    if (a.epgen != col.gen or (col.live and col.fgen != g.gen)) rej(s, 1)
    else if (g.scope != 0) rej(s, 3)
    else if (not(g.live) or not(col.live) or cmd.ph != 0) rej(s, 2)
    else if (col.pin != 0) rej(s, 3)
    else if (a.outcome != 0) rej(s, outS(a.outcome))
    else ok(
      {
        ...s,
        f: { ...g, next: g.next + 1, children: g.children + 1 },
        c: s.c.replaceAt(a.cidx, { ...col, pin: g.next }),
        k: s.k.replaceAt(a.slot, { ph: 1, gen: g.next, fgen: g.gen, ci: a.cidx, cgen: col.gen, staged: false, consumed: false })
      },
      { ...noFx, acq: 1, pin: 1 }
    )
  }

  // ---- commands ---------------------------------------------------------------------
  pure def release(s: S, a: A, e: Fx): R = {
    val cmd = s.k.nth(a.slot)
    val col = s.c.nth(cmd.ci)
    ok(
      {
        ...s,
        f: { ...s.f, children: s.f.children - 1 },
        c: s.c.replaceAt(cmd.ci, { ...col, pin: 0 }),
        k: s.k.replaceAt(a.slot, { ...k0, gen: cmd.gen })
      },
      { ...e, unp: 1, rel: 1 }
    )
  }

  pure def withK(s: S, a: A, n: K, e: Fx, st: int): R =
    { s: { ...s, k: s.k.replaceAt(a.slot, n) }, st: st, fx: e }

  // Command update that also replaces the fixture record (scope reservation, observer count).
  pure def withKF(s: S, a: A, n: K, g2: F, e: Fx, st: int): R =
    { s: { ...s, f: g2, k: s.k.replaceAt(a.slot, n) }, st: st, fx: e }

  // Operation guards are split across small functions so the compiled IR stays shallow
  // (the Rust evaluator rejects JSON nested deeper than its recursion limit).
  pure def isCmdA(o: str): bool =
    o == "handle" or o == "pass" or o == "open" or o == "end" or o == "observe_enter" or o == "observe_exit" or o == "stage"

  pure def tCmdA(s: S, a: A, cmd: K): R = {
    val g = s.f
    if (a.op == "handle") {
      if (cmd.ph == 1 or cmd.ph == 2 or cmd.ph == 4) rej(s, 0) else rej(s, 2)
    } else if (a.op == "pass") {
      if (cmd.ph != 1) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else rej(s, 0)
    } else if (a.op == "open") {
      if (cmd.ph != 1) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else withK(s, a, { ...cmd, ph: 2 }, { ...noFx, opn: 1 }, 0)
    } else if (a.op == "end") {
      if (cmd.ph != 2) rej(s, 2) else withK(s, a, { ...cmd, ph: 1 }, { ...noFx, end: 1 }, 0)
    } else if (a.op == "observe_enter") {
      if (cmd.ph != 1) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else withKF(s, a, { ...cmd, ph: 3 }, { ...g, observing_count: g.observing_count + 1 }, noFx, 0)
    } else if (a.op == "observe_exit") {
      val e = { ...noFx, opn: a.opens, end: a.opens }
      val g2 = { ...g, observing_count: if (g.observing_count > 0) g.observing_count - 1 else 0 }
      if (cmd.ph != 3) rej(s, 2)
      else if (a.fault or a.imb) withKF(s, a, { ...cmd, ph: 8 }, g2, e, 9)
      else if (not(a.cbok) and a.opens > 0) withKF(s, a, { ...cmd, ph: 8 }, g2, e, 0)
      else withKF(s, a, { ...cmd, ph: 1 }, g2, e, 0)
    } else {
      // stage
      if (cmd.ph != 1 or cmd.staged) rej(s, 2)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else withK(s, a, { ...cmd, ph: 4, staged: true }, { ...noFx, blt: 1 }, 0)
    }
  }

  pure def tCmdB(s: S, a: A, cmd: K, col: C): R = {
    val g = s.f
    if (a.op == "commit") {
      if (cmd.ph != 1 and cmd.ph != 4) rej(s, 2) else withK(s, a, { ...cmd, ph: 5 }, { ...noFx, sub: 1 }, 0)
    } else if (a.op == "wait") {
      if (cmd.ph != 5) rej(s, 2)
      else if (a.outcome == 7) withK(s, a, cmd, { ...noFx, wt: 1 }, 10)
      else if (a.outcome == 8) withK(s, a, { ...cmd, ph: 7 }, { ...noFx, wt: 1 }, 11)
      else withK(s, a, { ...cmd, ph: 6 }, { ...noFx, wt: 1 }, 0)
    } else if (a.op == "take") {
      if (cmd.ph != 6 or cmd.consumed) rej(s, 2)
      else if (not(cmd.staged) and col.stor != 1) rej(s, 12)
      else if (a.outcome != 0) rej(s, outS(a.outcome))
      else withK(s, a, { ...cmd, consumed: true }, { ...noFx, cp: 1 }, 0)
    } else if (a.op == "interval") {
      if (cmd.ph != 6) rej(s, 2) else rej(s, 0)
    } else if (a.op == "discard") {
      if (cmd.ph == 1 or cmd.ph == 4 or cmd.ph == 8) release(s, a, noFx)
      else if (cmd.ph == 2) release(s, a, { ...noFx, end: 1 })
      else rej(s, 2)
    } else if (a.op == "close") {
      if (cmd.ph == 6 or cmd.ph == 7) release(s, a, noFx) else rej(s, 2)
    } else if (a.op == "absent_enter") {
      if (cmd.ph != 1 or a.pipeline_absent) rej(s, 2)
      else if (g.observing_count != 0) rej(s, 3)
      else if (a.callback_nil) rej(s, 4)
      else ok({ ...s, f: { ...g, scope: 1, scope_cmd_gen: cmd.gen } }, noFx)
    } else {
      // completed_enter
      if (cmd.ph != 6) rej(s, 2)
      else if (g.observing_count != 0) rej(s, 3)
      else if (a.callback_nil) rej(s, 4)
      else ok({ ...s, f: { ...g, scope: 2, scope_cmd_gen: cmd.gen } }, noFx)
    }
  }

  pure def tCommand(s: S, a: A): R = {
    val g = s.f
    val cmd = s.k.nth(a.slot)
    val isCleanup = a.op == "discard" or a.op == "close"
    if (cmd.ph == 0) {
      if (isCleanup) rej(s, 0) else rej(s, 2)
    } else {
      val col = s.c.nth(cmd.ci)
      val badOwner = or {
        a.egen != cmd.gen,
        a.epgen != g.gen,
        cmd.fgen != g.gen,
        not(col.live),
        col.gen != cmd.cgen,
        col.pin != cmd.gen,
        col.fgen != g.gen,
        cmd.gen == 0,
        cmd.gen >= g.next,
        g.gen == 0,
        col.gen == 0,
        col.gen >= g.next
      }
      val isExit = a.op == "absent_exit" or a.op == "completed_exit"
      val wantScope = if (a.op == "absent_exit") 1 else 2
      val designated = g.scope == 1 and cmd.gen == g.scope_cmd_gen
      val observerOp = a.op == "observe_enter" or a.op == "observe_exit"
      val decObs = if (g.observing_count > 0) g.observing_count - 1 else 0
      if (badOwner) rej(s, 1)
      else if (not(g.live)) rej(s, 2)
      else if (isExit) {
        if (g.scope == 0) rej(s, 2)
        else if (g.scope != wantScope or cmd.gen != g.scope_cmd_gen) rej(s, 3)
        else if (a.op == "absent_exit" and (g.observing_count != 0 or cmd.ph == 3)) rej(s, 3)
        else if (a.op == "absent_exit" and cmd.ph != 1 and cmd.ph != 8) rej(s, 2)
        else if (a.op == "completed_exit" and cmd.ph != 6) rej(s, 2)
        else ok({ ...s, f: { ...g, scope: 0, scope_cmd_gen: 0 } }, noFx)
      } else if (g.scope != 0 and not(designated and observerOp)) rej(s, 3)
      else if (isCmdA(a.op)) tCmdA(s, a, cmd)
      else tCmdB(s, a, cmd, col)
    }
  }

  pure def isFixtureOp(o: str): bool = o == "init" or o == "destroy" or o == "renderer"
  pure def isColorOp(o: str): bool = o == "make_color" or o == "release_color" or o == "target"
  pure def isDiagOp(o: str): bool = o == "make_diag" or o == "release_diag" or o == "diag_pass" or o == "diag_target"

  pure def trans(s: S, a: A): R =
    if (a.imm) rej(s, 1)
    else if (a.outcome == 9 and a.op != "make_diag") rej(s, 4)
    else if (isFixtureOp(a.op)) tFixture(s, a)
    else if (isColorOp(a.op)) tColor(s, a)
    else if (isDiagOp(a.op)) tDiag(s, a)
    else if (a.op == "begin") tBegin(s, a)
    else tCommand(s, a)

  // ---- actions ----------------------------------------------------------------------
  val cur: S = { f: f, c: c, d: d, k: k }

  action init = all {
    act' = startA,
    status' = 0,
    fx' = noFx,
    tot' = noFx,
    f' = f0,
    c' = [c0, c0],
    d' = d0,
    k' = [k0, k0]
  }

  action doApply(a: A): bool = {
    val r = trans(cur, a)
    all {
      act' = a,
      status' = r.st,
      fx' = r.fx,
      tot' = addFx(tot, r.fx),
      f' = r.s.f,
      c' = r.s.c,
      d' = r.s.d,
      k' = r.s.k
    }
  }

  pure def mk(o: str, slot: int, cidx: int, stor: int, egen: int, epgen: int): A =
    { ...startA, op: o, slot: slot, cidx: cidx, stor: stor, egen: egen, epgen: epgen }

  pure def withOutcome(a: A, o: int): A = { ...a, outcome: o }

  // ---- random exploration -----------------------------------------------------------
  pure val OPS: Set[str] = Set(
    "init", "destroy", "make_color", "release_color", "make_diag", "release_diag", "begin", "renderer", "target",
    "diag_pass", "handle", "pass", "open", "end", "observe_enter", "observe_exit", "stage", "commit", "wait", "take",
    "interval", "discard", "close", "diag_target", "absent_enter", "absent_exit", "completed_enter", "completed_exit"
  )

  // (op, slot, color index, storage)
  pure val ALL: Set[(str, int, int, int)] =
    OPS.map(o => 0.to(1).map(sl => 0.to(1).map(ci => 1.to(2).map(st => (o, sl, ci, st))).flatten()).flatten()).flatten()

  // Only begin reads the color index and only make_color reads storage.
  pure def canon(t: (str, int, int, int)): (str, int, int, int) =
    (t._1, t._2, if (t._1 == "begin") t._3 else 0, if (t._1 == "make_color") t._4 else 1)

  pure val CANON: Set[(str, int, int, int)] = ALL.map(t => canon(t))

  // The current binding the wrapper would hold for this operation.
  pure def goodGen(s: S, t: (str, int, int, int)): int =
    if (isFixtureOp(t._1)) s.f.gen
    else if (isColorOp(t._1)) s.c.nth(t._2).gen
    else if (isDiagOp(t._1)) s.d.gen
    else if (t._1 == "begin") s.k.nth(t._2).gen
    else s.k.nth(t._2).gen

  pure def goodParent(s: S, t: (str, int, int, int)): int =
    if (isFixtureOp(t._1)) 0
    else if (t._1 == "begin") s.c.nth(t._3).gen
    else s.f.gen

  pure def mkGood(s: S, t: (str, int, int, int)): A = {
    ...startA,
    op: t._1,
    slot: t._2,
    cidx: if (t._1 == "begin") t._3 else 0,
    stor: if (t._1 == "make_color") t._4 else 0,
    egen: goodGen(s, t),
    epgen: goodParent(s, t)
  }

  pure def isEnabled(s: S, t: (str, int, int, int)): bool = trans(s, mkGood(s, t)).st == 0

  // Outcomes a native step may report for the operation. Outcome 9 only for make_diag.
  pure def outSet(o: str): Set[int] =
    if (o == "init" or o == "make_color") Set(3, 4, 5)
    else if (o == "make_diag") Set(3, 4, 5, 9)
    else if (o == "begin") Set(1, 2, 3, 4)
    else if (o == "pass" or o == "open" or o == "diag_pass") Set(1, 4)
    else if (o == "observe_enter") Set(6)
    else if (o == "stage") Set(3, 4, 5)
    else if (o == "wait") Set(7, 8)
    else if (o == "take") Set(5)
    else Set(0)

  action step = {
    nondet pick = 0.to(5).oneOf()
    nondet raw = ALL.oneOf()
    val on = CANON.filter(u => isEnabled(cur, u))
    val live = ALL.filter(u => on.contains(canon(u)))
    nondet good = (if (live.size() == 0) ALL else live).oneOf()
    val t = if (pick == 0) raw else good
    nondet gm = 0.to(3).oneOf()
    nondet im = 0.to(19).oneOf()
    nondet oc = outSet(t._1).oneOf()
    nondet oz = 0.to(3).oneOf()
    nondet opens = 0.to(2).oneOf()
    nondet cb = 0.to(2).oneOf()
    nondet ft = 0.to(5).oneOf()
    nondet ib = 0.to(3).oneOf()
    nondet ht = 0.to(3).oneOf()
    nondet pa = 0.to(5).oneOf()
    nondet cn = 0.to(5).oneOf()
    val base = mkGood(cur, t)
    val exiting = t._1 == "observe_exit"
    val staleGen = pick == 0 and gm == 0
    val staleParent = pick == 0 and gm == 1
    val a = {
      ...base,
      egen: if (staleGen) base.egen + 3 else base.egen,
      epgen: if (staleParent) base.epgen + 3 else base.epgen,
      imm: im == 0,
      outcome: if (pick != 0 and oz != 0) 0 else if (outSet(t._1) == Set(0)) 0 else oc,
      opens: if (exiting) opens else 0,
      cbok: if (exiting) cb != 0 else true,
      fault: exiting and ft == 0,
      imb: exiting and opens > 0 and ib == 0,
      has_target: t._1 == "make_diag" and ht != 0,
      pipeline_absent: t._1 == "absent_enter" and pa == 0,
      callback_nil: (t._1 == "absent_enter" or t._1 == "completed_enter") and cn == 0
    }
    doApply(a)
  }

  // ---- invariants -----------------------------------------------------------------------
  val liveColors: int = c.indices().filter(i => c.nth(i).live).size()
  val liveKs: int = k.indices().filter(i => k.nth(i).ph != 0).size()
  val encoding: int = k.indices().filter(i => k.nth(i).ph == 2).size()
  val observing: int = k.indices().filter(i => k.nth(i).ph == 3).size()
  val pinned: int = c.indices().filter(i => c.nth(i).pin != 0).size()

  val childrenOk: bool = f.children == liveColors + (if (d.live) 1 else 0) + liveKs

  // Every nonempty command pins its color exclusively and reciprocally.
  val pinConservation: bool = and {
    pinned == liveKs,
    k.indices().forall(i =>
      k.nth(i).ph == 0 or and {
        k.nth(i).ci >= 0,
        k.nth(i).ci <= 1,
        c.nth(k.nth(i).ci).live,
        c.nth(k.nth(i).ci).pin == k.nth(i).gen,
        c.nth(k.nth(i).ci).gen == k.nth(i).cgen,
        k.nth(i).fgen == f.gen,
        k.nth(i).gen > 0,
        k.nth(i).gen < f.next
      }
    ),
    c.indices().forall(i => c.nth(i).pin == 0 or c.nth(i).live)
  }

  // Empty commands carry no payload.
  val emptyClean: bool = k.indices().forall(i =>
    k.nth(i).ph != 0 or (k.nth(i).ci == -1 and k.nth(i).cgen == 0 and not(k.nth(i).staged) and not(k.nth(i).consumed))
  )

  // At most one active encoder per command, and no two commands share a color.
  val encoderOk: bool = encoding <= 2 and k.indices().forall(i => k.nth(i).ph >= 0 and k.nth(i).ph <= 8)

  // Exactly-once logical effects, balanced over the whole trace.
  val balanced: bool = and {
    tot.acq - tot.rel == (if (f.live) 1 else 0) + f.children,
    tot.pin - tot.unp == pinned,
    tot.opn - tot.end == encoding,
    tot.cp <= tot.sub,
    tot.blt <= tot.acq
  }

  // "No submit after partial failure" holds by the transition table: commit is allowed only
  // from Recording or Sealed, so Discard_Required, Encoding and Observing commands can never
  // reach Submitted. The directed observedUnwindTest checks the rejection (status 2).

  val consumedOk: bool = k.indices().forall(i => not(k.nth(i).consumed) or (k.nth(i).ph == 6 and (k.nth(i).staged or c.nth(k.nth(i).ci).stor == 1)))

  val stagedOk: bool = k.indices().forall(i => not(k.nth(i).staged) or k.nth(i).ph >= 4)

  // The observer count equals the number of Observing commands.
  val observingOk: bool = f.observing_count == observing

  // A target implies a live diagnostic.
  val targetOk: bool = not(d.has_target) or d.live

  // The reservation is None exactly when its designation is zero.
  val scopeNone: bool = and {
    f.scope >= 0,
    f.scope <= 2,
    (f.scope == 0) == (f.scope_cmd_gen == 0)
  }

  // An active reservation has a live fixture, exactly one designated nonempty (reciprocally
  // pinned, see pinConservation) command in the allowed phases. Under Absent only that command
  // may observe. Under Completed_Borrow none may.
  val scopeOk: bool = f.scope == 0 or and {
    f.live,
    k.indices().filter(i => k.nth(i).ph != 0 and k.nth(i).gen == f.scope_cmd_gen).size() == 1,
    k.indices().forall(i =>
      k.nth(i).ph == 0 or k.nth(i).gen != f.scope_cmd_gen or
        (if (f.scope == 1) (k.nth(i).ph == 1 or k.nth(i).ph == 3 or k.nth(i).ph == 8) else k.nth(i).ph == 6)
    ),
    k.indices().forall(i => k.nth(i).ph != 3 or (f.scope == 1 and k.nth(i).gen == f.scope_cmd_gen))
  }

  val safe: bool = and {
    childrenOk, pinConservation, emptyClean, encoderOk, balanced, consumedOk, stagedOk,
    observingOk, targetOk, scopeNone, scopeOk
  }

  val canonOk: bool = ALL.forall(t => mkGood(cur, t) == mkGood(cur, canon(t)))

  run canonicalCandidatesTest =
    init.expect(CANON.size() == 60 and ALL.size() == 224 and canonOk)
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(canonOk)
      .then(doApply(mk("make_color", 0, 0, 2, 0, 1))).expect(canonOk)
      .then(doApply(mk("make_color", 1, 0, 1, 0, 1))).expect(canonOk)
      .then(doApply(mk("begin", 0, 1, 0, 0, 3))).expect(canonOk and k.nth(0).gen == 4)

  // ---- directed witnesses (replayed in Odin) -------------------------------------------
  // Generations: init -> F=1; make_color slot 0 -> C0=2; first begin -> K0=3.

  // Private attachments require staging before submission. Rejection must
  // preserve the pin and the command until explicit close, without a copy.
  run privateUnstagedTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and status == 0)
      .then(doApply(mk("make_color", 0, 0, 2, 0, 1))).expect(safe and c.nth(0).stor == 2)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 5)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 12 and fx == noFx and
        not(k.nth(0).consumed) and k.nth(0).ph == 6 and c.nth(0).pin == 3)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and c.nth(0).pin == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe and f.children == 0)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and not(f.live) and tot.acq == tot.rel)

  run successReuseTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and f.live and f.gen == 1 and status == 0)
      .then(doApply(mk("make_color", 0, 0, 2, 0, 1))).expect(safe and c.nth(0).gen == 2 and c.nth(0).stor == 2)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).ph == 1 and k.nth(0).gen == 3 and c.nth(0).pin == 3)
      .then(doApply(mk("handle", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      .then(doApply(mk("pass", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      .then(doApply(mk("open", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 2 and fx.opn == 1)
      .then(doApply(mk("handle", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 2 and k.nth(0).ph == 2)
      .then(doApply(mk("end", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 1 and fx.end == 1)
      .then(doApply(mk("stage", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 4 and k.nth(0).staged)
      .then(doApply(mk("stage", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 5 and fx.sub == 1)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and status == 2 and k.nth(0).ph == 5)
      .then(doApply(withOutcome(mk("wait", 0, 0, 0, 3, 1), 7))).expect(safe and status == 10 and k.nth(0).ph == 5 and fx.wt == 1)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 6)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("interval", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      .then(doApply(withOutcome(mk("take", 0, 0, 0, 3, 1), 5))).expect(safe and status == 8 and not(k.nth(0).consumed))
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).consumed and fx.cp == 1)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0 and k.nth(0).gen == 3 and c.nth(0).pin == 0 and fx.unp == 1)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and status == 0 and fx == noFx)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4 and c.nth(0).pin == 4)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0 and c.nth(0).pin == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe and not(c.nth(0).live) and f.children == 0)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and not(f.live) and tot.acq == tot.rel)

  run illegalTransitionsTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and status == 2 and fx == noFx)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe and c.nth(0).gen == 2)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe and status == 2)
      .then(doApply(mk("make_color", 1, 0, 0, 0, 1))).expect(safe and status == 4 and not(c.nth(1).live))
      .then(doApply(mk("begin", 0, 1, 0, 0, 0))).expect(safe and status == 2)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 2 and fx == noFx)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("begin", 1, 0, 0, 0, 2))).expect(safe and status == 3 and k.nth(1).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe and status == 3 and c.nth(0).live)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and status == 3 and f.live)
      .then(doApply({ ...mk("end", 0, 0, 0, 3, 1), imm: true })).expect(safe and status == 1 and fx == noFx)
      .then(doApply(mk("end", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and status == 2 and k.nth(0).ph == 1)

  run staleGenerationTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 1 and fx == noFx and k.nth(0).ph == 1)
      .then(doApply(mk("commit", 0, 0, 0, 4, 9))).expect(safe and status == 1 and k.nth(0).ph == 1)
      .then(doApply(mk("begin", 1, 0, 0, 0, 7))).expect(safe and status == 1)
      .then(doApply(mk("commit", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 5)
      .then(doApply(mk("wait", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("close", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and not(f.live))
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and f.gen == 5)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe and status == 1 and not(c.nth(0).live))

  run failedAcquisitionTest =
    init
      .then(doApply(withOutcome(mk("init", 0, 0, 0, 0, 0), 4))).expect(safe and status == 7 and not(f.live) and f.next == 1)
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and f.live)
      .then(doApply(withOutcome(mk("make_color", 0, 0, 2, 0, 1), 5))).expect(safe and status == 8 and not(c.nth(0).live))
      .then(doApply(mk("make_color", 0, 0, 2, 0, 1))).expect(safe and c.nth(0).live)
      .then(doApply(withOutcome(mk("begin", 0, 0, 0, 0, 2), 4))).expect(safe and status == 7 and k.nth(0).ph == 0 and c.nth(0).pin == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).ph == 1)
      .then(doApply(withOutcome(mk("pass", 0, 0, 0, 3, 1), 4))).expect(safe and status == 7)
      .then(doApply(withOutcome(mk("open", 0, 0, 0, 3, 1), 4))).expect(safe and status == 7 and k.nth(0).ph == 1 and fx == noFx)
      .then(doApply(withOutcome(mk("stage", 0, 0, 0, 3, 1), 4))).expect(safe and status == 7 and k.nth(0).ph == 1)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 5)
      .then(doApply(withOutcome(mk("wait", 0, 0, 0, 3, 1), 8))).expect(safe and status == 11 and k.nth(0).ph == 7)
      .then(doApply(mk("interval", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("make_diag", 0, 0, 0, 0, 1))).expect(safe and d.live and f.children == 2)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and status == 3)
      .then(doApply(mk("release_diag", 0, 0, 0, 4, 1))).expect(safe and not(d.live))

  run observedUnwindTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe)
      .then(doApply(withOutcome(mk("observe_enter", 0, 0, 0, 3, 1), 6))).expect(safe and status == 9 and k.nth(0).ph == 1)
      .then(doApply(mk("observe_enter", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 3)
      .then(doApply(mk("open", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 3, 1), opens: 2 })).expect(safe and k.nth(0).ph == 1 and fx.opn == 2 and fx.end == 2)
      .then(doApply(mk("observe_enter", 0, 0, 0, 3, 1))).expect(safe)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 3, 1), cbok: false })).expect(safe and k.nth(0).ph == 1 and status == 0)
      .then(doApply(mk("observe_enter", 0, 0, 0, 3, 1))).expect(safe)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 3, 1), opens: 1, cbok: false })).expect(safe and k.nth(0).ph == 8 and status == 0)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and status == 2 and k.nth(0).ph == 8)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe)
      .then(doApply(mk("observe_enter", 0, 0, 0, 4, 1))).expect(safe)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 4, 1), fault: true })).expect(safe and status == 9 and k.nth(0).ph == 8 and fx.opn == 0)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe)
      .then(doApply(mk("open", 0, 0, 0, 5, 1))).expect(safe and k.nth(0).ph == 2)
      .then(doApply(mk("discard", 0, 0, 0, 5, 1))).expect(safe and k.nth(0).ph == 0 and fx.end == 1 and tot.opn == tot.end)
      // Imbalance witness: a real encoder was still open when the scope unwound. The forced
      // end is counted, the scope reports an observation fault and discard is required.
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 6)
      .then(doApply(mk("observe_enter", 0, 0, 0, 6, 1))).expect(safe and k.nth(0).ph == 3)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 6, 1), opens: 1, imb: true })).expect(safe and status == 9 and k.nth(0).ph == 8 and fx.opn == 1 and fx.end == 1)
      .then(doApply(mk("commit", 0, 0, 0, 6, 1))).expect(safe and status == 2 and k.nth(0).ph == 8)
      .then(doApply(mk("discard", 0, 0, 0, 6, 1))).expect(safe and k.nth(0).ph == 0 and tot.opn == tot.end)

  run concurrentCommandsTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 2, 0, 1))).expect(safe)
      .then(doApply(mk("make_color", 1, 0, 1, 0, 1))).expect(safe and c.nth(1).gen == 3)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("begin", 1, 1, 0, 0, 3))).expect(safe and k.nth(1).gen == 5)
      .then(doApply(mk("commit", 0, 0, 0, 4, 1))).expect(safe)
      .then(doApply(mk("commit", 1, 0, 0, 5, 1))).expect(safe)
      .then(doApply(mk("wait", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("close", 1, 0, 0, 5, 1))).expect(safe and status == 2)
      .then(doApply(mk("close", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0 and k.nth(1).ph == 5)
      .then(doApply(mk("wait", 1, 0, 0, 5, 1))).expect(safe)
      .then(doApply(mk("take", 1, 0, 0, 5, 1))).expect(safe and k.nth(1).consumed)
      .then(doApply(mk("close", 1, 0, 0, 5, 1))).expect(safe and k.nth(1).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("release_color", 1, 0, 0, 3, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  run diagnosticTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("make_diag", 0, 0, 0, 0, 1))).expect(safe and d.live and d.gen == 3)
      .then(doApply(mk("diag_pass", 0, 0, 0, 3, 1))).expect(safe and status == 2) // no recording command
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe)
      .then(doApply(mk("diag_pass", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      .then(doApply(mk("diag_pass", 0, 0, 0, 9, 1))).expect(safe and status == 1)
      .then(doApply(mk("target", 0, 0, 0, 2, 1))).expect(safe and status == 0)
      .then(doApply(mk("renderer", 0, 0, 0, 1, 0))).expect(safe and status == 0)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and not(d.live))
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and status == 0 and fx == noFx)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe)

  // ---- scope and diagnostic-target witnesses -------------------------------------------
  // Generations: init F=1; make_color slot 0 -> C0=2; make_diag -> D=3; first begin -> K0=4.

  // diag_target reads F and D only: ok in every command phase, owner errors for stale or foreign
  // generations, phase error once the diagnostic is released or has no target.
  run diagnosticTargetTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe and c.nth(0).gen == 2)
      .then(doApply({ ...mk("make_diag", 0, 0, 0, 0, 1), has_target: true })).expect(safe and d.live and d.has_target and d.gen == 3)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 0 and fx == noFx and d.has_target)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 1)
      .then(doApply(mk("commit", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 5)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 5)
      .then(doApply(mk("wait", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 6)
      .then(doApply(mk("diag_target", 0, 0, 0, 6, 1))).expect(safe and status == 1 and fx == noFx)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 4))).expect(safe and status == 1 and fx == noFx)
      .then(doApply({ ...mk("diag_target", 0, 0, 0, 3, 1), imm: true })).expect(safe and status == 1)
      .then(doApply(mk("close", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and not(d.live) and not(d.has_target))
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 2 and fx == noFx)
      .then(doApply(mk("make_diag", 0, 0, 0, 0, 1))).expect(safe and d.live and not(d.has_target) and d.gen == 5)
      .then(doApply(mk("diag_target", 0, 0, 0, 5, 1))).expect(safe and status == 2 and d.live)
      .then(doApply(mk("release_diag", 0, 0, 0, 5, 1))).expect(safe and not(d.live))
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and not(f.live) and tot.acq == tot.rel)

  // Outcome 9 (Unsupported) is a make_diag-only outcome. The single status-13 step is the
  // eligible make_diag with outcome 9. Any other operation carrying 9 is Bad_Input (4).
  run diagnosticUnsupportedTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe and c.nth(0).gen == 2)
      .then(doApply(withOutcome({ ...mk("make_diag", 0, 0, 0, 0, 1), has_target: true }, 9))).expect(safe and status == 13 and
        fx == noFx and not(d.live) and not(d.has_target) and f.next == 3 and f.children == 1)
      .then(doApply(withOutcome({ ...mk("make_diag", 0, 0, 0, 0, 1), has_target: true }, 4))).expect(safe and status == 7 and not(d.live) and f.next == 3)
      .then(doApply({ ...mk("make_diag", 0, 0, 0, 0, 1), has_target: true })).expect(safe and status == 0 and d.live and d.has_target and d.gen == 3)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(withOutcome(mk("wait", 0, 0, 0, 4, 1), 9))).expect(safe and status == 4 and fx == noFx and k.nth(0).ph == 1)
      .then(doApply(withOutcome(mk("commit", 0, 0, 0, 4, 1), 9))).expect(safe and status == 4 and k.nth(0).ph == 1)
      .then(doApply(withOutcome(mk("diag_target", 0, 0, 0, 3, 1), 9))).expect(safe and status == 4)
      .then(doApply(withOutcome(mk("absent_enter", 0, 0, 0, 4, 1), 9))).expect(safe and status == 4 and f.scope == 0)
      .then(doApply({ ...withOutcome(mk("wait", 0, 0, 0, 4, 1), 9), imm: true })).expect(safe and status == 1)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and not(d.live))
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // Generations: init F=1; C0=2; D=3; K0=4.
  // Keep the nested then/expect expressions below the Rust evaluator's JSON depth limit.
  run absentScopePrefix =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply({ ...mk("make_diag", 0, 0, 0, 0, 1), has_target: true })).expect(safe and d.gen == 3)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 4, 1), callback_nil: true })).expect(safe and status == 4 and f.scope == 0)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 4, 1), pipeline_absent: true })).expect(safe and status == 2 and f.scope == 0)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 4, 1), pipeline_absent: true, callback_nil: true })).expect(safe and status == 2)
      .then(doApply(mk("absent_enter", 0, 0, 0, 4, 1))).expect(safe and status == 0 and fx == noFx and
        f.scope == 1 and f.scope_cmd_gen == 4 and k.nth(0).ph == 1)
      // Reentry and nested entries are Busy even with an absent pipeline and a nil callback.
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 4, 1), pipeline_absent: true, callback_nil: true })).expect(safe and status == 3 and f.scope == 1)
      .then(doApply(mk("completed_enter", 0, 0, 0, 4, 1))).expect(safe and status == 3 and f.scope == 1)
      // Conflicting owner operations are Busy and leave the snapshot unchanged.
      .then(doApply(mk("make_color", 1, 0, 1, 0, 1))).expect(safe and status == 3 and not(c.nth(1).live) and fx == noFx)
      .then(doApply(mk("begin", 1, 0, 0, 0, 2))).expect(safe and status == 3 and k.nth(1).ph == 0)
      .then(doApply(mk("make_diag", 0, 0, 0, 0, 1))).expect(safe and status == 3)
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and status == 3 and d.live)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe and status == 3 and c.nth(0).live)
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe and status == 3)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and status == 3 and f.live)
      .then(doApply(mk("diag_pass", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("handle", 0, 0, 0, 4, 1))).expect(safe and status == 3)

  run absentScopeTest =
    absentScopePrefix
      .then(doApply(mk("pass", 0, 0, 0, 4, 1))).expect(safe and status == 3)
      .then(doApply(mk("open", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 1)
      .then(doApply(mk("stage", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 1)
      .then(doApply(mk("commit", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 1)
      .then(doApply(mk("interval", 0, 0, 0, 4, 1))).expect(safe and status == 3)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 1)
      .then(doApply(mk("close", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 1)
      // Pure reads stay allowed.
      .then(doApply(mk("renderer", 0, 0, 0, 1, 0))).expect(safe and status == 0)
      .then(doApply(mk("target", 0, 0, 0, 2, 1))).expect(safe and status == 0)
      .then(doApply(mk("diag_target", 0, 0, 0, 3, 1))).expect(safe and status == 0)
      // Wrong kind of exit is Busy. The designated observer pair runs with normal rules.
      .then(doApply(mk("completed_exit", 0, 0, 0, 4, 1))).expect(safe and status == 3 and f.scope == 1)
      .then(doApply(mk("observe_enter", 0, 0, 0, 4, 1))).expect(safe and status == 0 and k.nth(0).ph == 3 and f.observing_count == 1)
      .then(doApply({ ...mk("observe_enter", 0, 0, 0, 4, 1), callback_nil: true })).expect(safe and status == 2 and f.observing_count == 1)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 3 and f.scope == 1)
      .then(doApply(mk("observe_exit", 0, 0, 0, 4, 1))).expect(safe and status == 0 and k.nth(0).ph == 1 and f.observing_count == 0)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 0 and fx == noFx and
        f.scope == 0 and f.scope_cmd_gen == 0 and k.nth(0).ph == 1 and c.nth(0).pin == 4)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 2 and f.scope == 0)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_diag", 0, 0, 0, 3, 1))).expect(safe and not(d.live))
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // Generations: init F=1; C0=2; C1=3; K0=4; K1=5.
  run absentSiblingTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("make_color", 1, 0, 2, 0, 1))).expect(safe and c.nth(1).gen == 3)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("begin", 1, 1, 0, 0, 3))).expect(safe and k.nth(1).gen == 5)
      // A sibling's active observer blocks entry and stays balanced.
      .then(doApply(mk("observe_enter", 1, 0, 0, 5, 1))).expect(safe and status == 0 and k.nth(1).ph == 3 and f.observing_count == 1)
      .then(doApply(mk("absent_enter", 0, 0, 0, 4, 1))).expect(safe and status == 3 and f.scope == 0)
      .then(doApply(mk("observe_exit", 1, 0, 0, 5, 1))).expect(safe and status == 0 and k.nth(1).ph == 1 and f.observing_count == 0)
      .then(doApply(mk("absent_enter", 0, 0, 0, 4, 1))).expect(safe and status == 0 and f.scope == 1 and f.scope_cmd_gen == 4)
      // Under the reservation the sibling cannot observe, even though setup would succeed.
      .then(doApply(mk("observe_enter", 1, 0, 0, 5, 1))).expect(safe and status == 3 and k.nth(1).ph == 1 and f.observing_count == 0 and fx == noFx)
      .then(doApply(mk("absent_exit", 1, 0, 0, 5, 1))).expect(safe and status == 3 and f.scope == 1)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("discard", 1, 0, 0, 5, 1))).expect(safe and k.nth(1).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("release_color", 1, 0, 0, 3, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // Generations: init F=1; C0=2; K0=3, then K0=4.
  run absentUnwindTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("absent_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 1)
      .then(doApply(mk("observe_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 3)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 3, 1), opens: 1, cbok: false })).expect(safe and status == 0 and
        k.nth(0).ph == 8 and fx.opn == 1 and fx.end == 1 and f.observing_count == 0 and f.scope == 1)
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 0 and k.nth(0).ph == 8)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("absent_enter", 0, 0, 0, 4, 1))).expect(safe and status == 0)
      .then(doApply(mk("observe_enter", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 3)
      .then(doApply({ ...mk("observe_exit", 0, 0, 0, 4, 1), fault: true })).expect(safe and status == 9 and
        k.nth(0).ph == 8 and fx.opn == 0 and f.observing_count == 0 and f.scope == 1)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and status == 3 and k.nth(0).ph == 8)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 0 and f.scope == 0 and k.nth(0).ph == 8)
      .then(doApply(mk("discard", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.opn == tot.end and tot.acq == tot.rel)

  // Generations: init F=1; C0=2; K0=3.
  run completedBorrowTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 2 and f.scope == 0)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 5)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 2 and f.scope == 0)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply({ ...mk("completed_enter", 0, 0, 0, 3, 1), callback_nil: true })).expect(safe and status == 4 and f.scope == 0)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and fx == noFx and
        f.scope == 2 and f.scope_cmd_gen == 3 and k.nth(0).ph == 6)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 3 and not(k.nth(0).consumed))
      .then(doApply(mk("interval", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("handle", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("discard", 0, 0, 0, 3, 1))).expect(safe and status == 3 and k.nth(0).ph == 6)
      .then(doApply(mk("observe_enter", 0, 0, 0, 3, 1))).expect(safe and status == 3 and k.nth(0).ph == 6)
      .then(doApply(mk("observe_exit", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("absent_enter", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 3)
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 1))).expect(safe and status == 3 and f.scope == 2)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and fx == noFx and
        f.scope == 0 and f.scope_cmd_gen == 0 and k.nth(0).ph == 6 and not(k.nth(0).consumed) and c.nth(0).pin == 3)
      .then(doApply(mk("take", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).consumed)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).consumed)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).consumed and k.nth(0).ph == 6 and c.nth(0).pin == 3)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0 and c.nth(0).pin == 0)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // The single `close` refused with Busy is the designated Completed command during the borrow.
  run completedCloseTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and f.scope == 2)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and status == 3 and fx == noFx and
        k.nth(0).ph == 6 and c.nth(0).pin == 3 and f.scope == 2 and f.children == 2)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and status == 0 and k.nth(0).ph == 0 and c.nth(0).pin == 0 and fx.unp == 1)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // Overlapping faults pin the precedence: owner, then empty slot and phase, then reservation,
  // then absent pipeline, then nil callback. Generations: F=1; C0=2; K0=3.
  // Keep the nested then/expect expressions below the Rust evaluator's JSON depth limit.
  run scopeRefusalMatrixPrefix =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 3)
      // Wrong owner plus nil callback is Owner for every scope operation.
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 3, 1), imm: true, callback_nil: true })).expect(safe and status == 1 and f.scope == 0)
      .then(doApply({ ...mk("completed_enter", 0, 0, 0, 3, 1), imm: true, callback_nil: true })).expect(safe and status == 1)
      .then(doApply({ ...mk("absent_exit", 0, 0, 0, 3, 1), imm: true })).expect(safe and status == 1)
      .then(doApply({ ...mk("completed_exit", 0, 0, 0, 3, 1), imm: true })).expect(safe and status == 1)
      // Stale child and parent generations are Owner, even with a nil callback.
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 6, 1), callback_nil: true })).expect(safe and status == 1)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 3, 4), callback_nil: true })).expect(safe and status == 1)
      .then(doApply(mk("completed_enter", 0, 0, 0, 6, 1))).expect(safe and status == 1)
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 4))).expect(safe and status == 1)
      .then(doApply(mk("completed_exit", 0, 0, 0, 6, 1))).expect(safe and status == 1)
      // An empty command slot is Phase, even with stale generations.
      .then(doApply(mk("absent_enter", 1, 0, 0, 0, 1))).expect(safe and status == 2)
      .then(doApply({ ...mk("completed_enter", 1, 0, 0, 9, 9), callback_nil: true })).expect(safe and status == 2)
      .then(doApply(mk("absent_exit", 1, 0, 0, 0, 1))).expect(safe and status == 2)
      .then(doApply(mk("completed_exit", 1, 0, 0, 0, 1))).expect(safe and status == 2)
      // Wrong phase plus nil callback is Phase. Absent pipeline plus nil callback is Phase.
      .then(doApply({ ...mk("completed_enter", 0, 0, 0, 3, 1), callback_nil: true })).expect(safe and status == 2 and f.scope == 0)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 3, 1), pipeline_absent: true, callback_nil: true })).expect(safe and status == 2 and f.scope == 0)
      // Exits without a reservation are Phase.
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 1))).expect(safe and status == 2)

  run scopeRefusalMatrixTest =
    scopeRefusalMatrixPrefix
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 2)
      // Reentry plus absent pipeline plus nil callback is Busy.
      .then(doApply(mk("absent_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 1)
      .then(doApply({ ...mk("absent_enter", 0, 0, 0, 3, 1), pipeline_absent: true, callback_nil: true })).expect(safe and status == 3 and f.scope == 1)
      .then(doApply({ ...mk("completed_enter", 0, 0, 0, 3, 1), callback_nil: true })).expect(safe and status == 3)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 3 and f.scope == 1)
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 0)
      // The completed kind: absent entry on a Completed command is Phase, wrong exit is Busy.
      .then(doApply(mk("commit", 0, 0, 0, 3, 1))).expect(safe)
      .then(doApply(mk("wait", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("absent_enter", 0, 0, 0, 3, 1))).expect(safe and status == 2 and f.scope == 0)
      .then(doApply(mk("completed_enter", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 2)
      .then(doApply(mk("absent_exit", 0, 0, 0, 3, 1))).expect(safe and status == 3 and f.scope == 2)
      .then(doApply(mk("completed_exit", 0, 0, 0, 3, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("close", 0, 0, 0, 3, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and tot.acq == tot.rel)

  // Scope cycles on both commands, then command slot reuse and a balanced teardown.
  // Generations: F=1; C0=2; C1=3; K0=4; K1=5; K0 again=6.
  run scopeCleanupReuseTest =
    init
      .then(doApply(mk("init", 0, 0, 0, 0, 0))).expect(safe)
      .then(doApply(mk("make_color", 0, 0, 1, 0, 1))).expect(safe)
      .then(doApply(mk("make_color", 1, 0, 2, 0, 1))).expect(safe)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 4)
      .then(doApply(mk("begin", 1, 1, 0, 0, 3))).expect(safe and k.nth(1).gen == 5)
      .then(doApply(mk("absent_enter", 0, 0, 0, 4, 1))).expect(safe and status == 0 and f.scope_cmd_gen == 4)
      .then(doApply(mk("absent_exit", 0, 0, 0, 4, 1))).expect(safe and status == 0 and f.scope_cmd_gen == 0)
      .then(doApply(mk("absent_enter", 1, 0, 0, 5, 1))).expect(safe and status == 0 and f.scope_cmd_gen == 5)
      .then(doApply(mk("absent_exit", 1, 0, 0, 5, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("commit", 0, 0, 0, 4, 1))).expect(safe)
      .then(doApply(mk("commit", 1, 0, 0, 5, 1))).expect(safe)
      .then(doApply(mk("wait", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 6)
      .then(doApply(mk("wait", 1, 0, 0, 5, 1))).expect(safe and k.nth(1).ph == 6)
      .then(doApply(mk("completed_enter", 1, 0, 0, 5, 1))).expect(safe and status == 0 and f.scope == 2 and f.scope_cmd_gen == 5)
      .then(doApply(mk("completed_exit", 1, 0, 0, 5, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("close", 0, 0, 0, 4, 1))).expect(safe and k.nth(0).ph == 0 and c.nth(0).pin == 0)
      .then(doApply(mk("begin", 0, 0, 0, 0, 2))).expect(safe and k.nth(0).gen == 6 and c.nth(0).pin == 6)
      .then(doApply(mk("absent_enter", 0, 0, 0, 6, 1))).expect(safe and status == 0 and f.scope_cmd_gen == 6)
      .then(doApply(mk("absent_exit", 0, 0, 0, 6, 1))).expect(safe and status == 0 and f.scope == 0)
      .then(doApply(mk("discard", 0, 0, 0, 6, 1))).expect(safe and k.nth(0).ph == 0)
      .then(doApply(mk("close", 1, 0, 0, 5, 1))).expect(safe and k.nth(1).ph == 0)
      .then(doApply(mk("release_color", 0, 0, 0, 2, 1))).expect(safe)
      .then(doApply(mk("release_color", 1, 0, 0, 3, 1))).expect(safe)
      .then(doApply(mk("destroy", 0, 0, 0, 1, 0))).expect(safe and not(f.live) and f.children == 0 and
        f.scope == 0 and f.observing_count == 0 and tot.acq == tot.rel and tot.pin == tot.unp)
}
