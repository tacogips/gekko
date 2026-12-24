// Close and quit requests of window/close_request.odin. Two windows, one process.
// The replay (tests/close_request/replay) drives the production window procedures on the
// fake backend from `act` alone and compares every other column.
//
// act.op: 0 start, 1 open, 2 press the close button, 3 quit, 4 complete, 5 request_close,
//         6 relaunch after an exit (identity while the process is alive)
// act.a, act.b: what the hook of window 0 and window 1 does if it is asked in this step:
//         0 refuse, 1 allow, 2 defer, 3 call request_close, 4 complete(allow) then defer,
//         5 complete(refuse) then defer
// res: 1 when the operation took effect (window opened, closed now, process exited,
//      answer accepted, window stopped), else 0
module close {
  type Win = { live: bool, ord: int, pend: int, quit: bool }
  type Act = { op: int, win: int, id: int, allow: bool, a: int, b: int, modal: bool }
  type St = {
    w0: Win, w1: Win, nextId: int, nextOrd: int, quitting: bool, last: int, exited: bool,
    asks: int, closes: int, res: int,
    // Ghosts of the safety property, absent from the implementation.
    consent: Set[int], // windows (by order) whose latest answer to the current quit is allow
    bad: bool
  }

  pure val none: Win = { live: false, ord: 0, pend: 0, quit: false }

  var st: St
  var act: Act

  pure def winAt(s: St, i: int): Win = if (i == 0) s.w0 else s.w1
  pure def setWin(s: St, i: int, w: Win): St = if (i == 0) s.with("w0", w) else s.with("w1", w)
  pure def lives(s: St): Set[int] = Set(0, 1).filter(i => winAt(s, i).live)
  pure def pending(s: St): Set[int] = Set(0, 1).filter(i => winAt(s, i).pend != 0)

  pure def dropQuit(w: Win): Win = if (w.quit) w.with("pend", 0).with("quit", false) else w

  // A window that stops drops its request. It also cancels a waiting quit, whichever window
  // that quit waits for.
  pure def stop(s: St, i: int): St =
    if (winAt(s, i).live) {
      val n = setWin(s, i, none)
      n.with("w0", dropQuit(n.w0)).with("w1", dropQuit(n.w1)).with("quitting", false).with("consent", Set())
    } else s

  pure def effective(k: int): int = if (k == 4) 1 else if (k == 5) 0 else k

  // One hook call. A deferred request stays pending under a fresh id.
  pure def ask(s: St, i: int, quit: bool, k: int): St = {
    val w = winAt(s, i)
    val n = s.with("asks", s.asks + 1).with("nextId", s.nextId + 1).with("bad", s.bad or w.pend != 0 or not(w.live))
    if (k == 3) stop(n, i)
    else if (k == 2) setWin(n, i, { live: true, ord: w.ord, pend: s.nextId, quit: quit })
    else n
  }

  pure def visit(s: St, i: int, k: int): St =
    if (not(s.quitting) or pending(s) != Set() or not(winAt(s, i).live) or winAt(s, i).ord <= s.last) s
    else {
      val o = winAt(s, i).ord
      val n = ask(s, i, true, k)
      if (effective(k) == 1) n.with("last", o).with("consent", n.consent.union(Set(o)))
      else if (effective(k) == 0) n.with("quitting", false).with("consent", Set())
      else n
    }

  // Asks the remaining windows, oldest first. Exits when nobody is left to ask.
  pure def advance(s: St, a: int, b: int): St = {
    val first = if (s.w0.ord <= s.w1.ord) 0 else 1
    val k0 = if (first == 0) a else b
    val k1 = if (first == 0) b else a
    val n = visit(visit(s, first, k0), 1 - first, k1)
    if (n.quitting and pending(n) == Set())
      n.with("quitting", false).with("exited", true).with("res", 1)
       .with("bad", n.bad or lives(n).exists(i => not(n.consent.contains(winAt(n, i).ord))))
    else n
  }

  pure def closeNow(s: St, i: int): St = stop(s, i).with("closes", s.closes + 1).with("res", 1)

  pure def after(s0: St, e: Act): St = {
    val s = s0.with("res", 0)
    val w = winAt(s, e.win)
    val k = if (e.win == 0) e.a else e.b
    if (s.exited) {
      if (e.op == 6) s.with("w0", none).with("w1", none).with("exited", false).with("consent", Set()).with("res", 1) else s
    }
    else if (e.op == 1) {
      if (w.live) s
      else setWin(s, e.win, { live: true, ord: s.nextOrd, pend: 0, quit: false }).with("nextOrd", s.nextOrd + 1).with("res", 1)
    }
    else if (e.op == 2) {
      if (not(w.live) or w.pend != 0 or s.quitting or e.modal) s
      else {
        val n = ask(s, e.win, false, k)
        if (effective(k) == 1) closeNow(n, e.win) else n
      }
    }
    else if (e.op == 3) {
      if (lives(s) == Set()) s.with("exited", true).with("res", 1)
      else if (s.quitting or pending(s) != Set() or e.modal) s
      else advance(s.with("quitting", true).with("last", 0).with("consent", Set()), e.a, e.b)
    }
    else if (e.op == 4) {
      val hit = Set(0, 1).filter(i => e.id != 0 and winAt(s, i).pend == e.id)
      if (hit == Set()) s
      else {
        val i = if (hit.contains(0)) 0 else 1
        val h = winAt(s, i)
        val n = setWin(s, i, { live: true, ord: h.ord, pend: 0, quit: false }).with("res", 1)
        if (not(h.quit)) { if (e.allow) closeNow(n, i) else n }
        else if (not(e.allow)) n.with("quitting", false).with("consent", Set())
        else advance(n.with("last", h.ord).with("consent", n.consent.union(Set(h.ord))), e.a, e.b)
      }
    }
    else if (e.op == 5) { if (w.live) stop(s, e.win).with("res", 1) else s }
    else s
  }

  action init = all {
    st' = { w0: none, w1: none, nextId: 1, nextOrd: 1, quitting: false, last: 0, exited: false,
            asks: 0, closes: 0, res: 0, consent: Set(), bad: false },
    act' = { op: 0, win: 0, id: 0, allow: false, a: 0, b: 0, modal: false }
  }

  action apply(e: Act): bool = all { st' = after(st, e), act' = e }

  pure def open(i: int): Act = { op: 1, win: i, id: 0, allow: false, a: 0, b: 0, modal: false }
  pure def press(i: int, k: int): Act = { op: 2, win: i, id: 0, allow: false, a: k, b: k, modal: false }
  pure def quit(a: int, b: int): Act = { op: 3, win: 0, id: 0, allow: false, a: a, b: b, modal: false }
  pure def answer(id: int, allow: bool, a: int, b: int): Act = { op: 4, win: 0, id: id, allow: allow, a: a, b: b, modal: false }
  pure def drop(i: int): Act = { op: 5, win: i, id: 0, allow: false, a: 0, b: 0, modal: false }

  action step = {
    // Weighted: opening and completing are the steps that reach the interesting states.
    nondet p = Set(1, 2, 3, 4, 5, 6, 7, 8, 9, 10).oneOf()
    nondet i = Set(0, 1).oneOf()
    nondet back = 0.to(3).oneOf()
    nondet yes = Set(true, false).oneOf()
    nondet ka = 0.to(8).oneOf()
    nondet kb = 0.to(8).oneOf()
    nondet busy = 0.to(5).oneOf()
    val op = if (st.exited) 6 else if (p <= 3) 1 else if (p <= 5) 2 else if (p == 6) 3 else if (p <= 9) 4 else 5
    val recent = if (st.nextId > back) st.nextId - back else 0
    apply({ op: op, win: i, id: if (op == 4) recent else 0, allow: yes,
            a: if (ka > 5) 2 else ka, b: if (kb > 5) 2 else kb, modal: busy == 0 })
  }

  val safe = and {
    not(st.bad),
    Set(0, 1).forall(i => winAt(st, i).pend != 0 implies (winAt(st, i).live and winAt(st, i).pend < st.nextId)),
    st.w0.pend != 0 implies st.w0.pend != st.w1.pend,
    // A waiting quit waits for exactly one window, and nothing else waits meanwhile.
    st.quitting implies (pending(st).size() == 1 and pending(st).forall(i => winAt(st, i).quit)),
    not(st.quitting) implies pending(st).forall(i => not(winAt(st, i).quit))
  }

  // Refused, deferred and allowed close; a repeat does not stack; a late answer does nothing.
  run closeTest = init
    .then(apply(open(0))).expect(st.res == 1)
    .then(apply(press(0, 0))).expect(st.res == 0 and st.w0.live and st.asks == 1)
    .then(apply(press(0, 2))).expect(st.w0.pend == 2)
    .then(apply(press(0, 1))).expect(st.asks == 2 and st.w0.pend == 2 and st.w0.live)
    .then(apply(answer(2, false, 0, 0))).expect(st.w0.pend == 0 and st.w0.live)
    .then(apply(answer(2, true, 0, 0))).expect(st.res == 0 and st.w0.live)
    .then(apply(press(0, 2))).expect(st.w0.pend == 3)
    .then(apply(answer(3, true, 0, 0))).expect(not(st.w0.live) and st.closes == 1 and safe)

  // The request of a retired window never reaches the window reopened in the same storage.
  run reopenTest = init
    .then(apply(open(0)))
    .then(apply(press(0, 2))).expect(st.w0.pend == 1)
    .then(apply(drop(0))).expect(st.res == 1 and not(st.w0.live))
    .then(apply(open(0))).expect(st.w0.ord == 2)
    .then(apply(answer(1, true, 0, 0))).expect(st.res == 0 and st.w0.live)
    .then(apply(press(0, 2))).expect(st.w0.pend == 2)
    .then(apply(answer(1, true, 0, 0))).expect(st.w0.pend == 2 and st.w0.live and safe)

  // Window 1 is older. Quit asks it first, waits, then asks window 0, and exits.
  run quitOrderTest = init
    .then(apply(open(1)))
    .then(apply(open(0)))
    .then(apply(quit(2, 2))).expect(st.w1.pend == 1 and st.w0.pend == 0 and st.asks == 1)
    .then(apply(quit(1, 1))).expect(st.asks == 1 and not(st.exited))
    .then(apply(press(0, 1))).expect(st.asks == 1 and st.w0.live)
    .then(apply(answer(1, true, 2, 0))).expect(st.w0.pend == 2 and not(st.exited))
    .then(apply(answer(2, true, 0, 0))).expect(st.exited and st.closes == 0 and safe)

  // One refusal cancels: the second window is not asked and both stay open.
  run quitRefusedTest = init
    .then(apply(open(0)))
    .then(apply(open(1)))
    .then(apply(quit(0, 1))).expect(st.asks == 1 and not(st.quitting))
    .then(apply(quit(1, 2))).expect(st.asks == 3 and st.w1.pend == 3)
    .then(apply(answer(3, false, 0, 0))).expect(not(st.quitting) and st.w0.live and st.w1.live)
    .then(apply(quit(1, 1))).expect(st.exited and st.asks == 5 and safe)

  // Teardown of any window cancels a waiting quit. A pending close refuses a quit.
  run teardownTest = init
    .then(apply(open(0)))
    .then(apply(open(1)))
    .then(apply(quit(2, 1))).expect(st.quitting)
    .then(apply(drop(1))).expect(not(st.quitting) and st.w0.pend == 0 and st.w0.live)
    .then(apply(answer(1, true, 0, 0))).expect(st.res == 0 and not(st.exited))
    .then(apply(press(0, 2))).expect(st.w0.pend == 2)
    .then(apply(quit(1, 1))).expect(st.asks == 2 and not(st.exited))
    .then(apply(answer(2, true, 0, 0))).expect(not(st.w0.live) and not(st.exited) and safe)

  // Answers given while the hook is on the stack, and a hook that tears its window down.
  run reentryTest = init
    .then(apply(open(0)))
    .then(apply(open(1)))
    .then(apply(press(0, 5))).expect(st.asks == 1 and st.w0.live and st.w0.pend == 0)
    .then(apply(quit(4, 5))).expect(st.asks == 3 and not(st.quitting) and not(st.exited))
    .then(apply(quit(1, 3))).expect(not(st.w1.live) and st.w0.live and not(st.exited))
    .then(apply(press(0, 4))).expect(not(st.w0.live) and st.closes == 1)
    .then(apply(open(0)))
    .then(apply(press(0, 3))).expect(not(st.w0.live) and st.closes == 1 and st.res == 0)
    .then(apply(quit(0, 0))).expect(st.exited and st.asks == 7 and safe)
}
