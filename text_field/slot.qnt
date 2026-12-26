// Ownership of one native view by at most one of two fields. Tokens are distinct
// deliveries, so a lost or repeated delivery is visible in the documents.
// `deny` is the application's validator refusing a commit at the deferred or immediate
// unmark: the composition is cancelled after one "Rejected" refusal. It does not affect
// messages from the input method itself.
module slot {
  type Field = { doc: List[int], mark: int }
  var op: str
  var arg: int      // target field for show, otherwise 0
  var commit: bool  // resolution policy for show and blur; the new veto for veto
  var deny: bool    // the validator refuses commits
  var done: bool    // what show or blur returned: false while the request is queued
  var refusals: int
  var reason: str   // last refusal reason, "none" before the first
  var active: int   // 0 none, 1, 2
  var pending: str  // "none", "show", "blur"
  var target: int
  var policy: bool
  var pinned: bool  // a key event is being interpreted
  var f1: Field
  var f2: Field
  var holds: int    // token the input method still holds
  var fresh: int
  var dropped: Set[int] // cancelled by policy, Escape or refusal

  pure val empty: Field = { doc: [], mark: 0 }
  pure val TOKENS = 6
  pure def settle(f: Field, keep: bool): Field =
    if (f.mark == 0) f
    else if (keep) { doc: f.doc.append(f.mark), mark: 0 }
    else { doc: f.doc, mark: 0 }
  val current: Field = if (active == 1) f1 else if (active == 2) f2 else empty

  action keep = all { active' = active, pending' = pending, target' = target, policy' = policy, pinned' = pinned }
  action store(f: Field): bool = all {
    f1' = if (active == 1) f else f1,
    f2' = if (active == 2) f else f2
  }
  action init = all {
    op' = "init", arg' = 0, commit' = false, active' = 1, pending' = "none", target' = 0,
    policy' = false, pinned' = false, f1' = empty, f2' = empty, holds' = 0, fresh' = 1, dropped' = Set(),
    deny' = false, done' = false, refusals' = 0, reason' = "none"
  }
  action tag(name: str, a: int, c: bool): bool = all { op' = name, arg' = a, commit' = c }
  action same(d: bool): bool = all { deny' = deny, done' = d, refusals' = refusals, reason' = reason }

  // Resolve the outgoing composition once, then change the owner.
  action finish(kind: str, dest: int, c: bool, d: bool): bool = {
    val vetoed = c and deny and current.mark != 0
    val kept = c and not(vetoed)
    all {
    store(settle(current, kept)),
    dropped' = if (current.mark != 0 and not(kept)) dropped.union(Set(current.mark)) else dropped,
    holds' = if (current.mark != 0) 0 else holds,
    deny' = deny,
    done' = d,
    refusals' = if (vetoed) refusals + 1 else refusals,
    reason' = if (vetoed) "Rejected" else reason,
    active' = if (kind == "show") dest else active,
    pending' = "none", target' = 0, policy' = false,
    fresh' = fresh
    }
  }
  action show(dest: int, c: bool): bool = all {
    tag("show", dest, c),
    if (dest == active) all { active' = active, pending' = "none", target' = 0, policy' = false,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned, same(true) }
    else if (pinned) all { active' = active, pending' = "show", target' = dest, policy' = c,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned, same(false) }
    else all { finish("show", dest, c, true), pinned' = pinned }
  }
  action blur(c: bool): bool = all {
    tag("blur", 0, c), active != 0,
    if (pinned) all { active' = active, pending' = if (pending == "show") "show" else "blur",
        target' = target, policy' = if (pending == "show") policy else c,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned, same(false) }
    else all { finish("blur", 0, c, true), pinned' = pinned }
  }
  action keyBegin = all {
    tag("keyBegin", 0, false), active != 0, not(pinned), pinned' = true,
    active' = active, pending' = pending, target' = target, policy' = policy,
    f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, same(false)
  }
  action keyEnd = all {
    tag("keyEnd", 0, false), pinned, pinned' = false,
    if (pending == "none") all { active' = active, pending' = pending, target' = target, policy' = policy,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, same(false) }
    else finish(pending, target, policy, false)
  }
  action veto(c: bool): bool = all {
    tag("veto", 0, c), keep, f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped,
    deny' = c, done' = false, refusals' = refusals, reason' = reason
  }
  // setMarkedText: a new composition, or an update of the held one.
  action mark = all {
    tag("mark", 0, false), active != 0, fresh <= TOKENS, keep,
    store({ doc: current.doc, mark: fresh }),
    dropped' = if (current.mark != 0) dropped.union(Set(current.mark)) else dropped,
    holds' = fresh, fresh' = fresh + 1, same(false)
  }
  // insertText: the input method delivers the token it holds, or a new one.
  action insert = all {
    tag("insert", 0, false), active != 0, keep, holds != 0 or fresh <= TOKENS,
    val t = if (holds != 0) holds else fresh
    all {
      store({ doc: current.doc.append(t), mark: 0 }),
      dropped' = if (current.mark != 0 and current.mark != t) dropped.union(Set(current.mark)) else dropped,
      holds' = 0, fresh' = if (holds != 0) fresh else fresh + 1, same(false)
    }
  }
  action escape = all {
    tag("escape", 0, false), active != 0, current.mark != 0, keep,
    store({ doc: current.doc, mark: 0 }), dropped' = dropped.union(Set(current.mark)),
    holds' = 0, fresh' = fresh, same(false)
  }
  action step = {
    nondet dest = 0.to(2).oneOf()
    nondet c = Set(true, false).oneOf()
    any { show(dest, c), blur(c), keyBegin, keyEnd, mark, insert, escape, veto(c) }
  }

  pure def countOf(l: List[int], t: int): int = l.foldl(0, (n, x) => if (x == t) n + 1 else n)
  val once: bool = 1.to(fresh - 1).forall(t =>
    countOf(f1.doc, t) + countOf(f2.doc, t)
      + (if (f1.mark == t) 1 else 0) + (if (f2.mark == t) 1 else 0)
      + (if (dropped.contains(t)) 1 else 0) == 1)
  val safe: bool = and {
    once,
    f1.mark != 0 implies active == 1,
    f2.mark != 0 implies active == 2,
    holds == current.mark,
    pending != "none" implies pinned,
    pending != "show" implies target == 0,
    pinned implies active != 0
  }
  run deferredSwapTest = init.then(keyBegin).then(mark).then(show(2, true))
    .expect(active == 1 and pending == "show" and f1.mark == 1)
    .then(insert).expect(f1.doc == [1] and f2.doc == [])
    .then(keyEnd).expect(active == 2 and pending == "none" and f1.doc == [1])
    .then(insert).expect(f2.doc == [2] and f1.doc == [1])
  run acceptedDeferredCommitTest = init.then(keyBegin).then(mark).then(show(2, true))
    .expect(not(done) and active == 1 and pending == "show" and f1.mark == 1)
    .then(keyEnd).expect(active == 2 and f1.doc == [1] and f2.doc == [] and refusals == 0 and dropped == Set())
    .then(insert).expect(f2.doc == [2] and f1.doc == [1])
  run vetoedDeferredCommitTest = init.then(veto(true)).then(keyBegin).then(mark).then(show(2, true))
    .expect(not(done) and active == 1 and pending == "show" and f1.mark == 1 and refusals == 0)
    .then(keyEnd).expect(active == 2 and pending == "none" and f1.doc == [] and f1.mark == 0 and holds == 0
      and refusals == 1 and reason == "Rejected" and dropped == Set(1))
    .then(insert).expect(f2.doc == [2] and f1.doc == [])
  run commitOnSwapTest = init.then(mark).then(show(2, true)).expect(f1.doc == [1] and holds == 0)
    .then(insert).expect(f2.doc == [2])
  run cancelOnBlurTest = init.then(insert).then(mark).then(blur(false))
    .expect(active == 1 and f1.doc == [1] and f1.mark == 0 and holds == 0)
    .then(insert).expect(f1.doc == [1, 3])
  run latestSwapWinsTest = init.then(keyBegin).then(show(2, true)).then(show(0, false)).then(keyEnd)
    .expect(active == 0).then(show(1, true)).expect(active == 1)
}
