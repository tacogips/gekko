// The bounded press queue of gekko/accessibility. Identity (the pressed object is one of
// the current children) is an input of its own, independent of the publication generation.
// The queue is the ordered list of accepted ID and generation pairs: publications and
// invalidations keep it, poll takes its head and detach clears it. Press ids are a wrapping
// sequence, so a changed or reordered older entry differs from the model.
module Press {
  type Entry = { id: int, gen: int }

  var generation: int
  var attached: bool
  var live: bool
  var isEnabled: bool
  var op: str
  var target: int
  var identity: bool
  var accepted: bool
  var emittedId: int
  var emittedGeneration: int
  var queue: List[Entry]
  var nextId: int

  pure val CAPACITY = 16
  // Ids wrap after one more than the capacity: queued entries stay distinct and the model finite.
  pure val IDS = 17
  pure def following(id: int): int = (id % IDS) + 1

  action init = all {
    generation' = 1, attached' = true, live' = true, isEnabled' = true, op' = "init",
    target' = 0, identity' = true, accepted' = false, emittedId' = 0, emittedGeneration' = 0,
    queue' = [], nextId' = 1
  }
  action quiet(name: str): bool = all {
    op' = name, target' = 0, identity' = true, accepted' = false
  }
  action publish(e: bool): bool = all {
    attached, generation == 1, generation' = 2, attached' = attached, live' = true, isEnabled' = e,
    quiet("publish"), emittedId' = 0, emittedGeneration' = 0, queue' = queue, nextId' = nextId
  }
  action invalidate = all {
    attached, generation' = generation, attached' = attached, live' = false, isEnabled' = isEnabled,
    quiet("invalidate"), emittedId' = 0, emittedGeneration' = 0, queue' = queue, nextId' = nextId
  }
  action detach = all {
    attached, generation' = generation, attached' = false, live' = false, isEnabled' = isEnabled,
    quiet("detach"), emittedId' = 0, emittedGeneration' = 0, queue' = [], nextId' = nextId
  }
  action press(g: int, c: bool): bool = {
    val ok = attached and live and isEnabled and c and g == generation and queue.length() < CAPACITY
    all {
      generation' = generation, attached' = attached, live' = live, isEnabled' = isEnabled,
      op' = "press", target' = g, identity' = c, accepted' = ok,
      emittedId' = if (ok) nextId else 0,
      emittedGeneration' = if (ok) g else 0,
      queue' = if (ok) queue.append({ id: nextId, gen: g }) else queue,
      nextId' = if (ok) following(nextId) else nextId
    }
  }
  action poll = all {
    queue.length() > 0,
    generation' = generation, attached' = attached, live' = live, isEnabled' = isEnabled,
    quiet("poll"), emittedId' = queue[0].id, emittedGeneration' = queue[0].gen,
    queue' = queue.slice(1, queue.length()), nextId' = nextId
  }
  action fill = all {
    attached, queue.length() == 0,
    generation' = generation, attached' = attached, live' = live, isEnabled' = isEnabled,
    quiet("fill"), emittedId' = 0, emittedGeneration' = 0,
    queue' = range(0, 15).foldl([], (acc, i) => acc.append({ id: (nextId - 1 + i) % IDS + 1, gen: generation })),
    nextId' = (nextId - 1 + 15) % IDS + 1
  }
  action step = if (queue.length() >= 15 and live and isEnabled)
    any { press(generation, true), press(generation, false), poll }
  else any {
    publish(true), publish(false), invalidate, fill, poll,
    press(1, true), press(2, true), press(1, false), press(2, false),
    all { queue.length() > 0, not(live), detach }
  }

  val safe = and {
    generation >= 1, generation <= 2, queue.length() <= CAPACITY,
    queue.indices().forall(i => i == 0 or queue[i].id == following(queue[i - 1].id)),
    not(attached) implies (not(live) and queue.length() == 0),
    accepted implies and {
      op == "press", attached, live, isEnabled, identity, target == generation,
      queue.length() > 0, queue[queue.length() - 1] == { id: emittedId, gen: emittedGeneration },
      emittedGeneration == target
    },
    (not(accepted) and op != "poll") implies (emittedId == 0 and emittedGeneration == 0)
  }

  // Directed witnesses: the equal-generation impostor, a full queue that is polled, republished,
  // wrapped, invalidated, drained and then detached empty, and a detach that still owes presses.
  run identityTest = init.then(press(1, false)).then(press(1, true)).then(press(1, false))
  run wrapTest = init.then(fill).then(press(1, true)).then(press(1, true)).then(poll).then(poll)
    .then(publish(true)).then(press(2, true)).then(press(2, true)).then(invalidate)
    .then(press(2, true)).then(16.reps(_ => poll)).then(detach)
  run detachTest = init.then(press(1, true)).then(press(1, true)).then(invalidate).then(detach)
}
