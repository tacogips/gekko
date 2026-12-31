// Finite model of the painter lifecycle of Gekko scene_paint (scene_paint/design.md,
// "Proof correspondence and replay"). The Odin replay (scene_paint/replay/main.odin) drives the
// REAL init, draw, capture, release and destroy from the explicit action inputs in `op` and
// `args` alone, plays a fixture frame owner (submit, abandon, drain), observes production state
// and effect counters independently and compares every expected column on every row, including
// the first. Expected results (res, hits, misses and the state columns) are never inputs.
//
// ---- exact commands (check.py adapts these; run from the repository root) ---------------------
//   typecheck : bin/raven quint check scene_paint/painter.qnt        (or `quint typecheck`)
//   directed  : quint test scene_paint/painter.qnt --backend rust --seed 12345 --max-samples 1 \
//                 --out-itf <dir>/{test}.itf.json          (one ITF file per name below)
//   random    : quint run scene_paint/painter.qnt --backend rust --invariant safe \
//                 --max-samples 100 --n-traces 100 --max-steps 60 --seed 12345 \
//                 --out-itf <dir>/trace_{seq}.itf.json
//   replay    : odin build scene_paint/replay -define:SCENE_PAINT_TEST_HOOKS=true -vet \
//                 -out:<exe> ;  <exe> TRACE.itf.json ...   (negative mode: <exe> --negative F...)
//
// ---- directed run names (every name must yield one ITF trace) ---------------------------------
//   failedAndDoubleInitTest, emptyAndAtLimitTest, staleEqualityAndMaxGenerationTest,
//   resizeFailureThenRetryTest, modeConflictTest, abandonThenReuseTest,
//   twoSubmissionsThenDrainTest, coldFailuresThenOppositeModeTest,
//   outputHeldAcrossDestroyAndReinitTest, captureLimitsTest, warmCaptureFaultsTest,
//   warmDrawFaultsTest, endsLiveWithOutputTest, endsWithPendingDrawTest
//
// ---- required coverage (op, res) pairs across the directed set -----------------------------------
//   paint_init        None Already_Initialized Bad_Input Capacity
//   paint_init_fault  Allocation
//   draw              None Not_Ready Bad_Input Stale Capacity
//   draw_fault        Metal                  (sites 1 bind, 2 upload, 3 encode)
//   capture           None Not_Ready Bad_Input Stale Capacity
//   capture_fault     Metal GPU              (sites 1 renderer, 2 pipeline, 3 upload, 4 target,
//                                             5 buffer, 6 command, 7 encode, 8 blit, 9 completion)
//   submit abandon drain destroy release     None
//
// ---- representation notes ------------------------------------------------------------------------
//   * Generation is the symbol 0..4. Symbols 1..3 are the u64 values 1..3 and symbol 4 is
//     max(u64). The replay maps symbols to concrete u64 values and maps the observed u64 back, so
//     no generation ever narrows through a signed integer. The full u64 range is also exercised
//     by the Odin oracle tests against Lean.
//   * Capacity codes: -1 negative, 0..3 literal, 99 means max(int) (checked-overflow Capacity).
//   * Extent ids z 1..3 are the logical sizes (8x6, 12x9, 20x10); z 4 is 4097x16380 and exists only
//     for capture, where scale 1 exceeds the 256 MiB staging limit (Capacity) and scale 2 leaves
//     the axis range (Bad_Input). Pixels are logical * scale for scale 1 or 2 (exact).
//   * Label sets l 0..4: [], [A], [A,B], [B,A,B], [A14] where A is "Ab"@12, B is "TOKYO" in
//     Japanese@12, A14 is "Ab"@14. A key identity is label*10 + effective scale.
//   * f is the number of surviving full-viewport fills. Readback and staging for z <= 3 have the
//     aligned pitch 256, so staging = 256 * pixel height.
//   * hits and misses are per step (lookups at the actual cache sites, including staged hits and
//     the work done before a failure), zero for every other operation.
//   * `p` keeps the previous state as a witness for the transition properties in `safe`; the
//     replay does not compare it.
//   * Capture waits internally and never touches pending, inflight, submitted, abandoned or retired.
module scene_paint {
  type Out = { held: int, w: int, h: int, stride: int, fmt: int }
  type St = {
    live: int, mode: str, mq: int, ml: int, gen: int, pw: int, ph: int, ukeys: List[int],
    tw: int, th: int, blen: int, outs: List[Out],
    pending: int, inflight: int, submitted: int, abandoned: int, retired: int
  }
  type Scan = { ukeys: List[int], staged: List[int], hits: int, misses: int, stop: bool }

  var op: str
  var args: List[int]
  var res: str
  var live: int
  var mode: str
  var mq: int
  var ml: int
  var gen: int
  var pw: int
  var ph: int
  var ukeys: List[int]
  var tw: int
  var th: int
  var blen: int
  var outs: List[Out]
  var pending: int
  var inflight: int
  var submitted: int
  var abandoned: int
  var retired: int
  var hits: int
  var misses: int
  var p: St

  val emptyOut: Out = { held: 0, w: 0, h: 0, stride: 0, fmt: 0 }
  val noOuts: List[Out] = [emptyOut, emptyOut]
  val zeroSt: St = {
    live: 0, mode: "Unbound", mq: 0, ml: 0, gen: 0, pw: 0, ph: 0, ukeys: List(),
    tw: 0, th: 0, blen: 0, outs: noOuts,
    pending: 0, inflight: 0, submitted: 0, abandoned: 0, retired: 0
  }

  val cur: St = {
    live: live, mode: mode, mq: mq, ml: ml, gen: gen, pw: pw, ph: ph, ukeys: ukeys,
    tw: tw, th: th, blen: blen, outs: outs,
    pending: pending, inflight: inflight, submitted: submitted, abandoned: abandoned,
    retired: retired
  }

  // ---- pure helpers -----------------------------------------------------------------------------

  pure def has(l: List[int], k: int): bool = l.indices().exists(i => l.nth(i) == k)

  pure def labelsOf(l: int): List[int] =
    if (l == 0) List()
    else if (l == 1) List(1)
    else if (l == 2) List(1, 2)
    else if (l == 3) List(2, 1, 2)
    else List(3)

  pure def logicalW(z: int): int =
    if (z == 1) 8 else if (z == 2) 12 else if (z == 3) 20 else 4097

  pure def logicalH(z: int): int =
    if (z == 1) 6 else if (z == 2) 9 else if (z == 3) 10 else 16380

  // One lookup. failAt > 0 fails the failAt-th miss (an upload failure): that miss is counted and
  // nothing after it runs.
  pure def stepScan(acc: Scan, k: int, failAt: int): Scan =
    if (acc.stop) acc
    else if (has(acc.ukeys, k) or has(acc.staged, k)) { ...acc, hits: acc.hits + 1 }
    else if (failAt != 0 and acc.misses + 1 == failAt) { ...acc, misses: acc.misses + 1, stop: true }
    else { ...acc, misses: acc.misses + 1, staged: acc.staged.append(k) }

  pure def scan(active: List[int], labels: List[int], s: int, failAt: int): Scan =
    labels.foldl(
      { ukeys: active, staged: List(), hits: 0, misses: 0, stop: false },
      (acc, l) => stepScan(acc, l * 10 + s, failAt)
    )

  // The unique keys of one call in first-use order.
  pure def uniq(labels: List[int], s: int): List[int] =
    labels.foldl(List(), (acc, l) => if (has(acc, l * 10 + s)) acc else acc.append(l * 10 + s))

  // Ordered admission shared by draw and capture (design.md table, rows 1 to 5 as modelled).
  pure def admit(c: St, want: str, g: int, z: int, s: int, l: int, f: int): str =
    if (c.live == 0) "Not_Ready"
    else if (c.mode != "Unbound" and c.mode != want) "Not_Ready"
    else if (g == 0) "Bad_Input"
    else if (g < c.gen) "Stale"
    else if (want == "Capture" and z == 4 and s == 2) "Bad_Input"
    else if (want == "Capture" and z == 4) "Capacity"
    else if (labelsOf(l).length() > c.ml) "Capacity"
    else if (f > c.mq) "Capacity"
    else "None"

  // ---- the single recording action --------------------------------------------------------------

  action emit(o: str, ar: List[int], r: str, n: St, h: int, m: int): bool = all {
    op' = o, args' = ar, res' = r,
    live' = n.live, mode' = n.mode, mq' = n.mq, ml' = n.ml, gen' = n.gen, pw' = n.pw, ph' = n.ph,
    ukeys' = n.ukeys, tw' = n.tw, th' = n.th, blen' = n.blen, outs' = n.outs,
    pending' = n.pending, inflight' = n.inflight, submitted' = n.submitted,
    abandoned' = n.abandoned, retired' = n.retired,
    hits' = h, misses' = m, p' = cur
  }

  action init: bool = all {
    op' = "init", args' = List(), res' = "None",
    live' = 0, mode' = "Unbound", mq' = 0, ml' = 0, gen' = 0, pw' = 0, ph' = 0, ukeys' = List(),
    tw' = 0, th' = 0, blen' = 0, outs' = noOuts,
    pending' = 0, inflight' = 0, submitted' = 0, abandoned' = 0, retired' = 0,
    hits' = 0, misses' = 0, p' = zeroSt
  }

  // ---- painter lifecycle -------------------------------------------------------------------------

  pure def capCode(a: int): bool = a == -1 or (a >= 0 and a <= 3) or a == 99

  action doInit(a: int, b: int): bool = {
    val c = cur
    val r =
      if (c.live == 1) "Already_Initialized"
      else if (a < 0 or b < 0) "Bad_Input"
      else if (a == 99 or b == 99) "Capacity"
      else "None"
    all {
      capCode(a), capCode(b),
      if (r == "None") emit("paint_init", [a, b], r, { ...c, live: 1, mq: a, ml: b, mode: "Unbound" }, 0, 0)
      else emit("paint_init", [a, b], r, c, 0, 0)
    }
  }

  // An allocator failure during init. Only a fresh init reaches the allocation, so it needs
  // a dead painter and valid capacities.
  action doInitFault(a: int, b: int): bool = all {
    cur.live == 0, a >= 0, a <= 3, b >= 0, b <= 3,
    emit("paint_init_fault", [a, b], "Allocation", cur, 0, 0)
  }

  action doDestroy: bool = all {
    cur.pending == 0, cur.inflight == 0,
    emit("destroy", List(), "None",
      { ...cur, live: 0, mode: "Unbound", mq: 0, ml: 0, gen: 0, pw: 0, ph: 0, ukeys: List(),
        tw: 0, th: 0, blen: 0 }, 0, 0)
  }

  action doRelease(slot: int): bool = all {
    slot >= 0, slot <= 1,
    emit("release", [slot], "None", { ...cur, outs: cur.outs.replaceAt(slot, emptyOut) }, 0, 0)
  }

  // ---- fixture frame owner -------------------------------------------------------------------------

  action doSubmit: bool = all {
    cur.pending == 1,
    emit("submit", List(), "None",
      { ...cur, pending: 0, inflight: cur.inflight + 1, submitted: cur.submitted + 1 }, 0, 0)
  }

  action doAbandon: bool = all {
    cur.pending == 1,
    emit("abandon", List(), "None", { ...cur, pending: 0, abandoned: cur.abandoned + 1 }, 0, 0)
  }

  // Waits for and verifies every submitted command, then releases the owner records.
  action doDrain: bool = all {
    cur.pending == 0,
    emit("drain", List(), "None",
      { ...cur, inflight: 0, retired: cur.retired + cur.inflight }, 0, 0)
  }

  // ---- draw (borrowed frame) -----------------------------------------------------------------------
  // site: 0 none, 1 cold binding, 2 first sprite upload, 3 composite encoding.

  action drawImpl(o: str, g: int, z: int, s: int, l: int, f: int, site: int): bool = {
    val c = cur
    val a = admit(c, "Draw", g, z, s, l, f)
    val ok = a == "None"
    val cold = c.mode == "Unbound"
    val sc = scan(c.ukeys, labelsOf(l), s, if (site == 2) 1 else 0)
    all {
      g >= 0, g <= 4, z >= 1, z <= 3, s >= 1, s <= 2, l >= 0, l <= 4, f >= 0, f <= 3,
      site >= 0, site <= 3,
      c.pending == 0,
      // A fault is only enabled where production really reaches its site.
      (site != 0) implies (ok and (site != 1 or cold) and (site != 2 or sc.misses > 0)),
      if (not(ok)) emit(o, [g, z, s, l, f, site], a, c, 0, 0)
      else if (site == 1) emit(o, [g, z, s, l, f, site], "Metal", c, 0, 0)
      else if (site == 2 or site == 3) emit(o, [g, z, s, l, f, site], "Metal", c, sc.hits, sc.misses)
      else emit(o, [g, z, s, l, f, site], "None",
        { ...c, mode: "Draw", gen: g, pw: logicalW(z) * s, ph: logicalH(z) * s,
          ukeys: uniq(labelsOf(l), s), pending: 1 }, sc.hits, sc.misses)
    }
  }

  action doDraw(g: int, z: int, s: int, l: int, f: int): bool = drawImpl("draw", g, z, s, l, f, 0)

  action doDrawFault(g: int, z: int, s: int, l: int, f: int, site: int): bool = all {
    site >= 1, site <= 3,
    drawImpl("draw_fault", g, z, s, l, f, site)
  }

  // ---- capture (private target, completed owned pixels) ---------------------------------------------
  // site: 0 none, 1 renderer, 2 pipeline, 3 upload, 4 target, 5 buffer, 6 command, 7 encode,
  // 8 blit, 9 completion.

  action captureImpl(o: str, slot: int, g: int, z: int, s: int, l: int, f: int, site: int): bool = {
    val c = cur
    val a = admit(c, "Capture", g, z, s, l, f)
    val ok = a == "None"
    val cold = c.mode == "Unbound"
    val pxw = logicalW(z) * s
    val pxh = logicalH(z) * s
    val sc = scan(c.ukeys, labelsOf(l), s, if (site == 3) 1 else 0)
    val needT = c.tw != pxw or c.th != pxh
    val needB = c.blen < 256 * pxh
    val ar = [slot, g, z, s, l, f, site]
    all {
      slot >= 0, slot <= 1, c.outs.nth(slot).held == 0,
      g >= 0, g <= 4, z >= 1, z <= 4, s >= 1, s <= 2, l >= 0, l <= 4, f >= 0, f <= 3,
      site >= 0, site <= 9,
      (site != 0) implies (
        ok and ((site != 1 and site != 2) or cold) and (site != 3 or sc.misses > 0) and
        (site != 4 or needT) and (site != 5 or needB)
      ),
      if (not(ok)) emit(o, ar, a, c, 0, 0)
      else if (site == 1 or site == 2) emit(o, ar, "Metal", c, 0, 0)
      else if (site == 3) emit(o, ar, "Metal", c, sc.hits, sc.misses)
      else if (site == 9) emit(o, ar, "GPU", c, sc.hits, sc.misses)
      else if (site >= 4) emit(o, ar, "Metal", c, sc.hits, sc.misses)
      else emit(o, ar, "None",
        { ...c, mode: "Capture", gen: g, pw: pxw, ph: pxh, ukeys: uniq(labelsOf(l), s),
          tw: pxw, th: pxh, blen: (if (needB) 256 * pxh else c.blen),
          outs: c.outs.replaceAt(slot, { held: 1, w: pxw, h: pxh, stride: 4 * pxw, fmt: 1 }) },
        sc.hits, sc.misses)
    }
  }

  action doCapture(slot: int, g: int, z: int, s: int, l: int, f: int): bool =
    captureImpl("capture", slot, g, z, s, l, f, 0)

  action doCaptureFault(slot: int, g: int, z: int, s: int, l: int, f: int, site: int): bool = all {
    site >= 1, site <= 9,
    captureImpl("capture_fault", slot, g, z, s, l, f, site)
  }

  // ---- invariants -------------------------------------------------------------------------------------

  val isDrawOp: bool = op == "draw" or op == "draw_fault"
  val isCaptureOp: bool = op == "capture" or op == "capture_fault"

  val safe: bool = and {
    live == 0 or live == 1,
    mode == "Unbound" or mode == "Draw" or mode == "Capture",
    // No use before init or after destroy: a dead painter carries nothing.
    live == 0 implies (mode == "Unbound" and mq == 0 and ml == 0),
    // Unbound means nothing is published (also after any failed cold operation).
    mode == "Unbound" implies (
      gen == 0 and pw == 0 and ph == 0 and ukeys.length() == 0 and tw == 0 and th == 0 and blen == 0
    ),
    mode != "Unbound" implies (live == 1 and gen >= 1 and pw >= 1 and ph >= 1),
    mode == "Draw" implies (tw == 0 and th == 0 and blen == 0),
    mode == "Capture" implies (tw >= 1 and th >= 1 and blen >= 256 * th),
    ukeys.length() <= ml,
    outs.length() == 2,
    // Draw owner accounting.
    pending == 0 or pending == 1,
    pending == 1 implies (mode == "Draw" and live == 1),
    inflight >= 0, abandoned >= 0, retired >= 0,
    submitted == retired + inflight,
    // A rejected or failed step publishes nothing and changes no owner state.
    (res != "None") implies (
      live == p.live and mode == p.mode and mq == p.mq and ml == p.ml and gen == p.gen and
      pw == p.pw and ph == p.ph and ukeys == p.ukeys and tw == p.tw and th == p.th and
      blen == p.blen and outs == p.outs and pending == p.pending and inflight == p.inflight and
      submitted == p.submitted and abandoned == p.abandoned and retired == p.retired
    ),
    // Generations never regress within one lifetime.
    (live == 1 and p.live == 1) implies gen >= p.gen,
    // Use of a dead painter is Not_Ready and changes nothing.
    ((isDrawOp or isCaptureOp) and p.live == 0) implies (res == "Not_Ready" and live == 0),
    // Capture never touches the draw counters.
    isCaptureOp implies (
      pending == p.pending and inflight == p.inflight and submitted == p.submitted and
      abandoned == p.abandoned and retired == p.retired
    ),
    (not(isDrawOp or isCaptureOp)) implies (hits == 0 and misses == 0),
    // Outputs are independent of the painter: only a capture success or release changes them.
    (op != "capture" and op != "release") implies outs == p.outs,
    (op == "capture" and res == "None") implies (mode == "Capture" and gen >= p.gen),
    (op == "draw" and res == "None") implies (mode == "Draw" and pending == 1 and p.pending == 0),
    (op == "submit") implies (
      p.pending == 1 and pending == 0 and inflight == p.inflight + 1 and submitted == p.submitted + 1
    ),
    (op == "abandon") implies (
      p.pending == 1 and pending == 0 and abandoned == p.abandoned + 1 and gen == p.gen and
      ukeys == p.ukeys and submitted == p.submitted
    ),
    (op == "drain") implies (
      p.pending == 0 and inflight == 0 and retired == p.retired + p.inflight and
      submitted == p.submitted
    ),
    (op == "destroy") implies (p.pending == 0 and p.inflight == 0 and live == 0),
    (op == "destroy" or op == "paint_init" or op == "paint_init_fault") implies (pending == p.pending)
  }

  // ---- random relation -----------------------------------------------------------------------------------

  action stepInit = {
    nondet a = Set(-1, 0, 1, 2, 3, 99).oneOf()
    nondet b = Set(-1, 0, 1, 2, 3, 99).oneOf()
    doInit(a, b)
  }

  action stepInitFault = {
    nondet a = 0.to(3).oneOf()
    nondet b = 0.to(3).oneOf()
    doInitFault(a, b)
  }

  action stepDrawPick = {
    nondet g = 0.to(4).oneOf()
    nondet z = 1.to(3).oneOf()
    nondet s = 1.to(2).oneOf()
    nondet l = 0.to(4).oneOf()
    nondet f = 0.to(3).oneOf()
    doDraw(g, z, s, l, f)
  }

  action stepDrawFaultPick = {
    nondet g = 0.to(4).oneOf()
    nondet z = 1.to(3).oneOf()
    nondet s = 1.to(2).oneOf()
    nondet l = 0.to(4).oneOf()
    nondet f = 0.to(3).oneOf()
    nondet site = 1.to(3).oneOf()
    doDrawFault(g, z, s, l, f, site)
  }

  action stepCapturePick = {
    nondet slot = 0.to(1).oneOf()
    nondet g = 0.to(4).oneOf()
    nondet z = 1.to(4).oneOf()
    nondet s = 1.to(2).oneOf()
    nondet l = 0.to(4).oneOf()
    nondet f = 0.to(3).oneOf()
    doCapture(slot, g, z, s, l, f)
  }

  action stepCaptureFaultPick = {
    nondet slot = 0.to(1).oneOf()
    nondet g = 0.to(4).oneOf()
    nondet z = 1.to(4).oneOf()
    nondet s = 1.to(2).oneOf()
    nondet l = 0.to(4).oneOf()
    nondet f = 0.to(3).oneOf()
    nondet site = 1.to(9).oneOf()
    doCaptureFault(slot, g, z, s, l, f, site)
  }

  // Avoid exploring picks when every assignment would be disabled.
  action stepDraw = all { cur.pending == 0, stepDrawPick }
  action stepDrawFault = all { cur.pending == 0, cur.live == 1, cur.mode != "Capture", stepDrawFaultPick }
  action stepCapture = all { (cur.outs.nth(0).held == 0 or cur.outs.nth(1).held == 0), stepCapturePick }
  action stepCaptureFault = all { (cur.outs.nth(0).held == 0 or cur.outs.nth(1).held == 0), cur.live == 1, cur.mode != "Draw", stepCaptureFaultPick }

  action stepRelease = {
    nondet slot = 0.to(1).oneOf()
    doRelease(slot)
  }

  action step = any {
    stepInit, stepInitFault, stepDraw, stepDrawFault, stepCapture, stepCaptureFault,
    stepRelease, doSubmit, doAbandon, doDrain, doDestroy
  }

  // ---- directed witnesses (one named ITF trace each) --------------------------------------------------

  // Failed and double init, negative and overflowing capacities, allocation failure.
  run failedAndDoubleInitTest =
    init
      .then(doInitFault(1, 1)).expect(safe and res == "Allocation" and live == 0)
      .then(doInit(-1, 1)).expect(safe and res == "Bad_Input" and live == 0)
      .then(doInit(1, -1)).expect(safe and res == "Bad_Input" and live == 0)
      .then(doInit(99, 1)).expect(safe and res == "Capacity" and live == 0)
      .then(doInit(1, 99)).expect(safe and res == "Capacity" and live == 0)
      .then(doInit(-1, 99)).expect(safe and res == "Bad_Input" and live == 0)
      .then(doInit(1, 1)).expect(safe and res == "None" and live == 1 and mq == 1 and ml == 1)
      .then(doInit(2, 2)).expect(safe and res == "Already_Initialized" and mq == 1 and ml == 1)
      .then(doDestroy).expect(safe and live == 0 and mq == 0)
      .then(doInitFault(2, 2)).expect(safe and res == "Allocation" and live == 0)
      .then(doInit(2, 2)).expect(safe and res == "None" and mq == 2 and ml == 2)

  // Empty calls, exact capacity and one over, on both counts.
  run emptyAndAtLimitTest =
    init
      .then(doInit(0, 0)).expect(safe and live == 1 and mq == 0 and ml == 0)
      .then(doDraw(1, 1, 1, 0, 0)).expect(
        safe and res == "None" and mode == "Draw" and pending == 1 and ukeys.length() == 0 and
        gen == 1 and hits == 0 and misses == 0)
      .then(doAbandon).expect(safe and pending == 0 and abandoned == 1 and gen == 1)
      .then(doDraw(2, 1, 1, 1, 0)).expect(safe and res == "Capacity" and gen == 1 and pending == 0)
      .then(doDraw(2, 1, 1, 0, 1)).expect(safe and res == "Capacity" and gen == 1)
      .then(doDestroy).expect(safe and live == 0)
      .then(doInit(2, 3)).expect(safe and live == 1 and mq == 2 and ml == 3)
      .then(doDraw(1, 2, 2, 3, 2)).expect(
        safe and res == "None" and ukeys == [22, 12] and hits == 1 and misses == 2 and
        pw == 24 and ph == 18)
      .then(doSubmit).expect(safe and inflight == 1 and submitted == 1)
      .then(doDrain).expect(safe and inflight == 0 and retired == 1)
      .then(doDraw(1, 2, 2, 3, 3)).expect(safe and res == "Capacity" and ukeys == [22, 12])
      .then(doDraw(1, 2, 2, 3, 2)).expect(safe and res == "None" and hits == 3 and misses == 0)
      .then(doAbandon)

  // Stale after success, equality redraw, changed label with equal generation, max generation.
  run staleEqualityAndMaxGenerationTest =
    init
      .then(doInit(1, 3))
      .then(doDraw(2, 1, 1, 1, 1)).expect(safe and res == "None" and gen == 2 and ukeys == [11] and misses == 1)
      .then(doSubmit)
      .then(doDrain)
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and res == "Stale" and gen == 2 and ukeys == [11])
      .then(doDraw(0, 1, 1, 1, 1)).expect(safe and res == "Bad_Input" and gen == 2)
      .then(doDraw(2, 1, 1, 1, 1)).expect(safe and res == "None" and hits == 1 and misses == 0 and ukeys == [11])
      .then(doAbandon)
      .then(doDraw(2, 1, 1, 2, 1)).expect(safe and res == "None" and hits == 1 and misses == 1 and ukeys == [11, 21])
      .then(doAbandon)
      .then(doDraw(2, 1, 1, 4, 1)).expect(safe and res == "None" and ukeys == [31] and hits == 0 and misses == 1)
      .then(doAbandon)
      .then(doDraw(4, 1, 1, 4, 0)).expect(safe and res == "None" and gen == 4 and hits == 1)
      .then(doAbandon)
      .then(doDraw(3, 1, 1, 4, 0)).expect(safe and res == "Stale" and gen == 4)
      .then(doDraw(4, 1, 2, 4, 0)).expect(safe and res == "None" and gen == 4 and pw == 16 and ph == 12 and ukeys == [32])

  // Resize failure keeps the old size and its retry succeeds; buffer growth and shrink reuse.
  run resizeFailureThenRetryTest =
    init
      .then(doInit(1, 2))
      .then(doCapture(0, 1, 1, 1, 1, 1)).expect(
        safe and res == "None" and mode == "Capture" and tw == 8 and th == 6 and blen == 1536 and
        outs.nth(0).held == 1 and outs.nth(0).w == 8 and outs.nth(0).h == 6 and
        outs.nth(0).stride == 32 and outs.nth(0).fmt == 1 and misses == 1)
      .then(doCaptureFault(1, 1, 2, 1, 1, 1, 4)).expect(
        safe and res == "Metal" and tw == 8 and th == 6 and gen == 1 and outs.nth(1).held == 0)
      .then(doCapture(1, 1, 1, 1, 1, 1)).expect(
        safe and res == "None" and hits == 1 and misses == 0 and tw == 8 and outs.nth(1).held == 1)
      .then(doRelease(0)).expect(safe and outs.nth(0).held == 0 and outs.nth(1).held == 1)
      .then(doCapture(0, 2, 3, 1, 1, 1)).expect(
        safe and res == "None" and tw == 20 and th == 10 and blen == 2560 and gen == 2 and pw == 20)
      .then(doRelease(0))
      .then(doCapture(0, 2, 1, 1, 1, 1)).expect(
        safe and res == "None" and tw == 8 and th == 6 and blen == 2560 and pw == 8)

  // Mode conflicts in both directions.
  run modeConflictTest =
    init
      .then(doInit(1, 1))
      .then(doCapture(0, 1, 1, 1, 1, 0)).expect(safe and mode == "Capture")
      .then(doDraw(2, 1, 1, 1, 0)).expect(safe and res == "Not_Ready" and mode == "Capture" and gen == 1)
      .then(doDestroy)
      .then(doInit(1, 1))
      .then(doDraw(1, 1, 1, 1, 0)).expect(safe and mode == "Draw" and pending == 1)
      .then(doCapture(1, 1, 1, 1, 1, 0)).expect(safe and res == "Not_Ready" and mode == "Draw" and outs.nth(1).held == 0)
      .then(doAbandon)
      .then(doDestroy).expect(safe and live == 0 and outs.nth(0).held == 1)

  // An abandoned draw publishes its state; the next frame reuses the cache.
  run abandonThenReuseTest =
    init
      .then(doInit(1, 1))
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and pending == 1 and abandoned == 0 and misses == 1)
      .then(doAbandon).expect(safe and pending == 0 and abandoned == 1 and gen == 1 and ukeys == [11])
      .then(doDraw(2, 1, 1, 1, 1)).expect(safe and res == "None" and hits == 1 and misses == 0 and pending == 1)
      .then(doSubmit).expect(safe and submitted == 1 and inflight == 1)
      .then(doDrain).expect(safe and retired == 1 and inflight == 0 and abandoned == 1)

  // Two submissions stay outstanding until one drain verifies both.
  run twoSubmissionsThenDrainTest =
    init
      .then(doInit(1, 1))
      .then(doDraw(1, 1, 1, 1, 1))
      .then(doSubmit)
      .then(doDraw(2, 1, 2, 1, 0)).expect(safe and res == "None" and ukeys == [12] and misses == 1)
      .then(doSubmit).expect(safe and submitted == 2 and inflight == 2 and retired == 0)
      .then(doDrain).expect(safe and inflight == 0 and retired == 2 and submitted == 2)
      .then(doDestroy).expect(safe and live == 0)

  // Cold failures at every site leave Unbound; the opposite mode then succeeds.
  run coldFailuresThenOppositeModeTest =
    init
      .then(doInit(1, 2))
      .then(doDrawFault(1, 1, 1, 1, 1, 1)).expect(safe and res == "Metal" and mode == "Unbound" and gen == 0 and misses == 0)
      .then(doDrawFault(1, 1, 1, 1, 1, 2)).expect(safe and res == "Metal" and mode == "Unbound" and hits == 0 and misses == 1)
      .then(doDrawFault(1, 1, 1, 2, 1, 3)).expect(safe and res == "Metal" and mode == "Unbound" and ukeys.length() == 0 and misses == 2)
      .then(doCapture(0, 1, 1, 1, 1, 1)).expect(safe and res == "None" and mode == "Capture")
      .then(doDestroy)
      .then(doInit(1, 2))
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 1)).expect(safe and res == "Metal" and mode == "Unbound" and misses == 0)
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 2)).expect(safe and res == "Metal" and mode == "Unbound" and misses == 0)
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 3)).expect(safe and res == "Metal" and mode == "Unbound" and misses == 1)
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 4)).expect(safe and res == "Metal" and mode == "Unbound" and tw == 0)
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 5)).expect(safe and res == "Metal" and mode == "Unbound" and blen == 0)
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 6)).expect(safe and res == "Metal" and mode == "Unbound")
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 7)).expect(safe and res == "Metal" and mode == "Unbound")
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 8)).expect(safe and res == "Metal" and mode == "Unbound")
      .then(doCaptureFault(1, 1, 1, 1, 1, 1, 9)).expect(safe and res == "GPU" and mode == "Unbound" and gen == 0 and outs.nth(1).held == 0)
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and res == "None" and mode == "Draw" and outs.nth(0).held == 1)

  // Output held across destroy, double release, use after destroy, reinit restarts the stream.
  run outputHeldAcrossDestroyAndReinitTest =
    init
      .then(doInit(1, 1))
      .then(doCapture(0, 3, 1, 1, 1, 1)).expect(safe and outs.nth(0).held == 1 and gen == 3)
      .then(doDestroy).expect(safe and live == 0 and outs.nth(0).held == 1 and gen == 0)
      .then(doCapture(1, 1, 1, 1, 1, 1)).expect(safe and res == "Not_Ready" and live == 0 and outs.nth(1).held == 0)
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and res == "Not_Ready" and live == 0)
      .then(doInit(1, 1)).expect(safe and live == 1 and gen == 0)
      .then(doCapture(1, 1, 1, 1, 1, 1)).expect(safe and res == "None" and gen == 1 and outs.nth(1).held == 1)
      .then(doRelease(0)).expect(safe and outs.nth(0).held == 0 and outs.nth(1).held == 1)
      .then(doRelease(0)).expect(safe and res == "None" and outs.nth(0).held == 0)
      .then(doRelease(1)).expect(safe and outs.nth(1).held == 0)

  // Capture admission: zero and stale generation, extent capacity and range.
  run captureLimitsTest =
    init
      .then(doInit(1, 1))
      .then(doCapture(0, 0, 1, 1, 1, 1)).expect(safe and res == "Bad_Input" and mode == "Unbound" and outs.nth(0).held == 0)
      .then(doCapture(0, 1, 4, 1, 0, 0)).expect(safe and res == "Capacity" and mode == "Unbound")
      .then(doCapture(0, 1, 4, 2, 0, 0)).expect(safe and res == "Bad_Input" and mode == "Unbound")
      .then(doCapture(0, 1, 1, 1, 2, 0)).expect(safe and res == "Capacity")
      .then(doCapture(0, 1, 1, 1, 1, 2)).expect(safe and res == "Capacity")
      .then(doCapture(0, 4, 1, 1, 0, 0)).expect(safe and res == "None" and gen == 4 and ukeys.length() == 0)
      .then(doCapture(1, 3, 1, 1, 0, 0)).expect(safe and res == "Stale" and gen == 4)
      .then(doCapture(1, 0, 1, 1, 0, 0)).expect(safe and res == "Bad_Input" and gen == 4)
      .then(doCapture(1, 4, 1, 1, 0, 0)).expect(safe and res == "None" and outs.nth(1).held == 1)

  // Every warm capture failure site leaves the published state alone; success afterwards.
  run warmCaptureFaultsTest =
    init
      .then(doInit(2, 2))
      .then(doCapture(0, 1, 1, 1, 1, 1)).expect(safe and res == "None" and ukeys == [11])
      .then(doCaptureFault(1, 2, 2, 1, 2, 1, 3)).expect(safe and res == "Metal" and gen == 1 and ukeys == [11] and hits == 1 and misses == 1)
      .then(doCaptureFault(1, 2, 2, 1, 1, 1, 4)).expect(safe and res == "Metal" and tw == 8 and gen == 1)
      .then(doCaptureFault(1, 2, 2, 1, 1, 1, 5)).expect(safe and res == "Metal" and blen == 1536)
      .then(doCaptureFault(1, 2, 1, 1, 1, 1, 6)).expect(safe and res == "Metal" and ukeys == [11])
      .then(doCaptureFault(1, 2, 1, 1, 1, 1, 7)).expect(safe and res == "Metal" and gen == 1)
      .then(doCaptureFault(1, 2, 1, 1, 1, 1, 8)).expect(safe and res == "Metal" and gen == 1)
      .then(doCaptureFault(1, 2, 1, 2, 1, 1, 9)).expect(safe and res == "GPU" and ukeys == [11] and gen == 1 and outs.nth(1).held == 0)
      .then(doCapture(1, 3, 3, 1, 1, 1)).expect(safe and res == "None" and gen == 3 and tw == 20 and blen == 2560)

  // Warm draw failures: upload and encode keep the previous cache and generation.
  run warmDrawFaultsTest =
    init
      .then(doInit(2, 2))
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and res == "None" and ukeys == [11])
      .then(doSubmit)
      .then(doDrain)
      .then(doDrawFault(2, 1, 1, 2, 1, 2)).expect(safe and res == "Metal" and mode == "Draw" and ukeys == [11] and gen == 1 and hits == 1 and misses == 1 and pending == 0)
      .then(doDrawFault(2, 1, 1, 2, 1, 3)).expect(safe and res == "Metal" and mode == "Draw" and ukeys == [11] and gen == 1 and hits == 1 and misses == 1)
      .then(doDraw(2, 1, 1, 2, 1)).expect(safe and res == "None" and ukeys == [11, 21] and gen == 2 and pending == 1)
      .then(doAbandon)

  // Traces that end live: held output with no drain owed, and a pending draw.
  run endsLiveWithOutputTest =
    init
      .then(doInit(1, 1))
      .then(doCapture(0, 1, 1, 1, 1, 1)).expect(safe and live == 1 and outs.nth(0).held == 1)

  run endsWithPendingDrawTest =
    init
      .then(doInit(1, 1))
      .then(doDraw(1, 1, 1, 1, 1)).expect(safe and pending == 1)
}
