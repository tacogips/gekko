// Finite model of the Gekko window session lifecycle (window/design.md,
// "Quint and Odin replay"). The Odin replay (window/replay/main.odin) drives the REAL
// session procedures (window_begin, window_acquire_next, window_enter_init, ...) on a
// fake native backend from `op` and `arg` alone, observes callbacks and releases
// independently, and compares every column below on every row, including init.
//
// Phases: 0 New, 1 Starting, 2 Live, 3 Stopping, 4 Draining, 5 Closed.
// Stopped means phase >= 3. Slots are acquired as an ordered prefix; the mask values
// 0, 1, 3, 7, 15, 31 stand for none, renderer, +completion block, +window and view,
// +delegates and tracking, +timer. Release happens only inside cleanup, after drain.
// Submissions are bounded to two; callback depth is zero at every action boundary.
// Production counters are unbounded: the bounds belong to this model only.
//
// Effect bits (fx), observed from independent counters:
//   1 init hook      2 close hook      4 draw hook       8 loop wake posted
//  16 loop stop     32 display        64 commit        128 stop gate quiesce
// 256 pointer delivered   512 native detach   1024 native window closed
// 2048 frame cycle began (skipped or drawn)
//
// Operations (arg): init 0 | begin 0 | acquire 0 | acquire_fail 0 | init_ok 0 |
// init_reject 0 | init_close 0 | loop_start 0 or 1 (1: wake creation fails) |
// invalidate 0 | input 0 | skip 0 | draw_ok 0 | draw_defer 0 | draw_fail 0 |
// draw_close 0 | request_close 0 or 1 (1: from inside a pointer callback) |
// native_close 0 | loop_return 0 | finish 0 or 1 (1: GPU error) | poll 0 |
// unwind 0 | drain_timeout 0 | cleanup 0.
module lifecycle {
  type S = {
    phase: int, initE: int, quiet: int, closes: int, dirty: int, waiting: int, loop: int, ever: int,
    wake: int, stops: int, failedFlag: int, acq: int, rel: int, sub: int, fin: int,
    comp: int, gf: int, nclosed: int, ncl: int
  }

  var op: str
  var arg: int
  var phase: int
  var initE: int
  var quiet: int
  var closes: int
  var dirty: int
  var waiting: int
  var depth: int
  var loop: int
  var ever: int
  var wake: int
  var stops: int
  var failedFlag: int
  var acq: int
  var rel: int
  var sub: int
  var fin: int
  var comp: int
  var gf: int
  var nclosed: int
  var ncl: int
  var fx: int
  var pphase: int
  var psub: int
  var pfin: int
  var pfail: int
  var pstops: int
  var pwake: int

  val cur: S = {
    phase: phase, initE: initE, quiet: quiet, closes: closes, dirty: dirty, waiting: waiting, loop: loop, ever: ever,
    wake: wake, stops: stops, failedFlag: failedFlag, acq: acq, rel: rel, sub: sub, fin: fin,
    comp: comp, gf: gf, nclosed: nclosed, ncl: ncl
  }

  pure def has(f: int, bit: int): bool = (f / bit) % 2 == 1

  // ---- the single stop gate --------------------------------------------------------
  // Irreversible. A wake is posted at most once, and only for an entered loop.
  pure def stopS(s: S): S =
    if (s.phase == 1 or s.phase == 2)
      { ...s, phase: 3, stops: if (s.loop == 1) 1 else s.stops, wake: if (s.loop == 1) 1 else s.wake }
    else s

  pure def stopFx(s: S): int =
    if (s.phase == 1 or s.phase == 2) 128 + (if (s.loop == 1) 24 else 0) else 0

  // A failure is sticky and always latches the stop gate.
  pure def failS(s: S): S = stopS({ ...s, failedFlag: 1 })

  pure def live(s: S): bool = s.phase == 2

  pure def canDraw(s: S): bool = live(s) and s.dirty == 1 and s.waiting == 0

  // ---- transitions ---------------------------------------------------------------------
  action pub(o: str, a: int, n: S, f: int): bool = all {
    op' = o,
    arg' = a,
    phase' = n.phase,
    initE' = n.initE,
    quiet' = n.quiet,
    closes' = n.closes,
    dirty' = n.dirty,
    waiting' = n.waiting,
    depth' = 0,
    loop' = n.loop,
    ever' = n.ever,
    wake' = n.wake,
    stops' = n.stops,
    failedFlag' = n.failedFlag,
    acq' = n.acq,
    rel' = n.rel,
    sub' = n.sub,
    fin' = n.fin,
    comp' = n.comp,
    gf' = n.gf,
    nclosed' = n.nclosed,
    ncl' = n.ncl,
    fx' = f,
    pphase' = phase,
    psub' = sub,
    pfin' = fin,
    pfail' = failedFlag,
    pstops' = stops,
    pwake' = wake
  }

  action init = all {
    op' = "init",
    arg' = 0,
    phase' = 0,
    initE' = 0,
    quiet' = 0,
    closes' = 0,
    dirty' = 0,
    waiting' = 0,
    depth' = 0,
    loop' = 0,
    ever' = 0,
    wake' = 0,
    stops' = 0,
    failedFlag' = 0,
    acq' = 0,
    rel' = 0,
    sub' = 0,
    fin' = 0,
    comp' = 0,
    gf' = 0,
    nclosed' = 0,
    ncl' = 0,
    fx' = 0,
    pphase' = 0,
    psub' = 0,
    pfin' = 0,
    pfail' = 0,
    pstops' = 0,
    pwake' = 0
  }

  action doBegin = all {
    phase == 0,
    pub("begin", 0, { ...cur, phase: 1 }, 0)
  }

  action doAcquire = all {
    phase == 1,
    acq != 31,
    pub("acquire", 0, { ...cur, acq: acq * 2 + 1 }, 0)
  }

  // The next acquisition fails: the prefix stays, the stop gate latches, nothing runs.
  action doAcquireFail = all {
    phase == 1,
    acq != 31,
    pub("acquire_fail", 0, failS(cur), stopFx(cur))
  }

  action doInitOk = all {
    phase == 1,
    acq == 31,
    initE == 0,
    pub("init_ok", 0, { ...cur, initE: 1, phase: 2, dirty: 1 }, 1 + 32)
  }

  action doInitReject = all {
    phase == 1,
    acq == 31,
    initE == 0,
    pub("init_reject", 0, failS({ ...cur, initE: 1 }), 1 + stopFx(cur))
  }

  // The host closes the session from inside init, then reports success.
  action doInitClose = all {
    phase == 1,
    acq == 31,
    initE == 0,
    pub("init_close", 0, stopS({ ...cur, initE: 1 }), 1 + stopFx(cur))
  }

  action doLoopStart(k: int): bool = all {
    phase == 2,
    loop == 0,
    ever == 0,
    if (k == 0) pub("loop_start", 0, { ...cur, loop: 1, ever: 1 }, 0)
    else pub("loop_start", 1, failS(cur), stopFx(cur))
  }

  // Late input and invalidation are observable no-ops outside Live.
  // Live invalidation clears Waiting even when already dirty.
  action doInvalidate = pub(
    "invalidate", 0,
    if (live(cur)) { ...cur, dirty: 1, waiting: 0 } else cur,
    if (live(cur)) 32 else 0
  )

  action doInput = pub("input", 0, cur, if (live(cur)) 256 else 0)

  // A frame cycle that skips retains the dirty request and never submits.
  action doSkip = pub("skip", 0, cur, if (canDraw(cur)) 2048 else 0)

  action doDrawOk = all {
    canDraw(cur) implies sub < 2,
    if (canDraw(cur))
      pub("draw_ok", 0, { ...cur, dirty: 0, sub: sub + 1 }, 2048 + 4 + 64)
    else pub("draw_ok", 0, cur, 0)
  }

  // The host defers the frame inside draw: enters Waiting, retains dirty, never commits
  // or requests display. Finish alone never clears Waiting.
  action doDrawDefer =
    if (canDraw(cur))
      pub("draw_defer", 0, { ...cur, dirty: 1, waiting: 1 }, 2048 + 4)
    else pub("draw_defer", 0, cur, 0)

  // The host rejects the frame: failure, no submission, the request is consumed.
  action doDrawFail =
    if (canDraw(cur))
      pub("draw_fail", 0, failS({ ...cur, dirty: 0 }), 2048 + 4 + stopFx(cur))
    else pub("draw_fail", 0, cur, 0)

  // Close requested inside draw: the frame is abandoned before commit.
  action doDrawClose =
    if (canDraw(cur))
      pub("draw_close", 0, stopS({ ...cur, dirty: 0 }), 2048 + 4 + stopFx(cur))
    else pub("draw_close", 0, cur, 0)

  action doRequestClose(k: int): bool =
    if (k == 0)
      pub("request_close", 0, stopS(cur), stopFx(cur))
    else if (live(cur))
      pub("request_close", 1, stopS(cur), 256 + stopFx(cur))
    else pub("request_close", 1, cur, 0)

  // windowWillClose. Native closure is recorded separately, so it is never closed twice.
  action doNativeClose = all {
    phase >= 1,
    phase <= 3,
    acq >= 7,
    pub("native_close", 0, stopS({ ...cur, nclosed: 1 }), stopFx(cur))
  }

  // The application loop returned. Without a recorded stop that is a failure.
  action doLoopReturn = all {
    loop == 1,
    if (phase == 2) pub("loop_return", 0, failS({ ...cur, loop: 0 }), 128)
    else pub("loop_return", 0, { ...cur, loop: 0 }, 0)
  }

  // A Metal completion. Allowed in any phase, but only with outstanding work.
  action doFinish(k: int): bool = all {
    fin < sub,
    if (k == 0) pub("finish", 0, { ...cur, fin: fin + 1, comp: comp + 1 }, 0)
    else pub("finish", 1, { ...cur, fin: fin + 1, gf: gf + 1 }, 0)
  }

  // Health tick: finds an asynchronous GPU failure even while clean.
  action doPoll =
    if ((phase >= 1 and phase <= 4) and gf > 0 and failedFlag == 0)
      pub("poll", 0, failS(cur), stopFx(cur))
    else pub("poll", 0, cur, 0)

  action doUnwind =
    if (phase == 3 and loop == 0) pub("unwind", 0, { ...cur, phase: 4, quiet: initE }, 512)
    else pub("unwind", 0, cur, 0)

  // Sticky failure; resources stay retained while work is outstanding.
  action doDrainTimeout =
    if (phase == 4 and fin < sub) pub("drain_timeout", 0, { ...cur, failedFlag: 1 }, 0)
    else pub("drain_timeout", 0, cur, 0)

  // Refused while work is outstanding; repeated cleanup is a no-op.
  action doCleanup =
    if (phase == 4 and fin == sub) {
      val viewOpen = acq >= 7 and nclosed == 0
      pub(
        "cleanup", 0,
        {
          ...cur,
          phase: 5,
          closes: initE,
          dirty: 0,
          waiting: 0,
          rel: acq,
          failedFlag: if (gf > 0) 1 else failedFlag,
          nclosed: if (viewOpen) 1 else nclosed,
          ncl: if (viewOpen) ncl + 1 else ncl
        },
        (if (initE == 1) 2 else 0) + (if (viewOpen) 1024 else 0)
      )
    }
    else pub("cleanup", 0, cur, 0)

  action step = {
    nondet k = 0.to(1).oneOf()
    any {
      doBegin,
      doAcquire,
      doAcquireFail,
      doInitOk,
      doInitReject,
      doInitClose,
      doLoopStart(k),
      doInvalidate,
      doInput,
      doSkip,
      doDrawOk,
      doDrawDefer,
      doDrawFail,
      doDrawClose,
      doRequestClose(k),
      doNativeClose,
      doLoopReturn,
      doFinish(k),
      doPoll,
      doUnwind,
      doDrainTimeout,
      doCleanup
    }
  }

  // ---- invariants -------------------------------------------------------------------------
  val isInit: bool = op == "init"

  val resources: bool = and {
    acq == 0 or acq == 1 or acq == 3 or acq == 7 or acq == 15 or acq == 31,
    // Released is a subset of acquired; nothing is released before cleanup.
    rel == 0 or rel == acq,
    rel != 0 implies phase == 5,
    phase == 5 implies rel == acq,
    // Live implies complete acquisition and successful init.
    phase == 2 implies (acq == 31 and initE == 1),
    // No renderer or completion block release with outstanding work.
    rel != 0 implies fin == sub
  }

  val lifecycle: bool = and {
    depth == 0,
    phase >= 0 and phase <= 5,
    // Stop is irreversible and phases never move backwards.
    isInit or phase >= pphase,
    (pphase >= 3) implies phase >= 3,
    // At most one stop and one wake, only for an entered loop.
    stops <= 1,
    wake <= 1,
    wake == 1 implies (ever == 1 and stops == 1),
    loop == 1 implies ever == 1,
    isInit or (has(fx, 16) == (stops == 1 and pstops == 0)),
    isInit or (has(fx, 8) == (wake == 1 and pwake == 0)),
    // Ordinary delivery requires Live.
    has(fx, 256) implies (pphase == 2),
    has(fx, 4) implies (pphase == 2 and has(fx, 2048)),
    // Failure never clears.
    isInit or (pfail == 1 implies failedFlag == 1),
    // Close happens at most once, requires init entry and depth zero.
    quiet == (if (phase >= 4) initE else 0),
    quiet == 1 implies (depth == 0 and loop == 0),
    closes <= quiet,
    closes <= 1,
    closes == 1 implies (initE == 1 and depth == 0),
    has(fx, 2) implies (pphase == 4 and phase == 5 and initE == 1),
    has(fx, 1) implies (pphase == 1 and initE == 1),
    // Native closure is recorded once.
    ncl <= 1,
    ncl == 1 implies nclosed == 1,
    // Waiting requires dirty and clears by cleanup.
    waiting == 0 or waiting == 1,
    waiting == 1 implies dirty == 1,
    // Closed has no live resources, timer, dirty request or outstanding work.
    phase == 5 implies (rel == acq and dirty == 0 and waiting == 0 and fin == sub and loop == 0 and closes == initE),
    // Successful closure excludes any failure.
    (phase == 5 and failedFlag == 0) implies gf == 0,
    // Recorded GPU failure from a finished buffer is eventually sticky by cleanup.
    (phase == 5 and gf > 0) implies failedFlag == 1
  }

  val gpu: bool = and {
    comp + gf == fin,
    fin <= sub,
    sub <= 2,
    // Each commit increments submitted exactly once; skips and failed encoding never submit.
    isInit or (sub == psub + (if (has(fx, 64)) 1 else 0)),
    has(fx, 64) implies (pphase == 2 and phase == 2 and has(fx, 4)),
    (has(fx, 2048) and not(has(fx, 64))) implies sub == psub,
    // Completion only retires outstanding work.
    isInit or (fin == pfin or fin == pfin + 1),
    // Ordinary submission requires Live.
    (not(isInit) and sub > psub) implies (pphase == 2),
    // Host deferral never submits, finishes, changes phase/failure, commits or requests display.
    (op == "draw_defer") implies (
      sub == psub and fin == pfin and phase == pphase and failedFlag == pfail and
      not(has(fx, 64)) and not(has(fx, 32))
    ),
    (op == "draw_defer" and has(fx, 2048)) implies (waiting == 1 and dirty == 1 and has(fx, 4)),
    (op == "draw_defer" and not(has(fx, 2048))) implies (fx == 0)
  }

  val safe: bool = and { resources, lifecycle, gpu }

  // Targeted witnesses for replay coverage: random traces rarely survive startup
  // acquisition + init without a stop, so these runs exercise the full deferral cycle.
  run deferRetryTest =
    init
      .expect(safe)
      .then(doBegin).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doInitOk).expect(safe and phase == 2 and dirty == 1 and waiting == 0)
      .then(doDrawDefer).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 0 and fx == 2052)
      .then(doDrawOk).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 0 and fx == 0)
      .then(doSkip).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 0 and fx == 0)
      .then(doDrawDefer).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 0 and fx == 0)
      .then(doInvalidate).expect(safe and phase == 2 and dirty == 1 and waiting == 0 and fx == 32)
      .then(doDrawOk).expect(safe and phase == 2 and dirty == 0 and waiting == 0 and sub == 1 and fx == 2116)
      .then(doInvalidate).expect(safe and phase == 2 and dirty == 1 and waiting == 0 and fx == 32)
      .then(doDrawDefer).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 1 and fx == 2052)
      .then(doFinish(0)).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 1 and fin == 1)
      .then(doDrawOk).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 1 and fx == 0)
      .then(doInvalidate).expect(safe and phase == 2 and dirty == 1 and waiting == 0 and fx == 32)
      .then(doDrawOk).expect(safe and phase == 2 and dirty == 0 and waiting == 0 and sub == 2 and fx == 2116)
      .then(doFinish(0)).expect(safe and sub == 2 and fin == 2)
      .then(doRequestClose(0)).expect(safe and phase == 3)
      .then(doUnwind).expect(safe and phase == 4)
      .then(doCleanup).expect(safe and phase == 5 and waiting == 0 and dirty == 0 and rel == 31 and fin == sub)

  run deferCloseDrainTest =
    init
      .expect(safe)
      .then(doBegin).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doAcquire).expect(safe)
      .then(doInitOk).expect(safe and phase == 2 and dirty == 1 and waiting == 0)
      .then(doDrawOk).expect(safe and phase == 2 and dirty == 0 and waiting == 0 and sub == 1 and fx == 2116)
      .then(doInvalidate).expect(safe and phase == 2 and dirty == 1 and waiting == 0 and fx == 32)
      .then(doDrawDefer).expect(safe and phase == 2 and dirty == 1 and waiting == 1 and sub == 1 and fx == 2052)
      .then(doRequestClose(0)).expect(safe and phase == 3 and waiting == 1 and dirty == 1)
      .then(doInvalidate).expect(safe and phase == 3 and waiting == 1 and dirty == 1 and fx == 0)
      .then(doUnwind).expect(safe and phase == 4 and waiting == 1 and dirty == 1 and quiet == 1 and fin == 0)
      .then(doUnwind).expect(safe and quiet == 1 and closes == 0 and fx == 0)
      .then(doCleanup).expect(safe and phase == 4 and waiting == 1 and sub == 1 and fin == 0)
      .then(doFinish(0)).expect(safe and phase == 4 and waiting == 1 and sub == 1 and fin == 1)
      .then(doCleanup).expect(safe and phase == 5 and waiting == 0 and dirty == 0 and rel == 31 and fin == sub)
}
