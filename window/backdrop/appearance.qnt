// A stack prefix identifies the exact owned handles and AppKit edges.
// 1 window, 2 MTK, 3 root, 4 effect, 5 effect edge, 6 MTK edge, 7 content.
// phase 0 idle, 1 setup, 2 installed, 3 stopping, 4 releasing, 5 closed.
module appearance {
  type S = { phase: int, req: int, reduced: int, supported: int, title: int,
    plan: int, mode: int, reason: int, chrome: int, got: int, freed: int,
    committed: int, failed: int, nativeClosed: int, closes: int }
  var op: str
  var arg: int
  var phase: int
  var req: int
  var reduced: int
  var supported: int
  var title: int
  var plan: int
  var mode: int
  var reason: int
  var chrome: int
  var got: int
  var freed: int
  var committed: int
  var failed: int
  var nativeClosed: int
  var closes: int
  var fx: int
  var beforeDepth: int

  pure val emptyState: S = { phase: 0, req: 0, reduced: 0, supported: 0,
    title: 0, plan: 0, mode: 0, reason: 0, chrome: 0, got: 0, freed: 0,
    committed: 0, failed: 0, nativeClosed: 0, closes: 0 }
  val cur: S = { phase: phase, req: req, reduced: reduced, supported: supported,
    title: title, plan: plan, mode: mode, reason: reason, chrome: chrome,
    got: got, freed: freed, committed: committed, failed: failed, nativeClosed: nativeClosed, closes: closes }
  pure def total(m: int): int = if (m == 0) 3 else if (m == 1) 5 else 7
  pure def token(m: int, i: int): int =
    if (i == total(m)) 7 else if (m == 1 and i == 4) 6 else i
  val depth = got - freed

  action publish(o: str, a: int, s: S, e: int, prev: int): bool = all {
    op' = o, arg' = a, phase' = s.phase, req' = s.req, reduced' = s.reduced,
    supported' = s.supported, title' = s.title, plan' = s.plan, mode' = s.mode,
    reason' = s.reason, chrome' = s.chrome, got' = s.got, freed' = s.freed,
    committed' = s.committed, failed' = s.failed, nativeClosed' = s.nativeClosed, closes' = s.closes,
    fx' = e, beforeDepth' = prev
  }
  action init = publish("init", 0, emptyState, 0, 0)

  action start(k: int): bool = all {
    phase == 0 or phase == 5,
    {
      val r = k % 3
      val red = (k / 3) % 2
      val cap = (k / 6) % 2
      val t = k / 12
      val why = if (r != 0 and red == 1) 1 else if (r == 2 and cap == 0) 2 else 0
      val m = if (why == 0) r else 0
      publish("open", k, { ...emptyState, phase: 1, req: r, reduced: red,
        supported: cap, title: t, plan: m, mode: m, reason: why,
        chrome: if (why == 0) t else 0 }, 0, depth)
    }
  }
  action takeNext = all {
    phase == 1 and got < total(plan),
    publish("take", 0, { ...cur, got: got + 1 }, token(plan, got + 1), depth)
  }
  // Content may already be attached when tracking allocation fails.
  action commitInstall = all {
    phase == 1 and got == total(plan),
    publish("commit", 0, { ...cur, phase: 2, committed: 1 }, 0, depth)
  }
  action reject = all {
    phase == 1 or phase == 2,
    publish("fail", 0, { ...cur, phase: 3, failed: 1 }, 0, depth)
  }
  action reduceNow = all {
    phase == 2 and mode != 0,
    publish("reduce", 0, { ...cur, reduced: 1, mode: 0, reason: 1, chrome: 0 }, 8, depth)
  }
  action stop(k: int): bool = all {
    phase == 2,
    publish("stop", k, { ...cur, phase: 3, nativeClosed: k }, 0, depth)
  }
  // Barrier and close hook complete. No teardown before this boundary.
  action drained = all {
    phase == 3,
    publish("drain", 0, { ...cur, phase: 4 }, 0, depth)
  }
  action dropNext = all {
    phase == 4 and depth > 0,
    publish("drop", 0, { ...cur, freed: freed + 1,
      closes: if (depth == 1 and nativeClosed == 0) 1 else closes },
      10 + token(plan, depth), depth)
  }
  action finish = all {
    (phase == 4 or phase == 5) and depth == 0,
    publish("finish", 0, { ...cur, phase: 5 }, 0, depth)
  }
  action step = {
    nondet k = 0.to(23).oneOf()
    any { start(k), takeNext, commitInstall, reject, reduceNow, stop(k % 2), drained, dropNext, finish }
  }

  val safe = and {
    phase >= 0 and phase <= 5,
    0 <= freed and freed <= got and got <= total(plan),
    phase < 4 implies freed == 0,
    committed == 0 or committed == 1,
    phase <= 1 implies committed == 0,
    committed == 1 implies got == total(plan),
    phase == 2 implies (depth == total(plan) and committed == 1),
    phase >= 3 and committed == 0 implies failed == 1,
    op == "commit" implies (phase == 2 and committed == 1),
    phase == 5 implies depth == 0,
    failed == 1 implies phase >= 3,
    nativeClosed == 1 implies (phase >= 3 and got == total(plan) and closes == 0),
    closes == (if (got > 0 and depth == 0 and nativeClosed == 0) 1 else 0),
    plan == req or plan == 0,
    mode == (if (reason == 0) req else 0),
    reason == (if (req != 0 and reduced == 1) 1 else if (req == 2 and supported == 0) 2 else 0),
    chrome == (if (reason == 0) title else 0),
    mode != 0 implies mode == plan,
    plan == 2 implies supported == 1,
    op == "take" implies (depth == beforeDepth + 1 and fx == token(plan, depth)),
    op == "drop" implies (depth + 1 == beforeDepth and fx == 10 + token(plan, beforeDepth)),
    (op != "take" and op != "drop") implies
      (depth == beforeDepth and fx == (if (op == "reduce") 8 else 0))
  }

  run effectFailureTest = init.then(start(20)).then(takeNext).then(takeNext).then(takeNext)
    .then(reject).expect(safe and failed == 1 and depth == 3)
    .then(drained).then(dropNext).expect(safe and fx == 13)
    .then(dropNext).then(dropNext).then(finish).then(finish).expect(safe and closes == 1)
    .then(start(1)).expect(safe and plan == 1 and freed == 0)
  run attachmentFailureTest = init.then(start(8)).then(takeNext).then(takeNext)
    .then(takeNext).then(takeNext).then(takeNext).then(takeNext).then(reject)
    .then(drained).then(dropNext).expect(safe and fx == 16)
    .then(dropNext).expect(safe and fx == 15)
    .then(dropNext).then(dropNext).then(dropNext).then(dropNext).then(finish)
    .expect(safe and freed == 6 and failed == 1)
  run deniedTest = init.then(start(14)).expect(safe and reason == 2 and chrome == 0)
    .then(reject).then(drained).then(finish).expect(safe and closes == 0)
    .then(start(17)).expect(safe and reason == 1 and plan == 0)
  run trackingFailureTest = init.then(start(1)).then(takeNext).then(takeNext)
    .then(takeNext).then(takeNext).then(takeNext)
    .expect(safe and fx == 7 and phase == 1 and committed == 0)
    .then(reject).then(drained).then(dropNext).expect(safe and fx == 17)
    .then(dropNext).then(dropNext).then(dropNext).then(dropNext).then(finish)
    .expect(safe and failed == 1 and committed == 0 and closes == 1)
    .then(start(0)).then(takeNext).then(takeNext).then(takeNext)
    .then(commitInstall).then(reject).expect(safe and committed == 1 and failed == 1)
  run nativeTest = init.then(start(20)).then(takeNext).then(takeNext).then(takeNext)
    .then(takeNext).then(takeNext).then(takeNext).then(takeNext)
    .then(commitInstall).expect(safe and committed == 1)
    .then(reduceNow).expect(safe and mode == 0 and plan == 2 and fx == 8)
    .then(stop(1)).then(drained).then(dropNext).expect(safe and fx == 17)
    .then(dropNext).then(dropNext).then(dropNext).then(dropNext).then(dropNext)
    .then(dropNext).then(finish).expect(safe and closes == 0 and freed == 7)
}
