// Finite model of detached status graphs (impl-plans/gekko-detached-status/design.md): two
// slots, detached attachments only (registered attachment is outside this lane and would be a
// violation of `safe`). The Odin side (status_item/detached_replay_test.odin) executes every step
// of the ITF traces through the REAL attach_unattended/update/detach/poll/take_overflow facade
// and the production action selector, from fresh process state, and compares every column below
// with the production registry and the native graph table. Only `op` and `a` are stimuli.
//
// Columns per slot (index 0 and 1): live, host (0 none, 1 registered, 2 detached), rev, ser (the
// slot's serial high-water mark), qn (queued events), ovf (sticky overflow). Globals: regs (system
// registrations since process start), peak (peak outstanding registrations), res.
//
// Result codes: 0 ok, 1 invalid handle, 5 empty, 7 queue full (event rejected, overflow latched),
// 8 injected native failure.
module host {
  type Op = { o: str, x: int }

  var op: str
  var a: int
  var live: List[int]
  var host: List[int]
  var rev: List[int]
  var ser: List[int]
  var qn: List[int]
  var ovf: List[int]
  var cap: List[int] // a stale handle was captured for the slot
  var regs: int
  var peak: int
  var res: int
  var pc: int

  pure def setAt(l: List[int], i: int, v: int): List[int] = l.replaceAt(i, v)
  pure val MAXQ: int = 32

  action keep(o: str, x: int, r: int): bool = all {
    op' = o, a' = x, res' = r,
    live' = live, host' = host, rev' = rev, ser' = ser, qn' = qn, ovf' = ovf, cap' = cap,
    regs' = regs, peak' = peak
  }

  action init = all {
    op' = "init", a' = 0, res' = 0, pc' = 0,
    live' = [0, 0], host' = [0, 0], rev' = [0, 0], ser' = [0, 0], qn' = [0, 0], ovf' = [0, 0],
    cap' = [0, 0], regs' = 0, peak' = 0
  }

  // the lowest vacant slot, as the production chooser picks it
  pure def lowest(l: List[int]): int = if (l[0] == 0) 0 else if (l[1] == 0) 1 else -1

  action attachD(x: int): bool = all {
    lowest(live) >= 0,
    op' = "attachD", a' = x, res' = 0,
    live' = setAt(live, lowest(live), 1),
    host' = setAt(host, lowest(live), 2),
    rev' = setAt(rev, lowest(live), ser[lowest(live)] + 1),
    ser' = setAt(ser, lowest(live), ser[lowest(live)] + 1),
    qn' = setAt(qn, lowest(live), 0),
    ovf' = setAt(ovf, lowest(live), 0),
    cap' = cap, regs' = regs, peak' = peak
  }
  // injected native failure of an attach: nothing changes, no serial is consumed
  action attachF(x: int): bool = all { lowest(live) >= 0, keep("attachF", x, 8) }

  action update(x: int): bool = all {
    live[x] == 1,
    op' = "update", a' = x, res' = 0,
    live' = live, host' = host, cap' = cap, regs' = regs, peak' = peak,
    rev' = setAt(rev, x, ser[x] + 1), ser' = setAt(ser, x, ser[x] + 1), qn' = setAt(qn, x, 0), ovf' = setAt(ovf, x, 0)
  }
  action updateF(x: int): bool = all { live[x] == 1, keep("updateF", x, 8) }

  action send(x: int): bool = all {
    live[x] == 1,
    op' = "send", a' = x,
    live' = live, host' = host, rev' = rev, ser' = ser, cap' = cap, regs' = regs, peak' = peak,
    qn' = if (qn[x] < MAXQ) setAt(qn, x, qn[x] + 1) else qn,
    ovf' = if (qn[x] < MAXQ) ovf else setAt(ovf, x, 1),
    res' = if (qn[x] < MAXQ) 0 else 7
  }

  action poll(x: int): bool = all {
    live[x] == 1,
    op' = "poll", a' = x,
    live' = live, host' = host, rev' = rev, ser' = ser, ovf' = ovf, cap' = cap, regs' = regs, peak' = peak,
    qn' = if (qn[x] > 0) setAt(qn, x, qn[x] - 1) else qn,
    res' = if (qn[x] > 0) 0 else 5
  }

  action ack(x: int): bool = all {
    live[x] == 1,
    op' = "ack", a' = x, res' = 0,
    live' = live, host' = host, rev' = rev, ser' = ser, qn' = qn, cap' = cap, regs' = regs, peak' = peak,
    ovf' = setAt(ovf, x, 0)
  }

  action detach(x: int): bool = all {
    live[x] == 1,
    op' = "detach", a' = x, res' = 0,
    live' = setAt(live, x, 0), host' = setAt(host, x, 0), rev' = setAt(rev, x, 0), ser' = ser,
    qn' = setAt(qn, x, 0), ovf' = setAt(ovf, x, 0), cap' = setAt(cap, x, 1), regs' = regs, peak' = peak
  }

  // a retained handle from before the detach (or reuse) never regains authority
  action stale(x: int): bool = all { cap[x] == 1, keep("stale", x, 1) }

  action step: bool = {
    nondet x = oneOf(Set(0, 1))
    all {
      any {
        attachD(x), attachF(x), update(x), updateF(x), send(x), poll(x), ack(x), detach(x), stale(x)
      },
      pc' = pc
    }
  }

  // ---- directed scripts ----------------------------------------------------------------------
  pure def mk(o: str, x: int): Op = { o: o, x: x }

  action dispatch(p: Op): bool = any {
    all { p.o == "attachD", attachD(p.x) },
    all { p.o == "attachF", attachF(p.x) },
    all { p.o == "update", update(p.x) },
    all { p.o == "updateF", updateF(p.x) },
    all { p.o == "send", send(p.x) },
    all { p.o == "poll", poll(p.x) },
    all { p.o == "ack", ack(p.x) },
    all { p.o == "detach", detach(p.x) },
    all { p.o == "stale", stale(p.x) }
  }

  action runScript(s: List[Op]): bool = all {
    pc < length(s),
    dispatch(s[pc]),
    pc' = pc + 1
  }

  // two simultaneous attachments, replacement, a failed replacement, detach, stale and reuse
  pure val lifecycleScript: List[Op] = [
    mk("attachD", 0), mk("attachD", 0), mk("send", 0), mk("send", 1), mk("update", 0), mk("poll", 0),
    mk("send", 1), mk("updateF", 1), mk("poll", 1), mk("poll", 1), mk("poll", 1), mk("detach", 0),
    mk("attachF", 0), mk("stale", 0), mk("attachD", 0), mk("poll", 0), mk("send", 0), mk("detach", 1),
    mk("stale", 1), mk("detach", 0)
  ]
  action lifecycle = runScript(lifecycleScript)
  val lifecycleDone: bool = and { pc == lifecycleScript.length(), live == [0, 0], host == [0, 0], ser == [3, 1], cap == [1, 1], regs == 0, peak == 0 }

  // thirty-two events fit, the 33rd is rejected and latches sticky overflow that survives polling
  pure val overflowScript: List[Op] =
    range(0, MAXQ + 1).foldl([mk("attachD", 0)], (acc, i) => acc.append(mk("send", 0)))
      .append(mk("poll", 0)).append(mk("ack", 0)).append(mk("ack", 0))
      .append(mk("send", 0)).append(mk("send", 0)).append(mk("update", 0)).append(mk("poll", 0))
      .append(mk("detach", 0))
  action overflow = runScript(overflowScript)
  val overflowDone: bool = and { pc == overflowScript.length(), live == [0, 0], ser == [2, 0], regs == 0, peak == 0 }

  // ---- invariants ----------------------------------------------------------------------------
  val safe: bool = and {
    regs == 0,
    peak == 0,
    host[0] == (if (live[0] == 1) 2 else 0),
    host[1] == (if (live[1] == 1) 2 else 0),
    qn[0] >= 0 and qn[0] <= MAXQ, qn[1] >= 0 and qn[1] <= MAXQ,
    live[0] == 0 implies (qn[0] == 0 and ovf[0] == 0),
    live[1] == 0 implies (qn[1] == 0 and ovf[1] == 0),
    ser[0] >= live[0], ser[1] >= live[1],
    rev[0] >= 0, rev[1] >= 0,
    rev[0] <= ser[0], rev[1] <= ser[1]
  }
}
