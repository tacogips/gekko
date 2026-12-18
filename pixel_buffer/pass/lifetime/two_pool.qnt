// Two independently owned ledgers share the process-wide epoch allocator.
module two_pool {
  import lifecycle as p from "../../lifecycle"
  type Request = { pool: int, input: p::A }
  pure val zero: p::S = { last: 0, owner: 0, cap: 0, sl: [p::vac,p::vac] }
  var request: Request
  var pools: List[p::S]
  var result: p::R
  var totals: List[p::Fx]
  var epoch: int

  action init = all {
    request' = { pool: 0, input: p::startA }, pools' = [zero,zero],
    result' = p::rej(zero,0), totals' = [p::noFx,p::noFx], epoch' = 0
  }
  action apply(i: int, a: p::A): bool = {
    val old = pools.nth(i)
    // Production reserves globally only for a valid initialization. The
    // decision receives the current global high-water mark at that point.
    val input = if (a.op == "init" and old.owner == 0) { ...old, last: epoch } else old
    val r = p::trans(input,a)
    all {
      request' = { pool: i, input: a }, result' = r,
      pools' = pools.replaceAt(i, if (a.op == "init" and r.fx.epoch == 0) { ...r.s, last: old.last } else r.s),
      totals' = totals.replaceAt(i,p::addFx(totals.nth(i),r.fx)),
      epoch' = epoch + r.fx.epoch
    }
  }
  // Generate operations for either ledger, including tickets from its peer.
  action step = {
    nondet i = 0.to(1).oneOf()
    nondet slot = 0.to(1).oneOf()
    nondet choice = 0.to(99).oneOf()
    nondet fault = 0.to(19).oneOf()
    nondet path = 1.to(2).oneOf()
    nondet cmd = 0.to(3).oneOf()
    val current = pools.nth(i)
    val source = if (fault == 15) pools.nth(1 - i) else current
    val x = source.sl.nth(slot)
    val opening = { ...p::initA(if (choice % 2 == 0) 1 else 2),
      ready: fault != 11, failAt: if (fault == 10) 3 else 0 }
    val acquiring = { ...p::acq(path), srcNil: fault == 9,
      layStatus: if (fault == 4) 7 else 0,
      afail: if (fault == 6) 2 else if (fault == 7) 3 else if (fault == 8) 5 else 0,
      part: fault != 8 }
    val drawing = { ...p::drw(source.owner,x.gen,slot), dfail: if (fault == 13) 1 else 0 }
    val a0 = if (current.owner == 0)
      (if (choice < 75) opening else if (choice < 90) acquiring else p::destroyA)
      else if (choice < 5) p::destroyA
      else if (choice < 10) opening
      else if (choice < 35) acquiring
      else if (choice < 55) drawing
      else if (choice < 80) p::pol(source.owner,x.gen,slot,cmd)
      else p::can(source.owner,x.gen,slot,cmd)
    val a = if (fault == 16) { ...a0, reent: true }
      else if (fault == 17) { ...a0, ident: true }
      else if (fault == 18) { ...a0, tGen: a0.tGen + 1 }
      else a0
    apply(i,a)
  }
  val safe = and {
    pools.nth(0).owner == 0 or pools.nth(1).owner == 0 or pools.nth(0).owner != pools.nth(1).owner,
    0.to(1).forall(i => {
      val s = pools.nth(i)
      val f = totals.nth(i)
      val live = s.sl.indices().filter(j => s.sl.nth(j).ph != 0)
      val held = live.filter(j => s.sl.nth(j).ph >= 2)
      and {
        s.owner <= epoch, s.cap >= 0, s.cap <= 2,
        (s.owner == 0) == (s.cap == 0),
        live.forall(j => j < s.cap and s.sl.nth(j).gen > 0 and Set(1,2).contains(s.sl.nth(j).path)),
        f.pa - f.pr == 5 * p::b2i(s.owner != 0),
        f.ia - f.ir == live.size(), f.ma - f.mr == live.size(), f.ca - f.cr == held.size()
      }
    })
  }
  run crossPoolTest = init.expect(safe)
    .then(apply(0,p::initA(1))).expect(safe and result.s.owner == 1)
    .then(apply(1,p::initA(2))).expect(safe and result.s.owner == 2)
    .then(apply(0,p::acq(1))).expect(safe and result.tk == {o: 1,g: 1,s: 0})
    .then(apply(1,p::acq(2))).expect(safe and result.tk == {o: 2,g: 1,s: 0})
    .then(apply(0,p::drw(1,1,0))).expect(safe and result.st == 0)
    .then(apply(1,p::drw(1,1,0))).expect(safe and result.st == 1 and result.fx == p::noFx)
    .then(apply(0,p::pol(2,1,0,2))).expect(safe and result.st == 1 and result.fx == p::noFx)
    .then(apply(1,p::can(1,1,0,0))).expect(safe and result.st == 1 and result.fx == p::noFx)
    .then(apply(1,p::drw(2,1,0))).expect(safe and result.st == 0)
    .then(apply(1,p::pol(2,1,0,2))).expect(safe and result.st == 0)
    .then(apply(0,p::pol(1,1,0,3))).expect(safe and result.st == 22)
    .then(apply(0,p::destroyA)).then(apply(1,p::destroyA)).expect(safe)
    .then(apply(0,p::initA(1))).expect(safe and result.s.owner == 3)
    .then(apply(0,p::acq(1))).expect(safe and result.tk == {o: 3,g: 1,s: 0})
    .then(apply(0,p::drw(1,1,0))).expect(safe and result.st == 1)
    .then(apply(0,p::can(3,1,0,0))).then(apply(0,p::destroyA)).expect(safe)

  // An unsuccessful allocation consumes a global epoch but must not affect
  // the other pool. A submitted lease prevents destruction and cancellation
  // until a terminal observation, even while the peer is torn down.
  run independentRetirementTest = init.expect(safe)
    .then(apply(0,{ ...p::initA(1), failAt: 3 })).expect(safe and epoch == 1 and pools.nth(0).owner == 0)
    .then(apply(1,p::initA(1))).expect(safe and pools.nth(1).owner == 2)
    .then(apply(0,p::initA(1))).expect(safe and pools.nth(0).owner == 3)
    .then(apply(0,p::acq(2))).expect(safe and result.tk == {o: 3,g: 1,s: 0})
    .then(apply(1,p::acq(1))).expect(safe and result.tk == {o: 2,g: 1,s: 0})
    .then(apply(0,p::drw(3,1,0))).expect(safe and result.st == 0)
    .then(apply(0,p::pol(3,1,0,1))).expect(safe and result.st == 21)
    .then(apply(0,p::can(3,1,0,0))).expect(safe and result.st == 18)
    .then(apply(0,p::destroyA)).expect(safe and result.st == 3)
    .then(apply(1,p::can(2,1,0,0))).expect(safe and result.st == 0)
    .then(apply(1,p::destroyA)).expect(safe and result.st == 0)
    .then(apply(0,{ ...p::pol(3,1,0,2), ident: true, reent: true })).expect(safe and result.st == 1 and result.fx == p::noFx)
    .then(apply(0,p::pol(3,1,0,2))).expect(safe and result.st == 0)
    .then(apply(0,p::destroyA)).expect(safe and result.st == 0)
  // Every initialization rollback runs while the peer holds a command.
  // Invalid inputs do not reserve epochs; failed allocations do, without
  // disturbing the peer's ticket or command obligation.
  run peerInitRollbackTest = init.expect(safe)
    .then(apply(1,p::initA(1))).expect(safe and epoch == 1)
    .then(apply(1,p::acq(1))).expect(safe and result.tk == {o: 1,g: 1,s: 0})
    .then(apply(1,p::drw(1,1,0))).expect(safe and result.fx.ca == 1)
    .then(apply(0,p::initA(0))).expect(safe and result.st == 4 and epoch == 1)
    .then(apply(0,{ ...p::initA(1), ready: false })).expect(safe and result.st == 4 and epoch == 1)
    .then(apply(0,{ ...p::initA(1), failAt: 1 })).expect(safe and result.st == 12 and epoch == 2)
    .then(apply(0,{ ...p::initA(1), failAt: 3 })).expect(safe and result.st == 13 and epoch == 3)
    .then(apply(0,{ ...p::initA(1), failAt: 4 })).expect(safe and result.st == 20 and epoch == 4)
    .then(apply(0,{ ...p::initA(1), failAt: 5 })).expect(safe and result.st == 20 and epoch == 5)
    .then(apply(0,{ ...p::initA(1), failAt: 6 })).expect(safe and result.st == 12 and epoch == 6)
    .then(apply(0,{ ...p::initA(1), failAt: 7 })).expect(safe and result.st == 12 and epoch == 7 and pools.nth(1).sl.nth(0).ph == 2)
    .then(apply(0,p::initA(1))).expect(safe and result.s.owner == 8)
    .then(apply(1,p::pol(1,1,0,2))).expect(safe and result.st == 0 and result.fx.cr == 1)
    .then(apply(1,p::destroyA)).expect(safe and result.st == 0)
    .then(apply(0,p::destroyA)).expect(safe and result.st == 0)

  // Import failures in one pool must roll back without touching the peer's
  // already bound command, including both partial wrapper outcomes.
  run peerImportRollbackTest = init.expect(safe)
    .then(apply(0,p::initA(2))).then(apply(1,p::initA(1))).expect(safe)
    .then(apply(1,p::acq(1))).then(apply(1,p::drw(2,1,0))).expect(safe and result.fx.ca == 1)
    .then(apply(0,{ ...p::acq(1), srcNil: true })).expect(safe and result.st == 4 and result.fx == p::noFx)
    .then(apply(0,{ ...p::acq(1), layStatus: 7 })).expect(safe and result.st == 7 and result.fx == p::noFx)
    .then(apply(0,{ ...p::acq(1), afail: 1, part: false })).expect(safe and result.st == 12 and result.fx.ma == 0)
    .then(apply(0,{ ...p::acq(1), afail: 2, part: true })).expect(safe and result.st == 13 and result.fx.ma == 1 and result.fx.mr == 1)
    .then(apply(0,{ ...p::acq(2), afail: 3, part: true })).expect(safe and result.st == 14 and result.fx.fl == 0)
    .then(apply(0,{ ...p::acq(2), afail: 4, part: false })).expect(safe and result.st == 7)
    .then(apply(0,{ ...p::acq(2), afail: 5, part: true })).expect(safe and result.st == 15 and pools.nth(1).sl.nth(0).ph == 2)
    .then(apply(0,p::acq(2))).expect(safe and result.tk == {o: 1,g: 1,s: 0})
    .then(apply(0,p::can(1,1,0,0))).then(apply(0,p::destroyA)).expect(safe)
    .then(apply(1,p::pol(2,1,0,2))).then(apply(1,p::destroyA)).expect(safe)

}
