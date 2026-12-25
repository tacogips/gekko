// Ownership of a stack of popups (popup/owner.odin). Layer k covers x = k only; x = 9 is outside.
module owner {
  // outside: 0 consume, 1 pass, 2 keep, 3 pass and keep. chord: 0 consume, 1 close and pass, 2 pass.
  type Pol = { outside: int, chord: int, report: bool, dismiss: bool, paint: bool, stay: bool }
  type Layer = { serial: int, pol: Pol, focus: int, painted: bool }
  type Act = { op: str, arg: int, pol: Pol, flag: bool }
  type Out = { consumed: bool, target: int, chosen: int, closed: int, restore: int, err: int }
  type State = { layers: List[Layer], serial: int, press: int, ptok: int, ppart: int, held: Set[int], ended: bool }

  pure val none: Out = { consumed: false, target: 0, chosen: 0, closed: 0, restore: 0, err: 0 }
  pure val plain: Pol = { outside: 0, chord: 0, report: false, dismiss: true, paint: false, stay: false }
  pure val start: State = { layers: [], serial: 0, press: 0, ptok: 0, ppart: 0, held: Set(), ended: false }

  // press: 0 none, 1 content, 2 swallow, 3 popup.
  var s: State
  var out: Out
  var act: Act
  // What the content believes and the application focus. History, not replayed.
  var contentDown: bool
  var contentKeys: Set[int]
  // Presses the popups took: their releases must never reach the content.
  var popupDown: bool
  var popupKeys: Set[int]
  var focus: int
  var ran: Set[int]
  var bad: bool

  pure def n(x: State): int = x.layers.length()
  pure def topTok(x: State): int = if (n(x) == 0) 0 else x.layers[n(x) - 1].serial
  pure def ready(l: Layer): bool = l.painted or not(l.pol.paint)

  type R = { s: State, o: Out }
  // Closes layers[at..]. The focus of the lowest closed layer comes back.
  pure def cut(r: R, at: int): R =
    if (at >= n(r.s)) r else {
      val gone = at.to(n(r.s) - 1).map(i => r.s.layers[i].serial)
      val hit = r.s.press == 3 and gone.contains(r.s.ptok)
      { s: { ...r.s, layers: r.s.layers.slice(0, at), press: if (hit) 2 else r.s.press,
             ptok: if (hit) 0 else r.s.ptok, ppart: if (hit) 0 else r.s.ppart },
        o: { ...r.o, closed: r.o.closed + n(r.s) - at, restore: r.s.layers[at].focus } }
    }
  pure def lowest(x: State, i: int): int =
    range(0, i).foldl(i, (acc, k) =>
      if (acc == i - k and acc > 0 and x.layers[acc - 1].pol.dismiss) acc - 1 else acc)
  pure def pick(r: R, i: int): R = {
    val l = r.s.layers[i]
    val c = { ...r, o: { ...r.o, chosen: l.serial } }
    if (l.pol.dismiss) cut(c, lowest(r.s, i)) else c
  }
  // Closes from the top down to `floor` while `go` holds. Returns the reached depth.
  pure def reach(x: State, floor: int, go: Pol => bool): int =
    range(0, n(x) - floor).foldl(n(x), (d, k) =>
      if (d == n(x) - k and go(x.layers[d - 1].pol)) d - 1 else d)

  pure def down(x0: State, x: int, part: int): R = {
    val x1 = { ...x0, press: 0, ptok: 0, ppart: 0 }
    if (n(x1) == 0) { s: { ...x1, press: 1 }, o: none } else {
      val k = if (x < n(x1)) x else -1
      // The blocking layer is the highest Keep above the hit layer.
      val kept = range(k + 1, n(x1)).foldl(-1, (acc, i) => if (x1.layers[i].pol.outside == 2) i else acc)
      // Closing starts at the lowest Consume or Pass above both.
      val floor = if (kept >= 0) kept else k
      val low = range(floor + 1, n(x1)).foldl(n(x1), (acc, i) =>
        if (acc == n(x1) and Set(0, 1).contains(x1.layers[i].pol.outside)) i else acc)
      val r = cut({ s: x1, o: none }, low)
      if (kept >= 0) { s: { ...r.s, press: 2 }, o: { ...r.o, consumed: true, target: x1.layers[kept].serial } }
      else if (k < 0) {
        // The press passes when every layer above the hit passes.
        val pass = range(0, n(x1)).foldl(true, (a, i) => a and Set(1, 3).contains(x1.layers[i].pol.outside))
        { s: { ...r.s, press: if (pass) 1 else 2 }, o: { ...r.o, consumed: not(pass) } }
      } else {
        val l = x1.layers[k]
        { s: { ...r.s, press: 3, ptok: l.serial, ppart: if (ready(l)) part else 0 },
          o: { ...r.o, consumed: true, target: l.serial } }
      }
    }
  }
  // Every layer above layer i is passive.
  pure def uncovered(x: State, i: int): bool =
    range(i + 1, n(x)).foldl(true, (a, j) => a and x.layers[j].pol.outside == 3)
  pure def up(x0: State, x: int, part: int): R = {
    val x1 = { ...x0, press: 0, ptok: 0, ppart: 0 }
    if (x0.press == 0) { s: x1, o: { ...none, consumed: n(x0) > 0 } }
    else if (x0.press == 1) { s: x1, o: none }
    else if (x0.press == 2) { s: x1, o: { ...none, consumed: true } }
    else {
      val r = { s: x1, o: { ...none, consumed: true, target: x0.ptok } }
      if (x < n(x1) and uncovered(x1, x) and x1.layers[x].serial == x0.ptok and part != 0 and part == x0.ppart and ready(x1.layers[x]))
        pick(r, x) else r
    }
  }
  // Keys: 0 plain, 1 Escape, 2 a chord. A fresh press.
  pure def freshKey(x: State, k: int): R =
    if (n(x) == 0) { s: x, o: none }
    else if (k == 2) {
      val d = reach(x, 0, p => p.chord == 1)
      val r = cut({ s: x, o: none }, d)
      if (d > 0 and x.layers[d - 1].pol.chord == 0) { ...r, o: { ...r.o, consumed: true, target: topTok(r.s) } } else r
    }
    else if (k == 1 and not(x.layers[n(x) - 1].pol.report)) cut({ s: x, o: { ...none, consumed: true } }, n(x) - 1)
    else { s: x, o: { ...none, consumed: true, target: topTok(x) } }
  pure def press(x: State, k: int): R = {
    val r = freshKey(x, k)
    { ...r, s: { ...r.s, held: if (r.o.consumed) x.held.union(Set(k)) else x.held.exclude(Set(k)) } }
  }

  action keep = all { contentDown' = contentDown, contentKeys' = contentKeys, popupDown' = popupDown, popupKeys' = popupKeys }
  action commit(r: R, op: str, arg: int, pol: Pol, flag: bool): bool = all {
    s' = r.s, out' = r.o, act' = { op: op, arg: arg, pol: pol, flag: flag },
    focus' = if (r.s.serial > s.serial) 100 + r.s.serial
             else if (r.o.closed > 0 and not(r.s.ended)) r.o.restore else focus,
    ran' = if (r.o.chosen != 0) ran.union(Set(r.o.chosen)) else ran,
  }

  action init = all {
    s' = start, out' = none, act' = { op: "init", arg: 0, pol: plain, flag: false },
    contentDown' = false, contentKeys' = Set(), popupDown' = false, popupKeys' = Set(), focus' = 1, ran' = Set(), bad' = false
  }
  // flag claims the press that content holds.
  action open(p: Pol, claim: bool): bool = {
    val err = if (s.ended) 7 else if (s.press == 1 and not(claim)) 5 else if (n(s) == 4) 4 else 0
    val l = { serial: s.serial + 1, pol: p, focus: focus, painted: false }
    val nx = if (err != 0) s else
      { ...s, layers: s.layers.append(l), serial: s.serial + 1, press: if (s.press == 1) 2 else s.press }
    all { s.serial < 6, commit({ s: nx, o: { ...none, err: err } }, "open", 0, p, claim),
          contentDown' = if (err == 0) false else contentDown, contentKeys' = contentKeys,
          popupDown' = (popupDown or (err == 0 and s.press == 1)), popupKeys' = popupKeys, bad' = bad }
  }
  // Replaces layer i and everything above it.
  action swap(i: int, p: Pol): bool = all {
    i < n(s), s.serial < 6, not(s.ended), s.press != 1,
    val r = cut({ s: s, o: none }, i)
    val l = { serial: s.serial + 1, pol: p, focus: s.layers[i].focus, painted: false }
    commit({ s: { ...r.s, layers: r.s.layers.append(l), serial: s.serial + 1 }, o: { ...r.o, restore: 0 } }, "replace", i, p, false),
    keep, bad' = bad
  }
  action pointerDown(x: int, part: int): bool = {
    val r = down(s, x, part)
    all { commit(r, "down", x * 10 + part, plain, false), contentDown' = not(r.o.consumed), contentKeys' = contentKeys,
          popupDown' = r.o.consumed, popupKeys' = popupKeys,
          bad' = (bad or (not(r.o.consumed) and r.s.layers.select(l => l.pol.outside != 3).length() > 0)) }
  }
  action pointerUp(x: int, part: int): bool = {
    val r = up(s, x, part)
    all { commit(r, "up", x * 10 + part, plain, false), contentDown' = false, contentKeys' = contentKeys,
          popupDown' = false, popupKeys' = popupKeys,
          // content gets a release exactly when it holds the press, or nothing is open
          bad' = (bad or (contentDown and r.o.consumed) or (popupDown and not(r.o.consumed)) or (not(r.o.consumed) and not(contentDown) and n(s) > 0)
                 or (r.o.chosen != 0 and ran.contains(r.o.chosen) and s.layers.select(l => l.serial == r.o.chosen)[0].pol.dismiss)) }
  }
  action keyDown(k: int): bool = {
    val r = press(s, k)
    all { commit(r, "key", k, plain, false), contentDown' = contentDown,
          contentKeys' = if (r.o.consumed) contentKeys.exclude(Set(k)) else contentKeys.union(Set(k)),
          popupDown' = popupDown,
          popupKeys' = if (r.o.consumed) popupKeys.union(Set(k)) else popupKeys.exclude(Set(k)),
          bad' = (bad or (k == 1 and n(s) > 0 and (not(r.o.consumed) or r.o.closed > 1))) }
  }
  action keyUp(k: int): bool = all {
    commit({ s: { ...s, held: s.held.exclude(Set(k)) }, o: { ...none, consumed: s.held.contains(k) } }, "keyup", k, plain, false),
    contentDown' = contentDown, contentKeys' = contentKeys.exclude(Set(k)),
    popupDown' = popupDown, popupKeys' = popupKeys.exclude(Set(k)),
    bad' = (bad or contentKeys.contains(k) == s.held.contains(k) and (contentKeys.contains(k) or popupKeys.contains(k)))
  }
  action blur = {
    val d = reach(s, 0, p => not(p.stay))
    val r = cut({ s: { ...s, press: if (s.press == 1) 0 else s.press }, o: none }, d)
    all { commit(r, "blur", 0, plain, false), contentDown' = false, contentKeys' = contentKeys,
          popupDown' = popupDown, popupKeys' = popupKeys, bad' = bad }
  }
  action paint(i: int): bool = all {
    i < n(s), commit({ s: { ...s, layers: s.layers.replaceAt(i, { ...s.layers[i], painted: true }) }, o: none }, "paint", i, plain, false),
    keep, bad' = bad
  }
  action closeAt(i: int): bool = all { i < n(s), commit(cut({ s: s, o: none }, i), "close", i, plain, false), keep, bad' = bad }
  action end = {
    val r = cut({ s: s, o: none }, 0)
    all { commit({ s: { ...r.s, ended: true }, o: { ...r.o, restore: 0 } }, "end", 0, plain, false), keep, bad' = bad }
  }

  action step = {
    nondet ou = 0.to(3).oneOf()
    nondet ch = 0.to(2).oneOf()
    nondet a = Set(true, false).oneOf()
    nondet b = Set(true, false).oneOf()
    nondet c = Set(true, false).oneOf()
    nondet d = Set(true, false).oneOf()
    nondet x = Set(0, 1, 2, 3, 9).oneOf()
    nondet part = 0.to(2).oneOf()
    nondet k = 0.to(2).oneOf()
    nondet i = 0.to(3).oneOf()
    val p = { outside: ou, chord: ch, report: a, dismiss: b, paint: c, stay: d }
    any { open(p, a), open(p, a), pointerDown(x, part), pointerDown(x, part), pointerUp(x, part), pointerUp(x, part),
          keyDown(k), keyUp(k), blur, paint(i), paint(i), closeAt(i), swap(i, p), all { s.serial > 4, end } }
  }

  val safe = and {
    not(bad), n(s) <= 4,
    contentDown == (s.press == 1),
    s.press == 3 implies s.ptok != 0,
    contentKeys.intersect(s.held) == Set(),
    s.ended implies n(s) == 0,
    (n(s) == 0 and not(s.ended)) implies focus == 1,
    range(1, n(s)).foldl(true, (a, i) => a and s.layers[i - 1].serial < s.layers[i].serial),
  }
  val noChoice = out.chosen == 0
  val noNested = n(s) < 4
  val noKeep = not(act.op == "down" and out.consumed and out.closed > 0 and n(s) > 0)
  val noPassive = not(act.op == "down" and not(out.consumed) and n(s) > 0)

  pure def pol(o: int, c: int): Pol = { ...plain, outside: o, chord: c }
  run menuPressRun = init.then(pointerDown(9, 0)).then(open({ ...plain, paint: true }, true)).then(pointerUp(9, 0)).expect(out.consumed)
    .then(pointerDown(0, 1)).then(pointerUp(0, 1)).expect(out.chosen == 0 and n(s) == 1)
    .then(paint(0)).then(pointerDown(0, 1)).then(pointerUp(0, 2)).expect(out.chosen == 0)
    .then(pointerDown(0, 1)).then(pointerUp(0, 1)).expect(out.chosen == 1 and n(s) == 0 and focus == 1)
  run outsideRun = init.then(open(pol(0, 0), false)).then(pointerDown(9, 0)).expect(out.consumed and n(s) == 0)
    .then(pointerUp(9, 0)).expect(out.consumed)
    .then(open(pol(1, 0), false)).then(pointerDown(9, 0)).expect(not(out.consumed) and contentDown)
    .then(pointerUp(9, 0)).expect(not(out.consumed))
    .then(open(pol(2, 0), false)).then(pointerDown(9, 0)).expect(out.consumed and n(s) == 1)
  run escapeRun = init.then(open(pol(0, 0), false)).then(open(pol(0, 0), false)).then(keyDown(1)).expect(n(s) == 1 and focus == 101)
    .then(keyDown(1)).expect(n(s) == 0 and focus == 1).then(keyUp(1)).expect(out.consumed)
  run chordRun = init.then(open(pol(0, 1), false)).then(keyDown(2)).expect(not(out.consumed) and n(s) == 0)
    .then(keyUp(2)).expect(not(out.consumed)).then(open(pol(0, 0), false)).then(keyDown(2)).expect(out.consumed and n(s) == 1)
  run replaceRun = init.then(open(pol(0, 0), false)).then(open(pol(0, 0), false)).then(swap(0, pol(0, 0)))
    .expect(n(s) == 1 and out.closed == 2).then(closeAt(0)).expect(focus == 1)
  run heldPressRun = init.then(pointerDown(9, 0)).then(open(plain, false)).expect(out.err == 5 and n(s) == 0)
    .then(pointerUp(9, 0)).expect(not(out.consumed))
  run blurRun = init.then(open({ ...plain, stay: true }, false)).then(open(plain, false)).then(blur).expect(n(s) == 1)
    .then(end).expect(n(s) == 0).then(open(plain, false)).expect(out.err == 7)
  run passiveRun = init.then(open(pol(3, 0), false)).then(pointerDown(9, 0)).expect(not(out.consumed) and contentDown and n(s) == 1)
    .then(pointerUp(9, 0)).expect(not(out.consumed))
    .then(open(pol(0, 0), false)).then(pointerDown(9, 0)).expect(out.consumed and out.closed == 1 and n(s) == 1)
    .then(pointerUp(9, 0))
    .then(open(pol(1, 0), false)).then(pointerDown(9, 0)).expect(not(out.consumed) and out.closed == 1 and n(s) == 1)
    .then(pointerUp(9, 0))
    .then(closeAt(0)).then(open(pol(0, 0), false)).then(open(pol(3, 0), false))
    .then(pointerDown(9, 0)).expect(out.consumed and out.closed == 2 and n(s) == 0)
  run passiveKeepRun = init.then(open(pol(2, 0), false)).then(open(pol(3, 0), false))
    .then(pointerDown(9, 0)).expect(out.consumed and out.closed == 0 and out.target == 1 and n(s) == 2)
    .then(pointerUp(9, 0)).then(closeAt(0))
    .then(open(plain, false)).then(open(pol(3, 0), false))
    .then(pointerDown(0, 1)).then(pointerUp(0, 1)).expect(out.chosen == 3 and n(s) == 0)
}
