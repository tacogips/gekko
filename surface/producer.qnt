// Finite model of the local ownership transitions of the Gekko surface package
// (surface/design.md, "Transition replay"). The Odin replay (surface/replay/main.odin) drives the
// REAL operations init, ensure, begin, end_attach, discard, commit, release and destroy from `op`
// and `arg` alone, observes the resulting state and the native effect counters independently,
// and compares every column below on every row, including init. No window, application, ticket
// or scheduling state is modelled. Completion of every submitted use is an environment
// precondition of ensure, release and destroy (the caller drains first); it is not modelled.
//
// Columns
//   comp    1 while a compositor is initialized. gen is its logical generation: it increments on
//           every successful init and is compared with real instance ids by equality of mapped
//           generations, never by the process-wide counter offset.
//   tsize   0 for empty target storage, else the size id 1..3 (three distinct extents).
//   tgen    generation of the compositor that published the target (0 while empty). A target is
//           stale when tgen != gen or comp == 0; stale targets only allow size queries and release.
//   phase   producer phase derived from its handles: 0 Empty, 1 Painting, 2 Prepared.
//   res     result code, the package Error order: 0 None, 1 Invalid_Argument, 2 Invalid_Use,
//           3 Unavailable, 4 Incompatible, 5 Allocation, 6 Compilation, 7 Encoding.
//   e       effect counters observed at the native effect sites (cumulative since init):
//           allocs/frees textures, begins, ends (encoder ends), attaches, commits,
//           drops (prepared commands discarded), creates/destroys (pipelines).
//   p       state before the step: comp, size, phase, commits.
//
// Operations (arg):
//   init 0          fresh, empty state (only as the first state)
//   create 0        init the compositor (double initialization: Invalid_Use, unchanged)
//   create_fail k   k 0 library, 1 function, 2 pipeline (Compilation), 3 id exhaustion (Allocation)
//   ensure s        s in 0..3 (0 is an invalid size). Reuse on an equal size, allocate otherwise,
//                   release the old texture after publication. Requires producer Empty.
//   ensure_fail s   allocation failure for a size that would allocate: previous texture kept
//   begin 0         Empty -> Painting. Busy, dead compositor, empty or stale target: unchanged.
//   begin_fail k    k 0 descriptor, 1 command (Allocation), 2 encoder (Encoding): stays Empty
//   end_attach 0    Painting -> Prepared (one end, one attach). Any other phase: Invalid_Use.
//   end_nil 0       nil completion block while Painting: Invalid_Argument, still Painting
//   end_fail 0      injected failure after the end: one end, no attach, no commit, back to Empty
//   discard 0       Painting: one end; Prepared: dropped, never committed; Empty: harmless
//   commit 0        Prepared -> Empty with exactly one native commit (strict precondition)
//   release 0       Empty producer: free the texture and clear the storage
//   destroy 0       Empty producer: pipeline freed, compositor gone; a live target goes stale
module producer {
  type Fx = {
    allocs: int, frees: int, begins: int, ends: int, attaches: int, commits: int,
    drops: int, creates: int, destroys: int
  }
  type Prior = { comp: int, size: int, phase: int, commits: int }

  var op: str
  var arg: int
  var res: int
  var comp: int
  var gen: int
  var tsize: int
  var tgen: int
  var phase: int
  var e: Fx
  var p: Prior

  val zero: Fx = {
    allocs: 0, frees: 0, begins: 0, ends: 0, attaches: 0, commits: 0,
    drops: 0, creates: 0, destroys: 0
  }

  val prior: Prior = { comp: comp, size: tsize, phase: phase, commits: e.commits }

  action doInit: bool = all {
    op' = "init", arg' = 0, res' = 0, comp' = 0, gen' = 0, tsize' = 0, tgen' = 0, phase' = 0,
    e' = zero, p' = { comp: 0, size: 0, phase: 0, commits: 0 }
  }

  // Report only: result and prior columns change, no ownership or counter changes.
  action report(o: str, a: int, r: int): bool = all {
    op' = o, arg' = a, res' = r, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
    phase' = phase, e' = e, p' = prior
  }

  action doCreate: bool =
    if (comp == 0) all {
      op' = "create", arg' = 0, res' = 0, comp' = 1, gen' = gen + 1, tsize' = tsize, tgen' = tgen,
      phase' = phase, e' = { ...e, creates: e.creates + 1 }, p' = prior
    } else report("create", 0, 2)

  action doCreateFail(k: int): bool = all {
    comp == 0, k >= 0, k <= 3,
    // k == 3 (id exhaustion) fails after the pipeline was built, so the pipeline is created and then
    // freed on the failure path: creates and destroys both advance by one while comp stays 0.
    op' = "create_fail", arg' = k, res' = (if (k == 3) 5 else 6),
    comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen, phase' = phase,
    e' = (if (k == 3) { ...e, creates: e.creates + 1, destroys: e.destroys + 1 } else e),
    p' = prior
  }

  action doEnsure(s: int): bool = all {
    s >= 0, s <= 3, phase == 0,
    if (comp == 0) report("ensure", s, 2)
    else if (tsize != 0 and tgen != gen) report("ensure", s, 4)
    else if (s == 0) report("ensure", s, 1)
    else if (tsize == s) report("ensure", s, 0)
    else all {
      op' = "ensure", arg' = s, res' = 0, comp' = comp, gen' = gen, tsize' = s, tgen' = gen,
      phase' = phase,
      e' = { ...e, allocs: e.allocs + 1, frees: e.frees + (if (tsize != 0) 1 else 0) },
      p' = prior
    }
  }

  action doEnsureFail(s: int): bool = all {
    s >= 1, s <= 3, phase == 0, comp == 1, tsize != s, tsize == 0 or tgen == gen,
    report("ensure_fail", s, 5)
  }

  action doBegin: bool =
    if (phase != 0 or comp == 0 or tsize == 0) report("begin", 0, 2)
    else if (tgen != gen) report("begin", 0, 4)
    else all {
      op' = "begin", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
      phase' = 1, e' = { ...e, begins: e.begins + 1 }, p' = prior
    }

  action doBeginFail(k: int): bool = all {
    k >= 0, k <= 2, phase == 0, comp == 1, tsize != 0, tgen == gen,
    report("begin_fail", k, if (k == 2) 7 else 5)
  }

  action doEndAttach: bool =
    if (phase != 1) report("end_attach", 0, 2)
    else all {
      op' = "end_attach", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = tsize,
      tgen' = tgen, phase' = 2, e' = { ...e, ends: e.ends + 1, attaches: e.attaches + 1 },
      p' = prior
    }

  action doEndNil: bool = all {
    phase == 1,
    report("end_nil", 0, 1)
  }

  action doEndFail: bool = all {
    phase == 1,
    op' = "end_fail", arg' = 0, res' = 7, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
    phase' = 0, e' = { ...e, ends: e.ends + 1 }, p' = prior
  }

  action doDiscard: bool =
    if (phase == 1) all {
      op' = "discard", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
      phase' = 0, e' = { ...e, ends: e.ends + 1 }, p' = prior
    } else if (phase == 2) all {
      op' = "discard", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
      phase' = 0, e' = { ...e, drops: e.drops + 1 }, p' = prior
    } else report("discard", 0, 0)

  action doCommit: bool = all {
    phase == 2,
    op' = "commit", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = tsize, tgen' = tgen,
    phase' = 0, e' = { ...e, commits: e.commits + 1 }, p' = prior
  }

  action doRelease: bool = all {
    phase == 0,
    op' = "release", arg' = 0, res' = 0, comp' = comp, gen' = gen, tsize' = 0, tgen' = 0,
    phase' = 0, e' = { ...e, frees: e.frees + (if (tsize != 0) 1 else 0) }, p' = prior
  }

  action doDestroy: bool = all {
    phase == 0,
    if (comp == 0) report("destroy", 0, 0)
    else all {
      op' = "destroy", arg' = 0, res' = 0, comp' = 0, gen' = gen, tsize' = tsize, tgen' = tgen,
      phase' = 0, e' = { ...e, destroys: e.destroys + 1 }, p' = prior
    }
  }

  val safe: bool = and {
    phase >= 0, phase <= 2,
    comp == 0 or comp == 1,
    res >= 0, res <= 7,
    tsize >= 0, tsize <= 3,
    (tsize == 0) == (tgen == 0),
    tgen <= gen,
    // Ownership balance: a texture exists exactly while one allocation is unmatched.
    e.allocs - e.frees == (if (tsize != 0) 1 else 0),
    e.creates - e.destroys == comp,
    // The producer ledger is the handles alone: every begin is ended once, every attachment is
    // committed, dropped or pending, and a commit never exceeds an attachment.
    e.begins == e.ends + (if (phase == 1) 1 else 0),
    e.attaches == e.commits + e.drops + (if (phase == 2) 1 else 0),
    e.commits <= e.attaches,
    e.attaches <= e.ends,
    // A live producer needs a live compositor and a target of its own generation.
    phase != 0 implies (comp == 1 and tsize != 0 and tgen == gen),
    // A rejected step changes nothing but the report (an injected post-end failure ends once).
    (res != 0 and op != "end_fail") implies (
      tsize == p.size and phase == p.phase and comp == p.comp and e.commits == p.commits
    ),
    // Commit comes only from Prepared and consumes it with exactly one commit.
    (op == "commit") implies (p.phase == 2 and phase == 0 and e.commits == p.commits + 1),
    // Nothing but commit commits: discard and every failure leave the commit count alone.
    (op != "commit") implies (e.commits == p.commits),
    // Success with a target means the target belongs to the current generation.
    (op == "ensure" and res == 0) implies (tgen == gen and tsize == arg),
    (op == "begin" and res == 0) implies (phase == 1 and p.phase == 0),
    (op == "end_attach" and res == 0) implies (phase == 2 and p.phase == 1),
    (op == "end_fail") implies (phase == 0 and p.phase == 1 and res == 7),
    (op == "discard") implies (phase == 0 and res == 0),
    (op == "release") implies (tsize == 0 and tgen == 0 and phase == 0),
    (op == "destroy") implies (comp == 0 and phase == 0)
  }

  action init = doInit

  action stepEnsure = {
    nondet s = 0.to(3).oneOf()
    doEnsure(s)
  }

  action stepEnsureFail = {
    nondet s = 1.to(3).oneOf()
    doEnsureFail(s)
  }

  action stepCreateFail = {
    nondet k = 0.to(3).oneOf()
    doCreateFail(k)
  }

  action stepBeginFail = {
    nondet k = 0.to(2).oneOf()
    doBeginFail(k)
  }

  // Seeded nondeterministic relation. Every branch is guarded by its own preconditions.
  action step = any {
    doCreate, stepCreateFail, stepEnsure, stepEnsureFail, doBegin, stepBeginFail,
    doEndAttach, doEndNil, doEndFail, doDiscard, doCommit, doRelease, doDestroy
  }

  // ---- directed witnesses (named, one ITF trace each) ---------------------------------------

  run successAndReuseTest =
    init
      .then(doCreate).expect(safe and comp == 1 and gen == 1)
      .then(doEnsure(1)).expect(safe and tsize == 1 and tgen == 1 and e.allocs == 1)
      .then(doBegin).expect(safe and phase == 1)
      .then(doEndAttach).expect(safe and phase == 2 and e.ends == 1 and e.attaches == 1)
      .then(doCommit).expect(safe and phase == 0 and e.commits == 1)
      .then(doEnsure(1)).expect(safe and e.allocs == 1 and e.frees == 0 and res == 0)
      .then(doBegin).expect(safe and phase == 1)
      .then(doEndAttach).expect(safe and phase == 2)
      .then(doCommit).expect(safe and e.commits == 2)
      .then(doRelease).expect(safe and tsize == 0 and e.allocs == 1 and e.frees == 1)
      .then(doDestroy).expect(safe and comp == 0 and e.creates == 1 and e.destroys == 1)

  run changedExtentAndRollbackTest =
    init
      .then(doCreate)
      .then(doEnsure(1)).expect(safe and tsize == 1 and e.allocs == 1)
      .then(doEnsure(2)).expect(safe and tsize == 2 and e.allocs == 2 and e.frees == 1)
      .then(doEnsure(0)).expect(safe and res == 1 and tsize == 2 and e.allocs == 2)
      .then(doEnsureFail(3)).expect(safe and res == 5 and tsize == 2 and e.allocs == 2)
      .then(doEnsure(3)).expect(safe and tsize == 3 and e.allocs == 3 and e.frees == 2)
      .then(doEnsure(3)).expect(safe and e.allocs == 3)
      .then(doRelease).expect(safe and e.frees == 3)
      .then(doEnsureFail(1)).expect(safe and res == 5 and tsize == 0 and e.allocs == 3)
      .then(doDestroy)

  run painterRejectionTest =
    init
      .then(doCreate)
      .then(doEnsure(2))
      .then(doBeginFail(0)).expect(safe and phase == 0 and res == 5)
      .then(doBeginFail(1)).expect(safe and phase == 0 and res == 5)
      .then(doBeginFail(2)).expect(safe and phase == 0 and res == 7 and e.begins == 0)
      .then(doBegin).expect(safe and phase == 1)
      .then(doBegin).expect(safe and phase == 1 and res == 2 and e.begins == 1)
      .then(doDiscard).expect(safe and phase == 0 and e.ends == 1 and e.attaches == 0 and e.commits == 0)
      .then(doDiscard).expect(safe and phase == 0 and e.ends == 1)
      .then(doBegin).expect(safe and phase == 1)
      .then(doEndNil).expect(safe and phase == 1 and res == 1 and e.ends == 1)
      .then(doDiscard).expect(safe and phase == 0 and e.ends == 2)

  run discardAfterAttachmentTest =
    init
      .then(doCreate)
      .then(doEnsure(1))
      .then(doBegin)
      .then(doEndAttach).expect(safe and phase == 2 and e.attaches == 1)
      .then(doDiscard).expect(safe and phase == 0 and e.drops == 1 and e.commits == 0)
      .then(doBegin).expect(safe and phase == 1)
      .then(doEndAttach)
      .then(doCommit).expect(safe and e.commits == 1 and e.drops == 1)

  run postEndAttachFailureTest =
    init
      .then(doCreate)
      .then(doEnsure(3))
      .then(doBegin)
      .then(doEndFail).expect(safe and phase == 0 and res == 7 and e.ends == 1 and e.attaches == 0 and e.commits == 0)
      .then(doBegin).expect(safe and phase == 1)
      .then(doEndAttach).expect(safe and phase == 2 and e.ends == 2 and e.attaches == 1)
      .then(doCommit).expect(safe and e.commits == 1)

  run repeatedInvalidTransitionsTest =
    init
      .then(doEndAttach).expect(safe and res == 2 and phase == 0)
      .then(doBegin).expect(safe and res == 2 and phase == 0)
      .then(doEnsure(1)).expect(safe and res == 2 and tsize == 0)
      .then(doCreate)
      .then(doCreate).expect(safe and res == 2 and comp == 1 and gen == 1 and e.creates == 1)
      .then(doBegin).expect(safe and res == 2 and phase == 0)
      .then(doEnsure(1))
      .then(doBegin)
      .then(doBegin).expect(safe and res == 2 and phase == 1 and e.begins == 1)
      .then(doEndAttach)
      .then(doEndAttach).expect(safe and res == 2 and phase == 2 and e.ends == 1)
      .then(doDiscard)
      .then(doDiscard).expect(safe and res == 0 and e.drops == 1)
      .then(doRelease)
      .then(doRelease).expect(safe and e.frees == 1)
      .then(doDestroy)
      .then(doDestroy).expect(safe and e.destroys == 1)

  run createFailureTest =
    init
      .then(doCreateFail(0)).expect(safe and res == 6 and comp == 0 and e.creates == 0)
      .then(doCreateFail(1)).expect(safe and res == 6 and comp == 0)
      .then(doCreateFail(2)).expect(safe and res == 6 and comp == 0)
      .then(doCreateFail(3)).expect(safe and res == 5 and comp == 0 and gen == 0 and e.creates == 1 and e.destroys == 1)
      .then(doCreate).expect(safe and comp == 1 and gen == 1)

  run destroyWithSurvivingTargetTest =
    init
      .then(doCreate)
      .then(doEnsure(2))
      .then(doDestroy).expect(safe and comp == 0 and tsize == 2 and tgen == 1 and e.frees == 0)
      .then(doEnsure(2)).expect(safe and res == 2 and tsize == 2)
      .then(doBegin).expect(safe and res == 2 and phase == 0)
      .then(doRelease).expect(safe and tsize == 0 and e.allocs == 1 and e.frees == 1)

  run teardownAndReinitTest =
    init
      .then(doCreate)
      .then(doEnsure(1))
      .then(doDestroy)
      .then(doCreate).expect(safe and comp == 1 and gen == 2 and tgen == 1)
      .then(doEnsure(1)).expect(safe and res == 4 and tsize == 1 and tgen == 1 and e.allocs == 1)
      .then(doBegin).expect(safe and res == 4 and phase == 0)
      .then(doRelease).expect(safe and tsize == 0 and tgen == 0 and e.frees == 1)
      .then(doEnsure(1)).expect(safe and res == 0 and tgen == 2 and e.allocs == 2)
      .then(doBegin)
      .then(doEndAttach)
      .then(doCommit).expect(safe and e.commits == 1)

  run endsInPaintingTest =
    init
      .then(doCreate)
      .then(doEnsure(1))
      .then(doBegin).expect(safe and phase == 1 and e.begins == 1 and e.ends == 0)

  run endsInPreparedTest =
    init
      .then(doCreate)
      .then(doEnsure(1))
      .then(doBegin)
      .then(doEndAttach).expect(safe and phase == 2 and e.attaches == 1 and e.commits == 0)
}
