module lifetime {
  // 0 idle, 1 reserved, 2 encoded, 3 submitted, 4 discard
  // op 0 acquire/resize, 1 encode, 2 cancel, 3 submit, 4 poll,
  // 5 partial, 6 destroy. obs 1 success, 0 unavailable, 2 terminal GPU error (poll only).
  type Slot = { ph: int, gen: int, extent: int }
  type Event = { op: int, i: int, token: int, size: int, obs: int }
  type Pin = { gen: int, extent: int }
  pure val emptySlot: Slot = { ph: 0, gen: 0, extent: 0 }
  pure val noneHeld: Pin = { gen: 0, extent: 0 }
  var slots: List[Slot]
  var pins: List[Pin]
  var live: bool
  var act: Event
  var status: int
  var legal: bool

  pure def ev(op: int, i: int, t: int, dim: int, obs: int): Event =
    { op: op, i: i, token: t, size: dim, obs: obs }

  // 0 ok, 1 phase/busy, 2 stale, 3 unavailable/pending,
  // 4 discard required, 5 GPU error, 6 exhausted, 7 closed
  pure def result(s: Slot, a: Event, opened: bool, idle: bool): int =
    if (not(opened)) 7
    else if (a.op == 6) (if (idle) 0 else 1)
    else if (a.op == 0) {
      if (s.ph != 0) 1
      else if (s.gen == 4) 6
      else if (a.obs == 0) 3 else 0
    }
    else if (s.gen != a.token or a.token == 0) 2
    else if (a.op == 1 or a.op == 5) {
      if (s.ph != 1) 1 else if (a.op == 5) 4 else 0
    }
    else if (a.op == 2) {
      if (s.ph == 0 or s.ph == 3) 1 else if (a.obs == 0) 3 else 0
    }
    else if (a.op == 3) {
      if (s.ph != 2) 1 else if (a.obs == 0) 3 else 0
    }
    else if (s.ph != 3) 1 else if (a.obs == 0) 3 else if (a.obs == 2) 5 else 0

  pure def advance(s: Slot, a: Event, code: int): Slot =
    if (code == 4) { ...s, ph: 4 }
    else if (code == 5) { ...s, ph: 0 }
    else if (code != 0) s
    else if (a.op == 0) { ph: 1, gen: s.gen + 1, extent: a.size }
    else if (a.op == 1) { ...s, ph: 2 }
    else if (a.op == 3) { ...s, ph: 3 }
    else { ...s, ph: 0 }

  action init = all {
    slots' = [emptySlot, emptySlot], pins' = [noneHeld, noneHeld],
    live' = true, status' = 0, legal' = true, act' = ev(-1,0,0,0,0)
  }

  action applyEvent(a: Event): bool = {
    val s = slots.nth(a.i)
    val p = pins.nth(a.i)
    val code = result(s, a, live, slots.indices().forall(j => slots.nth(j).ph == 0))
    val closing = code == 0 and a.op == 6
    val n = advance(s, a, code)
    // Ghost ledger follows actual submit/terminal events independently of poll acceptance.
    val releasePin = a.op == 4 and p.gen > 0 and a.token == p.gen and a.obs != 0
    val hold = a.op == 3 and code == 0
    val ledger = if (hold) { gen: s.gen, extent: s.extent }
      else if (releasePin) noneHeld else p
    all {
      act' = a, status' = code, live' = (live and not(closing)),
      slots' = if (closing) [emptySlot, emptySlot] else slots.replaceAt(a.i, n),
      pins' = pins.replaceAt(a.i, ledger),
      legal' = and {
        not(hold) or p.gen == 0,
        p.gen == 0 or releasePin or (s == n and not(closing)),
        s.ph == 0 or (s.extent == n.extent and s.gen == n.gen),
        code == 0 or code == 4 or code == 5 or s == n,
        not(closing) or slots.indices().forall(j => slots.nth(j).ph == 0)
      }
    }
  }

  action step = {
    nondet i = 0.to(1).oneOf()
    nondet k = 0.to(9).oneOf()
    nondet raw = 0.to(6).oneOf()
    nondet z = 1.to(2).oneOf()
    nondet b = 0.to(5).oneOf()
    val s = slots.nth(i)
    val op = if (k < 6) [0,1,3,4,2].nth(s.ph) else raw
    val t = if (k == 9 and s.gen > 0) s.gen - 1 else s.gen
    val obs = if (b == 0) 0 else if (op == 4 and b == 1) 2 else 1
    applyEvent(ev(op,i,t,z,obs))
  }

  val safe = legal and Set(0,1).forall(i => {
    val s = slots.nth(i)
    val p = pins.nth(i)
    and {
      s.gen >= 0, s.gen <= 4, s.ph >= 0, s.ph <= 4,
      live or s == emptySlot,
      s.ph == 0 or (s.extent > 0 and s.gen > 0),
      if (s.ph == 3) (p.gen == s.gen and p.extent == s.extent) else p == noneHeld
    }
  })

  run reverseTest = init
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe)
    .then(applyEvent(ev(1,0,1,1,1))).expect(safe)
    .then(applyEvent(ev(3,0,1,1,1))).expect(safe)
    .then(applyEvent(ev(0,1,0,2,1))).expect(safe)
    .then(applyEvent(ev(1,1,1,2,1))).expect(safe)
    .then(applyEvent(ev(3,1,1,2,1))).expect(safe and pins.nth(1).gen == 1)
    .then(applyEvent(ev(0,0,0,2,1))).expect(safe and status == 1)
    .then(applyEvent(ev(4,0,1,1,0))).expect(safe and status == 3)
    .then(applyEvent(ev(4,1,1,2,2))).expect(safe and status == 5 and slots.nth(0).ph == 3)
    .then(applyEvent(ev(4,1,1,2,1))).expect(safe and status == 1)
    .then(applyEvent(ev(0,1,0,1,1))).expect(safe and slots.nth(1).extent == 1)
    .then(applyEvent(ev(1,1,2,1,1))).expect(safe)
    .then(applyEvent(ev(3,1,2,1,1))).expect(safe)
    .then(applyEvent(ev(4,1,1,1,1))).expect(safe and status == 2 and pins.nth(1).gen == 2)
    .then(applyEvent(ev(6,0,0,1,1))).expect(safe and status == 1)
    .then(applyEvent(ev(4,0,1,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(4,1,2,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(6,0,0,1,1))).expect(safe and not(live))

  // A racing commit precludes abandonment. Register submission and
  // retain the slot until the matching terminal observation.
  run cancelPendingTest = init
    .then(applyEvent(ev(0,0,0,2,1))).expect(safe and status == 0)
    .then(applyEvent(ev(1,0,1,2,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,1,2,0))).expect(safe and status == 3 and slots.nth(0).ph == 2)
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe and status == 1 and slots.nth(0).extent == 2)
    .then(applyEvent(ev(3,0,1,2,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,1,2,1))).expect(safe and status == 1 and pins.nth(0).gen == 1)
    .then(applyEvent(ev(4,0,1,2,1))).expect(safe and status == 0 and slots.nth(0).ph == 0)

  run discardTest = init
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe)
    .then(applyEvent(ev(5,0,1,1,1))).expect(safe and status == 4)
    .then(applyEvent(ev(2,0,1,1,0))).expect(safe and status == 3 and slots.nth(0).ph == 4)
    .then(applyEvent(ev(3,0,1,1,1))).expect(safe and status == 1)
    .then(applyEvent(ev(2,0,1,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(0,0,0,2,0))).expect(safe and status == 3 and slots.nth(0).extent == 1)
    .then(applyEvent(ev(0,0,0,2,1))).expect(safe and slots.nth(0).gen == 2)
    .then(applyEvent(ev(2,0,2,2,1))).expect(safe and slots.nth(0).ph == 0)

  run exhaustionTest = init
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,1,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,2,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,3,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(0,0,0,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(2,0,4,1,1))).expect(safe and status == 0)
    .then(applyEvent(ev(0,0,0,2,1))).expect(safe and status == 6 and slots.nth(0).gen == 4)
}
