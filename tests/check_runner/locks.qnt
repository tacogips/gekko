// The lock order of scripts/check_runner.py: gate, quiet, slot, resource, key.
// Two slots and three agents from independent runs: agent 0 uses the named
// resource and the key, agent 1 builds under the key, agent 2 is a `machine` task.
// Any agent can die in any state; the kernel then frees what it held.
module locks {
  pure val AGENTS = Set(0, 1, 2)
  pure val SLOTS = 2
  pure val MACHINE = 2
  pure val USES_RES = Set(0, 2)
  pure val USES_KEY = Set(0, 1)

  var phase: int -> str
  var gate: Set[int]
  var quietShared: Set[int]
  var quietExclusive: Set[int]
  var slots: Set[int]
  var res: Set[int]
  var key: Set[int]

  action init = all {
    phase' = AGENTS.mapBy(_ => "idle"),
    gate' = Set(),
    quietShared' = Set(),
    quietExclusive' = Set(),
    slots' = Set(),
    res' = Set(),
    key' = Set(),
  }

  action takeGate(a: int, from: str): bool = all {
    phase.get(a) == from,
    gate == Set(),
    gate' = Set(a),
    phase' = phase.set(a, "gate"),
    quietShared' = quietShared, quietExclusive' = quietExclusive, slots' = slots, res' = res, key' = key,
  }

  action takeQuiet(a: int): bool = all {
    a != MACHINE,
    phase.get(a) == "gate",
    quietExclusive == Set(),
    quietShared' = quietShared.union(Set(a)),
    gate' = gate.exclude(Set(a)),
    phase' = phase.set(a, "quiet"),
    quietExclusive' = quietExclusive, slots' = slots, res' = res, key' = key,
  }

  action takeSlot(a: int): bool = all {
    phase.get(a) == "quiet",
    slots.size() < SLOTS,
    slots' = slots.union(Set(a)),
    phase' = phase.set(a, "slot"),
    gate' = gate, quietShared' = quietShared, quietExclusive' = quietExclusive, res' = res, key' = key,
  }

  // The machine task keeps the gate while the running holders drain.
  action drain(a: int): bool = all {
    a == MACHINE,
    phase.get(a) == "gate",
    quietShared == Set(),
    quietExclusive == Set(),
    quietExclusive' = Set(a),
    phase' = phase.set(a, "slot"),
    gate' = gate, quietShared' = quietShared, slots' = slots, res' = res, key' = key,
  }

  action takeRes(a: int): bool = all {
    USES_RES.contains(a),
    phase.get(a) == "slot",
    res == Set(),
    res' = Set(a),
    phase' = phase.set(a, "res"),
    gate' = gate, quietShared' = quietShared, quietExclusive' = quietExclusive, slots' = slots, key' = key,
  }

  def ready(a: int): str = if (USES_RES.contains(a)) "res" else "slot"

  action takeKey(a: int, from: str): bool = all {
    USES_KEY.contains(a),
    phase.get(a) == from,
    key == Set(),
    key' = Set(a),
    phase' = phase.set(a, "key"),
    gate' = gate, quietShared' = quietShared, quietExclusive' = quietExclusive, slots' = slots, res' = res,
  }

  action finishBuild(a: int): bool = all {
    phase.get(a) == "key",
    key' = key.exclude(Set(a)),
    phase' = phase.set(a, "built"),
    gate' = gate, quietShared' = quietShared, quietExclusive' = quietExclusive, slots' = slots, res' = res,
  }

  action release(a: int): bool = all {
    gate' = gate.exclude(Set(a)),
    quietShared' = quietShared.exclude(Set(a)),
    quietExclusive' = quietExclusive.exclude(Set(a)),
    slots' = slots.exclude(Set(a)),
    res' = res.exclude(Set(a)),
    key' = key.exclude(Set(a)),
    phase' = phase.set(a, "done"),
  }

  action finish(a: int): bool = all {
    phase.get(a) == (if (USES_KEY.contains(a)) "built" else ready(a)),
    release(a),
  }

  action crash(a: int): bool = all {
    phase.get(a) != "done",
    release(a),
  }

  action work(a: int): bool = any {
    takeGate(a, "idle"),
    takeQuiet(a),
    takeSlot(a),
    drain(a),
    takeRes(a),
    takeKey(a, ready(a)),
    finishBuild(a),
    finish(a),
  }

  action idleStutter = all {
    AGENTS.forall(a => phase.get(a) == "done"),
    phase' = phase, gate' = gate, quietShared' = quietShared, quietExclusive' = quietExclusive,
    slots' = slots, res' = res, key' = key,
  }

  action step = any {
    nondet a = AGENTS.oneOf()
    any { work(a), crash(a) },
    idleStutter,
  }

  // Control: agent 1 takes the key first and then asks for a slot while holding it.
  action builderWork: bool = any {
    takeKey(1, "idle"),
    takeGate(1, "key"),
    takeQuiet(1),
    takeSlot(1),
    all { phase.get(1) == "slot", release(1) },
  }

  action stepBuilderWaitsForSlot = any {
    nondet a = Set(0, 2).oneOf()
    work(a),
    builderWork,
    idleStutter,
  }

  val safe = and {
    slots.size() <= SLOTS,
    quietExclusive != Set() implies (slots == Set() and quietShared == Set()),
    res.size() <= 1,
    key.size() <= 1,
    gate.size() <= 1,
  }

  // Some action other than a crash is canAct while an agent is unfinished.
  def canAct(a: int): bool = or {
    phase.get(a) == "idle" and gate == Set(),
    phase.get(a) == "gate" and a != MACHINE and quietExclusive == Set(),
    phase.get(a) == "gate" and a == MACHINE and quietShared == Set() and quietExclusive == Set(),
    phase.get(a) == "quiet" and slots.size() < SLOTS,
    phase.get(a) == "slot" and USES_RES.contains(a) and res == Set(),
    phase.get(a) == ready(a) and USES_KEY.contains(a) and key == Set(),
    phase.get(a) == "key",
    phase.get(a) == (if (USES_KEY.contains(a)) "built" else ready(a)),
  }

  val progress = AGENTS.exists(a => phase.get(a) != "done") implies
    AGENTS.exists(a => phase.get(a) != "done" and canAct(a))

  // Same question for the control, whose builder takes the locks in the other order.
  val progressControl = AGENTS.exists(a => phase.get(a) != "done") implies or {
    Set(0, 2).exists(a => phase.get(a) != "done" and canAct(a)),
    phase.get(1) == "idle" and key == Set(),
    phase.get(1) == "key" and gate == Set(),
    phase.get(1) == "gate" and quietExclusive == Set(),
    phase.get(1) == "quiet" and slots.size() < SLOTS,
    phase.get(1) == "slot",
  }
}
