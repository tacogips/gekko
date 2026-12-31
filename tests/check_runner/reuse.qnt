// When scripts/check_runner.py may reuse a pass: observe, record, change, eligible, reuse.
// Values: 0 is absent, 1 and 2 are two contents. A listing is an input of its own.
// The profile makes `reads` the only inputs the task can observe.
module reuse {
  pure val INPUTS = Set("file", "listing", "outside", "service")
  // What a record can hold. A service, the clock or a retained store cannot be recorded.
  pure val RECORDABLE = Set("file", "listing", "outside")
  pure val POLICY = 2

  var world: str -> int
  var reads: Set[str]
  var phase: str
  // Inputs when the task started, and when a pass was last recorded.
  var before: str -> int
  var passed: str -> int
  // 0: no record. Otherwise the policy version that wrote it.
  var version: int
  var changes: int
  // Set at the moment a run is declared passed with a reused verdict.
  var reused: bool
  var sound: bool

  def same(a: str -> int, b: str -> int, over: Set[str]): bool = over.forall(i => a.get(i) == b.get(i))
  def eligible(r: Set[str]): bool = r.subseteq(RECORDABLE)

  action init = {
    nondet r = INPUTS.powerset().oneOf()
    nondet old = Set(0, 1).oneOf()
    all {
      world' = INPUTS.mapBy(_ => 0),
      reads' = r,
      phase' = "idle",
      before' = INPUTS.mapBy(_ => 0),
      // An old record was written by policy 1, which knew nothing about listings.
      passed' = INPUTS.mapBy(i => if (i == "listing") 1 else 0),
      version' = old,
      changes' = 0,
      reused' = false,
      sound' = true,
    }
  }

  action keep = all { world' = world, reads' = reads, changes' = changes }
  action keepRecord = all { before' = before, passed' = passed, version' = version }
  action keepVerdict = all { reused' = reused, sound' = sound }

  // Anybody may change any input at any time, also during a run.
  action change = all {
    changes < 3,
    nondet i = INPUTS.oneOf()
    nondet v = Set(0, 1, 2).oneOf()
    world' = world.set(i, v),
    changes' = changes + 1,
    reads' = reads, phase' = phase, keepRecord, keepVerdict,
  }

  action start = all {
    phase == "idle",
    phase' = "running",
    before' = world,
    passed' = passed, version' = version, keep, keepVerdict,
  }

  // The task passes. It is recorded only if it is eligible and its inputs did not move.
  action finish = all {
    phase == "running",
    phase' = "idle",
    if (eligible(reads) and same(before, world, reads)) all { passed' = world, version' = POLICY }
    else all { passed' = passed, version' = version },
    before' = before, keep, keepVerdict,
  }

  def matches: bool = version == POLICY and eligible(reads) and same(passed, world, reads)

  action plan = all {
    phase == "idle", matches,
    phase' = "planned",
    keep, keepRecord, keepVerdict,
  }

  // Before the run is declared passed the inputs are compared again.
  action declare = all {
    phase == "planned", matches,
    phase' = "idle",
    reused' = true,
    sound' = (sound and same(passed, world, reads)),
    keep, keepRecord,
  }

  action refuse = all {
    phase == "planned", not(matches),
    phase' = "refused",
    keep, keepRecord, keepVerdict,
  }

  action step = any { change, start, finish, plan, declare, refuse,
    all { phase == "refused", phase' = "idle", keep, keepRecord, keepVerdict } }

  // Controls: each leaves out one part of the rule.
  action declareWithoutRecheck = all {
    phase == "planned",
    phase' = "idle",
    reused' = true, sound' = (sound and same(passed, world, reads)), keep, keepRecord,
  }
  action stepNoRecheck = any { change, start, finish, plan, declareWithoutRecheck }

  action declareIf(ok: bool): bool = all {
    phase == "idle", ok,
    phase' = "idle",
    reused' = true, sound' = (sound and same(passed, world, reads)), keep, keepRecord,
  }
  action stepNoListing = any { change, start, finish,
    declareIf(version == POLICY and eligible(reads) and same(passed, world, reads.exclude(Set("listing")))) }
  action stepOldPolicy = any { change, start, finish,
    declareIf(version > 0 and eligible(reads) and same(passed, world, reads.exclude(Set("listing")))) }
  action finishUnbounded = all {
    phase == "running",
    phase' = "idle",
    passed' = world, version' = POLICY, before' = before, keep, keepVerdict,
  }
  action stepUnbounded = any { change, start, finishUnbounded,
    declareIf(version == POLICY and same(passed, world, reads.intersect(RECORDABLE))) }

  // A reused pass implies that every input that can change its verdict is equal.
  val safe = sound
  // Both must be violated: reuse happens, and a late change is caught.
  val neverReused = not(reused)
  val neverRefused = phase != "refused"
}
