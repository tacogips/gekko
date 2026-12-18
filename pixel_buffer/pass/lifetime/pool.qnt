module pool_scope {
  import lifecycle as pool from "../../lifecycle"

  // Command observation: 0 fresh, 1 pending, 2 completed, 3 error, 4 discarded.
  // One open batch can bind both slots. Its disposition is shared by all tickets.
  type Rect = { x: int, y: int, w: int, h: int }
  type Input = { op: str, reg: int, fault: int, src: int, obs: int,
                 w: int, h: int, dest: Rect, clip: Rect, parent: Rect, code: int,
                 sourceNil: bool, layoutStatus: int, partial: bool, ident: bool, reent: bool, foreign: bool }
  pure val full = { x: 0, y: 0, w: 4, h: 4 }
  pure val blank = { x: 0, y: 0, w: 0, h: 0 }
  pure val initial: Input = { op: "init", reg: 0, fault: 0, src: 1, obs: 0,
                             w: 4, h: 4, dest: full, clip: full, parent: full, code: 0,
                             sourceNil: false, layoutStatus: 0, partial: true, ident: false, reent: false, foreign: false }
  pure def pixels(t: int, d: int, w: int, c: int, n: int): Set[int] =
    0.to(3).filter(i => i < t and d <= i and i < d+w and c <= i and i < c+n)
  pure def first(ps: Set[int]): int = ps.fold(4, (a,b) => if (a < b) a else b)
  pure def scissor(a: Input): Rect = {
    val xs = pixels(a.w,a.dest.x,a.dest.w,a.clip.x,a.clip.w).filter(i => a.parent.x <= i and i < a.parent.x+a.parent.w)
    val ys = pixels(a.h,a.dest.y,a.dest.h,a.clip.y,a.clip.h).filter(i => a.parent.y <= i and i < a.parent.y+a.parent.h)
    if (xs == Set() or ys == Set()) blank
    else { x: first(xs), y: first(ys), w: xs.size(), h: ys.size() }
  }
  var act: Input
  var result: pool::R
  var tot: pool::Fx
  var regs: List[pool::Tk]
  var batch: int
  var disposition: int
  var binding: List[int]
  var box: Rect
  var draws: int
  var opened: int
  var ended: int
  var legal: bool
  var staging: int

  pure val closed: pool::S = { last: 0, owner: 0, cap: 0, sl: [pool::vac,pool::vac] }
  action init = all {
    act' = initial, result' = pool::rej(closed,0), tot' = pool::noFx,
    regs' = [pool::tk0,pool::tk0,pool::tk0], batch' = 0, disposition' = 0,
    binding' = [0,0], box' = blank, draws' = 0, opened' = 0, ended' = 0, legal' = true, staging' = 0
  }

  // Seed boundary states directly so the replay can exercise overflow without
  // requiring 2^64 successful leases. The initial action selects the fixture.
  action initNearEpoch = all {
    act' = { ...initial, src: 2 }, result' = pool::rej({ ...closed, last: pool::MAXU - 1 },0), tot' = pool::noFx,
    regs' = [pool::tk0,pool::tk0,pool::tk0], batch' = 0, disposition' = 0,
    binding' = [0,0], box' = blank, draws' = 0, opened' = 0, ended' = 0, legal' = true, staging' = 0
  }
  action initSaturated = all {
    act' = { ...initial, src: 2, fault: 1 },
    result' = pool::rej({ last: 3, owner: 3, cap: 2, sl: [
      { ...pool::vac, gen: pool::MAXU }, { ...pool::vac, gen: pool::MAXU - 1 }] },0),
    tot' = { ...pool::noFx, epoch: 3, pa: 5 },
    regs' = [pool::tk0,pool::tk0,pool::tk0], batch' = 0, disposition' = 0,
    binding' = [0,0], box' = blank, draws' = 0, opened' = 0, ended' = 0, legal' = true, staging' = 0
  }

  // fault 1 input, 2 foreign, 3 alias, 4 pass, 5 encoder, 6 encoder owner,
  // 7 unready. Geometry precedes opening the pass, even for failed encoders.
  pure def planError(a: Input): int =
    if (a.w < 1 or a.w > 16384 or a.h < 1 or a.h > 16384 or a.parent.x < 0 or a.parent.y < 0 or a.parent.w < 0 or a.parent.h < 0 or a.parent.x+a.parent.w > a.w or a.parent.y+a.parent.h > a.h) 19
    else if (a.code > 7) 4
    else if (a.dest.w <= 0 or a.dest.h <= 0 or a.clip.w < 0 or a.clip.h < 0) 6
    else if (a.dest.x+a.dest.w > 9223372036854775807 or a.dest.y+a.dest.h > 9223372036854775807 or
             a.clip.x+a.clip.w > 9223372036854775807 or a.clip.y+a.clip.h > 9223372036854775807) 8
    else 0

  val cur = result.s
  val liveBatch = binding != [0,0]
  action advance(a: Input): bool = {
    val saved = regs.nth(a.reg)
    val t = if (a.foreign) { ...saved, o: if (saved.o == pool::MAXU) 1 else saved.o + 1 } else saved
    val active = binding.nth(t.s) != 0 and t == regs.nth(t.s)
    val observe = active and not(a.ident or a.reent) and (a.op == "poll" or a.op == "cancel")
    val seen = if (not(observe) or disposition >= 2) disposition
      else if (a.op == "cancel") (if (disposition == 0) 4 else disposition)
      else if (a.obs > disposition) a.obs else disposition
    val cmd = if (not(active) or seen == 4) 0 else seen
    val pre = if (a.fault == 1) 1 else if (a.fault == 2 or a.fault == 7) 2
      else if (liveBatch and disposition != 0) 5 else if (a.fault == 3) 3 else 0
    val gate = pool::trans(cur,{ ...pool::drw(t.o,t.g,t.s), dfail: pre })
    val err = if (gate.st != 0) gate.st else planError(a)
    val cut = if (a.op == "draw" and err == 0) scissor(a) else blank
    val visible = cut != blank
    val encode = visible and a.fault != 4 and a.fault != 5
    val success = encode and a.fault != 6
    val r = if (a.ident) pool::rej(cur, 1)
      else if (a.reent) pool::rej(cur, 3)
      else if (a.op == "open") pool::trans(cur,{ ...pool::initA(a.src), failAt: a.fault })
      else if (a.op == "destroy") pool::trans(cur,pool::destroyA)
      else if (a.op == "acquire") pool::trans(cur,{ ...pool::acq(a.src), srcNil: a.sourceNil, layStatus: a.layoutStatus, afail: a.fault, part: a.partial })
      else if (a.op == "cancel") pool::trans(cur,pool::can(t.o,t.g,t.s,cmd))
      else if (a.op == "poll") pool::trans(cur,pool::pol(t.o,t.g,t.s,cmd))
      else if (not(visible)) pool::rej(cur,err)
      else if (not(encode)) pool::rej(cur,20)
      else if (not(success)) pool::rej(cur,14)
      else gate
    val id = batch + pool::b2i(success and not(liveBatch))
    val keep = if (r.fx.cr == 1) binding.replaceAt(t.s,0)
      else if (success) binding.replaceAt(t.s,id) else binding
    val nextRegs = if (a.op == "acquire" and r.st == 0)
      regs.replaceAt(2,regs.nth(r.idx)).replaceAt(r.idx,r.tk) else regs
    all {
      act' = a, result' = r, tot' = pool::addFx(tot,r.fx), regs' = nextRegs,
      batch' = id, binding' = keep, disposition' = if (keep == [0,0]) 0 else seen,
      box' = cut, draws' = draws + pool::b2i(success),
      opened' = opened + pool::b2i(encode), ended' = ended + pool::b2i(encode),
      staging' = 0.to(1).filter(i => r.s.sl.nth(i).ph != 0 and r.s.sl.nth(i).path == 2).size(),
      legal' = and {
        (a.op == "draw" and not(success)) implies (r.s == cur and r.fx == pool::noFx),
        success implies (cur.sl.nth(t.s).ph == 1 and r.s.sl.nth(t.s).ph == 2 and r.fx.sub == 0),
        r.fx.sub == 1 implies (cur.sl.nth(t.s).ph == 2 and cmd > 0),
        r.fx.cr == 1 implies (active and (seen == 4 or seen == 2 or seen == 3)),
        (r.st != 0 and r.st != 21 and r.st != 22) implies
          (r.s.sl == cur.sl and r.s.owner == cur.owner and r.fx.ia == r.fx.ir and r.fx.ma == r.fx.mr),
        0.to(1).forall(i => r.s.owner != cur.owner or r.s.sl.nth(i).gen >= cur.sl.nth(i).gen)
      }
    }
  }

  val live = 0.to(1).filter(i => cur.sl.nth(i).ph != 0)
  val held = live.filter(i => cur.sl.nth(i).ph >= 2)
  val safe = and {
    legal, staging == live.filter(i => cur.sl.nth(i).path == 2).size(), draws == tot.ca, opened == ended, tot.sub <= tot.ca,
    tot.pa - tot.pr == 5 * pool::b2i(cur.owner != 0),
    tot.ia - tot.ir == live.size(), tot.ma - tot.mr == live.size(), tot.ca - tot.cr == held.size(),
    live.forall(i => i < cur.cap and cur.owner > 0 and cur.sl.nth(i).gen > 0 and
      regs.nth(i) == { o: cur.owner, g: cur.sl.nth(i).gen, s: i }),
    0.to(1).forall(i => (if (held.contains(i)) binding.nth(i) == batch and batch > 0 else binding.nth(i) == 0)
      and (if (live.contains(i)) Set(1,2).contains(cur.sl.nth(i).path) else cur.sl.nth(i).path == 0))
  }

  pure val begin = { ...initial, op: "open", src: 2 }
  pure val close = { ...initial, op: "destroy" }
  pure val take = { ...initial, op: "acquire" }
  pure val copy = { ...take, src: 2 }
  pure val draw = { ...initial, op: "draw" }
  pure def poll(i: int, c: int): Input = { ...initial, op: "poll", reg: i, obs: c }
  pure def cancel(i: int): Input = { ...initial, op: "cancel", reg: i }
  action step = {
    nondet i = 0.to(1).oneOf()
    nondet k = 0.to(19).oneOf()
    nondet p = Set(1,2).oneOf()
    nondet f = 0.to(7).oneOf()
    nondet c = 0.to(3).oneOf()
    nondet code = 0.to(8).oneOf()
    nondet nilSource = Set(true, false).oneOf()
    nondet layout = Set(0, 5, 6, 7, 8, 9).oneOf()
    nondet partial = Set(true, false).oneOf()
    nondet d = Set(full,{ x: -2, y: 1, w: 5, h: 4 },{ ...full, w: 0 },{ ...full, x: 9223372036854775807 }).oneOf()
    nondet parent = Set(full,blank,{ x: 1, y: 1, w: 2, h: 2 },{ x: 4, y: 0, w: 0, h: 4 }).oneOf()
    nondet clip = Set(full,blank,{ x: 1, y: -1, w: 1, h: 5 },{ ...full, y: 4 }).oneOf()
    val a = if (cur.owner == 0) { ...begin, src: p, fault: if (k < 4) f else 0 }
      else if (k == 0) close
      else if (k == 1) { ...draw, reg: 2 }
      else if (k == 2 or cur.sl.nth(i).ph == 0) { ...take, src: p,
        sourceNil: k == 2 and nilSource, layoutStatus: if (k == 2) layout else 0,
        partial: partial, fault: if (k < 6) (f % 6) else 0 }
      else if (k <= 5) cancel(i)
      else if (k <= 10) { ...draw, reg: i, fault: f, dest: d, clip: clip, parent: parent, code: code }
      else if (cur.sl.nth(i).ph == 1) { ...draw, reg: i, code: code }
      else poll(i,c)
    val request = if (a.op != "draw" and k == 18) { ...a, ident: true, reent: true }
      else if (a.op != "draw" and k == 19) { ...a, reent: true }
      else if (Set("draw", "poll", "cancel").contains(a.op) and k == 17) { ...a, foreign: true }
      else a
    advance(request)
  }

  run parentTest = init.expect(safe)
    .then(advance(begin)).then(advance(take)).then(advance(copy))
    .then(advance({ ...draw, parent: blank })).expect(safe and result.st == 0 and box == blank and cur.sl.nth(0).ph == 1)
    .then(advance({ ...draw, parent: { x: 1, y: 1, w: 2, h: 2 } })).expect(safe and box == { x: 1, y: 1, w: 2, h: 2 } and cur.sl.nth(0).ph == 2)
    .then(advance({ ...draw, reg: 1, parent: { x: 4, y: 0, w: 0, h: 4 } })).expect(safe and cur.sl.nth(1).ph == 1)
    .then(advance({ ...draw, reg: 1 })).expect(safe and binding == [1,1])
    .then(advance(poll(1,1))).then(advance(cancel(0))).expect(safe and result.st == 18)
    .then(advance(poll(1,2))).then(advance(poll(0,2))).then(advance(close)).expect(safe and result.st == 0)

  run retryTest = init.expect(safe)
    .then(advance(begin)).expect(safe and result.st == 0)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance({ ...draw, clip: blank, fault: 5 })).expect(safe and result.st == 0 and box == blank and opened == 0)
    .then(advance({ ...draw, fault: 1 })).expect(safe and result.st == 4)
    .then(advance({ ...draw, fault: 2 })).expect(safe and result.st == 14)
    .then(advance({ ...draw, fault: 3 })).expect(safe and result.st == 19)
    .then(advance({ ...draw, fault: 7 })).expect(safe and result.st == 14)
    .then(advance({ ...draw, fault: 4 })).expect(safe and result.st == 20)
    .then(advance({ ...draw, fault: 5 })).expect(safe and result.st == 20)
    .then(advance({ ...draw, fault: 6 })).expect(safe and result.st == 14)
    .then(advance(draw)).expect(safe and result.st == 0 and opened == 2 and draws == 1)
    .then(advance(draw)).expect(safe and result.st == 18)
    .then(advance(poll(0,3))).expect(safe and result.st == 22)
    .then(advance(close)).expect(safe and result.st == 0)

  run discardTest = init.expect(safe)
    .then(advance(begin)).expect(safe and result.st == 0)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance(copy)).expect(safe and result.st == 0)
    .then(advance(take)).expect(safe and result.st == 10)
    .then(advance(draw)).expect(safe and result.st == 0)
    .then(advance({ ...draw, reg: 1 })).expect(safe and result.st == 0 and binding == [1,1])
    .then(advance(close)).expect(safe and result.st == 3)
    .then(advance(cancel(1))).expect(safe and result.st == 0)
    .then(advance(poll(0,2))).expect(safe and result.st == 21 and disposition == 4 and tot.sub == 0)
    .then(advance(cancel(0))).expect(safe and result.st == 0)
    .then(advance(cancel(0))).expect(safe and result.st == 17)
    .then(advance(close)).expect(safe and result.st == 0)

  run submitTest = init.expect(safe)
    .then(advance(begin)).expect(safe and result.st == 0)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance(copy)).expect(safe and result.st == 0)
    .then(advance(draw)).expect(safe and result.st == 0)
    .then(advance({ ...draw, reg: 1 })).expect(safe and result.st == 0)
    .then(advance(poll(1,1))).expect(safe and result.st == 21)
    .then(advance(poll(1,1))).expect(safe and result.st == 21 and tot.sub == 1)
    .then(advance(cancel(0))).expect(safe and result.st == 18)
    .then(advance(poll(0,2))).expect(safe and result.st == 0)
    .then(advance(poll(1,3))).expect(safe and result.st == 0 and tot.sub == 2 and tot.cr == 2)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance({ ...draw, reg: 2 })).expect(safe and result.st == 16)
    .then(advance(draw)).expect(safe and result.st == 0)
    .then(advance(poll(0,2))).expect(safe and result.st == 0)
    .then(advance(close)).expect(safe and result.st == 0)

  run rollbackTest = init.expect(safe)
    .then(advance({ ...begin, fault: 3 })).expect(safe and result.st == 13)
    .then(advance(begin)).expect(safe and result.st == 0)
    .then(advance({ ...copy, fault: 2 })).expect(safe and result.st == 13)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance({ ...draw, w: 16385 })).expect(safe and result.st == 19 and opened == 0)
    .then(advance({ ...draw, h: 16385, code: 8 })).expect(safe and result.st == 19 and opened == 0)
    .then(advance({ ...draw, code: 8, dest: blank })).expect(safe and result.st == 4)
    .then(advance({ ...draw, dest: blank })).expect(safe and result.st == 6)
    .then(advance({ ...draw, dest: { ...full, x: 9223372036854775807 } })).expect(safe and result.st == 8)
    .then(advance(cancel(0))).expect(safe and result.st == 0)
    .then(advance(close)).expect(safe and result.st == 0)
    .then(advance(begin)).expect(safe and result.st == 0)
    .then(advance(draw)).expect(safe and result.st == 1)
    .then(advance(close)).expect(safe and result.st == 0)

  run capacityEpochTest = init.expect(safe)
    .then(advance({ ...begin, src: 1 })).expect(safe and cur.cap == 1)
    .then(advance(copy)).expect(safe and staging == 1)
    .then(advance(take)).expect(safe and result.st == 10 and staging == 1)
    .then(advance(draw)).expect(safe and result.st == 0)
    .then(advance(close)).expect(safe and result.st == 3)
    .then(advance(poll(0,2))).expect(safe and result.st == 0 and staging == 0)
    .then(advance(close)).expect(safe and result.st == 0)
    .then(advance(begin)).expect(safe and cur.cap == 2)
    .then(advance(take)).expect(safe and result.st == 0)
    .then(advance({ ...draw, reg: 2 })).expect(safe and result.st == 1)
    .then(advance(cancel(0))).expect(safe and result.st == 0)
    .then(advance(close)).expect(safe and result.st == 0)
  // Acquisition errors precede capacity and must roll back only resources actually acquired.
  run acquireGateTest = init.expect(safe)
    .then(advance(begin)).then(advance(take)).then(advance(copy))
    .then(advance({ ...take, sourceNil: true, layoutStatus: 7, fault: 1 })).expect(safe and result.st == 4)
    .then(advance({ ...take, layoutStatus: 7, fault: 1 })).expect(safe and result.st == 7)
    .then(advance(cancel(0)))
    .then(advance({ ...copy, fault: 2, partial: false })).expect(safe and result.st == 13 and result.fx.ma == 0 and result.fx.mr == 0)
    .then(advance({ ...copy, fault: 2, partial: true })).expect(safe and result.st == 13 and result.fx.ma == 1 and result.fx.mr == 1)
    .then(advance(copy)).expect(safe and result.st == 0)
    .then(advance(cancel(0))).then(advance(cancel(1))).then(advance(close)).expect(safe and result.st == 0)

  // Exercise every import failure with and without a partially acquired image,
  // then prove that a successful retry can still be drawn and retired.
  run importFailuresTest = init.expect(safe)
    .then(advance(begin))
    .then(advance({ ...take, fault: 1, partial: false })).expect(safe and result.st == 12 and result.fx.ma == 0)
    .then(advance({ ...take, fault: 2, partial: true })).expect(safe and result.st == 13 and result.fx.ma == 1 and result.fx.mr == 1)
    .then(advance({ ...copy, fault: 3, partial: false })).expect(safe and result.st == 14)
    .then(advance({ ...copy, fault: 4, partial: true })).expect(safe and result.st == 7)
    .then(advance({ ...copy, fault: 5, partial: true })).expect(safe and result.st == 15)
    .then(advance({ ...take, layoutStatus: 5 })).expect(safe and result.st == 5)
    .then(advance({ ...take, layoutStatus: 6 })).expect(safe and result.st == 6)
    .then(advance({ ...take, layoutStatus: 8 })).expect(safe and result.st == 8)
    .then(advance({ ...take, layoutStatus: 9 })).expect(safe and result.st == 9)
    .then(advance(copy)).expect(safe and staging == 1)
    .then(advance(poll(0, 1))).expect(safe and result.st == 18)
    .then(advance(draw)).then(advance(poll(0, 2)))
    .then(advance(close)).expect(safe and result.st == 0 and staging == 0)

  run epochExhaustionTest = initNearEpoch.expect(safe)
    .then(advance(begin)).expect(safe and result.st == 0 and cur.owner == pool::MAXU)
    .then(advance(close)).expect(safe and result.st == 0)
    .then(advance(begin)).expect(safe and result.st == 11 and cur.last == pool::MAXU)

  run generationExhaustionTest = initSaturated.expect(safe)
    .then(advance(take)).expect(safe and result.st == 0 and result.idx == 1 and result.tk.g == pool::MAXU)
    .then(advance(take)).expect(safe and result.st == 11)
    .then(advance(cancel(1))).expect(safe and result.st == 0)
    .then(advance(take)).expect(safe and result.st == 11)
    .then(advance(close)).expect(safe and result.st == 0)

  // Identity rejection precedes reentry and must not observe or retire a command.
  run identityReentryTest = init.expect(safe)
    .then(advance({ ...begin, ident: true, reent: true })).expect(safe and result.st == 1)
    .then(advance(begin)).then(advance(take)).then(advance(draw))
    .then(advance({ ...poll(0, 2), ident: true, reent: true })).expect(safe and result.st == 1 and disposition == 0 and binding == [1,0])
    .then(advance({ ...cancel(0), reent: true })).expect(safe and result.st == 3 and disposition == 0 and binding == [1,0])
    .then(advance({ ...close, ident: true })).expect(safe and result.st == 1)
    .then(advance(poll(0, 2))).then(advance(close)).expect(safe and tot.ca == tot.cr)

  // A ticket from another owner cannot affect an existing sibling, even when
  // geometry and encoder inputs would also fail.
  run foreignTicketTest = init.expect(safe)
    .then(advance(begin)).then(advance(take)).then(advance(copy))
    .then(advance(draw)).expect(safe and binding == [1,0])
    .then(advance({ ...draw, reg: 1, foreign: true, w: 16385, fault: 5 }))
      .expect(safe and result.st == 1 and binding == [1,0] and cur.sl.nth(1).ph == 1)
    .then(advance({ ...draw, reg: 1 })).expect(safe and binding == [1,1])
    .then(advance(poll(1,2))).then(advance(poll(0,2)))
    .then(advance(close)).expect(safe and tot.ca == tot.cr)

  // A foreign owner must not observe a terminal status or discard the shared
  // command. Both siblings remain bound until their own tickets retire them.
  run foreignRetirementTest = init.expect(safe)
    .then(advance(begin)).then(advance(take)).then(advance(copy))
    .then(advance(draw)).then(advance({ ...draw, reg: 1 }))
    .then(advance({ ...poll(0, 2), foreign: true }))
      .expect(safe and result.st == 1 and disposition == 0 and binding == [1,1] and tot.cr == 0)
    .then(advance({ ...cancel(1), foreign: true }))
      .expect(safe and result.st == 1 and disposition == 0 and binding == [1,1] and tot.cr == 0)
    .then(advance(poll(1, 1))).expect(safe and result.st == 21 and disposition == 1)
    .then(advance({ ...poll(0, 3), foreign: true }))
      .expect(safe and result.st == 1 and disposition == 1 and tot.cr == 0)
    .then(advance(poll(1, 2))).then(advance(poll(0, 2)))
    .then(advance(close)).expect(safe and tot.ca == tot.cr)

  // A rejected second child must not disturb the first child's command retain.
  run siblingFailureTest = init.expect(safe)
    .then(advance(begin)).then(advance(take)).then(advance(copy))
    .then(advance(draw)).expect(safe and binding == [1,0] and tot.ca == 1)
    .then(advance({ ...draw, reg: 1, fault: 5 })).expect(safe and result.st == 20 and binding == [1,0] and cur.sl.nth(1).ph == 1 and tot.ca == 1)
    .then(advance({ ...draw, reg: 1, parent: blank })).expect(safe and result.st == 0 and binding == [1,0] and cur.sl.nth(1).ph == 1 and tot.ca == 1)
    .then(advance({ ...draw, reg: 1 })).expect(safe and binding == [1,1] and tot.ca == 2)
    .then(advance(poll(0,1))).expect(safe and result.st == 21)
    .then(advance({ ...draw, reg: 1 })).expect(safe and result.st == 18 and binding == [1,1])
    .then(advance(poll(1,2))).then(advance(poll(0,2)))
    .then(advance(close)).expect(safe and tot.ca == tot.cr)

}
