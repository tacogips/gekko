module region {
  import lifecycle as pool from "../lifecycle"

  // Command observation: 0 fresh, 1 pending, 2 completed, 3 error, 4 discarded.
  // One open batch can bind both slots. Its disposition is shared by all tickets.
  type Rect = { x: int, y: int, w: int, h: int }
  type Input = { op: str, reg: int, fault: int, src: int, obs: int,
                 w: int, h: int, dest: Rect, clip: Rect, code: int }
  pure val full = { x: 0, y: 0, w: 4, h: 4 }
  pure val blank = { x: 0, y: 0, w: 0, h: 0 }
  pure val initial: Input = { op: "init", reg: 0, fault: 0, src: 1, obs: 0,
                             w: 4, h: 4, dest: full, clip: full, code: 0 }
  pure def pixels(t: int, d: int, w: int, c: int, n: int): Set[int] =
    0.to(3).filter(i => i < t and d <= i and i < d+w and c <= i and i < c+n)
  pure def first(ps: Set[int]): int = ps.fold(4, (a,b) => if (a < b) a else b)
  pure def scissor(a: Input): Rect = {
    val xs = pixels(a.w,a.dest.x,a.dest.w,a.clip.x,a.clip.w)
    val ys = pixels(a.h,a.dest.y,a.dest.h,a.clip.y,a.clip.h)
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

  pure val closed: pool::S = { last: 0, owner: 0, cap: 0, sl: [pool::vac,pool::vac] }
  action init = all {
    act' = initial, result' = pool::rej(closed,0), tot' = pool::noFx,
    regs' = [pool::tk0,pool::tk0,pool::tk0], batch' = 0, disposition' = 0,
    binding' = [0,0], box' = blank, draws' = 0, opened' = 0, ended' = 0, legal' = true
  }

  // fault 1 input, 2 foreign, 3 alias, 4 pass, 5 encoder, 6 encoder owner,
  // 7 unready. Geometry precedes opening the pass, even for failed encoders.
  pure def planError(a: Input): int =
    if (a.w < 1 or a.w > 16384 or a.h < 1 or a.h > 16384) 19
    else if (a.code > 7) 4
    else if (a.dest.w <= 0 or a.dest.h <= 0 or a.clip.w < 0 or a.clip.h < 0) 6
    else if (a.dest.x+a.dest.w > 9223372036854775807 or a.dest.y+a.dest.h > 9223372036854775807 or
             a.clip.x+a.clip.w > 9223372036854775807 or a.clip.y+a.clip.h > 9223372036854775807) 8
    else 0

  val cur = result.s
  val liveBatch = binding != [0,0]
  action advance(a: Input): bool = {
    val t = regs.nth(a.reg)
    val active = binding.nth(t.s) != 0 and t == regs.nth(t.s)
    val observe = active and (a.op == "poll" or a.op == "cancel")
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
    val r = if (a.op == "open") pool::trans(cur,{ ...pool::initA(2), failAt: a.fault })
      else if (a.op == "destroy") pool::trans(cur,pool::destroyA)
      else if (a.op == "acquire") pool::trans(cur,{ ...pool::acq(a.src), afail: a.fault, part: true })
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
    legal, draws == tot.ca, opened == ended, tot.sub <= tot.ca,
    tot.pa - tot.pr == 5 * pool::b2i(cur.owner != 0),
    tot.ia - tot.ir == live.size(), tot.ma - tot.mr == live.size(), tot.ca - tot.cr == held.size(),
    live.forall(i => i < cur.cap and cur.owner > 0 and cur.sl.nth(i).gen > 0 and
      regs.nth(i) == { o: cur.owner, g: cur.sl.nth(i).gen, s: i }),
    0.to(1).forall(i => (if (held.contains(i)) binding.nth(i) == batch and batch > 0 else binding.nth(i) == 0)
      and (if (live.contains(i)) Set(1,2).contains(cur.sl.nth(i).path) else cur.sl.nth(i).path == 0))
  }

  pure val begin = { ...initial, op: "open" }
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
    nondet d = Set(full,{ x: -2, y: 1, w: 5, h: 4 },{ ...full, w: 0 },{ ...full, x: 9223372036854775807 }).oneOf()
    nondet clip = Set(full,blank,{ x: 1, y: -1, w: 1, h: 5 },{ ...full, y: 4 }).oneOf()
    val a = if (cur.owner == 0) { ...begin, fault: if (k < 4) f else 0 }
      else if (k == 0) close
      else if (k == 1) { ...draw, reg: 2 }
      else if (k == 2 or cur.sl.nth(i).ph == 0) { ...take, src: p, fault: if (k < 6) c else 0 }
      else if (k <= 5) cancel(i)
      else if (k <= 10) { ...draw, reg: i, fault: f, dest: d, clip: clip, code: code }
      else if (cur.sl.nth(i).ph == 1) { ...draw, reg: i, code: code }
      else poll(i,c)
    advance(a)
  }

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
}
