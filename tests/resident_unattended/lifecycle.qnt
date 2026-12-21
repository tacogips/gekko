// Finite model of the unattended resident scope (window/resident_unattended.odin and the
// shipped resident driver, impl-plans/gekko-quiet-resident/design.md). tests/resident_unattended/
// replay feeds ONLY the op to the production driver on a fake backend, one op per step, and
// compares every column below with what the driver, the window, the fake's ledger and the client
// probe show. Bound: at most two admitted opens (epoch <= 2 plus one refusal) and two debts.
//
// Phase ph is the numeric Res_Phase of the driver: 0 Idle, 2 Live, 3 Stopping, 4 Draining,
// 6 Ended, 7 Done. Failure codes: 0 none, 1 Stalled, 2 Bad_Config, 3 Drain_Timeout,
// 4 Init_Rejected.
//
//   epoch   admitted opens, refusals included      starts   attempts that reserved a session
//   quit    the driver's sticky quit               lq       the scope latch quit
//   lf      the first scope failure                wf       the window's first failure
//   ef      failure of the pending/last Ended result   out  submitted minus finished
//   timed   drain deadline latched                 ended    Ended deliveries to the client
//   hc, rel host close calls and released slots of the current attempt
//   quar    quarantined (terminal exception)       rf       failure the client was told
//   res     failure of the scope Result once Done  vie      Done was reached through an Ended
module lifecycle {
  type S = {
    ph: int, epoch: int, quit: int, lq: int, lf: int, wf: int, ef: int, out: int, timed: int,
    starts: int, ended: int, hc: int, rel: int, quar: int, rf: int, vie: int
  }
  type Op = { o: str }

  var op: str
  var ph: int
  var epoch: int
  var quit: int
  var lq: int
  var lf: int
  var wf: int
  var ef: int
  var out: int
  var timed: int
  var starts: int
  var ended: int
  var hc: int
  var rel: int
  var quar: int
  var rf: int
  var vie: int
  var res: int
  var pwf: int
  var plf: int
  var pc: int

  def cur: S = {
    ph: ph, epoch: epoch, quit: quit, lq: lq, lf: lf, wf: wf, ef: ef, out: out, timed: timed,
    starts: starts, ended: ended, hc: hc, rel: rel, quar: quar, rf: rf, vie: vie
  }

  pure def first(a: int, b: int): int = if (a == 0) b else a

  action emit(o: str, n: S): bool = all {
    op' = o,
    ph' = n.ph, epoch' = n.epoch, quit' = n.quit, lq' = n.lq, lf' = n.lf, wf' = n.wf, ef' = n.ef,
    out' = n.out, timed' = n.timed, starts' = n.starts, ended' = n.ended, hc' = n.hc, rel' = n.rel,
    quar' = n.quar, rf' = n.rf, vie' = n.vie,
    res' = if (n.ph == 7) (if (n.vie == 1) n.rf else n.lf) else 0,
    pwf' = wf, plf' = lf
  }

  action init = all {
    op' = "init",
    ph' = 0, epoch' = 0, quit' = 0, lq' = 0, lf' = 0, wf' = 0, ef' = 0, out' = 0, timed' = 0,
    starts' = 0, ended' = 0, hc' = 0, rel' = 0, quar' = 0, rf' = 0, vie' = 0, res' = 0,
    pwf' = 0, plf' = 0, pc' = 0
  }

  // ---- stimuli ---------------------------------------------------------------------------------
  def canOpen: bool = ph == 0 and quit == 0 and lq == 0 and starts < 2 and epoch < 3

  action open = all {
    canOpen,
    emit("open", { ...cur, epoch: epoch + 1, starts: starts + 1, ph: 2, out: 0, wf: 0, timed: 0, hc: 0, rel: 0 })
  }
  // init rejected: the attempt stops during startup, its host close still pairs with init
  action openReject = all {
    canOpen,
    emit("open_reject", { ...cur, epoch: epoch + 1, starts: starts + 1, ph: 3, out: 0, wf: 4, timed: 0, hc: 0, rel: 0 })
  }
  // an Open without Config.unattended is refused: Bad_Config, one Ended, no backend contact
  action openBad = all {
    canOpen,
    emit("open_bad", { ...cur, epoch: epoch + 1, ph: 6, ef: 2 })
  }
  action submit = all { ph == 2, out < 2, emit("submit", { ...cur, out: out + 1 }) }
  action complete = all {
    ph == 2 or ph == 3 or ph == 4, out > 0,
    emit("complete", { ...cur, out: out - 1 })
  }
  action close = all { ph == 2, emit("close", { ...cur, ph: 3 }) }
  // a clean Close after the progress budget expired never outranks the stall
  action closeLate = all { ph == 2, emit("close_late", { ...cur, ph: 3, wf: first(wf, 1) }) }
  action stall = all { ph == 2, emit("stall", { ...cur, ph: 3, wf: first(wf, 1) }) }
  action quitIdle = all { ph == 0, lq == 0, emit("quit", { ...cur, ph: 7, quit: 1 }) }
  action quitLive = all { ph == 2, lq == 0, emit("quit", { ...cur, ph: 3, quit: 1 }) }
  // Stopping -> Draining, and the retirement when nothing is outstanding
  def retiredNext: S = { ...cur, ph: 6, hc: 1, rel: 5, ef: wf }
  def drainingNext: S = { ...cur, ph: 4 }
  def stepNext: S = if (out == 0) retiredNext else drainingNext
  action step = all {
    ph == 3 or (ph == 4 and out == 0),
    emit("step", stepNext)
  }
  def endedNext(reply_quit: bool): S = {
    val rfn = if (ef != 0) ef else lf
    val done = reply_quit or quit == 1 or lq == 1
    val n = { ...cur, ph: if (done) 7 else 0, quit: if (done) 1 else quit, ended: ended + 1, rf: rfn, ef: rfn,
              vie: if (done) 1 else vie }
    n
  }
  action endedWait = all { ph == 6, emit("ended", endedNext(false)) }
  action endedQuit = all { ph == 6, emit("ended_quit", endedNext(true)) }
  // scope exhaustion and contract violation: never a clean quit, first failure kept
  def latchNext(f: int): S = {
    ...cur,
    lf: first(lf, f), lq: 1,
    quit: if (ph == 6) quit else 1,
    ph: if (ph == 0) 7 else if (ph == 2) 3 else ph,
    wf: if (ph == 2) first(wf, f) else wf
  }
  def latchable: bool = lq == 0 and (ph == 0 or ph == 2 or ph == 3 or ph == 4 or ph == 6)
  action exhaust = all { latchable, emit("exhaust", latchNext(1)) }
  action violate = all { latchable, emit("violate", latchNext(2)) }
  // the drain deadline with debt: recheck, quarantine, one failed Ended, no release
  action timeout = all {
    ph == 4, out > 0,
    emit("timeout", { ...cur, timed: 1, wf: first(wf, 3), ph: 6, ef: first(wf, 3), lf: first(lf, 3), lq: 1, quar: 1 })
  }
  // a decision taken at another phase is discarded
  action stale = all { ph == 0 or ph == 2, lq == 0, emit("stale", cur) }

  action step_any = all {
    any {
      open, open, openReject, openBad, submit, submit, complete, complete, close, closeLate, stall,
      quitIdle, quitLive, step, step, step, endedWait, endedQuit, endedWait, exhaust, violate, timeout,
      stale
    },
    pc' = pc
  }

  // ---- invariants -------------------------------------------------------------------------------
  val safe: bool = and {
    ph == 0 or ph == 2 or ph == 3 or ph == 4 or ph == 6 or ph == 7,
    out >= 0, out <= 2, starts <= 2, epoch <= 3, starts <= epoch,
    // the latch always carries a failure, and never without it
    (lq == 1) implies (lf != 0),
    (lf != 0) implies (lq == 1),
    // exhaustion and violation are never clean: a Done scope that latched reports a failure
    (ph == 7 and lq == 1) implies (res != 0),
    // the first failure survives every later step of the same attempt, and the latch forever
    (pwf != 0 and op != "open" and op != "open_reject") implies (wf == pwf),
    (plf != 0) implies (lf == plf),
    // exactly one Ended per admitted attempt: nothing is owed at rest, one is owed at Ended
    (ph == 0 or ph == 7) implies (ended == epoch),
    (ph == 2 or ph == 3 or ph == 4 or ph == 6) implies (ended == epoch - 1),
    // retirement releases every slot after one paired host close; quarantine releases nothing
    (quar == 1) implies (hc == 0 and rel == 0 and lq == 1 and lf != 0 and ef != 0 and out > 0),
    (ph == 6 and quar == 0 and op == "step") implies (hc == 1 and rel == 5 and out == 0),
    // retirement never happens with debt
    (op == "step" and ph == 6) implies (out == 0),
    // a drain timeout only with debt
    (timed == 1) implies (quar == 1),
    // a Done scope delivered through Ended told the client exactly what it returns
    (ph == 7 and vie == 1) implies (res == rf)
  }

  // ---- directed witnesses -------------------------------------------------------------------------
  pure def mk(n: str): Op = { o: n }

  action runScript(script: List[Op]): bool = all {
    pc < length(script),
    any {
      all { nth(script, pc).o == "open", open },
      all { nth(script, pc).o == "open_reject", openReject },
      all { nth(script, pc).o == "open_bad", openBad },
      all { nth(script, pc).o == "submit", submit },
      all { nth(script, pc).o == "complete", complete },
      all { nth(script, pc).o == "close", close },
      all { nth(script, pc).o == "close_late", closeLate },
      all { nth(script, pc).o == "stall", stall },
      all { nth(script, pc).o == "quit_idle", quitIdle },
      all { nth(script, pc).o == "quit_live", quitLive },
      all { nth(script, pc).o == "step", step },
      all { nth(script, pc).o == "ended", endedWait },
      all { nth(script, pc).o == "ended_quit", endedQuit },
      all { nth(script, pc).o == "exhaust", exhaust },
      all { nth(script, pc).o == "violate", violate },
      all { nth(script, pc).o == "timeout", timeout },
      all { nth(script, pc).o == "stale", stale }
    },
    pc' = pc + 1
  }

  // two open-close-reopen attempts, a stale decision between them, then a live quit
  pure val sequenceScript: List[Op] = [
    mk("open"), mk("stale"), mk("submit"), mk("complete"), mk("close"), mk("step"), mk("ended"),
    mk("stale"), mk("open"), mk("submit"), mk("complete"), mk("quit_live"), mk("step"), mk("ended")
  ]
  action sequence = runScript(sequenceScript)
  val sequenceDone: bool = and { pc == 14, ph == 7, epoch == 2, starts == 2, ended == 2, lq == 0, res == 0, vie == 1 }

  // init rejection, then a clean reopen
  pure val recoverScript: List[Op] = [
    mk("open_reject"), mk("step"), mk("ended"), mk("open"), mk("close"), mk("step"), mk("ended"), mk("quit_idle")
  ]
  action recover = runScript(recoverScript)
  val recoverDone: bool = and { pc == 8, ph == 7, epoch == 2, ended == 2, rf == 0, wf == 0, res == 0 }

  // refusal, then a recovery
  pure val refuseScript: List[Op] = [
    mk("open_bad"), mk("ended"), mk("open"), mk("close"), mk("step"), mk("ended"), mk("quit_idle")
  ]
  action refuse = runScript(refuseScript)
  val refuseDone: bool = and { pc == 7, ph == 7, epoch == 2, starts == 1, ended == 2, res == 0 }

  // exhaustion from Idle: failed Result, no Ended
  pure val idleExhaustScript: List[Op] = [ mk("exhaust") ]
  action idleExhaust = runScript(idleExhaustScript)
  val idleExhaustDone: bool = and { pc == 1, ph == 7, lf == 1, res == 1, ended == 0, vie == 0 }

  // exhaustion from Live: Stalled, drain, one failed Ended
  pure val liveExhaustScript: List[Op] = [ mk("open"), mk("exhaust"), mk("step"), mk("ended") ]
  action liveExhaust = runScript(liveExhaustScript)
  val liveExhaustDone: bool = and { pc == 4, ph == 7, lf == 1, wf == 1, rf == 1, res == 1, ended == 1, hc == 1, rel == 5 }

  // exhaustion with debt: held through the drain, an earlier GPU-free failure survives
  pure val drainExhaustScript: List[Op] = [
    mk("open"), mk("submit"), mk("stall"), mk("step"), mk("exhaust"), mk("complete"), mk("step"), mk("ended")
  ]
  action drainExhaust = runScript(drainExhaustScript)
  val drainExhaustDone: bool = and { pc == 8, ph == 7, lf == 1, wf == 1, rf == 1, res == 1, quit == 1, ended == 1 }

  // exhaustion after the attempt already ended: the Ended still goes out, then Done
  pure val endedExhaustScript: List[Op] = [ mk("open"), mk("close"), mk("step"), mk("exhaust"), mk("ended") ]
  action endedExhaust = runScript(endedExhaustScript)
  val endedExhaustDone: bool = and { pc == 5, ph == 7, lf == 1, wf == 0, rf == 1, res == 1, ended == 1 }

  // violation in Live keeps an earlier stall as the attempt's failure and the latch as Bad_Config
  pure val violateScript: List[Op] = [ mk("open"), mk("stall"), mk("violate"), mk("step"), mk("ended") ]
  action violation = runScript(violateScript)
  val violationDone: bool = and { pc == 5, ph == 7, lf == 2, wf == 1, rf == 1, res == 1 }

  // late clean close after the progress budget expired fails Stalled
  pure val lateCloseScript: List[Op] = [ mk("open"), mk("close_late"), mk("step"), mk("ended"), mk("quit_idle") ]
  action lateClose = runScript(lateCloseScript)
  val lateCloseDone: bool = and { pc == 5, ph == 7, rf == 1, wf == 1, res == 0, vie == 0 }

  // timeout with persistent debt: quarantine, nothing released, one failed Ended, Done
  pure val timeoutScript: List[Op] = [
    mk("open"), mk("submit"), mk("close"), mk("step"), mk("timeout"), mk("ended")
  ]
  action quarantine = runScript(timeoutScript)
  val quarantineDone: bool = and {
    pc == 6, ph == 7, quar == 1, hc == 0, rel == 0, rf == 3, res == 3, lf == 3, out == 1, ended == 1
  }

  // a completion that arrives before the deadline retires normally: no timeout, no quarantine
  pure val lateFinishScript: List[Op] = [
    mk("open"), mk("submit"), mk("close"), mk("step"), mk("complete"), mk("step"), mk("ended")
  ]
  action lateFinish = runScript(lateFinishScript)
  val lateFinishDone: bool = and { pc == 7, ph == 0, quar == 0, timed == 0, hc == 1, rel == 5, rf == 0 }
}
