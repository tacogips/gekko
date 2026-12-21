// Finite model of one unattended window session (window/unattended.odin `model_step`,
// impl-plans/gekko-background/design.md). tests/unattended_window/replay drives the REAL
// production decisions (unattended_turn_decide, unattended_stall_expired, cleanup_allowed,
// unattended_select_path) from `op` and `a` alone and compares every column below on every row.
//
// Operations (a):
//   request           display request; refused once the session is no longer Live
//   turn o            one loop turn; o is the outcome of an eligible draw:
//                     0 commit (one commit, one outstanding GPU completion), 1 defer (waits for an
//                     explicit request), 2 skip (transient miss, retried), 3 stop inside the draw
//                     (the candidate is abandoned: no commit)
//   complete          one successful GPU completion
//   stall             five seconds without a commit: failure Stalled, stop; never a clean close
//   close             request_close
//   unwind            Stopping -> Draining
//   cleanup           Draining -> Closed only with zero outstanding completions; closes once
//   probe h           presentation path probe: 1 the view's drawable is usable, 0 it is not;
//                     three consecutive misses select the offscreen path; the choice is final
// Phase ph: 0 Live 1 Stopping 2 Draining 3 Closed. path: 0 unselected 1 drawable 2 offscreen.
// fail: 0 none, 1 Stalled. code: 1 the operation took effect, 0 refused or no-op.
// fr, ac, od, rl are the desktop effects of the step (front, activate, order, application
// loop): always 0; a replay row with a flipped expectation must fail at that row and field.
module lifecycle {
  type M = { ph: int, out: int, com: int, cls: int, dirty: int, pend: int, wait: int, fail: int, path: int, miss: int }
  type R = { m: M, code: int }
  type Op = { o: str, w: int }

  var op: str
  var a: int
  var ph: int
  var out: int
  var com: int
  var cls: int
  var dirty: int
  var pend: int
  var wait: int
  var flt: int
  var path: int
  var miss: int
  var code: int
  var unch: int
  var pph: int
  var fr: int
  var ac: int
  var od: int
  var rl: int
  var pc: int
  var svc: int
  var dlv: int

  def cur: M = { ph: ph, out: out, com: com, cls: cls, dirty: dirty, pend: pend, wait: wait, fail: flt, path: path, miss: miss }
  def plain(m: M, k: int): R = { m: m, code: k }

  def doRequest: R =
    if (ph == 0) plain({ ...cur, wait: 0, dirty: 1, pend: 1 }, 1) else plain(cur, 0)

  def doTurn(o: int): R =
    if (ph == 0 and pend == 1 and dirty == 1 and wait == 0)
      (if (o == 0) plain({ ...cur, pend: 0, dirty: 0, com: com + 1, out: out + 1 }, 1)
       else if (o == 1) plain({ ...cur, pend: 0, dirty: 1, wait: 1 }, 1)
       else if (o == 2) plain({ ...cur, pend: 1, dirty: 1 }, 1)
       else plain({ ...cur, pend: 0, dirty: 0, ph: 1 }, 1))
    else if (ph == 0 and pend == 1 and dirty == 0) plain({ ...cur, pend: 0 }, 1)
    else plain(cur, 0)

  def doComplete: R =
    if (out > 0) plain({ ...cur, out: out - 1 }, 1) else plain(cur, 0)

  def doStall: R =
    if (ph == 0) plain({ ...cur, ph: 1, fail: if (flt == 0) 1 else flt }, 1) else plain(cur, 0)

  def doClose: R =
    if (ph == 0) plain({ ...cur, ph: 1 }, 1) else plain(cur, 0)

  def doUnwind: R =
    if (ph == 1) plain({ ...cur, ph: 2 }, 1) else plain(cur, 0)

  def doCleanup: R =
    if (ph == 2 and out == 0) plain({ ...cur, ph: 3, cls: cls + 1 }, 1) else plain(cur, 0)

  def doProbe(h: int): R =
    if (path != 0) plain(cur, 0)
    else if (h == 1) plain({ ...cur, path: 1, miss: 0 }, 1)
    else plain({ ...cur, miss: miss + 1, path: if (miss + 1 >= 3) 2 else 0 }, 1)

  // One service opportunity (Hooks.unattended_service). Delivered only while Live with no
  // failure; the client's reaction x is 0 nothing, 1 request display, 2 close, 3 both.
  // Pending work, deferral waits and GPU debt do not inhibit delivery.
  def doService(x: int): R =
    if (ph == 0)
      plain({ ...cur,
              wait: if (x == 1 or x == 3) 0 else wait,
              dirty: if (x == 1 or x == 3) 1 else dirty,
              pend: if (x == 1 or x == 3) 1 else pend,
              ph: if (x >= 2) 1 else ph }, 1)
    else plain(cur, 0)

  // A published GPU failure observed by the loop: failure Gpu (2), stop.
  def doGpuFail: R =
    if (ph == 0) plain({ ...cur, ph: 1, fail: if (flt == 0) 2 else flt }, 1) else plain(cur, 0)

  def tr(o: str, x: int): R =
    if (o == "request") doRequest
    else if (o == "service") doService(x)
    else if (o == "gpufail") doGpuFail
    else if (o == "turn") doTurn(x)
    else if (o == "complete") doComplete
    else if (o == "stall") doStall
    else if (o == "close") doClose
    else if (o == "unwind") doUnwind
    else if (o == "cleanup") doCleanup
    else doProbe(x)

  action record_op(o: str, x: int): bool = {
    val t = tr(o, x)
    val d = if (o == "service" and ph == 0) 1 else 0
    all {
      svc' = svc + d, dlv' = d,
      op' = o, a' = x,
      ph' = t.m.ph, out' = t.m.out, com' = t.m.com, cls' = t.m.cls, dirty' = t.m.dirty,
      pend' = t.m.pend, wait' = t.m.wait, flt' = t.m.fail, path' = t.m.path, miss' = t.m.miss,
      code' = t.code, unch' = if (t.m == cur) 1 else 0, pph' = ph,
      fr' = 0, ac' = 0, od' = 0, rl' = 0
    }
  }

  action init = all {
    op' = "init", a' = 0,
    ph' = 0, out' = 0, com' = 0, cls' = 0, dirty' = 0, pend' = 0, wait' = 0, flt' = 0, path' = 0, miss' = 0,
    code' = 0, unch' = 1, pph' = 0, fr' = 0, ac' = 0, od' = 0, rl' = 0, pc' = 0,
    svc' = 0, dlv' = 0
  }

  // ---- random steps -----------------------------------------------------------------------
  action sRequest = record_op("request", 0)
  action sTurn = { nondet o = 0.to(3).oneOf()
    record_op("turn", o) }
  action sComplete = record_op("complete", 0)
  action sStall = record_op("stall", 0)
  action sClose = record_op("close", 0)
  action sUnwind = record_op("unwind", 0)
  action sCleanup = record_op("cleanup", 0)
  action sProbe = { nondet h = 0.to(1).oneOf()
    record_op("probe", h) }

  action sService = { nondet x = 0.to(3).oneOf()
    record_op("service", x) }
  action sGpuFail = record_op("gpufail", 0)

  action step = all {
    any {
      sRequest, sRequest, sRequest, sTurn, sTurn, sTurn, sTurn, sComplete, sComplete,
      sClose, sStall, sUnwind, sUnwind, sCleanup, sCleanup, sProbe,
      sService, sService, sService, sGpuFail
    },
    pc' = pc
  }

  // ---- invariants -----------------------------------------------------------------------------
  val safe: bool = and {
    ph >= 0, ph <= 3,
    cls >= 0, cls <= 1,
    (cls == 1) implies (ph == 3),
    (ph == 3) implies (cls == 1 and out == 0),
    out >= 0, out <= com,
    // never a desktop effect
    fr == 0, ac == 0, od == 0, rl == 0,
    // a stopped session is absorbing for requests, turns, stalls and closes
    (pph != 0 and (op == "request" or op == "turn" or op == "stall" or op == "close" or op == "service" or op == "gpufail")) implies unch == 1,
    // delivery: only a Live session, only for a service opportunity, never after stop or failure
    svc >= 0, dlv >= 0, dlv <= 1,
    (dlv == 1) implies (op == "service" and pph == 0),
    (op == "service" and pph != 0) implies (dlv == 0 and code == 0),
    (op == "service" and pph == 0) implies (dlv == 1 and code == 1),
    // an idle poll changes nothing and makes no progress toward a commit
    (op == "service" and a == 0) implies unch == 1,
    (op == "service") implies (out <= com),
    // a refused operation changes nothing
    (code == 0) implies unch == 1,
    // cleanup closes exactly once and never with debt
    (op == "cleanup" and code == 1) implies (cls == 1 and out == 0),
    // only a stall records a failure, and it stops the session
    flt >= 0, flt <= 2,
    (flt != 0) implies (ph != 0),
    // the presentation path is final once selected
    path >= 0, path <= 2, miss >= 0, miss <= 3,
    (path == 2) implies (miss == 3)
  }

  // ---- directed witnesses -------------------------------------------------------------------------
  pure def mk(n: str, w: int): Op = { o: n, w: w }

  action runScript(script: List[Op]): bool = all {
    pc < length(script),
    record_op(nth(script, pc).o, nth(script, pc).w),
    pc' = pc + 1
  }

  // startup: the first request is drawn, committed and completed
  pure val startupScript: List[Op] = [
    mk("request", 0), mk("turn", 0), mk("complete", 0), mk("turn", 0)
  ]
  action startup = runScript(startupScript)
  val startupDone: bool = and { pc == 4, op == "turn", code == 0, com == 1, out == 0, ph == 0, dirty == 0 }

  // re-request: a deferral waits for an explicit request; a skip is retried
  pure val rerequestScript: List[Op] = [
    mk("request", 0), mk("turn", 1), mk("turn", 0), mk("request", 0), mk("turn", 2), mk("turn", 0), mk("complete", 0)
  ]
  action rerequest = runScript(rerequestScript)
  val rerequestDone: bool = and { pc == 7, op == "complete", code == 1, com == 1, out == 0, ph == 0 }

  // stop with debt: cleanup is refused until the completion arrives; closes exactly once
  pure val stopDebtScript: List[Op] = [
    mk("request", 0), mk("turn", 0), mk("close", 0), mk("request", 0), mk("unwind", 0), mk("cleanup", 0),
    mk("complete", 0), mk("cleanup", 0), mk("cleanup", 0)
  ]
  action stopDebt = runScript(stopDebtScript)
  val stopDebtDone: bool = and { pc == 9, op == "cleanup", code == 0, cls == 1, com == 1, out == 0, ph == 3 }

  // stop inside the draw abandons the candidate: no commit, clean release
  pure val stopDrawScript: List[Op] = [
    mk("request", 0), mk("turn", 3), mk("unwind", 0), mk("cleanup", 0)
  ]
  action stopDraw = runScript(stopDrawScript)
  val stopDrawDone: bool = and { pc == 4, op == "cleanup", code == 1, cls == 1, com == 0, ph == 3 }

  // stall: five seconds without a commit fails and stops; a second stall changes nothing
  pure val stallScript: List[Op] = [
    mk("request", 0), mk("turn", 2), mk("stall", 0), mk("stall", 0), mk("unwind", 0), mk("cleanup", 0)
  ]
  action stall = runScript(stallScript)
  val stallDone: bool = and { pc == 6, op == "cleanup", code == 1, flt == 1, com == 0, ph == 3 }

  // presentation path: three misses select offscreen, and the choice is final
  pure val pathScript: List[Op] = [
    mk("probe", 0), mk("probe", 0), mk("probe", 0), mk("probe", 1)
  ]
  action pathSelect = runScript(pathScript)
  val pathSelectDone: bool = and { pc == 4, op == "probe", code == 0, path == 2, miss == 3 }

  // service: idle polls before and after the first draw change nothing
  pure val svcIdleScript: List[Op] = [
    mk("service", 0), mk("service", 0), mk("request", 0), mk("service", 0), mk("turn", 0), mk("service", 0)
  ]
  action svcIdle = runScript(svcIdleScript)
  val svcIdleDone: bool = and { pc == 6, op == "service", code == 1, dlv == 1, svc == 4, com == 1, out == 1, ph == 0, dirty == 0 }

  // service: a settled completion lets service request the next frame
  pure val svcSettledScript: List[Op] = [
    mk("request", 0), mk("turn", 0), mk("complete", 0), mk("service", 1), mk("turn", 0), mk("complete", 0)
  ]
  action svcSettled = runScript(svcSettledScript)
  val svcSettledDone: bool = and { pc == 6, op == "complete", code == 1, svc == 1, com == 2, out == 0, pend == 0, dirty == 0 }

  // service: a deferred frame waits through polls and is woken only by an explicit request
  pure val svcDeferWakeScript: List[Op] = [
    mk("request", 0), mk("turn", 1), mk("service", 0), mk("turn", 0), mk("service", 1), mk("turn", 0), mk("complete", 0)
  ]
  action svcDeferWake = runScript(svcDeferWakeScript)
  val svcDeferWakeDone: bool = and { pc == 7, op == "complete", code == 1, svc == 2, com == 1, out == 0, wait == 0, ph == 0 }

  // service: request then close in one call; stop wins, the pending frame is never drawn
  pure val svcCloseScript: List[Op] = [
    mk("request", 0), mk("turn", 0), mk("complete", 0), mk("service", 3), mk("turn", 0), mk("unwind", 0), mk("cleanup", 0)
  ]
  action svcClose = runScript(svcCloseScript)
  val svcCloseDone: bool = and { pc == 7, op == "cleanup", code == 1, svc == 1, com == 1, cls == 1, ph == 3 }

  // service: suppressed after a requested stop
  pure val svcStoppedScript: List[Op] = [
    mk("service", 0), mk("close", 0), mk("service", 1), mk("unwind", 0), mk("service", 3), mk("cleanup", 0)
  ]
  action svcStopped = runScript(svcStoppedScript)
  val svcStoppedDone: bool = and { pc == 6, op == "cleanup", code == 1, svc == 1, cls == 1, ph == 3, flt == 0 }

  // service: suppressed after a GPU failure, which stays the first failure
  pure val svcGpuScript: List[Op] = [
    mk("request", 0), mk("service", 0), mk("gpufail", 0), mk("service", 1), mk("turn", 0), mk("unwind", 0), mk("cleanup", 0)
  ]
  action svcGpu = runScript(svcGpuScript)
  val svcGpuDone: bool = and { pc == 7, op == "cleanup", code == 1, svc == 1, com == 0, flt == 2, cls == 1, ph == 3 }

  // service: repeated polling renews nothing, so the stall still fires; no service after it
  pure val svcStallScript: List[Op] = [
    mk("request", 0), mk("turn", 2), mk("service", 0), mk("service", 0), mk("service", 0), mk("stall", 0),
    mk("service", 1), mk("unwind", 0), mk("cleanup", 0)
  ]
  action svcStall = runScript(svcStallScript)
  val svcStallDone: bool = and { pc == 9, op == "cleanup", code == 1, svc == 3, com == 0, flt == 1, ph == 3 }
}
