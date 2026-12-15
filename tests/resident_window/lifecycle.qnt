// Resident window lifecycle model (tests/resident_window/design.md, "Proof and replay").
//
// An independent transcription of the decisions of window/resident_driver.odin `res_step`,
// written for model checking and trace replay. State is a record of integers. Phase codes:
// 0 Idle, 1 Starting, 2 Live, 3 Stopping, 4 Draining, 5 Retiring, 6 Ended, 7 Done.
// A replay row (`fire`) is a fixed composition of primitives, one per observation fact the
// driver feeds in one boundary. The serial is two 32-bit limbs.
//
// Scope: decisions and ordering only. Cocoa delivery and GPU completion are tested natively.
module lifecycle {
  type S = {
    ph: int, ehi: int, elo: int, quit: int, xf: int, starts: int, retires: int, begun: int,
    initE: int, up: int, acq: int, rel: int, stopped: int, reason: int, err: int, ncl: int,
    det: int, out: int, depth: int, timed: int, hc: int, nc: int, ended: int, upd: int,
    endR: int, endE: int
  }
  type R = (S, int)

  pure val zeroS: S = {
    ph: 0, ehi: 0, elo: 0, quit: 0, xf: 0, starts: 0, retires: 0, begun: 0,
    initE: 0, up: 0, acq: 0, rel: 0, stopped: 0, reason: 0, err: 0, ncl: 0,
    det: 0, out: 0, depth: 0, timed: 0, hc: 0, nc: 0, ended: 0, upd: 0, endR: 0, endE: 0
  }
  pure val M32: int = 4294967295
  pure val boundaryS: S = {
    ...zeroS, ehi: M32, elo: M32 - 1, starts: 1, retires: 1, ended: 1, endR: 1
  }

  pure def same(s: S): R = (s, 0)

  // bitwise or of two small effect masks
  pure def bor(a: int, b: int): int =
    List(1, 2, 4, 8, 16, 32, 64, 128, 256).foldl(0, (acc, p) => {
      if (((a / p) % 2 == 1) or ((b / p) % 2 == 1)) acc + p else acc
    })

  pure def fresh(s: S): S =
    { ...s, begun: 0, initE: 0, up: 0, stopped: 0, reason: 0, err: 0, ncl: 0, det: 0,
      timed: 0, acq: 0, rel: 0, out: 0, hc: 0, nc: 0 }

  pure def pQuit(s: S): R =
    if (s.ph == 0) ({ ...s, quit: 1, ph: 7 }, 64)
    else if (s.ph == 2) ({ ...s, quit: 1, stopped: 1, reason: 1, ph: 3 }, 2)
    else ({ ...s, quit: 1 }, 0)

  pure def pOpen(s: S, a: int): R =
    if (s.ehi == M32 and s.elo == M32) ({ ...s, ph: 7, xf: 1 }, 64)
    else {
      val n = if (s.elo == M32) { ...s, ehi: s.ehi + 1, elo: 0 } else { ...s, elo: s.elo + 1 }
      if (a == 1) ({ ...n, ph: 6, endR: 0, endE: 1 }, 144)
      else ({ ...fresh(n), starts: n.starts + 1, ph: 1 }, 1)
    }

  pure def pLive(s: S, k: int): R =
    if (k == 2) ({ ...s, stopped: 1, reason: 1, ph: 3 }, 2)
    else ({ ...s, upd: s.upd + 1 }, 32)

  pure def pTurn(s: S, k: int, a: int): R =
    if (s.depth != 0 or not(s.ph == 0 or s.ph == 2 or s.ph == 4 or (k == 3 and s.ph == 3))) same(s)
    else if (k == 3) pQuit(s)
    else if (s.quit == 1) same(s)
    else if (s.ph == 0) (if (k == 1) pOpen(s, a) else same(s))
    else if (s.ph == 2) pLive(s, k)
    else same(s)

  pure def pBegin(s: S, a: int): R =
    if (s.depth != 0 or s.ph != 1 or s.begun == 1) same(s)
    else if (a == 1) ({ ...s, ph: 6, retires: s.retires + 1, endR: 0, endE: 1, err: 1 }, 16)
    else ({ ...s, begun: 1 }, 0)

  pure def pAcquire(s: S, a: int): R =
    if (s.ph != 1 or s.begun == 0 or s.stopped == 1 or s.initE == 1 or 5 <= s.acq) same(s)
    else if (a == 0) ({ ...s, acq: s.acq + 1 }, 0)
    else ({ ...s, err: 1, stopped: 1, reason: 3, ph: 3 }, 2)

  pure def pInitEnter(s: S): R =
    if (s.ph == 1 and s.begun == 1 and s.stopped == 0 and s.acq == 5 and s.initE == 0)
      ({ ...s, initE: 1 }, 0)
    else same(s)

  pure def pGoLive(s: S): R =
    if (s.ph == 1 and s.initE == 1 and s.stopped == 0 and s.up == 0) ({ ...s, ph: 2, up: 1 }, 0)
    else same(s)

  pure def pStop(s: S, a: int): R =
    if (1 <= a and a <= 3 and ((s.ph == 1 and s.begun == 1) or s.ph == 2) and s.stopped == 0)
      ({ ...s, stopped: 1, reason: a, ph: 3 }, 2)
    else same(s)

  pure def pFail(s: S): R =
    if (s.ph == 2 or s.ph == 3 or s.ph == 4 or (s.ph == 1 and s.begun == 1)) ({ ...s, err: 1 }, 0)
    else same(s)

  pure def pNative(s: S, a: int): R =
    if (a == 1 or s.ncl == 1 or s.det == 1
        or not(s.ph == 2 or s.ph == 3 or s.ph == 4 or (s.ph == 1 and s.begun == 1)))
      same(s)
    else if ((s.ph == 1 or s.ph == 2) and s.stopped == 0)
      ({ ...s, ncl: 1, stopped: 1, reason: 2, ph: 3 }, 2)
    else ({ ...s, ncl: 1 }, 0)

  pure def pSubmit(s: S): R =
    if (s.stopped == 0 and (s.ph == 2 or (s.ph == 1 and s.initE == 1))) ({ ...s, out: s.out + 1 }, 0)
    else same(s)

  pure def pFinish(s: S): R =
    if (0 < s.out and (s.ph == 2 or s.ph == 3 or s.ph == 4 or (s.ph == 1 and s.begun == 1)))
      ({ ...s, out: s.out - 1 }, 0)
    else same(s)

  pure def pDetach(s: S): R =
    if (s.depth == 0 and s.ph == 3) ({ ...s, det: 1, ph: 4 }, 4) else same(s)

  pure def pDrain(s: S): R =
    if (s.ph == 4 and 0 < s.out and s.timed == 0) ({ ...s, timed: 1, err: 1 }, 0) else same(s)

  pure def pRetire(s: S): R =
    if (s.depth == 0 and s.ph == 4 and s.det == 1 and s.out == 0)
      ({ ...s, ph: 5, retires: s.retires + 1 }, 8)
    else same(s)

  pure def pCleanup(s: S): R =
    if (s.depth == 0 and s.ph == 5) {
      val hc2 = if (s.initE == 1) 1 else s.hc
      if (3 <= s.acq and s.ncl == 0)
        ({ ...s, hc: hc2, ncl: 1, nc: 1, rel: s.acq, ph: 6, endR: s.reason, endE: s.err }, 16)
      else ({ ...s, hc: hc2, rel: s.acq, ph: 6, endR: s.reason, endE: s.err }, 16)
    } else same(s)

  pure def pEnded(s: S, a: int): R =
    if (s.depth == 0 and s.ph == 6) {
      if (a == 3 or s.quit == 1) ({ ...s, ended: s.ended + 1, quit: 1, ph: 7 }, 64)
      else ({ ...s, ended: s.ended + 1, ph: 0 }, 0)
    } else same(s)

  pure def pEnter(s: S): R =
    if (s.depth == 0 and (s.ph == 2 or s.ph == 3 or s.ph == 4 or (s.ph == 1 and s.begun == 1)))
      ({ ...s, depth: 1 }, 0)
    else same(s)

  pure def pLeave(s: S): R = if (s.depth == 1) ({ ...s, depth: 0 }, 0) else same(s)

  pure def step1(s: S, o: int, a: int): R =
    if (s.ph == 7) same(s)
    else if (o <= 3) pTurn(s, o, a)
    else if (o == 4) pBegin(s, a)
    else if (o == 5) pAcquire(s, a)
    else if (o == 6) pInitEnter(s)
    else if (o == 7) pGoLive(s)
    else if (o == 8) pStop(s, a)
    else if (o == 9) pFail(s)
    else if (o == 10) pNative(s, a)
    else if (o == 11) pSubmit(s)
    else if (o == 12) pFinish(s)
    else if (o == 13) pDetach(s)
    else if (o == 14) pDrain(s)
    else if (o == 15) pRetire(s)
    else if (o == 16) pCleanup(s)
    else if (o == 17) pEnded(s, a)
    else if (o == 18) pEnter(s)
    else if (o == 19) pLeave(s)
    else same(s)

  pure def goLive(a: int): List[(int, int)] =
    if (a == 0) [(7, 0)]
    else if (a == 1) [(8, 3), (9, 0)]
    else if (a == 2) [(8, 1)]
    else if (a == 3) [(11, 0), (8, 1)]
    else if (a == 4) [(11, 0), (8, 3), (9, 0)]
    else if (a == 5) [(11, 0), (7, 0)]
    else [(8, 3), (9, 0)]

  pure def initEnter(a: int): List[(int, int)] =
    if (a == 0) [(6, 0)]
    else if (a == 1) [(6, 0), (8, 3), (9, 0)]
    else [(6, 0), (8, 1)]

  pure def prims(o: str, a: int): List[(int, int)] =
    if (o == "turn_wait") [(0, 0)]
    else if (o == "turn_open") [(1, a)]
    else if (o == "turn_close") [(2, 0)]
    else if (o == "turn_quit") [(3, 0)]
    else if (o == "begin") [(4, a)]
    else if (o == "acquire") [(5, a)]
    else if (o == "init_enter") initEnter(a)
    else if (o == "go_live") goLive(a)
    else if (o == "req_close") [(8, 1)]
    else if (o == "native_close") (if (a == 0) [(8, 2), (10, 0)] else [(10, 1)])
    else if (o == "submit") [(11, 0)]
    else if (o == "finish") (if (a == 0) [(12, 0)] else [(8, 3), (9, 0), (12, 0)])
    else if (o == "detach") [(13, 0)]
    else if (o == "drain_timeout") [(14, 0)]
    else if (o == "retire") [(15, 0)]
    else if (o == "cleanup") [(16, 0)]
    else if (o == "ended_reply") [(17, a)]
    else if (o == "enter_cb") [(18, 0)]
    else if (o == "leave_cb") [(19, 0)]
    else []

  // The accumulator is the pair (state, effects).
  pure def runRow(s: S, ps: List[(int, int)]): R =
    ps.foldl((s, 0), (acc, p) => {
      val r = step1(acc._1, p._1, p._2)
      (r._1, bor(acc._2, r._2))
    })

  // A rejected callback before admission cannot produce follow-up events.
  pure def dispatches(s: S, o: str): bool =
    if (o == "init_enter") s.ph == 1 and s.begun == 1 and s.stopped == 0 and s.acq == 5 and s.initE == 0
    else if (o == "go_live") s.ph == 1 and s.initE == 1 and s.stopped == 0 and s.up == 0
    else if (o == "finish") s.out > 0
    else if (o == "submit") s.ph == 2
    else true

  pure def row(s: S, o: str, a: int): R =
    if (dispatches(s, o)) runRow(s, prims(o, a)) else same(s)

  // ---- machine ----
  var op: str
  var arg: int
  var fx: int
  var st: S
  var pv: S

  pure val ops: Set[str] = Set(
    "turn_wait", "turn_open", "turn_close", "turn_quit", "begin", "acquire", "init_enter",
    "go_live", "req_close", "native_close", "submit", "finish", "detach", "drain_timeout",
    "retire", "cleanup", "ended_reply", "enter_cb", "leave_cb")

  pure def argsOf(o: str): Set[int] =
    if (o == "turn_open" or o == "begin" or o == "acquire" or o == "native_close" or o == "finish")
      Set(0, 1)
    else if (o == "init_enter") Set(0, 1, 2)
    else if (o == "go_live") Set(0, 1, 2, 3, 4, 5, 6)
    else if (o == "ended_reply") Set(0, 1, 2, 3)
    else Set(0)

  // Every (operation, argument) pair, including the ones that do nothing in a given state.
  pure val allMoves: Set[(str, int)] =
    ops.map(o => argsOf(o).map(a => (o, a))).flatten()

  // The moves that change the state: the guided random exploration only picks among these, so
  // random traces actually reach Live, Draining, Retiring, Ended and reopen. The unguided
  // branch of `step` keeps inapplicable inputs in the corpus.
  pure def moves(s: S): Set[(str, int)] =
    allMoves.filter(m => row(s, m._1, m._2)._1 != s)

  // Terminal moves (quit) wait until a second attempt was admitted, so traces keep running.
  pure def quiet(s: S): Set[(str, int)] =
    moves(s).filter(m => (not(m._1 == "turn_quit" or (m._1 == "ended_reply" and m._2 == 3))) or 2 <= s.starts)

  // Reserve the usual path for an uninterrupted startup. A zero argument also
  // encodes real close requests, which otherwise race each of the five acquisitions.
  // The quiet and unrestricted branches still inject callbacks, close and faults.
  pure def usual(s: S): Set[(str, int)] =
    if (s.depth > 0) Set(("leave_cb", 0))
    else if (s.ph == 0) Set(("turn_open", 0))
    else if (s.ph == 1) {
      if (s.begun == 0) Set(("begin", 0))
      else if (s.acq < 5) Set(("acquire", 0))
      else if (s.initE == 0) Set(("init_enter", 0))
      else Set(("go_live", 0))
    }
    else if (s.ph == 2 and s.out == 0) Set(("submit", 0), ("turn_wait", 0))
    else if (s.out > 0 and (s.ph == 2 or s.ph == 4)) Set(("finish", 0))
    else quiet(s).filter(m => m._2 == 0)

  // The operation "init" marks the first state of every trace (the replay resets on it alone).
  action init0 = all { op' = "init", arg' = 0, fx' = 0, st' = zeroS, pv' = zeroS }
  action init1 = all { op' = "init", arg' = 0, fx' = 0, st' = boundaryS, pv' = boundaryS }
  action init = any { init0, init1 }

  action fire(o: str, a: int): bool = all {
    op' = o,
    arg' = a,
    fx' = row(st, o, a)._2,
    st' = row(st, o, a)._1,
    pv' = st,
  }

  action stutter = all { op' = "stutter", arg' = 0, fx' = 0, st' = st, pv' = st }

  action step = any {
    stutter,
    // anything, including inputs that do not apply
    nondet o = ops.oneOf()
    nondet a = argsOf(o).oneOf()
    fire(o, a),
    // any state-changing move (refusals and injected failures included)
    nondet m = quiet(st).oneOf()
    fire(m._1, m._2),
    // the usual path, three times as likely
    nondet m = usual(st).oneOf()
    fire(m._1, m._2),
    nondet m = usual(st).oneOf()
    fire(m._1, m._2),
    nondet m = usual(st).oneOf()
    fire(m._1, m._2),
  }

  // ---- properties ----
  val inv: bool = all {
    st.ph >= 0, st.ph <= 7,
    st.det <= 1, st.initE <= 1, st.begun <= 1,
    (st.ph == 1 and st.begun == 0) implies st.out == 0,
    st.ehi <= M32, st.elo <= M32,
    (st.ph >= 1 and st.ph <= 4) implies st.starts == st.retires + 1,
    (st.ph == 0 or st.ph >= 5) implies st.starts == st.retires,
    (st.ph == 2) implies (st.up == 1 and st.stopped == 0),
    st.reason <= 3,
    (st.stopped == 0) implies st.reason == 0,
    (st.reason >= 1) implies st.stopped == 1,
    (st.ph == 1) implies st.stopped == 0,
    (st.ph >= 3 and st.ph <= 5) implies st.stopped == 1,
    (st.det == 1) implies st.stopped == 1,
    (st.ph == 3) implies st.det == 0,
    (st.ph == 4 or st.ph == 5) implies st.det == 1,
    st.acq <= 5, st.rel <= st.acq,
    (st.ph >= 1 and st.ph <= 5) implies st.rel == 0,
    (st.ph == 0 or st.ph >= 6) implies st.rel == st.acq,
    (st.initE == 1) implies (st.begun == 1 and st.acq == 5),
    (st.up == 1) implies st.initE == 1,
    (st.begun == 0) implies (st.acq == 0 and st.initE == 0),
    st.hc <= 1, st.nc <= 1,
    (st.ph >= 1 and st.ph <= 5) implies (st.hc == 0 and st.nc == 0),
    (st.hc == 1) implies st.initE == 1,
    (st.nc == 1) implies (st.ncl == 1 and st.acq >= 3),
    (st.ph == 0 or st.ph >= 6) implies st.hc == st.initE,
    (st.out > 0) implies (st.ph >= 1 and st.ph <= 4),
    st.depth <= 1,
    (st.depth == 1) implies (st.ph >= 1 and st.ph <= 4),
    (st.quit == 1) implies st.ph >= 3,
    (st.timed == 1) implies st.err == 1,
    st.starts <= st.ehi * 4294967296 + st.elo,
    (st.ph == 0 or st.ph == 7) implies st.ended <= st.ehi * 4294967296 + st.elo,
    (st.ph >= 1 and st.ph <= 6) implies st.ended + 1 <= st.ehi * 4294967296 + st.elo,
  }

  // monotone counters and sticky facts between two consecutive observations
  val trans: bool = all {
    st.ehi * 4294967296 + st.elo >= pv.ehi * 4294967296 + pv.elo,
    st.starts >= pv.starts, st.retires >= pv.retires, st.ended >= pv.ended, st.upd >= pv.upd,
    (pv.quit == 1) implies st.quit == 1,
    (pv.ph == 7) implies st.ph == 7,
    (pv.ph == 7) implies (st.ended == pv.ended and st.starts == pv.starts),
    (pv.stopped == 1 and pv.ph >= 3 and pv.ph <= 5 and st.ph >= 3 and st.ph <= 5)
      implies (st.reason == pv.reason and st.stopped == 1),
    (pv.err == 1 and pv.ph >= 1 and pv.ph <= 5 and st.ph >= 1 and st.ph <= 5) implies st.err == 1,
    st.ended <= pv.ended + 1,
    st.starts <= pv.starts + 1,
  }

  val safe: bool = inv and trans

  // ---- directed runs (replayed against production by check.py) ----
  // Reduced from seeds 20261216 and 20261217. No delegate, no submission,
  // and no init entry means the corresponding result cannot change state.
  run unsolicitedEventsTest = {
    init0
      .then(fire("native_close", 0))
      .expect(st == zeroS and fx == 0)
      .then(fire("turn_quit", 0))
      .then(fire("finish", 1))
      .expect(st == pv and fx == 0 and st.ph == 7 and st.out == 0)
  }

  run incompleteStartupTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("init_enter", 1))
      .expect(st == pv and fx == 0 and st.ph == 1)
      .then(fire("init_enter", 2))
      .expect(st == pv and fx == 0)
      .then(fire("go_live", 4))
      .expect(st == pv and fx == 0)
      .then(fire("finish", 1))
      .expect(st == pv and fx == 0 and st.err == 0 and st.stopped == 0)
  }

  // front, native close while live, reopen, quit while live
  run openCloseReopenQuitTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("native_close", 0))
      .then(fire("detach", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("turn_quit", 0))
      .then(fire("detach", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 3))
      .expect(st.ph == 7 and st.quit == 1 and st.starts == 2 and st.retires == 2
              and st.ended == 2 and st.endR == 1 and inv)
  }

  // quit while idle is terminal; a later open is ignored
  run idleQuitTest = {
    init0
      .then(fire("turn_quit", 0))
      .then(fire("turn_open", 0))
      .expect(st.ph == 7 and st.quit == 1 and st.starts == 0 and st.xf == 0)
  }

  // an open carrying a backend override is refused and delivered as Ended
  run overrideRefusedTest = {
    init0
      .then(fire("turn_open", 1))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.starts == 0 and st.ended == 1 and st.endE == 1 and st.ehi * 4294967296 + st.elo == 1)
  }

  // a refused begin retires the attempt, with no acquired resources
  run beginRefusedTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 1))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.starts == 1 and st.retires == 1 and st.acq == 0 and st.hc == 0 and st.endE == 1)
  }

  // an acquire failure after two acquisitions stops, drains and releases exactly those
  run acquireFailureTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 1))
      .then(fire("detach", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .expect(st.ph == 6 and st.acq == 2 and st.rel == 2 and st.reason == 3 and st.nc == 0 and st.hc == 0)
  }

  // a startup init stop (rejection) closes the host window exactly once
  run initRejectedTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 1))
      .then(fire("detach", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .expect(st.ph == 6 and st.hc == 1 and st.nc == 1 and st.rel == 5 and st.err == 1 and st.up == 0)
  }

  // outstanding work blocks the retirement claim until it finishes; a timeout keeps it blocked
  run outstandingBlocksRetireTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("submit", 0))
      .then(fire("req_close", 0))
      .then(fire("detach", 0))
      .then(fire("retire", 0))
      .then(fire("drain_timeout", 0))
      .then(fire("retire", 0))
      .expect(st.ph == 4 and st.out == 1 and st.timed == 1 and st.retires == 0 and st.rel == 0)
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .expect(st.ph == 5 and st.out == 0 and st.retires == 1)
  }

  // a stale native close after detach and a duplicate native close are ignored
  run staleNativeIgnoredTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("native_close", 1))
      .expect(st.ncl == 0 and st.ph == 2)
      .then(fire("native_close", 0))
      .then(fire("native_close", 0))
      .expect(st.ncl == 1 and st.reason == 2 and st.ph == 3)
      .then(fire("detach", 0))
      .then(fire("native_close", 0))
      .expect(st.ph == 4 and st.reason == 2 and st.det == 1)
  }

  // callbacks: a close inside a callback cannot detach or retire
  run callbackDepthBlocksTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("enter_cb", 0))
      .then(fire("req_close", 0))
      .then(fire("detach", 0))
      .expect(st.ph == 3 and st.det == 0 and st.depth == 1)
      .then(fire("leave_cb", 0))
      .then(fire("detach", 0))
      .expect(st.ph == 4 and st.depth == 0)
  }

  // a live wait updates the owner once and stays live; a live close and quit dominance
  run liveWaitAndQuitDominanceTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
      .then(fire("go_live", 0))
      .then(fire("turn_wait", 0))
      .expect(st.ph == 2 and st.upd == 1)
      .then(fire("turn_quit", 0))
      .then(fire("turn_open", 0))
      .expect(st.ph == 3 and st.quit == 1 and st.starts == 1 and st.reason == 1)
  }

  // serial exhaustion: the last serial is admitted, the next open is Done with no wrap
  run serialBoundaryTest = {
    init1
      .then(fire("turn_open", 0))
      .expect(st.ehi == M32 and st.elo == M32 and st.ph == 1 and st.starts == 2)
      .then(fire("begin", 1))
      .then(fire("ended_reply", 0))
      .then(fire("turn_open", 0))
      .expect(st.ph == 7 and st.xf == 1 and st.ehi == M32 and st.elo == M32 and st.starts == 2)
  }

  // ---- shared prefixes of the directed runs below (not tests themselves) ----
  // begin, all five slots and init entry of a freshly admitted open
  action tillInit =
    fire("turn_open", 0).then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 0))
  action tillLive = tillInit.then(fire("go_live", 0))
  // detach, the retirement claim, cleanup
  action wind = fire("detach", 0).then(fire("retire", 0)).then(fire("cleanup", 0))

  // startup with a commit during front, then a front failure: Starting -> Stopping -> Draining
  // with work outstanding; no Live; turns during the drain change nothing; the retirement waits
  // for the completion; a deadline records the failure but never releases.
  run startupDrainFrontFailTest = {
    init0
      .then(tillInit)
      .then(fire("go_live", 4))
      .expect(st.ph == 3 and st.out == 1 and st.up == 0 and st.reason == 3 and st.err == 1 and st.det == 0)
      .then(fire("turn_wait", 0)).then(fire("turn_open", 0)).then(fire("turn_close", 0))
      .expect(st == pv and fx == 0 and st.ph == 3)
      .then(fire("detach", 0))
      .expect(st.ph == 4 and st.det == 1 and fx == 4)
      .then(fire("retire", 0))
      .expect(st == pv and fx == 0 and st.out == 1)
      .then(fire("turn_wait", 0)).then(fire("turn_open", 0)).then(fire("turn_open", 1)).then(fire("turn_close", 0))
      .expect(st == pv and fx == 0 and st.ph == 4 and st.starts == 1)
      .then(fire("drain_timeout", 0))
      .expect(st.timed == 1 and st.err == 1 and st.ph == 4 and st.rel == 0)
      .then(fire("drain_timeout", 0))
      .expect(st == pv)
      .then(fire("retire", 0))
      .expect(st == pv and st.ph == 4)
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .expect(st.ph == 5 and st.retires == 1 and fx == 8)
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.up == 0 and st.endR == 3 and st.endE == 1 and st.ended == 1
              and st.rel == 5 and st.starts == 1 and st.retires == 1 and st.out == 0 and st.hc == 1)
  }

  // a commit during front followed by a requested close: the same drain, reason Requested
  run startupDrainRequestedTest = {
    init0
      .then(tillInit)
      .then(fire("go_live", 3))
      .expect(st.ph == 3 and st.out == 1 and st.up == 0 and st.reason == 1 and st.err == 0)
      .then(fire("detach", 0))
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.endR == 1 and st.endE == 0 and st.ended == 1 and st.up == 0)
  }

  // every other startup outcome of go_live, in one trace: front failure, a stop from the
  // front hook, a sample failure, and a commit that goes live
  run startupOutcomesTest = {
    init0
      .then(tillInit).then(fire("go_live", 1))
      .expect(st.ph == 3 and st.reason == 3 and st.out == 0 and st.up == 0 and st.err == 1)
      .then(wind).then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.starts == 1 and st.ended == 1)
      .then(tillInit).then(fire("go_live", 2))
      .expect(st.ph == 3 and st.reason == 1 and st.err == 0 and st.up == 0)
      .then(wind).then(fire("ended_reply", 0))
      .then(tillInit).then(fire("go_live", 6))
      .expect(st.ph == 3 and st.reason == 3 and st.err == 1 and st.up == 0)
      .then(wind).then(fire("ended_reply", 0))
      .then(tillInit).then(fire("go_live", 5))
      .expect(st.ph == 2 and st.up == 1 and st.out == 1)
      .then(fire("req_close", 0))
      .then(fire("detach", 0))
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.starts == 4 and st.retires == 4 and st.ended == 4 and st.endR == 1)
  }

  // Quit during the drain of a failed startup, with a deadline already latched
  run startupDrainQuitMidDrainTest = {
    init0
      .then(tillInit)
      .then(fire("go_live", 4))
      .then(fire("detach", 0))
      .then(fire("turn_quit", 0))
      .expect(st.quit == 1 and st.ph == 4 and st.out == 1 and fx == 0)
      .then(fire("turn_open", 0))
      .expect(st == pv)
      .then(fire("drain_timeout", 0))
      .expect(st.timed == 1 and st.ph == 4)
      .then(fire("retire", 0))
      .expect(st == pv)
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 7 and st.quit == 1 and st.timed == 1 and st.endR == 3 and st.ended == 1
              and st.starts == 1 and st.retires == 1 and fx == 64)
  }

  // A stop observed in the same turn as a Quit (native close during the pump): the quit is
  // latched while Stopping, the first stop reason survives, Ended is terminal.
  run quitInStoppingLatchesTest = {
    init0
      .then(tillLive)
      .expect(st.ph == 2)
      .then(fire("submit", 0))
      .then(fire("native_close", 0))
      .expect(st.ph == 3 and st.reason == 2 and st.ncl == 1 and st.out == 1)
      .then(fire("turn_quit", 0))
      .expect(st.quit == 1 and st.ph == 3 and st.reason == 2 and st.out == 1 and st.starts == 1 and fx == 0)
      .then(fire("turn_open", 0))
      .expect(st == pv)
      .then(fire("detach", 0))
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .expect(st.ph == 6 and st.nc == 0 and st.hc == 1 and st.endR == 2)
      .then(fire("ended_reply", 1))
      .expect(st.ph == 7 and st.quit == 1 and st.endR == 2 and st.nc == 0 and st.hc == 1 and st.ended == 1)
  }

  // Ended after a latched Quit ignores every non-quit reply
  run endedAfterQuitIgnoresRepliesTest = {
    init0
      .then(tillLive)
      .then(fire("turn_quit", 0))
      .expect(st.ph == 3 and st.quit == 1 and st.reason == 1 and fx == 2)
      .then(wind)
      .then(fire("ended_reply", 2))
      .expect(st.ph == 7 and st.quit == 1 and st.endR == 1 and st.nc == 1 and st.ended == 1 and fx == 64)
  }

  // the payload of an Ended reply is ignored: open (also with a backend override) and close
  run endedReplyPayloadsTest = {
    init0
      .then(fire("turn_open", 0)).then(fire("begin", 1))
      .expect(st.ph == 6 and st.retires == 1)
      .then(fire("ended_reply", 1))
      .expect(st.ph == 0 and st.ended == 1 and st.starts == 1 and st.quit == 0)
      .then(fire("turn_open", 0)).then(fire("begin", 1))
      .then(fire("ended_reply", 2))
      .expect(st.ph == 0 and st.ended == 2 and st.starts == 2 and st.quit == 0)
      .then(fire("turn_open", 1))
      .expect(st.ph == 6 and st.starts == 2 and st.endE == 1)
      .then(fire("ended_reply", 1))
      .expect(st.ph == 0 and st.ended == 3 and st.starts == 2)
      .then(fire("ended_reply", 2))
      .expect(st == pv and fx == 0)
  }

  // at max(u64): Wait and Close are valid and change nothing, Quit ends cleanly
  run maxSerialWaitCloseQuitTest = {
    init1
      .then(fire("turn_open", 0))
      .expect(st.ehi == M32 and st.elo == M32 and st.ph == 1)
      .then(fire("begin", 1))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.ehi == M32 and st.elo == M32)
      .then(fire("turn_wait", 0))
      .expect(st == pv and fx == 0)
      .then(fire("turn_close", 0))
      .expect(st == pv and fx == 0)
      .then(fire("turn_quit", 0))
      .expect(st.ph == 7 and st.quit == 1 and st.xf == 0 and st.ehi == M32 and st.elo == M32 and fx == 64)
  }

  // a duplicate or repeated open while live keeps the same session (one owner update each)
  run liveOpenKeepsSessionTest = {
    init0
      .then(tillLive)
      .then(fire("turn_open", 0))
      .expect(st.ph == 2 and st.upd == 1 and fx == 32 and st.starts == 1 and st.acq == 5)
      .then(fire("turn_open", 0))
      .expect(st.ph == 2 and st.upd == 2 and st.starts == 1)
      .then(fire("turn_wait", 0))
      .expect(st.ph == 2 and st.upd == 3 and st.starts == 1 and st.det == 0)
  }

  // wait, open and close while draining change nothing and never leave a pending reopen
  run drainingIgnoresTurnsTest = {
    init0
      .then(tillLive)
      .then(fire("submit", 0))
      .then(fire("req_close", 0))
      .then(fire("detach", 0))
      .expect(st.ph == 4 and st.out == 1)
      .then(fire("turn_wait", 0)).expect(st == pv and fx == 0)
      .then(fire("turn_open", 0)).expect(st == pv and fx == 0)
      .then(fire("turn_open", 1)).expect(st == pv and fx == 0)
      .then(fire("turn_close", 0)).expect(st == pv and fx == 0)
      .then(fire("finish", 0))
      .then(fire("retire", 0))
      .then(fire("cleanup", 0))
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.ended == 1 and st.starts == 1 and st.ehi == 0 and st.elo == 1)
  }

  // a requested close followed by the native close: the reason stays Requested and the second
  // native close is suppressed; cleanup does not close the native window again
  run requestedThenNativeCloseTest = {
    init0
      .then(tillLive)
      .then(fire("turn_close", 0))
      .expect(st.ph == 3 and st.reason == 1 and fx == 2)
      .then(fire("native_close", 0))
      .expect(st.ph == 3 and st.reason == 1 and st.ncl == 1 and fx == 0)
      .then(fire("native_close", 0))
      .expect(st == pv and fx == 0)
      .then(wind)
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.endR == 1 and st.nc == 0 and st.hc == 1 and st.rel == 5 and st.ended == 1)
  }

  // an asynchronous GPU failure while live stops with reason Failure
  run asyncGpuFailureLiveTest = {
    init0
      .then(tillLive)
      .then(fire("submit", 0))
      .then(fire("finish", 1))
      .expect(st.ph == 3 and st.reason == 3 and st.err == 1 and st.out == 0 and st.up == 1 and fx == 2)
      .then(wind)
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.endR == 3 and st.endE == 1 and st.nc == 1 and st.ended == 1)
  }

  // a GPU failure after a requested close keeps the reason and records the failure
  run gpuFailureAfterCloseTest = {
    init0
      .then(tillLive)
      .then(fire("submit", 0))
      .then(fire("req_close", 0))
      .then(fire("finish", 1))
      .expect(st.ph == 3 and st.reason == 1 and st.err == 1 and st.out == 0)
      .then(wind)
      .then(fire("ended_reply", 0))
      .expect(st.ph == 0 and st.endR == 1 and st.endE == 1 and st.ended == 1)
  }

  // a stopped session is never made live by a late go_live
  run stoppedNeverLiveTest = {
    init0
      .then(fire("turn_open", 0))
      .then(fire("begin", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("acquire", 0)).then(fire("acquire", 0))
      .then(fire("init_enter", 2))
      .then(fire("go_live", 0))
      .expect(st.ph == 3 and st.up == 0 and st.reason == 1 and st.initE == 1)
  }
}
