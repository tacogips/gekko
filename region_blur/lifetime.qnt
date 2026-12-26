module lifetime {
  // Ticket ledger of region_blur (region_blur/lifetime/lifetime.odin). Capacity 3 and
  // serial ceiling 6 keep exploration finite; the Odin reducer takes both as parameters.
  // result: 0 ok, 1 busy, 2 incompatible, 3 invalid use, 4 exhausted, 5 encoding failed,
  //         6 scratch refused.
  // op: -1 start, 0 draw, 1 invisible draw, 2 encode failure, 3 retire, 4 retire_all,
  //     5 trim, 6 destroy, 7 init. A ticket is (owner instance, serial); (0,0) is zero.
  // noScratch refuses the scratch step of op 2; it is false for every other op.
  // (issuedOwner, issuedSerial) is the ticket a step returns, zero without issuance.
  pure val cap = 3
  pure val ceiling = 6
  type Act = { op: int, owner: int, serial: int, noScratch: bool }

  var live: bool
  var inst: int
  var nextSerial: int
  var held: Set[int]
  var res: int
  var act: Act
  var issued: Set[int]
  var legal: bool
  var issuedOwner: int
  var issuedSerial: int

  pure def ev(op: int, owner: int, serial: int): Act = { op: op, owner: owner, serial: serial, noScratch: false }
  // A visible draw whose scratch growth is refused.
  pure val refusedScratch: Act = { op: 2, owner: 0, serial: 0, noScratch: true }

  action init = all {
    live' = true, inst' = 1, nextSerial' = 1, held' = Set(), res' = 0,
    act' = ev(-1, 0, 0), issued' = Set(), legal' = true, issuedOwner' = 0, issuedSerial' = 0
  }

  // Code of an admission: whether a new serial may be issued now.
  pure def admit(l: bool, count: int, n: int): int =
    if (not(l)) 3 else if (count >= cap) 1 else if (n > ceiling) 4 else 0

  pure def outcome(a: Act, l: bool, i: int, n: int, h: Set[int]): int =
    if (a.op == 0) admit(l, h.size(), n)
    else if (a.op == 1) { if (l) 0 else 3 }
    else if (a.op == 2) { val c = admit(l, h.size(), n) if (c != 0) c else if (a.noScratch) 6 else 5 }
    else if (a.op == 3) {
      if (a.owner == 0 and a.serial == 0) 0
      else if (not(l)) 3
      else if (a.owner != i or not(h.contains(a.serial))) 2
      else 0
    }
    else if (a.op == 4) 0
    else if (a.op == 5 or a.op == 6) {
      if (not(l)) 3 else if (h.size() > 0) 1 else 0
    }
    else if (l) 3 else 0

  action applyAct(a: Act): bool = {
    val code = outcome(a, live, inst, nextSerial, held)
    val ok = code == 0
    val drew = a.op == 0 and ok
    val retired = a.op == 3 and ok and not(a.owner == 0 and a.serial == 0)
    val closed = a.op == 6 and ok
    val opened = a.op == 7 and ok
    val nLive = if (opened) true else if (closed) false else live
    val nInst = if (opened) inst + 1 else inst
    val nNext = if (opened) 1 else if (drew) nextSerial + 1 else nextSerial
    val nHeld =
      if (opened or closed) Set()
      else if (drew) held.union(Set(nextSerial))
      else if (retired) held.exclude(Set(a.serial))
      else if (a.op == 4 and live) Set()
      else held
    val nIssued = if (opened) Set() else if (drew) issued.union(Set(nextSerial)) else issued
    all {
      act' = a, res' = code,
      issuedOwner' = if (drew) inst else 0, issuedSerial' = if (drew) nextSerial else 0,
      live' = nLive, inst' = nInst, nextSerial' = nNext, held' = nHeld, issued' = nIssued,
      legal' = and {
        nHeld.size() <= cap,
        not(drew) or not(issued.contains(nextSerial)),
        not(closed) or held.size() == 0,
        ok or (nLive == live and nInst == inst and nNext == nextSerial and nHeld == held)
      }
    }
  }

  // The selector of step: draws and retirements are weighted, every other operation has one value.
  pure def kindOf(k: int): int =
    if (k < 3) 0 else if (k < 6) 3 else if (k == 6) 1 else if (k == 7) 2 else k - 4
  // Owner of a sampled ticket: zero, future, prior or current instance.
  pure def ownerOf(who: int, i: int): int =
    if (who == 0) 0 else if (who == 1) i + 1 else if (who == 2) i - 1 else i

  action step = {
    nondet k = 0.to(11).oneOf()
    nondet s = 0.to(7).oneOf()
    nondet who = 0.to(5).oneOf()
    nondet refuse = Set(false, true).oneOf()
    val kind = kindOf(k)
    val owner = ownerOf(who, inst)
    val serial = if (who == 0) 0 else s
    if (kind == 2 and refuse) applyAct(refusedScratch)
    else applyAct(ev(kind, if (kind == 3) owner else 0, if (kind == 3) serial else 0))
  }

  val safe = legal and held.size() <= cap and held.forall(s => issued.contains(s) and s < nextSerial)

  run fillAndRetireTest = init
    .expect(0.to(11).map(k => kindOf(k)) == 0.to(7))
    .expect(0.to(5).map(w => ownerOf(w, 2)) == Set(0, 1, 2, 3))
    .then(applyAct(ev(0,0,0))).expect(safe and res == 0 and issuedOwner == 1 and issuedSerial == 1)
    .then(applyAct(ev(0,0,0))).expect(safe and res == 0)
    .then(applyAct(ev(0,0,0))).expect(safe and res == 0 and held == Set(1,2,3))
    .then(applyAct(ev(0,0,0))).expect(safe and res == 1 and nextSerial == 4)
    .then(applyAct(ev(5,0,0))).expect(safe and res == 1)
    .then(applyAct(ev(6,0,0))).expect(safe and res == 1 and live)
    .then(applyAct(ev(3,1,2))).expect(safe and res == 0 and held == Set(1,3))
    .then(applyAct(ev(3,1,2))).expect(safe and res == 2)
    .then(applyAct(ev(3,2,1))).expect(safe and res == 2 and held == Set(1,3))
    .then(applyAct(ev(3,0,0))).expect(safe and res == 0 and held == Set(1,3))
    .then(applyAct(ev(4,0,0))).expect(safe and held == Set())
    .then(applyAct(ev(5,0,0))).expect(safe and res == 0)
    .then(applyAct(ev(6,0,0))).expect(safe and res == 0 and not(live))
    .then(applyAct(ev(7,0,0))).expect(safe and res == 0 and inst == 2 and issuedSerial == 0)
    .then(applyAct(ev(0,0,0))).expect(safe and res == 0 and issuedOwner == 2 and issuedSerial == 1)
    .then(applyAct(ev(3,1,1))).expect(safe and res == 2 and held == Set(1))

  run exhaustionTest = init
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,1))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,2))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,3))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,4))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,5))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe and res == 0)
    .then(applyAct(ev(3,1,6))).expect(safe)
    .then(applyAct(ev(0,0,0))).expect(safe and res == 4 and nextSerial == 7 and held == Set())
    .then(applyAct(ev(2,0,0))).expect(safe and res == 4)

  run reinitTest = init
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(7,0,0))).expect(safe and res == 3)
    .then(applyAct(ev(3,1,1))).expect(safe)
    .then(applyAct(ev(6,0,0))).expect(safe and not(live))
    .then(applyAct(ev(0,0,0))).expect(safe and res == 3)
    .then(applyAct(ev(1,0,0))).expect(safe and res == 3)
    .then(applyAct(ev(5,0,0))).expect(safe and res == 3)
    .then(applyAct(ev(6,0,0))).expect(safe and res == 3)
    .then(applyAct(ev(3,1,1))).expect(safe and res == 3)
    .then(applyAct(ev(3,0,0))).expect(safe and res == 0)
    .then(applyAct(ev(7,0,0))).expect(safe and res == 0 and inst == 2 and nextSerial == 1)
    .then(applyAct(ev(0,0,0))).expect(safe)
    .then(applyAct(ev(3,1,1))).expect(safe and res == 2 and held == Set(1))
    .then(applyAct(ev(3,2,1))).expect(safe and res == 0)

  run encodingTest = init
    .then(applyAct(ev(2,0,0))).expect(safe and res == 5 and nextSerial == 1 and held == Set())
    .then(applyAct(ev(1,0,0))).expect(safe and res == 0 and held == Set())
    .then(applyAct(ev(0,0,0))).expect(safe and held == Set(1))
    .then(applyAct(ev(2,0,0))).expect(safe and res == 5 and held == Set(1) and nextSerial == 2)
    .then(applyAct(refusedScratch))
    .expect(safe and res == 6 and issuedOwner == 0 and issuedSerial == 0 and held == Set(1) and nextSerial == 2)
    .then(applyAct(ev(0,0,0)))
    .expect(safe and res == 0 and issuedOwner == 1 and issuedSerial == 2 and held == Set(1,2) and nextSerial == 3)
}
