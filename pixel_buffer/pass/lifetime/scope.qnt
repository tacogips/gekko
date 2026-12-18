// Scope lifetime independent of texture geometry and pool operations.
// An encoder is outstanding exactly when the counters differ.
module scope {
  type State = { ph:int, serial:int, active:int, error:int, opened:int, ended:int }
  type Request = { op:str, who:int, raw:int }
  pure val zero = { ph:0, serial:0, active:0, error:0, opened:0, ended:0 }
  pure def req(op:str, who:int, raw:int): Request = { op:op, who:who, raw:raw }
  pure def simple(op) = req(op,0,0)
  pure val begin = simple("reserve")
  pure val openOK = req("open",1,0)
  pure val take = simple("end")
  pure val finish = simple("finish")
  pure val leave = simple("leave")
  pure val paint = simple("paint")
  pure val draw = simple("draw")
  var cur: State
  var prev: State
  var act: Request
  var status: int
  var consumed: bool

  // who on child admission: 0 owner, 1 worker, 2 copied cell, 3 prior ID,
  // 4 damaged cell, 5 sibling renderer, 6 foreign device, 7 damaged renderer.
  pure def admit(s, who) =
    if (who == 1) 1 else if (s.ph == 0) 2 else if (s.ph != 2) 3
    else if (who == 0) s.error else if (who == 3 or who == 4) 16 else 1
  pure def first(old, fresh) = if (old != 0) old else fresh
  pure def reply(s, st) = { state:s, st:st, consumed:false }
  pure def transition(s:State, a:Request): {state:State, st:int, consumed:bool} = {
    val code = if (a.raw > 22) 4 else a.raw
    val busy = reply(s,3)
    if (a.op == "reserve" and s.ph == 0)
      reply({ ...s, ph:1, serial:s.serial+1, active:s.serial+1, error:0 },0)
    else if (a.op == "open" and s.ph == 1) {
      val err = if (a.who == 0 and code == 0) 20 else code
      reply({ ...s, opened:s.opened+a.who, ph:if (err == 0) 2 else 5,
        active:if (err == 0) s.serial else 0, error:err },err)
    } else if (a.op == "draw" or a.op == "paint") {
      val st = admit(s,a.who)
      val broken = s.ph == 2 and (a.who == 4 or a.who == 7)
      reply({ ...s, ph:if (st != 0) s.ph else if (a.op == "draw") 4 else 3,
              error:if (broken) first(s.error,st) else s.error },st)
    } else if (a.op == "return" and (s.ph == 3 or s.ph == 4))
      reply({ ...s, ph:2, error:code },code)
    else if (a.op == "leave" and s.ph == 2) {
      val damage = if (a.who % 2 == 1) 16 else if (a.who == 2) 1 else code
      val err = first(s.error,damage)
      reply({ ...s, active:0, ph:5, error:err },err)
    } else if (a.op == "end") {
      val yes = s.ph == 5 and s.opened > s.ended
      { state:{ ...s, ended:if (yes) s.opened else s.ended }, st:0, consumed:yes }
    } else if (a.op == "finish" and s.ph == 5 and s.ended == s.opened)
      reply({ ...s, ph:0 },s.error)
    else busy
  }
  action init = all { cur'=zero, prev'=zero, act'=simple("init"), status'=0, consumed'=false }
  action go(a) = {
    val r = transition(cur,a)
    all { cur'=r.state, prev'=cur, act'=a, status'=r.st, consumed'=r.consumed }
  }
  val safe = and {
    cur.ended <= cur.opened, cur.opened <= cur.serial, cur.opened-cur.ended <= 1,
    (cur.ph == 5 or (cur.opened-cur.ended == (if (cur.ph >= 2) 1 else 0))),
    cur.active == (if (cur.ph == 0 or cur.ph == 5) 0 else cur.serial),
    cur.serial == prev.serial + (if (act.op == "reserve" and status == 0) 1 else 0),
    cur.ended == prev.ended + (if (consumed) 1 else 0),
    not(consumed) or (prev.ph == 5 and prev.opened > prev.ended),
    prev.error == 0 or cur.error == prev.error or cur.serial > prev.serial,
    cur.ph < 3 or cur.ph > 4 or cur.error == 0
  }
  action step = {
    nondet k = 0.to(11).oneOf()
    nondet who = 0.to(7).oneOf()
    nondet code = Set(0,1,4,16,22,23,255).oneOf()
    val child = req(if (k % 2 == 0) "paint" else "draw", if (k < 6) 0 else who, 0)
    val a = if (k == 11) begin else if (k == 10) child
      else if (cur.ph == 0) begin
      else if (cur.ph == 1) (if (k < 7) openOK else req("open",who % 2,if (k == 7) 0 else 20))
      else if (cur.ph == 2) (if (k < 2 or (cur.error != 0 and k < 7))
            req("leave",who % 4,code) else child)
      else if (cur.ph < 5) (if (k < 7) req("return",0,if (k < 4) 0 else code) else child)
      else if ((cur.opened > cur.ended) == (k < 8)) take else finish
    go(a)
  }

  run failureTest = init.expect(safe)
    .then(go(begin)).then(go(req("open",0,0))).expect(safe and status == 20)
    .then(go(take)).expect(safe and not(consumed)).then(go(finish))
    .then(go(begin)).then(go(req("open",1,19))).expect(safe and status == 19)
    .then(go(finish)).expect(safe and status == 3)
    .then(go(take)).expect(safe and consumed).then(go(take)).expect(safe and not(consumed))
    .then(go(finish)).expect(safe and status == 19)
  run borrowTest = init.expect(safe)
    .then(go(begin)).then(go(openOK)).then(go(paint)).then(go(draw)).expect(status == 3)
    .then(go(take)).expect(not(consumed)).then(go(simple("return"))).then(go(leave))
    .then(go(take)).then(go(finish)).then(go(begin)).then(go(openOK))
    .then(go(req("draw",3,0))).expect(status == 16 and cur.error == 0)
    .then(go(req("paint",1,0))).then(go(req("draw",2,0)))
    .then(go(req("draw",5,0))).then(go(req("paint",6,0))).expect(cur.error == 0)
    .then(go(draw)).then(go(req("return",0,255))).expect(status == 4)
    .then(go(req("draw",4,0))).expect(status == 16 and cur.error == 4)
    .then(go(req("leave",3,22))).then(go(take)).then(go(finish)).expect(safe and status == 4)
  run rendererDamageTest = init.expect(safe)
    .then(go(begin)).then(go(openOK))
    .then(go(req("draw",5,0))).expect(status == 1 and cur.error == 0)
    .then(go(req("draw",7,0))).expect(status == 1 and cur.error == 1)
    .then(go(draw)).expect(status == 1 and cur.ph == 2)
    .then(go(req("leave",0,22))).expect(status == 1 and cur.error == 1)
    .then(go(take)).expect(consumed)
    .then(go(finish)).expect(status == 1 and safe)
    .then(go(begin)).then(go(openOK)).then(go(paint))
    .then(go(req("return",0,22))).expect(status == 22)
    .then(go(leave)).then(go(take)).then(go(finish)).expect(status == 22 and safe)
  run cellDamageTest = init.expect(safe)
    .then(go(begin)).then(go(openOK))
    .then(go(req("draw",2,0))).expect(status == 1 and cur.error == 0)
    .then(go(req("draw",3,0))).expect(status == 16 and cur.error == 0)
    .then(go(req("draw",4,0))).expect(status == 16 and cur.error == 16)
    .then(go(req("paint",5,0))).expect(status == 1 and cur.error == 16)
    .then(go(paint)).expect(status == 16 and cur.ph == 2)
    .then(go(req("leave",2,22))).expect(status == 16 and cur.error == 16)
    .then(go(take)).expect(consumed)
    .then(go(finish)).expect(status == 16 and safe)
}
