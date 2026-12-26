// Finite, input-driven transaction model. Offsets are UTF-16 units.
// Inputs are op, payload and veto; all other columns are observations for replay.
// The bounded documents below have an ASCII prefix and suffix and a replaceable
// middle. The newline is part of the payload, not a line separator in the model.
module multiline {
  type Snapshot = { text: str, start: int, end: int, markStart: int, markEnd: int }
  type State = { live: Snapshot, saved: Snapshot, hasSaved: bool }
  // One callback: the views it was given (accept: old and proposal; changed: old and
  // published) and the session as read while it ran.
  type Event = { name: str, kind: str, old: Snapshot, view: Snapshot, session: State }
  var op: str
  var payload: int
  var veto: bool
  var live: Snapshot
  var saved: Snapshot
  var hasSaved: bool
  var before: State
  var result: str
  // Ordered callbacks for this operation: approval observes old state; changed
  // observes the published state. A veto emits approval only.
  var events: List[Event]

  pure val texts: List[str] = ["a😀b", "aに\n本b", "a日\n本b"]
  pure val widths: List[int] = [2, 3, 3]
  pure val initial: Snapshot = { text: "a😀b", start: 1, end: 3, markStart: -1, markEnd: -1 }
  pure val emptySnapshot: Snapshot = { text: "", start: -1, end: -1, markStart: -1, markEnd: -1 }
  val current: State = { live: live, saved: saved, hasSaved: hasSaved }
  pure def marked(s: Snapshot): bool = s.markStart != -1
  pure def proposal(s: State, actionName: str, p: int): State = {
    val x = s.live
    if (actionName == "mark") {
      live: { text: texts.nth(p), start: 1 + widths.nth(p), end: 1 + widths.nth(p), markStart: 1, markEnd: 1 + widths.nth(p) },
      saved: if (s.hasSaved) s.saved else x,
      hasSaved: true
    } else if (actionName == "commit") {
      live: { text: texts.nth(p), start: 1 + widths.nth(p), end: 1 + widths.nth(p), markStart: -1, markEnd: -1 },
      saved: emptySnapshot, hasSaved: false
    } else if (actionName == "cancel" and s.hasSaved) {
      live: s.saved, saved: emptySnapshot, hasSaved: false
    } else s
  }
  pure def kindName(actionName: str): str =
    if (actionName == "mark") "Mark" else if (actionName == "commit") "Commit" else "Cancel"
  pure def callbacks(actionName: str, old: State, p: int, deny: bool): List[Event] = {
    val proposed = proposal(old, actionName, p)
    val kind = kindName(actionName)
    val approval = { name: "accept", kind: kind, old: old.live, view: proposed.live, session: old }
    if (deny) [approval]
    else [approval, { name: "changed", kind: kind, old: old.live, view: proposed.live, session: proposed }]
  }
  pure def names(es: List[Event]): List[str] = es.foldl([], (acc, e) => acc.append(e.name))
  action apply(actionName: str, p: int, deny: bool): bool = {
    val effective = actionName != "cancel" or hasSaved
    val staged = if (deny or not(effective)) current else proposal(current, actionName, p)
    all {
      op' = actionName, payload' = p, veto' = deny,
      before' = current,
      live' = staged.live, saved' = staged.saved, hasSaved' = staged.hasSaved,
      result' = if (not(effective)) "ok" else if (deny) "veto" else "ok",
      events' = if (not(effective)) [] else callbacks(actionName, current, p, deny)
    }
  }
  action init = all {
    op' = "init", payload' = 0, veto' = false,
    live' = initial, saved' = emptySnapshot, hasSaved' = false,
    before' = { live: initial, saved: emptySnapshot, hasSaved: false },
    result' = "ok", events' = []
  }
  action reset = all {
    op' = "reset", payload' = 0, veto' = false,
    live' = initial, saved' = emptySnapshot, hasSaved' = false,
    before' = current,
    result' = "ok", events' = []
  }
  action step = {
    nondet p = 1.to(2).oneOf()
    nondet deny = Set(true, false).oneOf()
    // After a commit the native caret is collapsed, so restore the selected
    // initial middle before generating another replacement operation.
    if (not(hasSaved) and live != initial) reset
    else any { apply("mark", p, deny), apply("commit", p, deny), apply("cancel", 0, deny) }
  }
  // A named deterministic scenario: multiline mark, denied commit during
  // composition, successful cancel, and a successful retry of the edit.
  run requiredTrace = init.expect(live == initial)
    .then(apply("mark", 1, false)).expect(live.text == "aに\n本b" and hasSaved)
    .then(apply("mark", 2, false)).expect(live.text == "a日\n本b" and saved == initial and
      events.nth(0).old.text == "aに\n本b" and events.nth(0).view.text == "a日\n本b")
    .then(apply("commit", 1, true)).expect(result == "veto" and live.text == "a日\n本b" and saved == initial)
    .then(apply("cancel", 0, false)).expect(live == initial and not(hasSaved))
    .then(apply("mark", 1, false)).expect(hasSaved)
    .then(apply("commit", 2, false)).expect(live.text == "a日\n本b" and not(hasSaved))
    .then(reset).expect(live == initial and not(hasSaved))
    .then(apply("mark", 1, false)).expect(hasSaved)
  val safe: bool = and {
    hasSaved == marked(live),
    hasSaved implies and { live.markStart == 1, live.markEnd > live.markStart, live.start >= live.markStart, live.end <= live.markEnd },
    not(hasSaved) implies saved == emptySnapshot,
    result == "veto" implies and { live == before.live, saved == before.saved, hasSaved == before.hasSaved, names(events) == ["accept"] },
    (op == "mark" and result == "ok" and before.hasSaved) implies saved == before.saved,
    (op == "mark" and result == "ok" and not(before.hasSaved)) implies saved == before.live,
    (op == "cancel" and result == "ok" and before.hasSaved) implies and { live == before.saved, not(hasSaved), names(events) == ["accept", "changed"] },
    (op == "cancel" and not(before.hasSaved)) implies and { live == before.live, events.length() == 0 },
    (op == "commit" and result == "ok") implies and { live.text == texts.nth(payload), not(hasSaved), names(events) == ["accept", "changed"] }
  }
}
