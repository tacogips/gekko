// Finite model of the NEW resource transitions of the Gekko atlas package (atlas/design.md,
// "Proof correspondence and lifecycle replay"). The Odin replay (atlas/replay/main.odin) drives
// the REAL operations init, create, upload, preflight, release and destroy from `op` and `arg`
// alone, observes the resulting state independently (owner storage, device tags, native
// acquisition counters) and compares every column below on every row, including init.
// Prepared is a lexical borrow with no persistent state, so it is not modelled: preflight only
// shows that it preserves ownership. Placement, LRU, regions, generations and frame policy stay
// in the host. Completion of every submitted reader is the host's precondition of release and
// destroy; it is not modelled.
//
// State (`st`)
//   pl      1 while the pipeline owner is live. pdev is its retained device tag (0 while empty).
//   rdev    device tag of the renderer the next operation sees; rdead 1 when it is no longer ready.
//   edev    device tag of the encoder and target of the next preflight.
//   s0, s1  two independent texture owners: live, dev (device tag, 0 empty), ext (extent id 1..2).
//   acq,rel explicit atlas-owned +1 references obtained and given back (cumulative).
// Columns: op, arg, res (package Error order: 0 None, 1 Bad_Input, 2 Not_Ready, 3 Already_Live,
// 4 Overflow, 5 Foreign, 6 Unsupported, 7 Metal), pv (the state before the step), pc (script
// counter of the directed scenarios, not compared by the replay).
//
// Operations (arg)
//   init_p 0            pipeline init (7 acquired, 5 released on success)
//   init_nil k          acquisition k (1..7) returns nil: k-1 acquired and released, Metal
//   init_after k        acquisition k succeeded, then the unwind: k acquired and released, Metal
//   create a            a = 4*slot + extent (extent 0 invalid, 1 and 2 valid, 3 above the ceiling)
//   create_nil_desc a   nil descriptor: 0/0 (only enabled where the create would allocate)
//   create_nil_tex a    nil texture: 0/0
//   create_reject a     allocated texture rejected by verification: 1 acquired, 1 released
//   upload a            a = 2*slot + bad (bad 1: invalid destination region)
//   preflight a         a = 2*slot + bad (bad 1: invalid draw)
//   release i           release slot i (idempotent)
//   destroy 0           destroy the pipeline (idempotent, independent of the slots)
//   set_rdev d          the renderer now reports device tag d (drift)
//   set_rdead v         the renderer is no longer ready (1) or ready again (0)
//   set_edev d          the next preflight sees an encoder and target on device tag d
module lifecycle {
  type Slot = { live: int, dev: int, ext: int }
  type St = {
    pl: int, pdev: int, rdev: int, rdead: int, edev: int,
    s0: Slot, s1: Slot, acq: int, rel: int
  }
  type Out = { st: St, res: int }

  var op: str
  var arg: int
  var res: int
  var st: St
  var pv: St
  var pc: int

  pure val emptySlot: Slot = { live: 0, dev: 0, ext: 0 }
  pure val start: St = {
    pl: 0, pdev: 0, rdev: 1, rdead: 0, edev: 1, s0: emptySlot, s1: emptySlot, acq: 0, rel: 0
  }

  pure def getSlot(s: St, i: int): Slot = if (i == 0) s.s0 else s.s1
  pure def putSlot(s: St, i: int, v: Slot): St =
    if (i == 0) { ...s, s0: v } else { ...s, s1: v }

  // Pipeline check: empty or dead renderer is Not_Ready, a drifted renderer device is Foreign.
  pure def pcheck(s: St): int =
    if (s.pl == 0 or s.rdead == 1) 2 else if (s.rdev != s.pdev) 5 else 0

  pure def tInit(s: St, mode: int, k: int): Out =
    if (s.pl == 1) { st: s, res: 3 }
    else if (s.rdead == 1) { st: s, res: 2 }
    else if (mode == 1) { st: { ...s, acq: s.acq + k - 1, rel: s.rel + k - 1 }, res: 7 }
    else if (mode == 2) { st: { ...s, acq: s.acq + k, rel: s.rel + k }, res: 7 }
    else { st: { ...s, pl: 1, pdev: s.rdev, acq: s.acq + 7, rel: s.rel + 5 }, res: 0 }

  // kind 0 plain, 1 nil descriptor, 2 nil texture, 3 rejected after allocation.
  pure def tCreate(s: St, a: int, kind: int): Out = {
    val i = a / 4
    val e = a % 4
    val c = pcheck(s)
    if (c != 0) { st: s, res: c }
    else if (getSlot(s, i).live == 1) { st: s, res: 3 }
    else if (e == 0) { st: s, res: 1 }
    else if (e == 3) { st: s, res: 6 }
    else if (kind == 1 or kind == 2) { st: s, res: 7 }
    else if (kind == 3) { st: { ...s, acq: s.acq + 1, rel: s.rel + 1 }, res: 6 }
    else {
      st: putSlot({ ...s, acq: s.acq + 1 }, i, { live: 1, dev: s.pdev, ext: e }),
      res: 0
    }
  }

  pure def tUpload(s: St, a: int): Out = {
    val sl = getSlot(s, a / 2)
    val c = pcheck(s)
    if (c != 0) { st: s, res: c }
    else if (sl.live == 0) { st: s, res: 2 }
    else if (sl.dev != s.pdev) { st: s, res: 5 }
    else if (a % 2 == 1) { st: s, res: 1 }
    else { st: s, res: 0 }
  }

  pure def tPreflight(s: St, a: int): Out = {
    val sl = getSlot(s, a / 2)
    val c = pcheck(s)
    if (c != 0) { st: s, res: c }
    else if (s.edev != s.pdev) { st: s, res: 5 }
    else if (sl.live == 0) { st: s, res: 2 }
    else if (sl.dev != s.pdev) { st: s, res: 5 }
    else if (a % 2 == 1) { st: s, res: 1 }
    else { st: s, res: 0 }
  }

  pure def tRelease(s: St, i: int): Out =
    if (getSlot(s, i).live == 1) { st: putSlot({ ...s, rel: s.rel + 1 }, i, emptySlot), res: 0 }
    else { st: s, res: 0 }

  pure def tDestroy(s: St): Out =
    if (s.pl == 1) { st: { ...s, pl: 0, pdev: 0, rel: s.rel + 2 }, res: 0 }
    else { st: s, res: 0 }

  pure def transition(o: str, a: int, s: St): Out =
    if (o == "init_p") tInit(s, 0, 0)
    else if (o == "init_nil") tInit(s, 1, a)
    else if (o == "init_after") tInit(s, 2, a)
    else if (o == "create") tCreate(s, a, 0)
    else if (o == "create_nil_desc") tCreate(s, a, 1)
    else if (o == "create_nil_tex") tCreate(s, a, 2)
    else if (o == "create_reject") tCreate(s, a, 3)
    else if (o == "upload") tUpload(s, a)
    else if (o == "preflight") tPreflight(s, a)
    else if (o == "release") tRelease(s, a)
    else if (o == "destroy") tDestroy(s)
    else if (o == "set_rdev") { st: { ...s, rdev: a }, res: 0 }
    else if (o == "set_rdead") { st: { ...s, rdead: a }, res: 0 }
    else if (o == "set_edev") { st: { ...s, edev: a }, res: 0 }
    else { st: s, res: 1 }

  action init: bool = all {
    op' = "init", arg' = 0, res' = 0, st' = start, pv' = start, pc' = 0
  }

  // One transition. Never touches pc.
  action fire(o: str, a: int): bool = all {
    op' = o, arg' = a, res' = transition(o, a, st).res, st' = transition(o, a, st).st, pv' = st
  }

  // A failure injection is enabled only where the real operation reaches the injected site, so
  // the replay always consumes the armed fault.
  val initReaches: bool = st.pl == 0 and st.rdead == 0
  pure def createReaches(s: St, a: int): bool =
    pcheck(s) == 0 and getSlot(s, a / 4).live == 0 and (a % 4 == 1 or a % 4 == 2)

  action stepInitNil: bool = {
    nondet k = 1.to(7).oneOf()
    all { initReaches, fire("init_nil", k) }
  }
  action stepInitAfter: bool = {
    nondet k = 1.to(7).oneOf()
    all { initReaches, fire("init_after", k) }
  }
  action stepCreate: bool = {
    nondet a = 0.to(7).oneOf()
    fire("create", a)
  }
  action stepCreateFault(o: str): bool = {
    nondet a = 0.to(7).oneOf()
    all { createReaches(st, a), fire(o, a) }
  }
  action stepUpload: bool = {
    nondet a = 0.to(3).oneOf()
    fire("upload", a)
  }
  action stepPreflight: bool = {
    nondet a = 0.to(3).oneOf()
    fire("preflight", a)
  }
  action stepRelease: bool = {
    nondet i = 0.to(1).oneOf()
    fire("release", i)
  }
  action stepRdev: bool = {
    nondet d = 1.to(2).oneOf()
    fire("set_rdev", d)
  }
  action stepRdead: bool = {
    nondet v = 0.to(1).oneOf()
    fire("set_rdead", v)
  }
  action stepEdev: bool = {
    nondet d = 1.to(2).oneOf()
    fire("set_edev", d)
  }

  // Random exploration (raven quint simulate ... safe).
  action step: bool = all {
    any {
      fire("init_p", 0),
      stepInitNil,
      stepInitAfter,
      stepCreate,
      stepCreateFault("create_nil_desc"),
      stepCreateFault("create_nil_tex"),
      stepCreateFault("create_reject"),
      stepUpload,
      stepPreflight,
      stepRelease,
      fire("destroy", 0),
      stepRdev,
      stepRdead,
      stepEdev
    },
    pc' = pc
  }

  // ---- directed scenarios: exactly length(script) transitions each ------------------------------

  action runScript(script: List[(str, int)]): bool = all {
    pc < length(script),
    fire(script.nth(pc)._1, script.nth(pc)._2),
    pc' = pc + 1
  }

  // 15 steps: every acquisition cutoff of init (nil and fail-after), then a retry that succeeds.
  pure val cutoffsScript: List[(str, int)] = [
    ("init_nil", 1), ("init_nil", 2), ("init_nil", 3), ("init_nil", 4), ("init_nil", 5),
    ("init_nil", 6), ("init_nil", 7),
    ("init_after", 1), ("init_after", 2), ("init_after", 3), ("init_after", 4), ("init_after", 5),
    ("init_after", 6), ("init_after", 7),
    ("init_p", 0)
  ]
  action scenInitCutoffs: bool = runScript(cutoffsScript)

  // 12 steps: create faults leave the slot retryable, duplicates reject, bad extents reject.
  pure val createScript: List[(str, int)] = [
    ("init_p", 0), ("create_nil_desc", 1), ("create_nil_tex", 1), ("create_reject", 1),
    ("create", 1), ("create", 1), ("create", 6), ("create", 4),
    ("release", 0), ("create", 0), ("create", 3), ("create", 1)
  ]
  action scenCreateFaults: bool = runScript(createScript)

  // 11 steps: upload and preflight preserve ownership and fail on missing slots, bad inputs and
  // a foreign encoder.
  pure val usageScript: List[(str, int)] = [
    ("init_p", 0), ("create", 1), ("upload", 0), ("upload", 1), ("upload", 2),
    ("preflight", 0), ("preflight", 1), ("preflight", 2), ("set_edev", 2), ("preflight", 0),
    ("set_edev", 1)
  ]
  action scenUsage: bool = runScript(usageScript)

  // 15 steps: slots survive destroy, are foreign after init on another device, and are usable
  // again after returning to their device, with both slots.
  pure val deviceScript: List[(str, int)] = [
    ("init_p", 0), ("create", 1), ("create", 5), ("destroy", 0), ("set_rdev", 2),
    ("init_p", 0), ("upload", 0), ("upload", 2), ("preflight", 0), ("set_rdev", 1),
    ("upload", 0), ("destroy", 0), ("init_p", 0), ("upload", 0), ("preflight", 2)
  ]
  action scenDevices: bool = runScript(deviceScript)

  // 13 steps: a dead renderer rejects everything but cleanup, and init stays retryable.
  pure val deadScript: List[(str, int)] = [
    ("init_p", 0), ("create", 1), ("set_rdead", 1), ("upload", 0), ("preflight", 0),
    ("create", 5), ("init_p", 0), ("destroy", 0), ("init_p", 0), ("set_rdead", 0),
    ("init_p", 0), ("release", 0), ("destroy", 0)
  ]
  action scenDead: bool = runScript(deadScript)

  // 13 steps: duplicate operations and repeated cleanup are idempotent.
  pure val cleanupScript: List[(str, int)] = [
    ("init_p", 0), ("init_p", 0), ("destroy", 0), ("destroy", 0), ("release", 0),
    ("release", 1), ("create", 1), ("init_p", 0), ("create", 1), ("release", 0),
    ("release", 0), ("destroy", 0), ("release", 1)
  ]
  action scenCleanup: bool = runScript(cleanupScript)

  // 12 steps: reinit after destroy with surviving slots, a mid-sequence fault, and full cleanup.
  pure val reinitScript: List[(str, int)] = [
    ("init_p", 0), ("create", 1), ("create", 6), ("destroy", 0), ("init_after", 3),
    ("init_p", 0), ("upload", 0), ("upload", 2), ("release", 0), ("release", 1),
    ("destroy", 0), ("init_p", 0)
  ]
  action scenReinit: bool = runScript(reinitScript)

  // 14 steps: each slot on a different device, then device drift of the renderer.
  pure val mixedScript: List[(str, int)] = [
    ("init_p", 0), ("create", 1), ("destroy", 0), ("set_rdev", 2), ("init_p", 0),
    ("create", 5), ("upload", 0), ("upload", 2), ("preflight", 0), ("preflight", 2),
    ("set_rdev", 1), ("upload", 2), ("release", 0), ("release", 1)
  ]
  action scenMixed: bool = runScript(mixedScript)

  // ---- invariants -------------------------------------------------------------------------------

  pure def slotShape(v: Slot): bool =
    if (v.live == 0) v.dev == 0 and v.ext == 0 else (v.dev == 1 or v.dev == 2) and (v.ext == 1 or v.ext == 2)

  // Every acquisition has one owner or a balancing release; no leak, no double release.
  val balance: bool = st.acq - st.rel == 2 * st.pl + st.s0.live + st.s1.live and st.rel <= st.acq
  val shape: bool =
    (if (st.pl == 0) st.pdev == 0 else st.pdev == 1 or st.pdev == 2) and
    slotShape(st.s0) and slotShape(st.s1)
  val resRange: bool = res >= 0 and res <= 7
  // No dead resource is used: a successful upload or preflight needs a live pipeline and slot.
  val noDeadUse: bool =
    ((op == "upload" or op == "preflight") and res == 0) implies
      (st.pl == 1 and st.rdead == 0 and getSlot(st, arg / 2).live == 1 and
       getSlot(st, arg / 2).dev == st.pdev and st.rdev == st.pdev)
  // A failure publishes nothing and a failed or non-owning step changes no ownership.
  val failurePublishesNothing: bool =
    (res != 0) implies
      (st.pl == pv.pl and st.pdev == pv.pdev and st.s0 == pv.s0 and st.s1 == pv.s1)
  val usagePreserves: bool =
    (op == "upload" or op == "preflight") implies (st == pv)
  val safe: bool =
    balance and shape and resRange and noDeadUse and failurePublishesNothing and usagePreserves
}
