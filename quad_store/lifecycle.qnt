// Finite model of the lifecycle of the Gekko persistent quad store (quad_store/design.md,
// "Arithmetic and lifecycle correspondence"). The Odin replay (quad_store/replay/main.odin) drives
// the REAL operations init, upload, validate_range, encode and destroy from `op` and `arg` alone,
// observes the resulting state independently (store fields, the renderer, native acquisition
// counters and captured encoder calls) and compares every column below on every row, including
// init. Nothing in the replay restores or computes expected state.
//
// The device buffer limit is fixed at LIMIT = 8192 bytes (256 records) by the test hooks so the
// growth, the 4096 byte floor, doubling and Device_Limit are all reachable in a few steps. The
// exact 64-bit arithmetic is proved separately in Bounds.lean.
//
// Readers. `open` is 1 while a command buffer holds at least one encoded draw of the store's
// buffer. It is the owner's pending reader: while open, upload, destroy and init are withheld
// (quiescence). `complete` (commit and wait) and `abandon` (end the encoder, never submit) retire
// the reader. `timeout` models a failed drain: the reader stays pinned and mutations stay
// withheld. validate_range and encode are reads and stay allowed.
//
// State (`st`)
//   ini    1 while the store is initialized.
//   dead   1 when the renderer is no longer ready.
//   rdev   1 for the real renderer device, 2 when the renderer now reports another device.
//   edev   1 for the real encoder device, 2 when the encoder reports a distinct device.
//   buf    1 while the store owns a buffer; cap bytes and live records of the latest replacement.
//   acq,rel explicit store-owned +1 buffer references obtained and given back (cumulative).
//   open   pending reader (see above).  draws  successful encodes so far.
// Columns: op, arg, res (package Error order: 0 None, 1 Invalid_Store, 2 Already_Initialized,
// 3 Not_Ready, 4 Wrong_Device, 5 Wrong_Pipeline, 6 Invalid_Encoder, 7 Invalid_Data,
// 8 Invalid_Range, 9 Overflow, 10 Device_Limit, 11 Allocation, 12 Mapping), eff (native encoder
// setters and draws issued by this step), doff/dcnt (byte offset and instance count of the draw),
// dc/du/db (Delta of this step), pv (the state before the step), pc (script counter, not compared).
//
// Operations (arg)
//   init_s 0            init the store from the renderer
//   upload n            replace with n records (n >= 0)
//   upload_nildata n    n > 0 records behind a nil data pointer
//   upload_nilbuf n     the growth candidate is nil (a real candidate is released)
//   upload_foreign n    the candidate reports another device
//   upload_mode n       the candidate is not Shared
//   upload_short n      the candidate is shorter than requested
//   upload_nilc n       the candidate contents() is nil
//   validate a          a = 1000 * first + count
//   encode a            a = 1000 * first + count, into the pending command (opened on demand)
//   complete 0          commit, wait and retire the pending reader
//   abandon 0           end the encoder and drop the command without submitting
//   timeout 0           a failed drain: the reader stays pinned
//   destroy 0           destroy the store (idempotent)
//   set_rdev d          the renderer now reports device d
//   set_rdead v         the renderer is no longer ready (1) or ready again (0)
//   set_edev d          the next encodes see an encoder on device d
module lifecycle {
  type St = {
    ini: int, dead: int, rdev: int, edev: int, buf: int, cap: int, live: int,
    acq: int, rel: int, open: int, draws: int
  }
  type Out = { st: St, res: int, eff: int, doff: int, dcnt: int, dc: int, du: int, db: int }

  var op: str
  var arg: int
  var res: int
  var eff: int
  var doff: int
  var dcnt: int
  var dc: int
  var du: int
  var db: int
  var st: St
  var pv: St
  var pc: int

  pure val LIMIT = 8192
  pure val start: St = {
    ini: 0, dead: 0, rdev: 1, edev: 1, buf: 0, cap: 0, live: 0, acq: 0, rel: 0, open: 0, draws: 0
  }

  pure def imax(a: int, b: int): int = if (a >= b) a else b
  pure def imin(a: int, b: int): int = if (a <= b) a else b
  pure def satDouble(c: int): int = if (c <= 0) 0 else 2 * c

  // Growth target for n > 0 records that do not fit: the 4096 floor, the request or doubling,
  // never beyond the limit.
  pure def growWant(cap: int, n: int): int =
    if (32 * n <= cap) cap else imin(LIMIT, imax(4096, imax(32 * n, satDouble(cap))))

  pure def blank(s: St): Out = { st: s, res: 0, eff: 0, doff: 0, dcnt: 0, dc: 0, du: 0, db: 0 }
  pure def failed(s: St, c: int): Out = { ...blank(s), res: c }

  // Storage then owner: an uninitialized store and a dead renderer are Not_Ready and a drifted
  // renderer device is Wrong_Device.
  pure def ownerCode(s: St): int =
    if (s.ini == 0) 3 else if (s.dead == 1) 3 else if (s.rdev != 1) 4 else 0

  pure def tInit(s: St): Out =
    if (s.ini == 1) failed(s, 2)
    else if (s.dead == 1) failed(s, 3)
    else if (s.rdev != 1) failed(s, 4)
    else blank({ ...s, ini: 1 })

  pure def faultCode(k: int): int =
    if (k == 2) 11 else if (k == 3) 4 else if (k == 4) 12 else if (k == 5) 11 else 12

  // kind 0 plain, 1 nil data, 2..6 candidate faults (nilbuf, foreign, mode, short, nilc).
  pure def tUpload(s: St, n: int, kind: int): Out = {
    val oc = ownerCode(s)
    val z = { ...s, live: 0 }
    val bytes = 32 * n
    // A rejected owner check still follows the immediate clear of live in an initialized store.
    val ownerFail = if (s.ini == 1) failed(z, oc) else failed(s, oc)
    if (oc != 0) ownerFail
    else if (bytes > LIMIT) failed(z, 10)
    else if (n == 0) blank(z)
    else if (kind == 1) failed(z, 7)
    else if (bytes <= s.cap) { ...blank({ ...z, live: n }), du: 1, db: bytes }
    else if (kind >= 2) failed({ ...z, acq: s.acq + 1, rel: s.rel + 1 }, faultCode(kind))
    else {
      ...blank({
        ...z, buf: 1, cap: growWant(s.cap, n), live: n, acq: s.acq + 1,
        rel: s.rel + (if (s.buf == 1) 1 else 0)
      }),
      dc: 1, du: 1, db: bytes
    }
  }

  // Shared range plan. live > 0 is implied by a valid span; the offset and length guards of the
  // 64-bit plan are unreachable here (Bounds.lean).
  pure def rangeCode(s: St, first: int, count: int): int =
    if (first < 0 or first > s.live or first % 8 != 0 or count <= 0 or count > s.live - first) 8
    else if (s.buf == 0) 12
    else 0

  pure def tValidate(s: St, a: int): Out = {
    val oc = ownerCode(s)
    if (oc != 0) failed(s, oc) else failed(s, rangeCode(s, a / 1000, a % 1000))
  }

  pure def tEncode(s: St, a: int): Out = {
    val oc = ownerCode(s)
    val rc = rangeCode(s, a / 1000, a % 1000)
    if (oc != 0) failed(s, oc)
    else if (s.edev != 1) failed(s, 4)
    else if (rc != 0) failed(s, rc)
    else { ...blank({ ...s, open: 1, draws: s.draws + 1 }), eff: 3, doff: 32 * (a / 1000), dcnt: a % 1000 }
  }

  pure def tDestroy(s: St): Out =
    blank({
      ...s, ini: 0, buf: 0, cap: 0, live: 0,
      rel: s.rel + (if (s.ini == 1 and s.buf == 1) 1 else 0)
    })

  pure def transition(o: str, a: int, s: St): Out =
    if (o == "init_s") tInit(s)
    else if (o == "upload") tUpload(s, a, 0)
    else if (o == "upload_nildata") tUpload(s, a, 1)
    else if (o == "upload_nilbuf") tUpload(s, a, 2)
    else if (o == "upload_foreign") tUpload(s, a, 3)
    else if (o == "upload_mode") tUpload(s, a, 4)
    else if (o == "upload_short") tUpload(s, a, 5)
    else if (o == "upload_nilc") tUpload(s, a, 6)
    else if (o == "validate") tValidate(s, a)
    else if (o == "encode") tEncode(s, a)
    else if (o == "complete") blank({ ...s, open: 0 })
    else if (o == "abandon") blank({ ...s, open: 0 })
    else if (o == "timeout") blank(s)
    else if (o == "destroy") tDestroy(s)
    else if (o == "set_rdev") blank({ ...s, rdev: a })
    else if (o == "set_rdead") blank({ ...s, dead: a })
    else if (o == "set_edev") blank({ ...s, edev: a })
    else failed(s, 1)

  // Mutations are withheld while a reader is pending. A timeout needs a reader. An injected
  // candidate fault is enabled only where the real upload reaches the candidate, so the replay
  // always consumes the armed fault.
  pure def reachesGrowth(s: St, n: int): bool =
    ownerCode(s) == 0 and n > 0 and 32 * n <= LIMIT and 32 * n > s.cap

  pure def opEnabled(o: str, a: int, s: St): bool =
    if (o == "init_s" or o == "upload" or o == "upload_nildata" or o == "destroy") s.open == 0
    else if (o == "upload_nilbuf" or o == "upload_foreign" or o == "upload_mode" or
             o == "upload_short" or o == "upload_nilc") s.open == 0 and reachesGrowth(s, a)
    else if (o == "timeout") s.open == 1
    else true

  action init: bool = all {
    op' = "init", arg' = 0, res' = 0, eff' = 0, doff' = 0, dcnt' = 0, dc' = 0, du' = 0, db' = 0,
    st' = start, pv' = start, pc' = 0
  }

  // One transition. Never touches pc.
  action fire(o: str, a: int): bool = {
    val t = transition(o, a, st)
    all {
      opEnabled(o, a, st),
      op' = o, arg' = a, res' = t.res, eff' = t.eff, doff' = t.doff, dcnt' = t.dcnt,
      dc' = t.dc, du' = t.du, db' = t.db, st' = t.st, pv' = st
    }
  }

  pure val counts = Set(0, 1, 7, 8, 64, 100, 128, 129, 200, 256, 257)
  pure val firsts = Set(0, 1, 8, 16, 128, 129, 256)
  pure val sizes = Set(0, 1, 7, 8, 127, 128, 129, 256)

  action stepUpload(o: str): bool = {
    nondet n = counts.oneOf()
    fire(o, n)
  }
  action stepSpan(o: str): bool = {
    nondet f = firsts.oneOf()
    nondet c = sizes.oneOf()
    fire(o, 1000 * f + c)
  }
  action stepDev(o: str): bool = {
    nondet d = Set(1, 2).oneOf()
    fire(o, d)
  }
  action stepFlag(o: str): bool = {
    nondet v = Set(0, 1).oneOf()
    fire(o, v)
  }

  // Random exploration (raven quint simulate ... safe).
  action step: bool = all {
    any {
      fire("init_s", 0),
      stepUpload("upload"),
      stepUpload("upload_nildata"),
      stepUpload("upload_nilbuf"),
      stepUpload("upload_foreign"),
      stepUpload("upload_mode"),
      stepUpload("upload_short"),
      stepUpload("upload_nilc"),
      stepSpan("validate"),
      stepSpan("encode"),
      stepSpan("encode"),
      fire("complete", 0),
      fire("abandon", 0),
      fire("timeout", 0),
      fire("destroy", 0),
      stepDev("set_rdev"),
      stepFlag("set_rdead"),
      stepDev("set_edev")
    },
    pc' = pc
  }

  // ---- directed scenarios: exactly length(script) transitions each ------------------------------

  action runScript(script: List[(str, int)]): bool = all {
    pc < length(script),
    fire(script.nth(pc)._1, script.nth(pc)._2),
    pc' = pc + 1
  }

  // 19 steps: cold storage, double init, empty reads, a first growth and the span rules
  // (first = 8 with count 1 is past the live prefix 8, 1 is unaligned, 9 exceeds the prefix).
  pure val coldScript: List[(str, int)] = [
    ("upload", 8), ("validate", 1), ("encode", 1), ("destroy", 0), ("init_s", 0), ("init_s", 0),
    ("validate", 1), ("encode", 1), ("upload", 0), ("validate", 1), ("upload", 8),
    ("validate", 1), ("validate", 8001), ("validate", 7), ("validate", 9), ("validate", 1001),
    ("destroy", 0), ("destroy", 0), ("init_s", 0)
  ]
  action scenCold: bool = runScript(coldScript)

  // 18 steps: floor, reuse at the exact capacity, doubling to the limit, Device_Limit above it
  // with the allocation kept, stale reads after the failure, shrink, empty and retry.
  pure val growthScript: List[(str, int)] = [
    ("init_s", 0), ("upload", 100), ("validate", 100), ("upload", 128), ("upload", 129),
    ("validate", 129), ("upload", 256), ("upload", 257), ("validate", 1), ("upload", 7),
    ("validate", 7), ("upload", 0), ("validate", 1), ("upload", 200), ("validate", 200),
    ("upload", 1), ("upload", 257), ("destroy", 0)
  ]
  action scenGrowth: bool = runScript(growthScript)

  // 25 steps: every injected candidate fault at creation (capacity zero) and at growth (the old
  // allocation is kept), nil data before any allocation, stale reads and the retries.
  pure val faultScript: List[(str, int)] = [
    ("init_s", 0), ("upload_nilbuf", 1), ("validate", 1), ("upload_foreign", 1), ("upload_mode", 1),
    ("upload_short", 1), ("upload_nilc", 1), ("validate", 1), ("upload", 8), ("upload_nilbuf", 129),
    ("validate", 1), ("upload", 100), ("upload_foreign", 200), ("upload_short", 200),
    ("upload_mode", 200), ("upload_nilc", 200), ("validate", 1), ("upload_nildata", 5),
    ("upload_nildata", 257), ("upload_nildata", 0), ("validate", 1), ("upload", 200),
    ("validate", 200), ("destroy", 0), ("destroy", 0)
  ]
  action scenFaults: bool = runScript(faultScript)

  // 28 steps: ordered and offset spans, rejected spans without effect, an encoder on another
  // device, retirement by completion and by abandonment, a pinned timeout and reads while pinned.
  pure val spanScript: List[(str, int)] = [
    ("init_s", 0), ("upload", 129), ("encode", 129), ("encode", 8121), ("encode", 128001),
    ("encode", 128002), ("encode", 129001), ("encode", 1), ("encode", 8008), ("set_edev", 2),
    ("encode", 1), ("validate", 1), ("set_edev", 1), ("complete", 0), ("upload", 10),
    ("abandon", 0), ("encode", 10), ("timeout", 0), ("validate", 1), ("encode", 8002),
    ("timeout", 0), ("abandon", 0), ("upload", 10), ("encode", 8), ("complete", 0), ("upload", 0),
    ("destroy", 0), ("destroy", 0)
  ]
  action scenSpans: bool = runScript(spanScript)

  // 21 steps: renderer device drift (live cleared by a rejected upload, stale reads after
  // recovery), a dead renderer, init under each failure and recovery.
  pure val deviceScript: List[(str, int)] = [
    ("init_s", 0), ("upload", 8), ("set_rdev", 2), ("validate", 1), ("encode", 1), ("upload", 8),
    ("set_rdev", 1), ("validate", 1), ("upload", 8), ("validate", 1), ("set_rdead", 1),
    ("validate", 1), ("upload", 8), ("init_s", 0), ("destroy", 0), ("init_s", 0),
    ("set_rdead", 0), ("set_rdev", 2), ("init_s", 0), ("set_rdev", 1), ("init_s", 0)
  ]
  action scenDevices: bool = runScript(deviceScript)

  // 22 steps: destroy and reinit after completion and after abandonment, fresh storage has no
  // live records, release counts stay balanced and double destroy is idempotent.
  pure val reinitScript: List[(str, int)] = [
    ("init_s", 0), ("upload", 129), ("encode", 1), ("complete", 0), ("destroy", 0), ("init_s", 0),
    ("validate", 1), ("upload", 256), ("destroy", 0), ("destroy", 0), ("init_s", 0), ("upload", 1),
    ("encode", 1), ("abandon", 0), ("destroy", 0), ("init_s", 0), ("upload", 8), ("upload", 129),
    ("validate", 129), ("destroy", 0), ("init_s", 0), ("destroy", 0)
  ]
  action scenReinit: bool = runScript(reinitScript)

  // 16 steps: a failed drain keeps mutation withheld across repeated reads until the reader
  // is retired by completion, then by abandonment.
  pure val drainScript: List[(str, int)] = [
    ("init_s", 0), ("upload", 8), ("encode", 8), ("timeout", 0), ("validate", 8), ("encode", 8),
    ("timeout", 0), ("complete", 0), ("upload", 8), ("encode", 8), ("abandon", 0), ("destroy", 0),
    ("complete", 0), ("abandon", 0), ("validate", 1), ("init_s", 0)
  ]
  action scenDrain: bool = runScript(drainScript)

  // ---- invariants -------------------------------------------------------------------------------

  val isUpload: bool =
    op == "upload" or op == "upload_nildata" or op == "upload_nilbuf" or op == "upload_foreign" or
    op == "upload_mode" or op == "upload_short" or op == "upload_nilc"

  // Every acquisition has one owner or a balancing release; no leak, no double release.
  val balance: bool = st.acq - st.rel == st.buf and st.rel <= st.acq
  // A buffer exists exactly when a capacity does, and live records stay inside it.
  val shape: bool =
    (st.buf == 0 implies (st.cap == 0 and st.live == 0)) and
    (st.buf == 1 implies (st.ini == 1 and st.cap >= 4096 and st.cap <= LIMIT)) and
    st.live >= 0 and 32 * st.live <= st.cap and st.cap <= LIMIT
  val resRange: bool = res >= 0 and res <= 12
  // No mutation while a reader is pending: the state before a mutation was quiescent.
  val quiescent: bool = (isUpload or op == "destroy" or op == "init_s") implies pv.open == 0
  // A failed replacement leaves zero drawable records and keeps the allocation for retry.
  val failureKeeps: bool =
    (isUpload and res != 0) implies (st.live == 0 and st.cap == pv.cap and st.buf == pv.buf)
  // Reads never mutate the store, and a rejected read has no native effect.
  val readsPure: bool =
    (op == "validate" or op == "encode") implies
      (st.cap == pv.cap and st.buf == pv.buf and st.live == pv.live and st.acq == pv.acq and
       st.rel == pv.rel and st.ini == pv.ini and dc == 0 and du == 0 and db == 0)
  val noEffectOnFailure: bool =
    ((op == "validate" or op == "encode") and res != 0) implies (eff == 0 and st.draws == pv.draws)
  val validateNoEffect: bool = op == "validate" implies (eff == 0 and st.draws == pv.draws)
  // An empty prefix draws nothing: every read of it fails.
  val staleReads: bool =
    ((op == "validate" or op == "encode") and pv.live == 0) implies res != 0
  // A successful encode needs a live store, renderer, device, encoder and records; one draw
  // lies inside the live prefix at a 256 byte offset.
  val drawBounds: bool =
    (op == "encode" and res == 0) implies
      (st.ini == 1 and st.dead == 0 and st.rdev == 1 and st.edev == 1 and st.buf == 1 and
       st.live > 0 and st.open == 1 and eff == 3 and dcnt > 0 and doff % 256 == 0 and
       doff + 32 * dcnt <= 32 * st.live and st.draws == pv.draws + 1)
  // A successful replacement reports its creation, upload and byte counts.
  val deltaShape: bool =
    (isUpload and res == 0 and du == 1) implies
      (db == 32 * st.live and db > 0 and dc <= 1 and (dc == 1 implies st.acq == pv.acq + 1))
  val noDelta: bool = (not(isUpload) or res != 0) implies (dc == 0 and du == 0 and db == 0)
  val safe: bool =
    balance and shape and resRange and quiescent and failureKeeps and readsPure and
    noEffectOnFailure and validateNoEffect and staleReads and drawBounds and deltaShape and noDelta
}
