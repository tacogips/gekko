// Finite model of ordered multi-layer video composition in one Metal pass
// (pixel_buffer/batch/design.md §5.3).
//
// Models 4 pool slots, 5 ticket registers (0..3 live + 4 historical/stale),
// and 2 independent command slots (0, 1) with per-command monotonic disposition
// tracking (0=NotEnqueued, 1=Submitted, 2=Completed, 3=Error, 4=Discarded).
//
// Encodings (identical to pixel_buffer/decisions/decisions.odin and batch.odin):
//   status 0 Ok 1 Owner 2 Closed 3 Busy 4 Input 6 Dimensions 8 Overflow
//          10 Full 11 Exhausted 12 Allocation 13 Mapping 14 Device 15 Access
//          16 Stale 17 Duplicate 18 Phase 19 Target 20 Encoding 21 Pending 22 GPU_Error
//   phase  0 Vacant 1 Ready 2 Bound 3 In_Flight
//   path   0 None 1 Direct 2 Copy
//   cmd    0 Not_Enqueued 1 Submitted 2 Completed 3 Error 4 Unknown
//   afail  0 none 1 Allocation 2 Mapping 3 Device 4 Layout 5 Access
//   dfail  0 none 1 Input 2 Device 3 Target 4 Encoding 5 Phase
//   efail  0 none 1 pass(Encoding, 0 enc) 2 encoder(Encoding, 0 enc) 3 foreign(Device, 1/1 enc)

module batch {
  type Fx = { epoch: int, pa: int, pr: int, ia: int, ir: int, ma: int, mr: int, ca: int, cr: int, sub: int, fl: int }
  type Sl = { ph: int, gen: int, path: int }
  type Tk = { o: int, g: int, s: int }
  type S = { last: int, owner: int, cap: int, sl: List[Sl] }
  type Rect = { x: int, y: int, w: int, h: int }

  type LayerAct = {
    reg: int,
    owner_off: int,
    gen_mode: int, // 0=exact, 1=zero, 2=gen+1, 3=gen-1
    slot_off: int,
    alpha: int,    // 0=Straight, 1=Premultiplied, 2=invalid
    dest: Rect,
    clip: Rect,
    orient: int,   // 0..8
    src_fail: int, // 0=None, 2=Device, 3=Target
  }

  type Input = {
    op: str,
    cmd_slot: int,   // 0 or 1
    reg: int,        // 0..4 (for cancel, poll)
    obs: int,        // 0..3 (for poll)
    init_fail: int,  // 0..7 (for open)
    acq_path: int,   // 1=Direct, 2=Copy (for acquire)
    acq_fail: int,   // 0..5 (for acquire)
    frame_fail: int, // 0=None, 1=Input, 2=Device, 3=Target, 5=Phase
    enc_fail: int,   // 0=None, 1=pass, 2=encoder, 3=foreign_encoder
    tw: int,
    th: int,
    layers: List[LayerAct],
  }

  type PrepAcc = {
    st: int,
    idx: int,
    seen: Set[int],
    hasLast: bool,
    lastAlpha: int,
    visCount: int,
    binds: int,
    visList: List[bool],
    visSlots: Set[int],
  }

  type StepRes = {
    s: S,
    st: int,
    idx: int,
    tk: Tk,
    path: int,
    fx: Fx,
    encoded: int,
    binds: int,
    vis: List[bool],
    visSlots: Set[int],
    opened: int,
    ended: int,
  }

  pure val MAXU: int = 18446744073709551615
  pure val MAXI: int = 9223372036854775807
  pure val noFx: Fx = { epoch: 0, pa: 0, pr: 0, ia: 0, ir: 0, ma: 0, mr: 0, ca: 0, cr: 0, sub: 0, fl: 0 }
  pure val vac: Sl = { ph: 0, gen: 0, path: 0 }
  pure val tk0: Tk = { o: 0, g: 0, s: 0 }
  pure val closedS: S = { last: 0, owner: 0, cap: 0, sl: [vac, vac, vac, vac] }
  pure val full: Rect = { x: 0, y: 0, w: 4, h: 4 }
  pure val blank: Rect = { x: 0, y: 0, w: 0, h: 0 }
  pure val noVis: List[bool] = [false, false, false, false]
  pure val defaultLayer: LayerAct = {
    reg: 0, owner_off: 0, gen_mode: 0, slot_off: 0,
    alpha: 0, dest: full, clip: full, orient: 0, src_fail: 0
  }
  pure val initialAct: Input = {
    op: "init", cmd_slot: 0, reg: 0, obs: 0, init_fail: 0, acq_path: 1, acq_fail: 0,
    frame_fail: 0, enc_fail: 0, tw: 4, th: 4, layers: []
  }

  pure def b2i(b: bool): int = if (b) 1 else 0
  pure def max2(a: int, b: int): int = if (a >= b) a else b
  pure def min2(a: int, b: int): int = if (a <= b) a else b

  pure def addFx(a: Fx, b: Fx): Fx = {
    epoch: a.epoch + b.epoch, pa: a.pa + b.pa, pr: a.pr + b.pr,
    ia: a.ia + b.ia, ir: a.ir + b.ir, ma: a.ma + b.ma, mr: a.mr + b.mr,
    ca: a.ca + b.ca, cr: a.cr + b.cr, sub: a.sub + b.sub, fl: a.fl + b.fl
  }

  pure def failStatus(at: int): int =
    if (at == 3) 13 else if (at == 6 or at == 7) 12 else if (at >= 4) 20 else 12

  pure def failPrefix(at: int): int = if (at == 6) 2 else if (at == 7) 3 else at - 1

  pure def afStatus(a: int): int =
    if (a == 1) 12 else if (a == 2) 13 else if (a == 3) 14 else if (a == 4) 7 else 15

  pure def dfStatus(d: int): int =
    if (d == 0) 0 else if (d == 1) 4 else if (d == 2) 14 else if (d == 3) 19 else if (d == 4) 20 else if (d == 5) 18 else 4

  pure def vacOf(x: Sl): Sl = { ph: 0, gen: x.gen, path: 0 }

  pure def relFx(x: Sl, cm: int, sub: int): Fx =
    { ...noFx, ir: 1, mr: 1, cr: cm, sub: sub, fl: if (x.path == 1) 1 else 0 }

  pure def setSlot(s: S, i: int, v: Sl): S = { ...s, sl: s.sl.replaceAt(i, v) }

  pure def pick(s: S): int =
    if (s.cap > 0 and s.sl.nth(0).ph == 0 and s.sl.nth(0).gen < MAXU) 0
    else if (s.cap > 1 and s.sl.nth(1).ph == 0 and s.sl.nth(1).gen < MAXU) 1
    else if (s.cap > 2 and s.sl.nth(2).ph == 0 and s.sl.nth(2).gen < MAXU) 2
    else if (s.cap > 3 and s.sl.nth(3).ph == 0 and s.sl.nth(3).gen < MAXU) 3
    else 4

  pure def anyVacant(s: S): bool =
    0.to(3).exists(i => i < s.cap and s.sl.nth(i).ph == 0)

  pure def ticketGate(s: S, tk: Tk): int =
    if (tk.o != s.owner) 1
    else if (tk.s < 0 or tk.s >= s.cap or tk.g == 0) 16
    else if (tk.g != s.sl.nth(tk.s).gen) 16
    else if (s.sl.nth(tk.s).ph == 0) 17
    else 0

  pure def resolveTicket(regs: List[Tk], l: LayerAct): Tk = {
    val base = regs.nth(l.reg)
    val g = if (l.gen_mode == 0) base.g
      else if (l.gen_mode == 1) 0
      else if (l.gen_mode == 2) base.g + 1
      else if (base.g > 0) base.g - 1 else 0
    { o: base.o + l.owner_off, g: g, s: base.s + l.slot_off }
  }

  pure def planStatus(tw: int, th: int, d: Rect, c: Rect, ori: int): int =
    if (tw < 1 or tw > 16384 or th < 1 or th > 16384) 19
    else if (ori > 7) 4
    else if (d.w <= 0 or d.h <= 0 or c.w < 0 or c.h < 0) 6
    else if (d.x + d.w > MAXI or d.y + d.h > MAXI or c.x + c.w > MAXI or c.y + c.h > MAXI) 8
    else 0

  pure def planVisible(tw: int, th: int, d: Rect, c: Rect, ori: int): bool =
    if (planStatus(tw, th, d, c, ori) != 0) false
    else {
      val lx = max2(0, max2(d.x, c.x))
      val ly = max2(0, max2(d.y, c.y))
      val hx = min2(tw, min2(d.x + d.w, c.x + c.w))
      val hy = min2(th, min2(d.y + d.h, c.y + c.h))
      hx > lx and hy > ly
    }

  pure def rejRes(s: S, code: int): StepRes = {
    s: s, st: code, idx: 0, tk: tk0, path: 0, fx: noFx,
    encoded: 0, binds: 0, vis: noVis, visSlots: Set(), opened: 0, ended: 0
  }

  pure val initPrep: PrepAcc = {
    st: 0, idx: 0, seen: Set(), hasLast: false, lastAlpha: 0,
    visCount: 0, binds: 0, visList: noVis, visSlots: Set()
  }

  pure def prepFail(code: int): PrepAcc = { ...initPrep, st: code }

  pure def evalBatchPrep(s: S, regs: List[Tk], effFrameFail: int, tw: int, th: int, layers: List[LayerAct]): PrepAcc =
    if (s.owner == 0) prepFail(2)
    else if (s.cap < 1 or s.cap > 4 or layers.length() == 0 or layers.length() > s.cap) prepFail(4)
    else if (effFrameFail != 0) prepFail(dfStatus(effFrameFail))
    else if (tw < 1 or tw > 16384 or th < 1 or th > 16384) prepFail(19)
    else layers.foldl(initPrep, (acc, l) =>
      if (acc.st != 0) acc
      else {
        val tk = resolveTicket(regs, l)
        val g = ticketGate(s, tk)
        if (g != 0) prepFail(g)
        else if (s.sl.nth(tk.s).ph != 1) prepFail(18)
        else if (acc.seen.contains(tk.s)) prepFail(17)
        else if (l.alpha > 1) prepFail(4)
        else if (l.src_fail != 0) prepFail(dfStatus(l.src_fail))
        else {
          val ps = planStatus(tw, th, l.dest, l.clip, l.orient)
          if (ps != 0) prepFail(ps)
          else {
            val vis = planVisible(tw, th, l.dest, l.clip, l.orient)
            val bindInc = if (vis and (not(acc.hasLast) or acc.lastAlpha != l.alpha)) 1 else 0
            {
              st: 0,
              idx: acc.idx + 1,
              seen: acc.seen.union(Set(tk.s)),
              hasLast: if (vis) true else acc.hasLast,
              lastAlpha: if (vis) l.alpha else acc.lastAlpha,
              visCount: acc.visCount + b2i(vis),
              binds: acc.binds + bindInc,
              visList: if (vis) acc.visList.replaceAt(acc.idx, true) else acc.visList,
              visSlots: if (vis) acc.visSlots.union(Set(tk.s)) else acc.visSlots
            }
          }
        }
      }
    )

  pure def bindSlots(s: S, slots: Set[int]): S =
    0.to(3).fold(s, (curS, i) =>
      if (slots.contains(i)) {
        val sl = curS.sl.nth(i)
        setSlot(curS, i, { ph: 2, gen: sl.gen, path: sl.path })
      } else curS
    )

  pure def stepOpen(s: S, failAt: int): StepRes =
    if (s.owner != 0) rejRes(s, 3)
    else if (s.last == MAXU) rejRes(s, 11)
    else if (failAt != 0) {
      ...rejRes({ ...s, last: s.last + 1 }, failStatus(failAt)),
      fx: { ...noFx, epoch: 1, pa: failPrefix(failAt), pr: failPrefix(failAt) }
    } else {
      ...rejRes({ last: s.last + 1, owner: s.last + 1, cap: 4, sl: [vac, vac, vac, vac] }, 0),
      fx: { ...noFx, epoch: 1, pa: 5 }
    }

  pure def stepDestroy(s: S): StepRes =
    if (s.owner == 0) rejRes(s, 0)
    else if (0.to(3).exists(i => s.sl.nth(i).ph != 0)) rejRes(s, 3)
    else {
      ...rejRes({ last: s.last, owner: 0, cap: 0, sl: [vac, vac, vac, vac] }, 0),
      fx: { ...noFx, pr: 5 }
    }

  pure def stepAcquire(s: S, path: int, afail: int): StepRes =
    if (s.owner == 0) rejRes(s, 2)
    else {
      val i = pick(s)
      if (i == 4) rejRes(s, if (anyVacant(s)) 11 else 10)
      else if (afail != 0) {
        ...rejRes(s, afStatus(afail)),
        fx: { ...noFx, ia: 1, ir: 1, ma: 1, mr: 1, fl: if (path == 1) 1 else 0 }
      } else {
        val g = s.sl.nth(i).gen + 1
        val ns = setSlot(s, i, { ph: 1, gen: g, path: path })
        {
          ...rejRes(ns, 0),
          idx: i, tk: { o: s.owner, g: g, s: i }, path: path,
          fx: { ...noFx, ia: 1, ma: 1 }
        }
      }
    }

  pure def stepCancel(s: S, tk: Tk, cmd: int): StepRes =
    if (s.owner == 0) rejRes(s, 2)
    else {
      val g = ticketGate(s, tk)
      if (g != 0) rejRes(s, g)
      else {
        val x = s.sl.nth(tk.s)
        if (x.ph == 1) {
          ...rejRes(setSlot(s, tk.s, vacOf(x)), 0),
          fx: relFx(x, 0, 0)
        } else if (x.ph == 2 and cmd == 0) {
          ...rejRes(setSlot(s, tk.s, vacOf(x)), 0),
          fx: relFx(x, 1, 0)
        } else rejRes(s, 18)
      }
    }

  pure def stepPoll(s: S, tk: Tk, cmd: int): StepRes =
    if (s.owner == 0) rejRes(s, 2)
    else {
      val g = ticketGate(s, tk)
      if (g != 0) rejRes(s, g)
      else {
        val x = s.sl.nth(tk.s)
        if (x.ph == 1) rejRes(s, 18)
        else if (cmd == 1) {
          if (x.ph == 2) {
            ...rejRes(setSlot(s, tk.s, { ph: 3, gen: x.gen, path: x.path }), 21),
            fx: { ...noFx, sub: 1 }
          } else rejRes(s, 21)
        } else if (cmd == 2 or cmd == 3) {
          ...rejRes(setSlot(s, tk.s, vacOf(x)), if (cmd == 2) 0 else 22),
          fx: relFx(x, 1, if (x.ph == 2) 1 else 0)
        } else rejRes(s, 21)
      }
    }

  pure def stepDrawBatch(s: S, regs: List[Tk], effFrameFail: int, encFail: int, tw: int, th: int, layers: List[LayerAct]): StepRes = {
    val prep = evalBatchPrep(s, regs, effFrameFail, tw, th, layers)
    if (prep.st != 0) rejRes(s, prep.st)
    else if (prep.visCount == 0) rejRes(s, 0)
    else if (encFail == 1 or encFail == 2) rejRes(s, 20)
    else if (encFail == 3) { ...rejRes(s, 14), opened: 1, ended: 1 }
    else {
      s: bindSlots(s, prep.visSlots),
      st: 0, idx: 0, tk: tk0, path: 0,
      fx: { ...noFx, ca: prep.visCount },
      encoded: prep.visCount,
      binds: prep.binds,
      vis: prep.visList,
      visSlots: prep.visSlots,
      opened: 1, ended: 1
    }
  }

  // Matches dec.prepare_region / dec.finish_region single-draw precedence:
  // Closed -> ticket_gate -> Ready -> preflight(alpha/frame/src/disp) -> plan_region -> encode.
  pure def stepDrawSingle(s: S, regs: List[Tk], effFrameFail: int, encFail: int, tw: int, th: int, l: LayerAct): StepRes =
    if (s.owner == 0) rejRes(s, 2)
    else {
      val tk = resolveTicket(regs, l)
      val g = ticketGate(s, tk)
      if (g != 0) rejRes(s, g)
      else {
        val x = s.sl.nth(tk.s)
        if (x.ph != 1) rejRes(s, 18)
        else {
          val pre = if (l.alpha > 1 or effFrameFail == 1) 1
            else if (effFrameFail == 2 or l.src_fail == 2) 2
            else if (effFrameFail == 5) 5
            else if (effFrameFail == 3 or l.src_fail == 3) 3
            else 0
          if (pre != 0) rejRes(s, dfStatus(pre))
          else {
            val ps = planStatus(tw, th, l.dest, l.clip, l.orient)
            if (ps != 0) rejRes(s, ps)
            else if (not(planVisible(tw, th, l.dest, l.clip, l.orient))) rejRes(s, 0)
            else if (encFail == 1 or encFail == 2) rejRes(s, 20)
            else if (encFail == 3) { ...rejRes(s, 14), opened: 1, ended: 1 }
            else {
              s: setSlot(s, tk.s, { ph: 2, gen: x.gen, path: x.path }),
              st: 0, idx: 0, tk: tk0, path: x.path,
              fx: { ...noFx, ca: 1 },
              encoded: 1, binds: 1,
              vis: noVis.replaceAt(0, true),
              visSlots: Set(tk.s),
              opened: 1, ended: 1
            }
          }
        }
      }
    }

  // ---- state variables ------------------------------------------------------------------
  var act: Input
  var status: int
  var st: S
  var fx: Fx
  var tot: Fx
  var regs: List[Tk]
  var disp: List[int]
  var binding: List[int]
  var encoders_opened: int
  var encoders_ended: int
  var draws_emitted: int
  var pipeline_binds_total: int
  var batch_encoded: int
  var batch_binds: int
  var batch_visible: List[bool]
  var legal: bool

  action init = all {
    act' = initialAct,
    status' = 0,
    st' = closedS,
    fx' = noFx,
    tot' = noFx,
    regs' = [tk0, tk0, tk0, tk0, tk0],
    disp' = [0, 0],
    binding' = [0, 0, 0, 0],
    encoders_opened' = 0,
    encoders_ended' = 0,
    draws_emitted' = 0,
    pipeline_binds_total' = 0,
    batch_encoded' = 0,
    batch_binds' = 0,
    batch_visible' = noVis,
    legal' = true,
  }

  action advance(a: Input): bool = {
    val tk = regs.nth(a.reg)
    val boundCmd = if (tk.s >= 0 and tk.s < 4 and tk == regs.nth(tk.s)) binding.nth(tk.s) else 0
    val active = boundCmd > 0
    val cIdx = if (active) boundCmd - 1 else 0
    val curDisp = disp.nth(cIdx)
    val observe = active and (a.op == "poll" or a.op == "cancel")
    val seen = if (not(observe) or curDisp >= 2) curDisp
      else if (a.op == "cancel") (if (curDisp == 0) 4 else curDisp)
      else max2(curDisp, a.obs)
    val cmdObs = if (not(active) or seen == 4) 0 else seen

    val drawDisp = disp.nth(a.cmd_slot)
    val effFrameFail = if (a.frame_fail == 1) 1
      else if (a.frame_fail == 2) 2
      else if (drawDisp != 0) 5
      else a.frame_fail

    val r = if (a.op == "open") stepOpen(st, a.init_fail)
      else if (a.op == "destroy") stepDestroy(st)
      else if (a.op == "acquire") stepAcquire(st, a.acq_path, a.acq_fail)
      else if (a.op == "cancel") stepCancel(st, tk, cmdObs)
      else if (a.op == "poll") stepPoll(st, tk, cmdObs)
      else if (a.op == "draw_batch") stepDrawBatch(st, regs, effFrameFail, a.enc_fail, a.tw, a.th, a.layers)
      else stepDrawSingle(st, regs, effFrameFail, a.enc_fail, a.tw, a.th, a.layers.nth(0))

    val nextRegs = if (a.op == "acquire" and r.st == 0)
      regs.replaceAt(4, regs.nth(r.idx)).replaceAt(r.idx, r.tk) else regs

    val nextBinding = if (r.fx.cr == 1) binding.replaceAt(tk.s, 0)
      else if (r.encoded > 0) 0.to(3).fold(binding, (b, i) =>
        if (r.visSlots.contains(i)) b.replaceAt(i, a.cmd_slot + 1) else b)
      else binding

    val dispAfterObs = if (observe) disp.replaceAt(cIdx, seen) else disp
    val nextDisp = 0.to(1).fold(dispAfterObs, (d, c) =>
      if (0.to(3).forall(i => nextBinding.nth(i) != c + 1)) d.replaceAt(c, 0) else d)

    all {
      act' = a,
      status' = r.st,
      st' = r.s,
      fx' = r.fx,
      tot' = addFx(tot, r.fx),
      regs' = nextRegs,
      disp' = nextDisp,
      binding' = nextBinding,
      encoders_opened' = encoders_opened + r.opened,
      encoders_ended' = encoders_ended + r.ended,
      draws_emitted' = draws_emitted + r.encoded,
      pipeline_binds_total' = pipeline_binds_total + r.binds,
      batch_encoded' = r.encoded,
      batch_binds' = r.binds,
      batch_visible' = r.vis,
      legal' = and {
        ((a.op == "draw_batch" or a.op == "draw_single") and r.encoded == 0) implies
          (r.s == st and r.fx == noFx and r.binds == 0 and r.vis == noVis),
        (r.encoded > 0) implies (
          r.st == 0 and r.opened == 1 and r.ended == 1 and r.fx.ca == r.encoded and r.fx.sub == 0 and
          r.binds >= 1 and r.binds <= r.encoded and
          0.to(3).forall(i =>
            if (r.visSlots.contains(i)) (st.sl.nth(i).ph == 1 and r.s.sl.nth(i).ph == 2)
            else r.s.sl.nth(i) == st.sl.nth(i))
        ),
        (r.fx.sub == 1) implies (st.sl.nth(tk.s).ph == 2 and cmdObs > 0),
        (r.fx.cr == 1) implies (active and (seen == 4 or seen == 2 or seen == 3)),
        (r.st != 0 and r.st != 21 and r.st != 22) implies
          (r.s.sl == st.sl and r.s.owner == st.owner and r.fx.ia == r.fx.ir and r.fx.ma == r.fx.mr),
        0.to(3).forall(i => r.s.owner != st.owner or r.s.sl.nth(i).gen >= st.sl.nth(i).gen),
      }
    }
  }

  // ---- safety invariant -----------------------------------------------------------------
  val live = 0.to(3).filter(i => st.sl.nth(i).ph != 0)
  val held = live.filter(i => st.sl.nth(i).ph >= 2)

  val wf: bool = and {
    st.owner <= st.last,
    st.cap >= 0, st.cap <= 4,
    (st.owner == 0) implies (st.cap == 0 and live.size() == 0),
    (st.owner != 0) implies (st.cap == 4),
    0.to(3).forall(i =>
      (i < st.cap or st.sl.nth(i) == vac) and
      (if (live.contains(i)) (st.owner > 0 and st.sl.nth(i).gen > 0 and Set(1, 2).contains(st.sl.nth(i).path) and
        regs.nth(i) == { o: st.owner, g: st.sl.nth(i).gen, s: i })
       else st.sl.nth(i).path == 0) and
      (if (held.contains(i)) Set(1, 2).contains(binding.nth(i)) else binding.nth(i) == 0)
    ),
    0.to(1).forall(c =>
      0.to(4).contains(disp.nth(c)) and
      (0.to(3).forall(i => binding.nth(i) != c + 1) implies disp.nth(c) == 0)
    ),
  }

  val balanced: bool = and {
    tot.pa - tot.pr == 5 * b2i(st.owner != 0),
    tot.ia - tot.ir == live.size(),
    tot.ma - tot.mr == live.size(),
    tot.ca - tot.cr == held.size(),
    tot.epoch >= 0,
  }

  val safe: bool = and {
    legal,
    wf,
    balanced,
    encoders_opened == encoders_ended,
    draws_emitted == tot.ca,
    tot.sub <= tot.ca,
    pipeline_binds_total <= draws_emitted,
    (draws_emitted > 0) implies (pipeline_binds_total >= 1),
  }

  // ---- helpers for directed tests & random step -----------------------------------------
  pure def mkLayer(reg: int, alpha: int, clip: Rect): LayerAct =
    { ...defaultLayer, reg: reg, alpha: alpha, clip: clip }

  pure def mkVis(reg: int, alpha: int, ori: int): LayerAct =
    { ...defaultLayer, reg: reg, alpha: alpha, orient: ori }

  pure def mkHid(reg: int, alpha: int, ori: int): LayerAct =
    { ...defaultLayer, reg: reg, alpha: alpha, clip: blank, orient: ori }

  pure val actOpen: Input = { ...initialAct, op: "open" }
  pure val actDestroy: Input = { ...initialAct, op: "destroy" }
  pure def actAcq(path: int): Input = { ...initialAct, op: "acquire", acq_path: path }
  pure def actCancel(reg: int): Input = { ...initialAct, op: "cancel", reg: reg }
  pure def actPoll(reg: int, obs: int): Input = { ...initialAct, op: "poll", reg: reg, obs: obs }
  pure def actBatch(cmd: int, ls: List[LayerAct]): Input =
    { ...initialAct, op: "draw_batch", cmd_slot: cmd, layers: ls }
  pure def actSingle(cmd: int, l: LayerAct): Input =
    { ...initialAct, op: "draw_single", cmd_slot: cmd, layers: [l] }

  // ---- guided random exploration --------------------------------------------------------
  action step = {
    nondet k = 0.to(39).oneOf()
    nondet r0 = 0.to(3).oneOf()
    nondet r1 = 0.to(3).oneOf()
    nondet r2 = 0.to(3).oneOf()
    nondet cmd = 0.to(1).oneOf()
    nondet path = Set(1, 2).oneOf()
    nondet obs = 0.to(3).oneOf()
    nondet a0 = 0.to(1).oneOf()
    nondet a1 = 0.to(1).oneOf()
    nondet ori = 0.to(7).oneOf()
    nondet flt = 0.to(7).oneOf()

    val boundSlots = 0.to(3).filter(i => st.sl.nth(i).ph == 2)
    val heldSlots = 0.to(3).filter(i => st.sl.nth(i).ph >= 2)

    // Ordered distinct ready slots when available for multi-layer batches
    val s0 = if (st.sl.nth(0).ph == 1) [0] else []
    val s1 = if (st.sl.nth(1).ph == 1) s0.append(1) else s0
    val s2 = if (st.sl.nth(2).ph == 1) s1.append(2) else s1
    val readyList = if (st.sl.nth(3).ph == 1) s2.append(3) else s2
    val rc = readyList.length()

    val a =
      if (st.owner == 0) {
        if (k < 28) { ...actOpen, init_fail: if (k < 4) (if (flt == 0) 3 else flt) else 0 }
        else if (k < 32) actDestroy
        else if (k < 36) actBatch(0, [mkVis(0, 0, ori)])
        else actAcq(path)
      }
      else if (k == 0) actDestroy
      else if (k == 1) actOpen
      else if (k <= 4 and rc < 4) {
        ...actAcq(path), acq_fail: if (k == 4) (1 + flt % 5) else 0
      }
      else if (k == 5 and rc == 4) actAcq(path)
      // Multi-layer visible batch (2, 3, or 4 layers) with same or mixed alpha
      else if (k >= 6 and k <= 12 and rc >= 2) {
        val ls = if (rc >= 4 and k == 6) [mkVis(readyList.nth(0), a0, ori), mkVis(readyList.nth(1), a0, ori), mkVis(readyList.nth(2), a1, ori), mkVis(readyList.nth(3), a1, ori)]
          else if (rc >= 3 and k <= 9) [mkVis(readyList.nth(0), a0, ori), mkVis(readyList.nth(1), a0, ori), mkVis(readyList.nth(2), a1, ori)]
          else [mkVis(readyList.nth(0), a0, ori), mkVis(readyList.nth(1), if (k == 10) a0 else a1, ori)]
        actBatch(cmd, ls)
      }
      // Mixed visible + hidden batch (including S(vis), P(hid), S(vis) pipeline elision)
      else if (k >= 13 and k <= 16 and rc >= 2) {
        val ls = if (rc >= 3) [mkVis(readyList.nth(0), 0, ori), mkHid(readyList.nth(1), 1, ori), mkVis(readyList.nth(2), 0, ori)]
          else [mkVis(readyList.nth(0), a0, ori), mkHid(readyList.nth(1), a1, ori)]
        actBatch(cmd, ls)
      }
      // All-hidden batch (sometimes with armed encoder fault)
      else if (k >= 17 and k <= 18 and rc >= 1) {
        val ls = if (rc >= 2) [mkHid(readyList.nth(0), 0, ori), mkHid(readyList.nth(1), 1, ori)]
          else [mkHid(readyList.nth(0), 0, ori)]
        { ...actBatch(cmd, ls), enc_fail: if (k == 18) 2 else 0 }
      }
      // Single draw (visible, hidden, or rejected)
      else if (k >= 19 and k <= 20 and rc >= 1) {
        actSingle(cmd, if (k == 19) mkVis(readyList.nth(0), a0, ori) else mkHid(readyList.nth(0), a1, ori))
      }
      // Rejection suite: count, frame, target extent, duplicate (incl hidden), later-layer faults, encoder rollback
      else if (k == 21) actBatch(cmd, [])
      else if (k == 22) actBatch(cmd, [mkVis(0, 0, ori), mkVis(1, 0, ori), mkVis(2, 0, ori), mkVis(3, 0, ori), mkVis(0, 0, ori)])
      else if (k == 23 and rc >= 1) {
        val ff = if (flt == 0) 1 else if (flt == 1) 2 else if (flt == 2) 3 else 5
        { ...actBatch(cmd, [mkVis(readyList.nth(0), 0, ori)]), frame_fail: ff }
      }
      else if (k == 24 and rc >= 1) {
        { ...actBatch(cmd, [mkVis(readyList.nth(0), 0, ori)]), tw: 16385 }
      }
      else if (k == 25 and rc >= 1) {
        actBatch(cmd, [mkHid(readyList.nth(0), 0, ori), mkVis(readyList.nth(0), 1, ori)])
      }
      else if (k == 26 and rc >= 2) {
        val bad = if (flt == 0) { ...mkVis(readyList.nth(1), 2, ori) }
          else if (flt == 1) { ...mkVis(readyList.nth(1), 0, ori), orient: 8 }
          else if (flt == 2) { ...mkVis(readyList.nth(1), 0, ori), dest: blank }
          else if (flt == 3) { ...mkVis(readyList.nth(1), 0, ori), dest: { x: MAXI, y: 0, w: 1, h: 1 } }
          else if (flt == 4) { ...mkVis(readyList.nth(1), 0, ori), src_fail: 2 }
          else if (flt == 5) { ...mkVis(readyList.nth(1), 0, ori), src_fail: 3 }
          else if (flt == 6) { ...mkVis(readyList.nth(1), 0, ori), owner_off: 1 }
          else { ...mkVis(readyList.nth(1), 0, ori), gen_mode: 2 }
        actBatch(cmd, [mkVis(readyList.nth(0), 0, ori), bad])
      }
      else if (k == 27 and rc >= 1) {
        val ef = if (flt % 3 == 0) 1 else if (flt % 3 == 1) 2 else 3
        { ...actBatch(cmd, [mkVis(readyList.nth(0), 0, ori)]), enc_fail: ef }
      }
      // Stale register 4 draw
      else if (k == 28) actBatch(cmd, [mkVis(4, 0, ori)])
      // Cancel (precommit discard on bound, sibling cancel on disp==4, ready cancel, or rejected)
      else if (k >= 29 and k <= 32) {
        if (boundSlots.size() > 0 and k <= 30) actCancel(if (st.sl.nth(r0).ph == 2) r0 else r1)
        else actCancel(r0)
      }
      // Poll (pending, completed, error, or on discarded command)
      else if (k >= 33 and k <= 38) {
        if (heldSlots.size() > 0) {
          val pickSlot = if (st.sl.nth(r0).ph >= 2) r0
            else if (st.sl.nth(r1).ph >= 2) r1
            else if (st.sl.nth(r2).ph >= 2) r2
            else if (st.sl.nth(0).ph >= 2) 0
            else if (st.sl.nth(1).ph >= 2) 1
            else if (st.sl.nth(2).ph >= 2) 2
            else 3
          val pObs = if (k == 33) 1 else if (k == 34) 3 else if (k <= 37) 2 else obs
          actPoll(pickSlot, pObs)
        } else actAcq(path)
      }
      else {
        // Default: fill slots or redraw onto potentially discarded command slot
        if (rc < 3 and live.size() < 4) actAcq(path)
        else if (rc >= 1) actBatch(cmd, [mkVis(readyList.nth(0), a0, ori)])
        else actDestroy
      }

    advance(a)
  }

  // ---- 5 named directed Quint tests (design.md §5.3) ------------------------------------

  // 1. 4-layer batch (S,S,P,P -> 1 encoder, 2 binds, 4 draws), submit, pending poll,
  //    busy destroy & submitted cancel rejections, completion, reverse poll (3..0), destroy Ok.
  run batchHappyAndReverseRetireTest =
    init.expect(safe)
      .then(advance(actOpen)).expect(safe and status == 0 and st.owner == 1)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 0, full), mkLayer(2, 1, full), mkLayer(3, 1, full)])))
        .expect(safe and status == 0 and batch_encoded == 4 and batch_binds == 2 and
                encoders_opened == 1 and encoders_ended == 1 and draws_emitted == 4 and
                pipeline_binds_total == 2 and batch_visible == [true, true, true, true] and
                binding == [1, 1, 1, 1])
      .then(advance(actPoll(0, 1))).expect(safe and status == 21 and fx.sub == 1 and disp.nth(0) == 1)
      .then(advance(actPoll(0, 1))).expect(safe and status == 21 and fx == noFx)
      .then(advance(actDestroy)).expect(safe and status == 3)
      .then(advance(actCancel(1))).expect(safe and status == 18)
      .then(advance(actPoll(3, 2))).expect(safe and status == 0 and fx.sub == 1 and fx.cr == 1 and st.sl.nth(3).ph == 0)
      .then(advance(actPoll(2, 2))).expect(safe and status == 0 and fx.sub == 1 and fx.cr == 1 and st.sl.nth(2).ph == 0)
      .then(advance(actPoll(1, 2))).expect(safe and status == 0 and fx.sub == 1 and fx.cr == 1 and st.sl.nth(1).ph == 0)
      .then(advance(actPoll(0, 2))).expect(safe and status == 0 and fx.sub == 0 and fx.cr == 1 and st.sl.nth(0).ph == 0 and disp.nth(0) == 0)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0 and tot.ca == tot.cr)

  // 2. 3-layer [S(vis), P(hid), S(vis)] (1 encoder, 1 bind, 2 draws, hidden stays Ready),
  //    all-hidden batch with armed encoder fault (Ok, 0 encoders), Ready cancel of hidden slot
  //    while visible slots are In_Flight, completion of visible slots.
  run batchMixedHiddenAndCoalesceTest =
    init.expect(safe)
      .then(advance(actOpen)).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, blank), mkLayer(2, 0, full)])))
        .expect(safe and status == 0 and batch_encoded == 2 and batch_binds == 1 and
                encoders_opened == 1 and draws_emitted == 2 and pipeline_binds_total == 1 and
                batch_visible == [true, false, true, false] and
                st.sl.nth(0).ph == 2 and st.sl.nth(1).ph == 1 and st.sl.nth(2).ph == 2)
      .then(advance({ ...actBatch(1, [mkLayer(1, 1, blank)]), enc_fail: 2 }))
        .expect(safe and status == 0 and batch_encoded == 0 and batch_binds == 0 and
                encoders_opened == 1 and st.sl.nth(1).ph == 1)
      .then(advance(actPoll(0, 1))).expect(safe and status == 21 and st.sl.nth(0).ph == 3)
      .then(advance(actPoll(2, 1))).expect(safe and status == 21 and st.sl.nth(2).ph == 3)
      .then(advance(actCancel(1))).expect(safe and status == 0 and fx.cr == 0 and st.sl.nth(1).ph == 0)
      .then(advance(actPoll(0, 2))).expect(safe and status == 0 and st.sl.nth(0).ph == 0)
      .then(advance(actPoll(2, 2))).expect(safe and status == 0 and st.sl.nth(2).ph == 0)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0)

  // 3. 3-layer batch onto command 0 (NotEnqueued), definitive discard (cancel slot 2 moves
  //    disp[0] 0 -> 4), poll on sibling slot 1 returns Pending with tot.sub == 0, draw_batch
  //    and draw_single on command 0 return Phase, reverse cancel siblings (1 -> 0) resets
  //    disp[0] -> 0, clean destroy.
  run batchPrecommitDiscardTest =
    init.expect(safe)
      .then(advance(actOpen)).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 0, full), mkLayer(2, 1, full)])))
        .expect(safe and status == 0 and batch_encoded == 3 and disp.nth(0) == 0)
      .then(advance(actCancel(2))).expect(safe and status == 0 and disp.nth(0) == 4 and fx.cr == 1)
      .then(advance(actPoll(1, 2))).expect(safe and status == 21 and disp.nth(0) == 4 and tot.sub == 0)
      .then(advance(actBatch(0, [mkLayer(3, 0, full)]))).expect(safe and status == 18 and encoders_opened == 1)
      .then(advance(actSingle(0, mkLayer(3, 0, full)))).expect(safe and status == 18 and encoders_opened == 1)
      .then(advance(actCancel(1))).expect(safe and status == 0 and disp.nth(0) == 4 and fx.cr == 1)
      .then(advance(actCancel(0))).expect(safe and status == 0 and disp.nth(0) == 0 and fx.cr == 1)
      .then(advance(actCancel(3))).expect(safe and status == 0 and fx.cr == 0)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0)

  // 4. Count 0 and 5, frame faults (Input, Device, Phase, Target), target extent,
  //    duplicate ticket (incl hidden duplicate), invalid later layer (alpha, orient,
  //    dimensions, overflow, source alias, foreign source, stale, foreign owner),
  //    pass/encoder fail (Encoding, 0/0 encoders), foreign encoder (Device, 1/1 encoders, 0 draws),
  //    verifying tickets stay Ready and retry succeeds.
  run batchRejectionsAndEncoderRollbackTest =
    init.expect(safe)
      .then(advance(actOpen)).expect(safe and status == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actBatch(0, []))).expect(safe and status == 4)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 0, full), mkLayer(0, 0, full), mkLayer(1, 0, full), mkLayer(0, 0, full)])))
        .expect(safe and status == 4)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full)]), frame_fail: 1 })).expect(safe and status == 4)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full)]), frame_fail: 2 })).expect(safe and status == 14)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full)]), frame_fail: 5 })).expect(safe and status == 18)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full)]), frame_fail: 3 })).expect(safe and status == 19)
      .then(advance({ ...actBatch(0, [mkLayer(0, 2, full)]), tw: 16385 })).expect(safe and status == 19)
      .then(advance(actBatch(0, [mkLayer(0, 0, blank), mkLayer(0, 1, full)]))).expect(safe and status == 17)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 2, full)]))).expect(safe and status == 4)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), orient: 8 }]))).expect(safe and status == 4)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), dest: blank }]))).expect(safe and status == 6)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), dest: { x: MAXI, y: 0, w: 1, h: 1 } }]))).expect(safe and status == 8)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), src_fail: 3 }]))).expect(safe and status == 19)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), src_fail: 2 }]))).expect(safe and status == 14)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), gen_mode: 2 }]))).expect(safe and status == 16)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), { ...mkLayer(1, 0, full), owner_off: 1 }]))).expect(safe and status == 1)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, full)]), enc_fail: 1 }))
        .expect(safe and status == 20 and encoders_opened == 0 and encoders_ended == 0 and draws_emitted == 0)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, full)]), enc_fail: 2 }))
        .expect(safe and status == 20 and encoders_opened == 0 and encoders_ended == 0 and draws_emitted == 0)
      .then(advance({ ...actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, full)]), enc_fail: 3 }))
        .expect(safe and status == 14 and encoders_opened == 1 and encoders_ended == 1 and draws_emitted == 0)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, full)])))
        .expect(safe and status == 0 and batch_encoded == 2 and encoders_opened == 2 and draws_emitted == 2)
      .then(advance(actPoll(0, 2))).expect(safe and status == 0)
      .then(advance(actPoll(1, 2))).expect(safe and status == 0)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0)

  // 5. 2-layer batch observing Error (GPU_Error terminal retirement on both, submit edge once each),
  //    slot reuse at gen 2, stale gen 1 rejected inside mixed batch (Stale), valid retry,
  //    destroy, reopen (epoch 2), old-epoch ticket rejected with Owner.
  run batchCompletionErrorAndStaleReuseTest =
    init.expect(safe)
      .then(advance(actOpen)).expect(safe and status == 0 and st.owner == 1)
      .then(advance(actAcq(1))).expect(safe and status == 0)
      .then(advance(actAcq(2))).expect(safe and status == 0)
      .then(advance(actBatch(0, [mkLayer(0, 0, full), mkLayer(1, 1, full)])))
        .expect(safe and status == 0 and batch_encoded == 2)
      .then(advance(actPoll(0, 3))).expect(safe and status == 22 and fx.sub == 1 and fx.cr == 1 and st.sl.nth(0).ph == 0)
      .then(advance(actPoll(1, 3))).expect(safe and status == 22 and fx.sub == 1 and fx.cr == 1 and st.sl.nth(1).ph == 0 and disp.nth(0) == 0)
      .then(advance(actAcq(1))).expect(safe and status == 0 and st.sl.nth(0).gen == 2 and regs.nth(4).g == 1)
      .then(advance(actAcq(2))).expect(safe and status == 0 and st.sl.nth(1).gen == 2)
      .then(advance(actBatch(1, [mkLayer(0, 0, full), mkLayer(4, 1, full)])))
        .expect(safe and status == 16 and st.sl.nth(0).ph == 1 and st.sl.nth(1).ph == 1)
      .then(advance(actBatch(1, [mkLayer(0, 0, full), mkLayer(1, 0, full)])))
        .expect(safe and status == 0 and batch_encoded == 2 and batch_binds == 1)
      .then(advance(actPoll(1, 2))).expect(safe and status == 0)
      .then(advance(actPoll(0, 2))).expect(safe and status == 0)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0)
      .then(advance(actOpen)).expect(safe and status == 0 and st.owner == 2)
      .then(advance(actBatch(0, [mkLayer(0, 0, full)]))).expect(safe and status == 1)
      .then(advance(actDestroy)).expect(safe and status == 0 and st.owner == 0)
}
