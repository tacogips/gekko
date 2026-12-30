module panes {
  // 0 absent, 1 open, 2 closing. Tokens represent individual native edits.
  type State = {
    phase: List[int], focus: int, pinned: bool, pending: int,
    mark: List[int], doc: List[List[int]], policy: List[bool],
    fresh: int, owners: List[int], dropped: List[List[int]], gone: List[List[int]],
    retired: List[bool], stuck: bool, calls: List[int], requests: List[int]
  }

  var s: State
  var op: str
  var arg: int
  var commit: bool
  var done: bool

  pure val panes = Set(0, 1, 2)
  pure val ids = Set(1, 2, 3)
  pure val targets = ids.union(Set(0))

  action init = all {
    s' = {
      phase: [0, 0, 0], focus: 0, pinned: false, pending: -1,
      mark: [0, 0, 0], doc: [[], [], []], policy: [false, false, false],
      fresh: 1, owners: [], dropped: [[], [], []], gone: [[], [], []],
      retired: [false, false, false], stuck: false, calls: [0, 0, 0], requests: [0, 0, 0]
    },
    op' = "init", arg' = 0, commit' = false, done' = false
  }

  action record(name: str, p: int, c: bool, result: State, ok: bool): bool = all {
    s' = result, op' = name, arg' = p, commit' = c, done' = ok
  }

  pure def dropMark(v: State, i: int): State =
    if (v.mark[i] == 0) v
    else { ...v,
      dropped: v.dropped.replaceAt(i, v.dropped[i].append(v.mark[i])),
      mark: v.mark.replaceAt(i, 0)
    }

  pure def resolve(v: State, i: int, keep: bool): State =
    if (v.mark[i] == 0) v
    else if (keep) { ...v,
      doc: v.doc.replaceAt(i, v.doc[i].append(v.mark[i])),
      mark: v.mark.replaceAt(i, 0)
    } else dropMark(v, i)

  pure def canMove(v: State, p: int): bool =
    if (v.focus == p or v.focus == 0) true else not(v.stuck and v.mark[v.focus - 1] != 0)

  pure def move(v: State, p: int): State =
    if (v.focus == p) v
    else if (v.focus == 0) { ...v, focus: p }
    else { ...resolve(v, v.focus - 1, v.policy[v.focus - 1]), focus: p }

  pure def finishClose(v: State, i: int): State = {
    val resolved = resolve(v, i, v.policy[i] or v.stuck)
    { ...resolved,
      phase: resolved.phase.replaceAt(i, 0),
      focus: if (v.focus == i + 1) 0 else v.focus,
      gone: resolved.gone.replaceAt(i, resolved.gone[i].concat(resolved.doc[i])),
      doc: resolved.doc.replaceAt(i, []),
      policy: resolved.policy.replaceAt(i, false),
      retired: resolved.retired.replaceAt(i, true),
      calls: resolved.calls.replaceAt(i, resolved.calls[i] + 1)
    }
  }

  action open(p: int, c: bool): bool = all {
    s.phase[p - 1] == 0,
    record("open", p, c, { ...s,
      phase: s.phase.replaceAt(p - 1, 1),
      policy: s.policy.replaceAt(p - 1, c)
    }, true)
  }

  def target(p: int): bool = if (p == 0) true else s.phase[p - 1] == 1

  action focus(p: int): bool = all {
    target(p),
    if (s.pinned) record("focus", p, false, { ...s, pending: p }, false)
    else if (canMove(s, p)) record("focus", p, false, move(s, p), true)
    else record("focus", p, false, s, false)
  }

  action native(p: int): bool = all {
    target(p),
    if ((s.focus == p or not(s.pinned)) and canMove(s, p)) record("native", p, false, move(s, p), true)
    else record("native", p, false, s, false)
  }

  action close(p: int, c: bool): bool = all {
    s.phase[p - 1] == 1,
    val closing = { ...s,
      phase: s.phase.replaceAt(p - 1, 2),
      policy: s.policy.replaceAt(p - 1, c),
      requests: s.requests.replaceAt(p - 1, s.requests[p - 1] + 1),
      pending: if (s.pending == p) -1 else s.pending
    }
    if (s.pinned and s.focus == p) record("close", p, c, closing, false)
    else record("close", p, c, finishClose(closing, p - 1), true)
  }

  action keyBegin = all {
    not(s.pinned), s.focus != 0,
    record("keyBegin", 0, false, { ...s, pinned: true }, true)
  }

  action keyEnd = all {
    s.pinned,
    val released = { ...s, pinned: false, pending: -1 }
    val finished = if (s.phase[s.focus - 1] == 2) finishClose(released, s.focus - 1) else released
    val result = if (s.pending != -1 and canMove(finished, s.pending)) move(finished, s.pending) else finished
    record("keyEnd", 0, false, result, true)
  }

  action edit(p: int, marking: bool): bool = all {
    s.phase[p - 1] != 0,
    s.fresh <= 6,
    val name = if (marking) "mark" else "insert"
    if (s.focus == p and s.phase[p - 1] == 1) {
      val cleaned = dropMark(s, p - 1)
      val allocated = { ...cleaned, fresh: s.fresh + 1, owners: s.owners.append(p) }
      val result = if (marking) { ...allocated, mark: cleaned.mark.replaceAt(p - 1, s.fresh) }
        else { ...allocated, doc: cleaned.doc.replaceAt(p - 1, cleaned.doc[p - 1].append(s.fresh)) }
      record(name, p, false, result, true)
    } else record(name, p, false, s, false)
  }

  action stale(p: int): bool = all {
    s.retired[p - 1],
    record("stale", p, false, s, false)
  }

  action setStuck(b: bool): bool = record("setStuck", 0, b, { ...s, stuck: b }, true)

  action step = {
    nondet p = ids.oneOf()
    nondet targetId = targets.oneOf()
    nondet c = Bool.oneOf()
    any {
      open(p, c), focus(targetId), native(targetId), close(p, c), keyBegin, keyEnd,
      edit(p, c), stale(p), setStuck(c)
    }
  }

  pure def tokens(v: State, i: int): List[int] = {
    val stored = v.doc[i].concat(v.gone[i]).concat(v.dropped[i])
    if (v.mark[i] == 0) stored else stored.append(v.mark[i])
  }

  val safe = all {
    if (s.focus == 0) true else s.phase[s.focus - 1] != 0,
    not(s.pinned) or s.focus != 0,
    s.pending == -1 or s.pinned,
    panes.forall(i => all {
      s.mark[i] == 0 or s.focus == i + 1,
      s.phase[i] != 2 or (s.pinned and s.focus == i + 1),
      s.retired[i] == (s.calls[i] > 0),
      s.calls[i] >= 0,
      s.calls[i] + (if (s.phase[i] == 2) 1 else 0) == s.requests[i],
      tokens(s, i).indices().forall(j => {
        val t = tokens(s, i)[j]
        t > 0 and t < s.fresh and s.owners[t - 1] == i + 1
      })
    }),
    s.owners.length() == s.fresh - 1,
    Set(1, 2, 3, 4, 5, 6).filter(t => t < s.fresh).forall(t =>
      tokens(s, 0).select(x => x == t).length() +
      tokens(s, 1).select(x => x == t).length() +
      tokens(s, 2).select(x => x == t).length() == 1)
  }

  run commitThenMoveTest = init.then(open(1, true)).then(open(2, true)).then(focus(1))
    .then(edit(1, true)).then(focus(2)).expect(safe and s.doc[0] == [1] and s.focus == 2)
  run cancelThenMoveTest = init.then(open(1, false)).then(open(2, true)).then(focus(1))
    .then(edit(1, true)).then(focus(2)).expect(safe and s.dropped[0] == [1] and s.focus == 2)
  run lateInsertTest = init.then(open(1, true)).then(open(2, true)).then(focus(1))
    .then(focus(2)).then(edit(1, false)).expect(safe and not(done) and s.fresh == 1)
  run moveInsideKeyTest = init.then(open(1, true)).then(open(2, true)).then(focus(1))
    .then(keyBegin).then(focus(2)).then(edit(1, false)).then(keyEnd)
    .expect(safe and s.doc[0] == [1] and s.focus == 2)
  run latestMoveWinsTest = init.then(open(1, true)).then(open(2, true)).then(open(3, true))
    .then(focus(1)).then(keyBegin).then(focus(2)).then(focus(3)).then(keyEnd).expect(safe and s.focus == 3)
  run closeInsideKeyTest = init.then(open(1, true)).then(focus(1)).then(keyBegin)
    .then(close(1, true)).then(edit(1, false)).then(keyEnd).expect(safe and s.calls[0] == 1 and s.fresh == 1)
  run closeWhileMarkedTest = init.then(open(1, true)).then(focus(1)).then(edit(1, true))
    .then(close(1, true)).expect(safe and s.gone[0] == [1] and s.focus == 0)
  run stuckMoveTest = init.then(open(1, true)).then(open(2, true)).then(focus(1))
    .then(edit(1, true)).then(setStuck(true)).then(focus(2)).expect(safe and not(done) and s.mark[0] == 1)
  run stuckCloseTest = init.then(open(1, true)).then(focus(1)).then(edit(1, true))
    .then(setStuck(true)).then(close(1, true)).expect(safe and s.calls[0] == 1 and s.gone[0] == [1])
  run staleViewTest = init.then(open(1, true)).then(focus(1)).then(close(1, false))
    .then(open(1, true)).then(focus(1)).then(stale(1)).expect(safe and s.fresh == 1)
  run foreignMoveTest = init.then(open(1, true)).then(open(2, true)).then(focus(1))
    .then(edit(1, true)).then(keyBegin).then(native(2)).then(keyEnd).then(native(2))
    .expect(safe and s.focus == 2 and s.doc[0] == [1])
}
