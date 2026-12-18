// One transaction. Original scale 1, points 3 by 2, revision and sequence 1.
// phase 0 idle, 1 seeking, 2 held, 3 restoring, 4 verified, 5 failed
// effect 0 none, 1 redraw, 2 move then redraw, 3 restore then redraw,
//        4 release, 5 best effort undo and release
module scale {
  type A = { op: str, want: int, available: bool, applied: bool,
    backing: int, px: int, py: int, rev: int, seq: int,
    shown: bool, coherent: bool, original: bool }
  type S = { phase: int, target: int, baseRev: int, lastRev: int, lastScale: int,
    floorSeq: int, changed: bool, left: int, moved: bool, cause: str }
  type R = { state: S, status: str, effect: int }
  var act: A
  var s: S
  var status: str
  var effect: int
  var before: S

  pure val zero: S = { phase: 0, target: 1, baseRev: 1, lastRev: 1, lastScale: 1,
    floorSeq: 1, changed: false, left: 0, moved: false, cause: "none" }
  pure val seed: A = { op: "init", want: 2, available: true, applied: true,
    backing: 2, px: 6, py: 4, rev: 2, seq: 2,
    shown: true, coherent: true, original: false }

  pure def result(x: S, st: str, fx: int): R = { state: x, status: st, effect: fx }
  pure def rollback(x: S, why: str): R =
    result({ ...x, phase: 3, cause: why, target: 1, left: 3,
      baseRev: x.lastRev, changed: x.lastScale != 1 },
      "restoring", if (x.moved) 3 else 1)
  pure def abortRun(x: S, why: str): R =
    result({ ...x, phase: 5, left: 0 }, why, if (x.moved) 5 else 4)

  pure def observe(x: S, a: A): R = {
    val valid = a.shown and a.coherent and a.seq > x.floorSeq and
      a.rev >= x.lastRev and (a.rev > x.lastRev or a.backing == x.lastScale) and (not(x.changed) or a.rev > x.baseRev) and
      a.backing == x.target and a.px == 3 * x.target and a.py == 2 * x.target and
      (x.phase != 3 or a.original)
    val seen = { ...x, floorSeq: if (a.seq > x.floorSeq) a.seq else x.floorSeq,
      lastScale: if (a.rev > x.lastRev) a.backing else x.lastScale,
      lastRev: if (a.rev > x.lastRev) a.rev else x.lastRev }
    if (valid) {
      if (x.phase == 3) result({ ...seen, phase: 4, left: 0 }, "restored", 4)
      else result({ ...seen, phase: 2, left: 0 }, "ready", 0)
    } else if (x.left > 1) result({ ...seen, left: x.left - 1 }, "retry", 1)
    else if (x.phase == 3) abortRun(seen, "restore_failed")
    else rollback(seen, "timeout")
  }

  pure def transition(x: S, a: A): R = {
    if (x.phase >= 4 and a.op == "new") result(zero, "idle", 0)
    else if (x.phase == 0 and a.op == "begin") {
      val seek = { ...x, phase: 1, target: a.want, changed: a.want != 1,
        moved: a.want != 1, left: 3 }
      if (a.want != 1 and a.want != 2) result(x, "invalid", 0)
      else if (a.want == 2 and not(a.available)) rollback(x, "unavailable")
      else if (not(a.applied)) rollback(seek, "setup")
      else result(seek, "pending", if (seek.moved) 2 else 1)
    } else if (x.phase == 0 or x.phase >= 4) result(x, "phase", 0)
    else if (a.op == "close") abortRun(x, "closed")
    else if (a.op == "fault" or a.op == "timeout") {
      if (x.phase == 3) abortRun(x, "restore_failed")
      else rollback(x, a.op)
    } else if (a.op == "cancel" and x.phase != 3) rollback(x, "cancel")
    else if (a.op == "finish" and x.phase == 2) rollback(x, "complete")
    else if (a.op == "sample" and (x.phase == 1 or x.phase == 3)) observe(x, a)
    else result(x, "phase", 0)
  }

  action init = all {
    act' = seed, s' = zero, before' = zero, status' = "idle", effect' = 0
  }
  action drive(a: A): bool = {
    val r = transition(s, a)
    all { act' = a, before' = s, s' = r.state, status' = r.status, effect' = r.effect }
  }
  pure val start = { ...seed, op: "begin" }
  pure val sample = { ...seed, op: "sample" }
  pure val home = { ...sample, backing: 1, px: 3, py: 2, original: true, rev: 3, seq: 3 }
  action step = {
    nondet choice = 0.to(11).oneOf()
    nondet bad = 0.to(10).oneOf()
    nondet opName = Set("begin","sample","cancel","close","finish","fault","timeout").oneOf()
    val normal = if (s.phase == 0 or s.phase >= 4) "begin"
      else if (s.phase == 2) "finish" else "sample"
    val k = s.target
    val a = { ...seed, op: if (choice < 3) opName else normal,
      want: if (bad == 1) 0 else if (bad == 2) 1 else 2,
      available: bad != 3, applied: bad != 4,
      backing: if (bad == 1) 3 - k else k,
      px: if (bad == 2) 0 else 3 * k, py: if (bad == 3) 3 else 2 * k,
      seq: if (bad == 4) s.floorSeq else s.floorSeq + 1,
      rev: if (bad == 5) s.baseRev else s.lastRev + 1,
      shown: bad != 6, coherent: bad != 7, original: bad != 8 }
    if (s.phase >= 4 and choice >= 3) drive({ ...seed, op: "new" }) else drive(a)
  }

  val safe = all {
    s.left >= 0, s.left <= 3,
    (s.phase == 1 or s.phase == 3) == (s.left > 0),
    s.target == 1 or s.target == 2,
    (act.op != "new") implies (s.floorSeq >= before.floorSeq and s.lastRev >= before.lastRev),
    (status == "ready" or status == "restored") implies (all {
      act.op == "sample", act.shown, act.coherent, act.seq > before.floorSeq,
      act.rev >= before.lastRev, before.changed implies (act.rev > before.baseRev),
      (act.rev == before.lastRev) implies (act.backing == before.lastScale),
      act.backing == before.target, act.px == 3 * act.backing, act.py == 2 * act.backing
    }),
    (status == "ready") implies (before.phase == 1 and s.phase == 2 and effect == 0),
    (status == "restored") implies (before.phase == 3 and s.phase == 4 and
      act.original and act.backing == 1 and effect == 4),
    (s.phase == 3 or s.phase == 4) implies (s.target == 1 and s.cause != "none"),
    (status == "phase" or status == "invalid") implies (s == before and effect == 0),
    (effect == 2) implies (act.available and act.applied and act.want == 2),
    (effect == 3) implies (s.moved and s.phase == 3),
    (s.phase == 5) implies (status != "restored" and status != "ready")
  }

  run roundTripTest = init.then(drive(start)).then(drive(sample))
    .expect(safe and status == "ready")
    .then(drive({ ...seed, op: "finish" })).expect(safe and effect == 3)
    .then(drive(home)).expect(safe and status == "restored" and s.cause == "complete")
  run unavailableTest = init.then(drive({ ...start, available: false }))
    .expect(safe and s.cause == "unavailable" and effect == 1)
    .then(drive(home)).expect(safe and status == "restored" and s.cause == "unavailable")
  run staleTest = init.then(drive(start))
    .then(drive({ ...sample, rev: 1 })).expect(safe and status == "retry")
    .then(drive(sample)).then(drive(sample)).expect(safe and s.cause == "timeout")
    .then(drive({ ...home, original: false })).expect(safe and status == "retry")
    .then(drive({ ...seed, op: "timeout" })).expect(safe and status == "restore_failed")
  run partialTest = init.then(drive({ ...start, applied: false }))
    .expect(safe and effect == 3 and s.cause == "setup")
    .then(drive({ ...seed, op: "close" })).expect(safe and status == "closed" and effect == 5)
  run conflictingRevisionTest = init.then(drive(start))
    .then(drive({ ...home, rev: 2, seq: 2 })).expect(safe and status == "retry")
    .then(drive({ ...sample, seq: 3 })).expect(safe and status == "retry")
    .then(drive({ ...sample, seq: 4, rev: 3 })).expect(safe and status == "ready")
  run sameScaleTest = init.then(drive({ ...start, want: 1 }))
    .expect(safe and effect == 1 and not(s.moved))
    .then(drive({ ...home, rev: 1, seq: 2 })).expect(safe and status == "ready")
    .then(drive({ ...seed, op: "cancel" })).expect(safe and s.cause == "cancel")
    .then(drive({ ...home, rev: 1, seq: 2 })).expect(safe and status == "retry")
    .then(drive({ ...home, rev: 1 })).expect(safe and status == "restored" and s.cause == "cancel")
}
