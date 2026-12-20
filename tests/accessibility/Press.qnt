module Press {
  var generation: int
  var live: bool
  var isEnabled: bool
  var op: str
  var target: int
  var accepted: bool
  var emittedId: int
  var emittedGeneration: int
  var queued: int

  action init = all {
    generation' = 1, live' = true, isEnabled' = true, op' = "init",
    target' = 0, accepted' = false, emittedId' = 0, emittedGeneration' = 0, queued' = 0
  }
  action publish(e: bool): bool = all {
    generation == 1, generation' = 2, live' = true, isEnabled' = e,
    op' = "publish", target' = 0, accepted' = false, emittedId' = 0, emittedGeneration' = 0, queued' = queued
  }
  action invalidate = all {
    generation' = generation, live' = false, isEnabled' = isEnabled,
    op' = "invalidate", target' = 0, accepted' = false, emittedId' = 0, emittedGeneration' = 0, queued' = queued
  }
  action press(g: int): bool = all {
    generation' = generation, live' = live, isEnabled' = isEnabled,
    op' = "press", target' = g,
    accepted' = (live and isEnabled and g == generation and queued < 16),
    emittedId' = if (live and isEnabled and g == generation and queued < 16) 42 else 0,
    emittedGeneration' = if (live and isEnabled and g == generation and queued < 16) g else 0,
    queued' = if (live and isEnabled and g == generation and queued < 16) queued + 1 else queued
  }
  action fill = all {
    queued == 0, generation' = generation, live' = live, isEnabled' = isEnabled,
    op' = "fill", target' = 0, accepted' = false, emittedId' = 0,
    emittedGeneration' = 0, queued' = 15
  }
  action step = if (queued >= 15 and live and isEnabled)
    press(generation)
  else any { publish(true), publish(false), invalidate, fill, press(1), press(2) }
  val safe = and {
    generation >= 1, generation <= 2, queued >= 0, queued <= 16,
    accepted implies (op == "press" and live and isEnabled and target == generation and emittedId == 42 and emittedGeneration == target),
    not(accepted) implies (emittedId == 0 and emittedGeneration == 0)
  }
}
