// Bounded model of the Gekko text-input composition lifecycle.
// Mirrors ime/design.md "Bounded composition model and replay". The Odin replay
// (ime/replay/main.odin) drives the production session procedures from `op` and
// `arg` alone and compares every column below on every row, including init.
//
// The document is "a" + middle + "b". The middle token is an integer:
//   0 empty (0 units)   1 emoji U+1F600 (2 units)   2 "に" (1 unit)
//   3 "にほん" (3 units)   4 "日本" (2 units)
// All offsets are document UTF-16 units in 0..5. Unit 2 is the interior of the
// emoji whenever the middle is token 1, so it is never a valid endpoint then.
// Marks and saved state use -1 for "absent".
//
// Operations (op, canonical arg):
//   init 0
//   mark pt*4+rs     update/start preedit with payload token pt in 1..4 and a relative
//                    selection rs: 0 missing (caret at end), 1 whole payload, 2 from
//                    unit 1 to the end (only payloads of at least two units)
//                    Default target (missing replacement): the mark, else the selection.
//                    It is only enabled when that target is the whole middle.
//   mark_at pt*4+rs  same, with an explicit replacement range covering the whole middle
//   mark_empty 0     empty preedit with a missing replacement (same enabling rule)
//   commit ct        insertText of token ct in 0..4 with a missing replacement
//   commit_at ct     insertText with an explicit whole-middle replacement
//   unmark 0 | cancel 0 | esc 0 (cancelOperation:) | command 0 (any other selector)
//   select k         host selection while idle: 0 whole middle, 1 caret before it,
//                    2 caret after it
//   invalid b        0 range past the end, 1 range splitting the emoji (only while the
//                    middle is the emoji), 2 relative selection past the payload,
//                    3 wrapping length. Always rejected.
// Effect kinds: 0 none, 1 mark, 2 commit, 3 unmark, 4 cancel, 5 command.
// Arbitrary retargeting is covered by the native and unit tests, not by this model.
module composition {
  type St = {
    tok: int, ss: int, se: int,
    mlo: int, mhi: int,
    stok: int, sss: int, sse: int,
    res: int, fx: int
  }

  var op: str
  var arg: int
  var tok: int
  var ss: int
  var se: int
  var mlo: int
  var mhi: int
  var stok: int
  var sss: int
  var sse: int
  var res: int
  var fx: int
  // Observed state before the applied operation.
  var ptok: int
  var pss: int
  var pse: int
  var pmlo: int
  var pmhi: int
  var pstok: int
  var psss: int
  var psse: int

  pure val WIDTHS: List[int] = [0, 2, 1, 3, 2]
  pure def W(t: int): int = WIDTHS.nth(t)

  // Unit 2 is inside the emoji exactly when the middle is the emoji.
  pure def aligned(t: int, u: int): bool = not(t == 1 and u == 2)

  val current: St = {
    tok: tok, ss: ss, se: se, mlo: mlo, mhi: mhi,
    stok: stok, sss: sss, sse: sse, res: res, fx: fx
  }

  pure def isMarked(s: St): bool = s.mlo != -1
  pure def whole(s: St): bool = s.ss == 1 and s.se == 1 + W(s.tok)
  // The default replacement target is the mark if present, else the selection.
  pure def defaultOk(s: St): bool = isMarked(s) or whole(s)

  pure def keep(s: St): St = { ...s, res: 0, fx: 0 }
  pure def reject(s: St): St = { ...s, res: 1, fx: 0 }

  pure def doMark(s: St, pt: int, rs: int): St = {
    val wp = W(pt)
    val lo = if (rs == 2) 2 else if (rs == 1) 1 else 1 + wp
    val first = s.stok == -1
    {
      tok: pt, ss: lo, se: 1 + wp, mlo: 1, mhi: 1 + wp,
      stok: if (first) s.tok else s.stok,
      sss: if (first) s.ss else s.sss,
      sse: if (first) s.se else s.sse,
      res: 0, fx: 1
    }
  }

  pure def doMarkEmpty(s: St): St =
    { tok: 0, ss: 1, se: 1, mlo: -1, mhi: -1, stok: -1, sss: -1, sse: -1, res: 0, fx: 1 }

  pure def doCommit(ct: int): St =
    { tok: ct, ss: 1 + W(ct), se: 1 + W(ct), mlo: -1, mhi: -1, stok: -1, sss: -1, sse: -1, res: 0, fx: 2 }

  pure def doUnmark(s: St): St =
    if (isMarked(s)) { ...s, mlo: -1, mhi: -1, stok: -1, sss: -1, sse: -1, res: 0, fx: 3 }
    else keep(s)

  pure def doCancel(s: St): St =
    if (isMarked(s))
      { tok: s.stok, ss: s.sss, se: s.sse, mlo: -1, mhi: -1, stok: -1, sss: -1, sse: -1, res: 0, fx: 4 }
    else keep(s)

  pure def doEsc(s: St): St =
    if (isMarked(s)) doCancel(s) else { ...s, res: 0, fx: 5 }

  pure def doCommand(s: St): St = { ...s, res: 0, fx: 5 }

  pure def doSelect(s: St, k: int): St = {
    val w = W(s.tok)
    if (k == 0) { ...s, ss: 1, se: 1 + w, res: 0, fx: 0 }
    else if (k == 1) { ...s, ss: 1, se: 1, res: 0, fx: 0 }
    else { ...s, ss: 1 + w, se: 1 + w, res: 0, fx: 0 }
  }

  // Records the applied op and the observed pre-state; effects are rebuilt each step.
  action publish(o: str, a: int, r: St): bool = all {
    op' = o,
    arg' = a,
    tok' = r.tok,
    ss' = r.ss,
    se' = r.se,
    mlo' = r.mlo,
    mhi' = r.mhi,
    stok' = r.stok,
    sss' = r.sss,
    sse' = r.sse,
    res' = r.res,
    fx' = r.fx,
    ptok' = tok,
    pss' = ss,
    pse' = se,
    pmlo' = mlo,
    pmhi' = mhi,
    pstok' = stok,
    psss' = sss,
    psse' = sse
  }

  action init = all {
    op' = "init",
    arg' = 0,
    tok' = 1,
    ss' = 1,
    se' = 3,
    mlo' = -1,
    mhi' = -1,
    stok' = -1,
    sss' = -1,
    sse' = -1,
    res' = 0,
    fx' = 0,
    ptok' = 1,
    pss' = 1,
    pse' = 3,
    pmlo' = -1,
    pmhi' = -1,
    pstok' = -1,
    psss' = -1,
    psse' = -1
  }

  // Each choice is bound only inside the branch that uses it, so the branches do not
  // enumerate each other's unused values. The reachable states and the recorded
  // op/arg values are unchanged.
  // A relative selection from unit 1 needs a payload of at least two units.
  action markStep(o: str, needDefault: bool): bool = {
    nondet pt = 1.to(4).oneOf()
    nondet rs = 0.to(2).oneOf()
    all {
      not(needDefault) or defaultOk(current),
      rs != 2 or pt >= 3,
      publish(o, pt * 4 + rs, doMark(current, pt, rs))
    }
  }

  action commitStep(o: str, needDefault: bool): bool = {
    nondet ct = 0.to(4).oneOf()
    all {
      not(needDefault) or defaultOk(current),
      publish(o, ct, doCommit(ct))
    }
  }

  action selectStep = {
    nondet k = 0.to(2).oneOf()
    all { not(isMarked(current)), publish("select", k, doSelect(current, k)) }
  }

  action invalidStep = {
    nondet bad = 0.to(3).oneOf()
    all { bad != 1 or tok == 1, publish("invalid", bad, reject(current)) }
  }

  action step = any {
    markStep("mark", true),
    markStep("mark_at", false),
    all { defaultOk(current), publish("mark_empty", 0, doMarkEmpty(current)) },
    commitStep("commit", true),
    commitStep("commit_at", false),
    publish("unmark", 0, doUnmark(current)),
    publish("cancel", 0, doCancel(current)),
    publish("esc", 0, doEsc(current)),
    publish("command", 0, doCommand(current)),
    selectStep,
    invalidStep
  }

  // ---- invariants ---------------------------------------------------------------

  val wasMarked: bool = pmlo != -1
  val isMark: bool = op == "mark" or op == "mark_at"

  // 1. Aligned, ordered, bounded endpoints; a mark exists iff the rollback does; a
  //    marked middle is nonempty and contains the selection.
  val rangeRule: bool = and {
    tok >= 0,
    tok <= 4,
    ss >= 0,
    ss <= se,
    se <= 2 + W(tok),
    aligned(tok, ss),
    aligned(tok, se),
    (mlo == -1) == (mhi == -1),
    (mlo == -1) == (stok == -1),
    (mlo == -1) == (sss == -1),
    (mlo == -1) == (sse == -1),
    mlo != -1 implies and {
      stok >= 0,
      stok <= 4,
      mlo == 1,
      mhi == 1 + W(tok),
      mhi > mlo,
      mlo <= ss,
      se <= mhi,
      sss >= 0,
      sss <= sse,
      sse <= 2 + W(stok),
      aligned(stok, sss),
      aligned(stok, sse)
    }
  }

  // 2. A rejection preserves every semantic field and has no effect.
  val rejectRule: bool = (res == 1) implies and {
    tok == ptok,
    ss == pss,
    se == pse,
    mlo == pmlo,
    mhi == pmhi,
    stok == pstok,
    sss == psss,
    sse == psse,
    fx == 0
  }

  // 3. The original backup is the first idle snapshot and never changes while the
  //    composition is updated.
  val backupRule: bool = and {
    (isMark and res == 0 and wasMarked) implies (stok == pstok and sss == psss and sse == psse),
    (isMark and res == 0 and not(wasMarked)) implies (stok == ptok and sss == pss and sse == pse)
  }

  // 4. Cancel restores the original exactly; unmark keeps bytes and selection.
  val endingRule: bool = and {
    ((op == "cancel" or op == "esc") and wasMarked) implies and {
      tok == pstok, ss == psss, se == psse, mlo == -1, fx == 4
    },
    (op == "unmark" and wasMarked) implies and {
      tok == ptok, ss == pss, se == pse, mlo == -1, fx == 3
    }
  }

  // 5. Commit ends at the payload end with nothing left over.
  val commitRule: bool = ((op == "commit" or op == "commit_at") and res == 0) implies and {
    tok == arg,
    ss == 1 + W(tok),
    se == ss,
    mlo == -1,
    stok == -1,
    fx == 2
  }

  // 6. Effects follow the operation and the prior state, including idle endings.
  val effectRule: bool = and {
    fx >= 0,
    fx <= 5,
    (op == "init" or op == "select" or op == "invalid") implies fx == 0,
    (isMark or op == "mark_empty") implies fx == 1,
    (op == "commit" or op == "commit_at") implies fx == 2,
    (op == "unmark") implies fx == (if (wasMarked) 3 else 0),
    (op == "cancel") implies fx == (if (wasMarked) 4 else 0),
    (op == "esc") implies fx == (if (wasMarked) 4 else 5),
    (op == "command") implies fx == 5,
    (op == "invalid") implies res == 1,
    (op != "invalid") implies res == 0,
    ((op == "unmark" or op == "cancel") and not(wasMarked)) implies
      (tok == ptok and ss == pss and se == pse and mlo == pmlo and stok == pstok),
    (op == "command" or (op == "esc" and not(wasMarked))) implies
      (tok == ptok and ss == pss and se == pse and mlo == pmlo and stok == pstok and sss == psss),
    (op == "select") implies (mlo == -1 and pmlo == -1 and tok == ptok)
  }

  val safe: bool = and { rangeRule, rejectRule, backupRule, endingRule, commitRule, effectRule }
}
