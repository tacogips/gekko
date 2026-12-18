// Two pool ledgers share one scoped pass and host command disposition.
module scoped_two_pool {
  import lifecycle as p from "../../lifecycle"
  import scope as c from "./scope"
  pure val zero: p::S = { last: 0, owner: 0, cap: 0, sl: [p::vac,p::vac] }
  type Request = { kind: str, pool: int, input: p::A, scopeInput: c::Request, visible: bool, who: int, encodingFail: bool }
  pure val initial: Request = { kind: "init", pool: 0, input: p::startA, scopeInput: c::simple("init"), visible: false, who: 0, encodingFail: false }
  var request: Request
  var pools: List[p::S]
  var totals: List[p::Fx]
  var epoch: int
  var pass: c::State
  var command: int
  var status: int
  var issued: int
  // Live Copy leases require staging; idle cached entries are outside this ledger.
  pure def copies(s: p::S): int = s.sl.indices().filter(i => s.sl.nth(i).ph != 0 and s.sl.nth(i).path == 2).size()
  var occupancy: List[int]
  action init = all { request' = initial, pools' = [zero,zero], totals' = [p::noFx,p::noFx], epoch' = 0, pass' = c::zero, command' = 0, status' = 0, issued' = 0, occupancy' = [0,0] }
  action poolOp(i: int, a: p::A): bool = {
    val old = pools.nth(i)
    val opening = a.op == "init" and old.owner == 0
    val s = if (opening) { ...old, last: epoch } else old
    val observed = if (a.op == "poll" or a.op == "cancel") { ...a, cmd: if (command == 4) 0 else command } else a
    // Public pool entry checks owner first and then excludes the whole pass.
    val input = if (pass.ph != 0) { ...observed, reent: true } else observed
    val r = p::trans(s,input)
    val after = if (opening and r.fx.epoch == 0) { ...r.s, last: old.last } else r.s
    // A successful bound cancellation with a NotEnqueued observation is
    // legal only after the host has definitely abandoned the command.
    all { not(a.op == "cancel" and command == 0 and r.fx.cr != 0), request' = { ...initial, kind: "pool", pool: i, input: a }, pools' = pools.replaceAt(i,after), totals' = totals.replaceAt(i,p::addFx(totals.nth(i),r.fx)), epoch' = epoch + r.fx.epoch, pass' = pass, command' = command, status' = r.st, issued' = issued, occupancy' = occupancy.replaceAt(i,copies(after)) }
  }
  action scopeOp(a: c::Request): bool = {
    val r = c::transition(pass,a)
    all { request' = { ...initial, kind: "scope", scopeInput: a }, pools' = pools, totals' = totals, epoch' = epoch, pass' = r.state, command' = command, status' = r.st, issued' = issued, occupancy' = occupancy }
  }
  action drawFault(i: int, a: p::A, visible: bool, who: int, encodingFail: bool): bool = {
    val admission = c::transition(pass,c::req("draw",who,0))
    val gate = p::trans(pools.nth(i),if (command != 0) { ...a, dfail: 5 } else a)
    val r = if (admission.st != 0) p::rej(pools.nth(i),admission.st)
      else if (gate.st != 0) p::rej(pools.nth(i),gate.st)
      else if (visible and encodingFail) p::rej(pools.nth(i),20)
      else if (visible) gate else p::rej(pools.nth(i),0)
    val returned = if (admission.st == 0) c::transition(admission.state,c::req("return",0,r.st)) else admission
    all { request' = { ...initial, kind: "draw", pool: i, input: a, visible: visible, who: who, encodingFail: encodingFail }, pools' = pools.replaceAt(i,r.s), totals' = totals.replaceAt(i,p::addFx(totals.nth(i),r.fx)), epoch' = epoch, pass' = returned.state, command' = command, status' = returned.st, issued' = issued + (if (admission.st == 0 and visible and r.st == 0) 1 else 0), occupancy' = occupancy.replaceAt(i,copies(r.s)) }
  }
  action draw(i: int, a: p::A, visible: bool): bool = drawFault(i,a,visible,0,false)
  action commandOp(after: int): bool = {
    val retired = 0.to(1).forall(i => totals.nth(i).ca == totals.nth(i).cr)
    val valid = (command == 0 and Set(1,2,3,4).contains(after)) or (command == 1 and (after == 2 or after == 3)) or
      (after == 0 and command >= 2 and pass.ph == 0 and retired)
    all { request' = { ...initial, kind: "command", input: { ...p::startA, cmd: after } }, pools' = pools, totals' = totals, epoch' = epoch, pass' = pass, command' = if (valid) after else command, status' = if (valid) 0 else 18, issued' = issued, occupancy' = occupancy }
  }
  val safe = and {
    pass.ended <= pass.opened, pass.opened - pass.ended <= 1,
    pools.nth(0).owner == 0 or pools.nth(1).owner == 0 or pools.nth(0).owner != pools.nth(1).owner,
    issued == totals.nth(0).ca + totals.nth(1).ca,
    0.to(1).forall(i => occupancy.nth(i) == copies(pools.nth(i))),
    0.to(1).forall(i => {
      val s = pools.nth(i)
      val f = totals.nth(i)
      val live = s.sl.indices().filter(j => s.sl.nth(j).ph != 0)
      val held = live.filter(j => s.sl.nth(j).ph >= 2)
      and { s.owner <= epoch, s.cap >= 0, s.cap <= 2, (s.owner == 0) == (s.cap == 0),
        live.forall(j => j < s.cap and s.sl.nth(j).gen > 0 and Set(1,2).contains(s.sl.nth(j).path)),
        f.pa - f.pr == 5 * p::b2i(s.owner != 0), f.ia - f.ir == live.size(), f.ma - f.mr == live.size(), f.ca - f.cr == held.size() }
    })
  }
  // Choose either pool and occasionally use its peer's ticket. Poll and
  // cancel observe the common command, including reverse retirement.
  action step = {
    nondet i = 0.to(1).oneOf()
    nondet slot = 0.to(1).oneOf()
    nondet k = 0.to(19).oneOf()
    nondet fault = 0.to(15).oneOf()
    nondet path = 1.to(2).oneOf()
    nondet visible = Set(true,false).oneOf()
    val current = pools.nth(i)
    val source = if (fault == 1) pools.nth(1-i) else current
    val x = source.sl.nth(slot)
    val ticket = p::drw(source.owner, if (fault == 2) x.gen + 1 else x.gen, slot)
    if (k < 7) {
      val base = if (current.owner == 0) { ...p::initA(path), failAt: if (fault == 3) 3 else 0 }
        else if (k == 0) p::destroyA
        else if (k < 3) { ...p::acq(path), afail: if (fault == 4) 2 else 0, part: true }
        else if (k < 5) p::pol(source.owner,x.gen,slot,0)
        else p::can(source.owner,x.gen,slot,0)
      val selected = if (fault == 5) { ...base, ident: true, reent: true } else base
      // Keep generated traces within the host's cancellation contract.
      val probe = p::trans(current, selected)
      val legal = if (selected.op == "cancel" and command == 0 and pass.ph == 0 and probe.fx.cr != 0)
        { ...selected, op: "poll" } else selected
      poolOp(i,legal)
    } else if (k < 13) {
      val a = if (pass.ph == 0) c::begin
        else if (pass.ph == 1) c::openOK
        else if (pass.ph == 2) (if (k < 10 or pass.error != 0) c::leave else c::paint)
        else if (pass.ph < 5) c::simple("return")
        else if (pass.opened > pass.ended) c::take else c::finish
      scopeOp(a)
    } else if (k >= 18) commandOp(if (command == 0) (if (fault == 0) 4 else if (fault == 1) 2 else if (fault == 2) 3 else 1) else if (command >= 2 and fault == 0) 0 else if (fault % 2 == 0) 2 else 3)
    else drawFault(i,ticket,visible,if (fault == 6) 3 else 0,fault == 7)
  }
  run sharedScopeTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(1,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true)).expect(safe and totals.nth(0).ca == 1)
    .then(draw(1,p::drw(2,1,0),false)).expect(safe and totals.nth(1).ca == 0)
    .then(draw(1,p::drw(2,1,0),true)).expect(safe and issued == 2)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(1)).then(poolOp(0,p::can(1,1,0,0))).expect(safe and status == 18)
    .then(poolOp(1,p::pol(2,1,0,0))).expect(safe and status == 21)
    .then(commandOp(2)).then(poolOp(1,p::pol(2,1,0,0))).then(poolOp(0,p::pol(1,1,0,0)))
    .then(poolOp(1,p::destroyA)).then(poolOp(0,p::destroyA)).expect(safe and issued == 2)
  run foreignScopeTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(1,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true)).then(draw(1,p::drw(1,1,0),false))
    .expect(safe and status == 1 and pass.error == 1 and totals.nth(0).ca == 1 and totals.nth(1).ca == 0)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(1,p::can(2,1,0,0))).then(commandOp(1)).then(commandOp(3))
    .then(poolOp(0,p::pol(1,1,0,0))).expect(safe and status == 22)
    .then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA)).expect(safe)
  run encodingPeerTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(1,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true))
    .then(drawFault(1,p::drw(2,1,0),false,0,true)).expect(safe and status == 0 and totals.nth(1).ca == 0)
    .then(drawFault(1,p::drw(2,1,0),true,0,true)).expect(safe and status == 20 and totals.nth(0).ca == 1 and totals.nth(1).ca == 0)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(1,p::can(2,1,0,0))).then(commandOp(1)).then(commandOp(2))
    .then(poolOp(0,p::pol(1,1,0,0))).then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA)).expect(safe)

  // Capacity, generation reuse and owner replacement while a peer remains live.
  run pressureEpochTest = init.expect(safe)
    .then(poolOp(0,p::initA(2))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(0,p::acq(2))).then(poolOp(1,p::acq(1)))
    .then(poolOp(0,p::acq(1))).expect(safe and status == 10)
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true)).then(draw(0,p::drw(1,1,1),true))
    .then(poolOp(0,p::destroyA)).expect(safe and status == 3)
    .then(poolOp(0,p::can(1,1,1,0))).expect(safe and status == 3 and pools.nth(0).sl.nth(1).ph == 2)
    .then(poolOp(0,{ ...p::acq(2), ident: true })).expect(safe and status == 1)
    .then(poolOp(0,p::acq(2))).expect(safe and status == 3)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(4)).then(poolOp(0,p::can(1,1,1,0))).then(poolOp(0,p::acq(2)))
    .then(poolOp(0,p::can(1,1,1,0))).expect(safe and status == 16 and pools.nth(0).sl.nth(1).ph == 1)
    .then(poolOp(0,p::can(1,2,1,0))).then(poolOp(0,p::can(1,1,0,0)))
    .then(poolOp(0,p::destroyA)).then(poolOp(0,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(0,p::can(1,1,0,0)))
    .expect(safe and status == 1 and pools.nth(0).owner == 3 and pools.nth(1).owner == 2)
    .then(poolOp(0,p::can(3,1,0,0))).then(poolOp(1,p::can(2,1,0,0)))
    .then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA)).expect(safe)

  // Definite abandonment is a host event, distinct from NotEnqueued.
  // A later submission is refused and both retained siblings can retire.
  run discardScopeTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(1,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true)).then(draw(1,p::drw(2,1,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(4)).then(commandOp(1)).expect(safe and status == 18 and command == 4)
    .then(poolOp(1,p::can(2,1,0,0))).then(poolOp(0,p::can(1,1,0,0)))
    .then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA))
    .expect(safe and totals.nth(0).ca == totals.nth(0).cr and totals.nth(1).ca == totals.nth(1).cr)

  // Initialization and import rollback must preserve a peer bound in a
  // completed scope, including the shared command's pending obligation.
  run scopedRollbackTest = init.expect(safe)
    .then(poolOp(1,p::initA(1))).then(poolOp(1,p::acq(1)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(1,p::drw(1,1,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(0,{ ...p::initA(1), failAt: 3 })).expect(safe and status == 13 and pools.nth(1).sl.nth(0).ph == 2)
    .then(poolOp(0,{ ...p::initA(1), failAt: 4 })).expect(safe and status == 20)
    .then(poolOp(0,p::initA(1))).expect(safe and pools.nth(0).owner == 4)
    .then(poolOp(0,{ ...p::acq(1), srcNil: true })).expect(safe and status == 4)
    .then(poolOp(0,{ ...p::acq(1), layStatus: 7 })).expect(safe and status == 7)
    .then(poolOp(0,{ ...p::acq(1), afail: 1, part: false })).expect(safe and status == 12)
    .then(poolOp(0,{ ...p::acq(1), afail: 2, part: true })).expect(safe and status == 13)
    .then(poolOp(0,{ ...p::acq(2), afail: 3, part: true })).expect(safe and status == 14)
    .then(poolOp(0,{ ...p::acq(2), afail: 4, part: false })).expect(safe and status == 7)
    .then(poolOp(0,{ ...p::acq(2), afail: 5, part: true })).expect(safe and status == 15 and pools.nth(1).sl.nth(0).ph == 2)
    .then(poolOp(0,p::acq(2))).then(poolOp(0,p::can(4,1,0,0)))
    .then(commandOp(1)).then(poolOp(1,p::pol(1,1,0,0))).expect(safe and status == 21)
    .then(commandOp(2)).then(poolOp(1,p::pol(1,1,0,0)))
    .then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA)).expect(safe)

  // A new host command can be used only after every old obligation retires.
  run commandReuseTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(0,p::acq(1)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(1)).then(commandOp(2))
    .then(commandOp(0)).expect(safe and status == 18 and command == 2)
    .then(poolOp(0,p::pol(1,1,0,0))).then(commandOp(0)).expect(safe and status == 0)
    .then(poolOp(0,p::acq(2))).then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,2,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(4)).then(poolOp(0,p::can(1,2,0,0)))
    .then(poolOp(0,p::destroyA)).expect(safe and issued == 2)

  // Submission closes the command to further work, even when the child is
  // clipped out. Terminal completion does not reopen it for another scope.
  run submittedDrawTest = init.expect(safe)
    .then(poolOp(0,p::initA(1))).then(poolOp(1,p::initA(1)))
    .then(poolOp(0,p::acq(1))).then(poolOp(1,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(1)).then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(1,p::drw(2,1,0),false)).expect(safe and status == 18 and pools.nth(1).sl.nth(0).ph == 1)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(2)).then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(1,p::drw(2,1,0),true)).expect(safe and status == 18 and issued == 1)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(0,p::pol(1,1,0,0))).then(poolOp(1,p::can(2,1,0,0)))
    .then(poolOp(0,p::destroyA)).then(poolOp(1,p::destroyA)).expect(safe)

  // The first observation after host submission may already be terminal.
  run immediateTerminalTest = init.expect(safe)
    .then(poolOp(0,p::initA(2))).then(poolOp(0,p::acq(1))).then(poolOp(0,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,1,0),true)).then(draw(0,p::drw(1,1,1),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(2)).then(poolOp(0,p::pol(1,1,1,0)))
    .expect(safe and status == 0 and totals.nth(0).sub == 1 and totals.nth(0).cr == 1)
    .then(poolOp(0,p::pol(1,1,0,0))).expect(safe and totals.nth(0).sub == 2)
    .then(commandOp(0)).then(poolOp(0,p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,p::drw(1,2,0),true))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(3)).then(poolOp(0,p::pol(1,2,0,0)))
    .expect(safe and status == 22 and totals.nth(0).sub == 3 and totals.nth(0).cr == 3)
    .then(poolOp(0,p::destroyA)).expect(safe)

}
