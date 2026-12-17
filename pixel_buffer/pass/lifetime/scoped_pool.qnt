// Composition witness: a child may touch the pool only after scope admission.
module scoped_pool {
  import lifecycle as p from "../../lifecycle"
  import scope as c from "./scope"
  pure val empty: p::S = { last: 0, owner: 0, cap: 0, sl: [p::vac,p::vac] }
  // Record every external input in the trace. Unused fields use fixed defaults;
  // the consumer must derive decisions from this record, never post-state.
  type Request = { kind: str, poolInput: p::A, scopeInput: c::Request,
                   who: int, visible: bool, slot: int, owner: int, gen: int, encodingFail: bool }
  pure val initialRequest: Request = { kind: "init", poolInput: p::startA,
    scopeInput: c::simple("init"), who: 0, visible: false, slot: 0, owner: 0, gen: 0, encodingFail: false }
  var request: Request
  var pool: p::S
  var pass: c::State
  var totals: p::Fx
  var status: int
  var issued: int
  // Disposition of one host-owned command shared by all bound siblings.
  var command: int

  action init = all { request' = initialRequest, pool' = empty, pass' = c::zero, totals' = p::noFx, status' = 0, issued' = 0, command' = 0 }
  action poolOp(a: p::A): bool = {
    val r = p::trans(pool,a)
    all { request' = { ...initialRequest, kind: "pool", poolInput: a }, pool' = r.s, pass' = pass, totals' = p::addFx(totals,r.fx), status' = r.st, issued' = issued, command' = command }
  }
  // The host may submit once, then observe exactly one terminal outcome.
  // Every ticket sees the same disposition, independently of poll order.
  action commandOp(disposition: int): bool = {
    val valid = (command == 0 and disposition == 1) or
      (command == 1 and (disposition == 2 or disposition == 3))
    all { request' = { ...initialRequest, kind: "command", poolInput: { ...p::startA, cmd: disposition } },
      pool' = pool, pass' = pass, totals' = totals, issued' = issued,
      command' = if (valid) disposition else command, status' = if (valid) 0 else 18 }
  }
  action sharedPoolOp(a: p::A): bool = {
    val r = p::trans(pool,{ ...a, cmd: command })
    all { request' = { ...initialRequest, kind: "sharedPool", poolInput: a },
      pool' = r.s, pass' = pass, totals' = p::addFx(totals,r.fx),
      status' = r.st, issued' = issued, command' = command }
  }
  action scopeOp(a: c::Request): bool = {
    val r = c::transition(pass,a)
    all { request' = { ...initialRequest, kind: "scope", scopeInput: a }, pool' = pool, pass' = r.state, totals' = totals, status' = r.st, issued' = issued, command' = command }
  }
  // Empty work is admitted but does not bind; failed admission never evaluates
  // a pool operation. A successful child returns to the parent scope.
  action drawFault(who: int, visible: bool, slot: int, owner: int, gen: int, encodingFail: bool): bool = {
    val admission = c::transition(pass,c::req("draw",who,0))
    // Ticket and phase checks precede the empty-parent fast path. Evaluating
    // the candidate transition is pure; only a visible success may commit it.
    val gate = p::trans(pool,p::drw(owner,gen,slot))
    val r = if (admission.st != 0) p::rej(pool,admission.st)
      else if (gate.st != 0) p::rej(pool,gate.st)
      else if (visible and encodingFail) p::rej(pool,20)
      else if (visible) gate else p::rej(pool,0)
    val returned = if (admission.st == 0) c::transition(admission.state,c::req("return",0,r.st)) else admission
    all { request' = { ...initialRequest, kind: "draw", who: who, visible: visible, slot: slot, owner: owner, gen: gen, encodingFail: encodingFail }, pool' = r.s, pass' = returned.state, totals' = p::addFx(totals,r.fx), status' = returned.st, command' = command,
      issued' = issued + (if (admission.st == 0 and visible and r.st == 0) 1 else 0) }
  }
  action drawTicket(who: int, visible: bool, slot: int, owner: int, gen: int): bool =
    drawFault(who,visible,slot,owner,gen,false)
  action draw(who: int, visible: bool, slot: int): bool =
    drawTicket(who,visible,slot,pool.owner,pool.sl.nth(slot).gen)
  val safe = and {
    pass.ended <= pass.opened, pass.opened - pass.ended <= 1,
    totals.ca - totals.cr == pool.sl.indices().filter(i => pool.sl.nth(i).ph >= 2).size(),
    totals.ia - totals.ir == pool.sl.indices().filter(i => pool.sl.nth(i).ph != 0).size(),
    issued == totals.ca,
    totals.pa - totals.pr == 5 * p::b2i(pool.owner != 0),
    totals.ma - totals.mr == pool.sl.indices().filter(i => pool.sl.nth(i).ph != 0).size(),
    pool.sl.indices().forall(i => pool.sl.nth(i).ph == 0 or
      (i < pool.cap and Set(1,2).contains(pool.sl.nth(i).path)))
  }
  // State-directed generation keeps traces moving through reservation, child
  // entry, teardown and pool reuse while still injecting invalid capabilities.
  action step = {
    nondet k = 0.to(21).oneOf()
    nondet i = 0.to(1).oneOf()
    nondet path = 1.to(2).oneOf()
    nondet who = 0.to(7).oneOf()
    nondet visible = Set(true,false).oneOf()
    nondet cmd = 0.to(4).oneOf()
    nondet fault = 0.to(7).oneOf()
    nondet perturb = 0.to(15).oneOf()
    val x = pool.sl.nth(i)
    if (k < 7) {
      val base = if (pool.owner == 0) { ...p::initA(path),
          failAt: if (perturb == 0) fault else 0,
          ready: perturb != 1, capArg: if (perturb == 2) 0 else path }
        else if (k == 0) p::destroyA
        else if (k < 3) { ...p::acq(path),
          afail: if (perturb == 3) 1 + fault % 5 else 0,
          part: perturb % 2 == 0, srcNil: perturb == 4,
          layStatus: if (perturb == 5) 7 else 0 }
        else if (k < 5) p::pol(pool.owner,x.gen,i,cmd)
        else p::can(pool.owner,x.gen,i,cmd)
      val a = if (perturb == 6) { ...base, ident: true, reent: true }
        else if (perturb == 7) { ...base, reent: true }
        else if (perturb == 8) { ...base, tOwner: base.tOwner + 1 }
        else if (perturb == 9) { ...base, tGen: 0 }
        else base
      if (a.op == "poll" or a.op == "cancel") sharedPoolOp(a) else poolOp(a)
    } else if (k < 13) {
      val a = if (pass.ph == 0) c::begin
        else if (pass.ph == 1) c::openOK
        else if (pass.ph == 2) (if (k < 9 or pass.error != 0) c::leave else c::paint)
        else if (pass.ph < 5) c::simple("return")
        else if (pass.opened > pass.ended) c::take else c::finish
      scopeOp(a)
    } else if (k >= 20) commandOp(if (command == 0) 1 else if (perturb % 2 == 0) 2 else 3)
    else drawFault(if (k < 18) 0 else who, visible, i,
      if (k == 19) pool.owner + 1 else pool.owner,
      if (k == 18) x.gen + 1 else x.gen, perturb == 10)
  }
  run composedTest = init.expect(safe)
    .then(poolOp(p::initA(2))).then(poolOp(p::acq(1))).then(poolOp(p::acq(2)))
    .then(draw(0,true,0)).expect(safe and status == 2 and totals.ca == 0)
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(2,true,0)).expect(safe and status == 1 and totals.ca == 0)
    .then(draw(0,false,0)).expect(safe and status == 0 and totals.ca == 0)
    .then(draw(0,true,0)).expect(safe and status == 0 and totals.ca == 1)
    .then(scopeOp(c::paint)).then(draw(0,true,1)).expect(safe and status == 3 and totals.ca == 1)
    .then(scopeOp(c::simple("return"))).then(draw(0,true,1)).expect(safe and totals.ca == 2)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(draw(0,true,1)).expect(safe and status == 2 and totals.ca == 2)
    .then(poolOp(p::pol(1,1,1,2))).then(poolOp(p::pol(1,1,0,2)))
    .then(poolOp(p::destroyA)).expect(safe and totals.ca == totals.cr)
  // Pool failures and terminal retirement while a scope remains open must not
  // alter the capability or consume another child's command retain.
  run poolEdgesTest = init.expect(safe)
    .then(poolOp({ ...p::initA(2), failAt: 3 })).expect(safe and status == 13)
    .then(poolOp(p::initA(2))).then(poolOp({ ...p::acq(1), afail: 2, part: true }))
    .expect(safe and status == 13 and totals.ia == totals.ir)
    .then(poolOp(p::acq(1))).then(poolOp(p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,true,0)).then(draw(0,true,1))
    .then(poolOp(p::pol(pool.owner,1,0,1))).expect(safe and status == 21)
    .then(poolOp(p::can(pool.owner,1,0,0))).expect(safe and status == 18)
    .then(poolOp(p::destroyA)).expect(safe and status == 3)
    .then(poolOp(p::pol(pool.owner,1,1,3))).expect(safe and status == 22 and totals.cr == 1)
    .then(poolOp(p::pol(pool.owner,1,0,2))).expect(safe and status == 0 and totals.cr == 2)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(p::destroyA)).expect(safe and totals.ca == totals.cr)
  run emptyInvalidTest = init.expect(safe)
    .then(poolOp(p::initA(2))).then(poolOp(p::acq(1))).then(poolOp(p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,true,0)).expect(safe and totals.ca == 1)
    .then(drawTicket(0,false,1,pool.owner,0))
    .expect(safe and status == 16 and pass.error == 16 and totals.ca == 1 and pool.sl.nth(1).ph == 1)
    .then(draw(0,true,1)).expect(safe and status == 16 and totals.ca == 1)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(p::can(1,1,1,0))).then(poolOp(p::pol(1,1,0,2)))
    .then(poolOp(p::destroyA)).expect(safe and totals.ca == totals.cr)

  run encodingFailureTest = init.expect(safe)
    .then(poolOp(p::initA(2))).then(poolOp(p::acq(1))).then(poolOp(p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,true,0)).expect(safe and totals.ca == 1)
    .then(drawFault(0,false,1,pool.owner,1,true)).expect(safe and status == 0 and totals.ca == 1)
    .then(drawFault(0,true,1,pool.owner,1,true))
    .expect(safe and status == 20 and pass.error == 20 and totals.ca == 1 and pool.sl.nth(1).ph == 1)
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(poolOp(p::can(1,1,1,0))).then(poolOp(p::pol(1,1,0,2)))
    .then(poolOp(p::destroyA)).expect(safe and totals.ca == totals.cr)
  run sharedCommandTest = init.expect(safe)
    .then(poolOp(p::initA(2))).then(poolOp(p::acq(1))).then(poolOp(p::acq(2)))
    .then(scopeOp(c::begin)).then(scopeOp(c::openOK))
    .then(draw(0,true,0)).then(draw(0,true,1))
    .then(scopeOp(c::leave)).then(scopeOp(c::take)).then(scopeOp(c::finish))
    .then(commandOp(1)).expect(safe and command == 1)
    .then(sharedPoolOp(p::can(1,1,0,0))).expect(safe and status == 18)
    .then(sharedPoolOp(p::pol(1,1,1,0))).expect(safe and status == 21)
    .then(commandOp(2)).expect(safe and command == 2)
    .then(commandOp(3)).expect(safe and status == 18 and command == 2)
    .then(sharedPoolOp(p::pol(1,1,1,3))).expect(safe and status == 0 and totals.cr == 1)
    .then(sharedPoolOp(p::pol(1,1,0,3))).expect(safe and status == 0 and totals.cr == 2)
    .then(poolOp(p::destroyA)).expect(safe)

}
