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
}
