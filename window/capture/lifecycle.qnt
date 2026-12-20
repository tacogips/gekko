// Finite owner model. Accounting is separate from publication and disposition.
module capture_lifecycle {
  var dispositionTrue: Set[int]
  var dispositionFalse: Set[int]
  var dispositionValid: bool
  var slot: int // 0 empty, 1 staged, 2 submitted, 3 ready, 4 failed
  var id: int
  var nextId: int
  var frameId: int // acquisition identity attached to the current frame
  var published: int
  var accounted: int
  var sequence: int
  var acquisition: int
  var proposed: int
  var abandonedOther: int
  var releases: int
  var allocations: int
  var transfers: int
  var debt: int
  var committedIds: Set[int]
  var publishedIds: Set[int]
  var accountedIds: Set[int]
  var takenIds: Set[int]
  var releasedIds: Set[int]
  var closed: bool
  var stopped: bool
  var quiesced: bool
  var armed: bool

  action init = all { slot' = 0, id' = 0, nextId' = 1, frameId' = 0, published' = 0, accounted' = 0, sequence' = 0, acquisition' = 0, proposed' = 0, abandonedOther' = 0, dispositionTrue' = Set(), dispositionFalse' = Set(), dispositionValid' = true,
    releases' = 0, allocations' = 0, transfers' = 0, debt' = 0,
    committedIds' = Set(), publishedIds' = Set(), accountedIds' = Set(), takenIds' = Set(), releasedIds' = Set(), closed' = false,
    stopped' = false, quiesced' = false, armed' = false }
  action stageFor(actual: int): bool = all { actual >= 1, actual <= 2, not(closed), slot == 0, nextId <= 2, not(stopped), slot' = 1,
    id' = nextId, frameId' = actual, acquisition' = actual, proposed' = sequence + 1, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, published' = published, accounted' = accounted, nextId' = nextId + 1, allocations' = allocations + 1,
    sequence' = sequence, releases' = releases, transfers' = transfers, debt' = debt,
    committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action stage = stageFor(3 - nextId)
  action move(s: int, r: int, t: int, d: int, p: int, a: int): bool = all {
    slot' = s, releases' = releases + r, transfers' = transfers + t, debt' = debt + d,
    id' = id, frameId' = frameId, published' = published + p, accounted' = accounted + a, nextId' = nextId, sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, allocations' = allocations,
    committedIds' = committedIds, publishedIds' = if (p == 1) publishedIds.union(Set(id)) else publishedIds, accountedIds' = accountedIds, takenIds' = if (t == 1) takenIds.union(Set(id)) else takenIds, releasedIds' = if (r == 1) releasedIds.union(Set(id)) else releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action commitFor(attachedId: int, actualAcquisition: int): bool = all { slot == 1, attachedId == id, actualAcquisition == acquisition, actualAcquisition == frameId, not(stopped), not(quiesced),
    slot' = 2, debt' = debt + 1, sequence' = proposed,
    id' = id, frameId' = frameId, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther,
    published' = published, accounted' = accounted, nextId' = nextId, releases' = releases,
    allocations' = allocations, transfers' = transfers, committedIds' = committedIds.union(Set(id)), publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action rejectCommit(attachedId: int, actualAcquisition: int): bool = all { slot == 1, attachedId >= 1, attachedId <= 2, actualAcquisition >= 1, actualAcquisition <= 2, attachedId != id or actualAcquisition != acquisition or actualAcquisition != frameId, move(1, 0, 0, 0, 0, 0) }
  action commit = commitFor(id, acquisition)
  action abandonFor(other: int): bool = any { all { slot == 1, other == id, move(0, 1, 0, 0, 0, 0) }, all { slot != 0, other != id, other >= 1, other <= 2, abandonOther } }
  action abandon = abandonFor(id)
  action abandonOther = all { slot != 0, abandonedOther == 0, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther + 1,
    slot' = slot, id' = id, frameId' = frameId, acquisition' = acquisition, proposed' = proposed,
    published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence,
    releases' = releases, allocations' = allocations, transfers' = transfers, debt' = debt,
    committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action observeDisposition(committed: bool): bool = all { id > 0, not(dispositionTrue.contains(id)), not(dispositionFalse.contains(id)), (committed and committedIds.contains(id)) or (not(committed) and releasedIds.contains(id) and not(committedIds.contains(id))), dispositionTrue' = if (committed) dispositionTrue.union(Set(id)) else dispositionTrue, dispositionFalse' = if (committed) dispositionFalse else dispositionFalse.union(Set(id)), dispositionValid' = (dispositionValid and ((committed and (not(takenIds.contains(id)) or publishedIds.contains(id))) or (not(committed) and slot == 0))), abandonedOther' = abandonedOther,
    slot' = slot, id' = id, frameId' = frameId, acquisition' = acquisition, proposed' = proposed,
    published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence,
    releases' = releases, allocations' = allocations, transfers' = transfers, debt' = debt,
    committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action publish(ok: bool): bool = all { slot == 2, move(if (ok) 3 else 4, 0, 0, 0, 1, 0) }
  action take = all { slot == 3, move(0, 1, 1, 0, 0, 0) }
  action release = all { slot == 3 or slot == 4, move(0, 1, 0, 0, 0, 0) }
  action accountFor(command: int): bool = all { publishedIds.contains(command), not(accountedIds.contains(command)),
    accountedIds' = accountedIds.union(Set(command)), accounted' = accounted + 1, debt' = debt - 1,
    slot' = slot, id' = id, nextId' = nextId, frameId' = frameId, published' = published,
    sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther,
    releases' = releases, allocations' = allocations, transfers' = transfers, committedIds' = committedIds,
    publishedIds' = publishedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed,
    stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action account = any { accountFor(1), accountFor(2) }
  action close = all { not(closed), stopped, quiesced, debt == 0, not(armed), slot != 2, closed' = true,
    slot' = 0, releases' = releases + (if (slot == 0) 0 else 1),
    releasedIds' = if (slot == 0) releasedIds else releasedIds.union(Set(id)),
    id' = id, nextId' = nextId, frameId' = frameId, published' = published, accounted' = accounted,
    sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther,
    allocations' = allocations, transfers' = transfers, debt' = debt, committedIds' = committedIds,
    publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds,
    stopped' = stopped, quiesced' = quiesced, armed' = armed }
  action stop = all { not(stopped), committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = true, quiesced' = quiesced, armed' = armed,
    slot' = slot, id' = id, frameId' = frameId, published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, releases' = releases,
    allocations' = allocations, transfers' = transfers, debt' = debt }
  action quiesce = all { stopped, not(quiesced), quiesced' = true, committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, armed' = armed,
    slot' = slot, id' = id, frameId' = frameId, published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, releases' = releases,
    allocations' = allocations, transfers' = transfers, debt' = debt }
  action pump = all { quiesced, debt > 0, not(armed), armed' = true, committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced,
    slot' = slot, id' = id, frameId' = frameId, published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, releases' = releases,
    allocations' = allocations, transfers' = transfers, debt' = debt }
  action disarm = all { armed, armed' = false, committedIds' = committedIds, publishedIds' = publishedIds, accountedIds' = accountedIds, takenIds' = takenIds, releasedIds' = releasedIds, closed' = closed, stopped' = stopped, quiesced' = quiesced,
    slot' = slot, id' = id, frameId' = frameId, published' = published, accounted' = accounted, nextId' = nextId, sequence' = sequence, acquisition' = acquisition, proposed' = proposed, dispositionTrue' = dispositionTrue, dispositionFalse' = dispositionFalse, dispositionValid' = dispositionValid, abandonedOther' = abandonedOther, releases' = releases,
    allocations' = allocations, transfers' = transfers, debt' = debt }
  action step = any { stageFor(1), stageFor(2), commitFor(1, 1), commitFor(1, 2), commitFor(2, 1), commitFor(2, 2), rejectCommit(1, 1), rejectCommit(1, 2), rejectCommit(2, 1), rejectCommit(2, 2), abandonFor(1), abandonFor(2), observeDisposition(true), observeDisposition(false), close, publish(true), publish(false), take, release, account, stop, quiesce, pump, disarm }
  val safe = and { dispositionValid, dispositionTrue.subseteq(committedIds), dispositionFalse.intersect(committedIds) == Set(), releases <= allocations, allocations - releases == (if (slot == 0) 0 else 1),
    transfers == takenIds.size(), releases == releasedIds.size(), accounted == accountedIds.size(), debt == committedIds.size() - accountedIds.size(), takenIds.subseteq(publishedIds), publishedIds.subseteq(committedIds), accountedIds.subseteq(publishedIds), transfers <= releases, nextId <= 3, debt >= 0, accounted <= published,
    (slot != 0) implies frameId == acquisition, armed implies quiesced, quiesced implies stopped, closed implies (stopped and quiesced and debt == 0 and not(armed)) }
  run reuse = init.then(stage).then(abandon).then(stage).expect(safe and id == 2 and sequence == 0)
  run abandon_unrelated = init.then(stage).then(abandonFor(2)).expect(safe and slot == 1 and id == 1 and frameId == 2 and abandonedOther == 1)
  run reuse_before_account = init.then(stage).then(commit).then(publish(true)).then(take).then(stage).then(commit).then(account).expect(safe and id == 2 and frameId == 1 and sequence == 2 and debt == 1)
  run early = init.then(stage).then(commit).then(publish(true)).then(observeDisposition(true)).expect(safe and dispositionTrue.contains(1) and slot == 3 and debt == 1 and not(accountedIds.contains(1))).then(take).then(account).expect(safe and transfers == 1 and debt == 0)
  run false_disposition = init.then(stage).then(abandon).then(observeDisposition(false)).expect(safe and dispositionFalse.contains(1) and slot == 0)
  run mismatched_identity = init.then(stage).then(rejectCommit(1, 1)).then(abandonFor(2)).then(commitFor(1, 2)).then(publish(true)).expect(safe and abandonedOther == 1 and slot == 3)
  run unread_close = init.then(stage).then(commit).then(publish(true)).then(stop).then(quiesce).then(account).then(close).expect(safe and closed and transfers == 0 and releases == 1)
  run drain = init.then(stage).then(commit).then(stop).then(quiesce).then(pump).then(publish(false)).then(account).then(disarm).then(release).expect(safe and debt == 0)
}
