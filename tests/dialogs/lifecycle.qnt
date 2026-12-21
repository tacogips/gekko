// Finite model of the dialogs completion machine (dialogs/state, design.md "Presentation and
// completion"). tests/dialogs/replay drives the REAL production transitions of dialogs/state
// from `op`, `a`, `b`, `c`, `d` alone and compares every column below on every row.
//
// Operations (a b c d):
//   admit main valid kind count   main/valid 0|1, kind 0 choose 1 open, count 0..5
//                                 code 0 admitted, 1 not main, 2 busy, 3 invalid
//   finish tokmode o idx hp       o: 0 accepted 1 cancelled 2 invalid 3 unavailable 4 allocation
//   native tokmode n              finish with the production choice mapping of native index n
//   take tokmode                  code 1 consumed (tres tidx thp the taken payload), 0 refused
//   release tokmode               final reset of the owning admission
// Token modes: 0 the current admission, 1 the previous one (0 before any admission), 2 a future one.
// Result codes of the machine: res 0 Accepted 1 Cancelled 2 Invalid 3 Unavailable 4 Allocation;
// idx -1 means no index; hp 1 means an owned path copy is present.
module lifecycle {
  type M = { ph: int, kd: int, cnt: int, tok: int, adm: int, cmp: int, res: int, idx: int, hp: int }
  type R = { m: M, code: int, tr: int, ti: int, th: int }
  type Op = { o: str, w: int, x: int, y: int, z: int }

  var op: str
  var a: int
  var b: int
  var c: int
  var d: int
  var ph: int
  var kd: int
  var cnt: int
  var tok: int
  var adm: int
  var cmp: int
  var res: int
  var idx: int
  var hp: int
  var code: int
  var tres: int
  var tidx: int
  var thp: int
  var unch: int
  var pc: int

  def cur: M = { ph: ph, kd: kd, cnt: cnt, tok: tok, adm: adm, cmp: cmp, res: res, idx: idx, hp: hp }
  def plain(m: M, k: int): R = { m: m, code: k, tr: -1, ti: -1, th: 0 }

  pure def tokOf(t: int, mode: int): int =
    if (mode == 0) t else if (mode == 1) (if (t > 0) t - 1 else 0) else t + 1

  // the payload contract of an Accepted completion
  pure def payOk(k: int, n: int, i: int, h: int): bool =
    if (k == 0) (i >= 0 and i + 2 <= n and h == 0) else (i == -1 and h == 1)

  // the production choice mapping of a native button index
  pure def choiceRes(n: int, nat: int): int =
    if (n < 2 or n > 4 or nat < 0 or nat >= n) 3 else if (nat == n - 1) 1 else 0
  pure def choiceIdx(n: int, nat: int): int = if (choiceRes(n, nat) == 0) nat else -1

  def doAdmit(main: int, valid: int, kind: int, count: int): R =
    if (main == 0) plain(cur, 1)
    else if (ph != 0) plain(cur, 2)
    else if (valid == 0) plain(cur, 3)
    else plain({ ph: 1, kd: kind, cnt: count, tok: tok + 1, adm: adm + 1, cmp: cmp, res: 3, idx: -1, hp: 0 }, 0)

  def doFinish(t: int, o: int, i: int, h: int): R =
    if (ph != 1 or t == 0 or t != tok) plain(cur, 0)
    else if (o == 0 and payOk(kd, cnt, i, h)) plain({ ...cur, ph: 2, res: 0, idx: i, hp: h, cmp: cmp + 1 }, 1)
    else if (o == 0) plain({ ...cur, ph: 2, res: 3, idx: -1, hp: 0, cmp: cmp + 1 }, 1)
    else plain({ ...cur, ph: 2, res: o, idx: -1, hp: 0, cmp: cmp + 1 }, 1)

  def doTake(t: int): R =
    if (ph != 2 or t == 0 or t != tok) { m: cur, code: 0, tr: 3, ti: -1, th: 0 }
    else { m: { ...cur, ph: 0, res: 3, idx: -1, hp: 0 }, code: 1, tr: res, ti: idx, th: hp }

  def doRelease(t: int): R =
    if (t != 0 and t == tok and ph != 0)
      plain({ ...cur, ph: 0, res: 3, idx: -1, hp: 0, cmp: if (ph == 1) cmp + 1 else cmp }, 0)
    else plain(cur, 0)

  def tr(o: str, x: int, y: int, z: int, w: int): R =
    if (o == "admit") doAdmit(x, y, z, w)
    else if (o == "finish") doFinish(tokOf(tok, x), y, z, w)
    else if (o == "native") doFinish(tokOf(tok, x), choiceRes(cnt, y), choiceIdx(cnt, y), 0)
    else if (o == "take") doTake(tokOf(tok, x))
    else doRelease(tokOf(tok, x))

  action record_op(o: str, x: int, y: int, z: int, w: int): bool = {
    val t = tr(o, x, y, z, w)
    all {
      op' = o, a' = x, b' = y, c' = z, d' = w,
      ph' = t.m.ph, kd' = t.m.kd, cnt' = t.m.cnt, tok' = t.m.tok, adm' = t.m.adm, cmp' = t.m.cmp,
      res' = t.m.res, idx' = t.m.idx, hp' = t.m.hp,
      code' = t.code, tres' = t.tr, tidx' = t.ti, thp' = t.th,
      unch' = if (t.m == cur) 1 else 0
    }
  }

  action init = all {
    op' = "init", a' = 0, b' = 0, c' = 0, d' = 0,
    ph' = 0, kd' = 0, cnt' = 0, tok' = 0, adm' = 0, cmp' = 0, res' = 3, idx' = -1, hp' = 0,
    code' = 0, tres' = -1, tidx' = -1, thp' = 0, unch' = 1, pc' = 0
  }

  // ---- random steps -----------------------------------------------------------------------
  action sAdmit = { nondet m = 0.to(1).oneOf()
    nondet v = 0.to(1).oneOf()
    nondet k = 0.to(1).oneOf()
    nondet n = 0.to(5).oneOf()
    record_op("admit", m, v, k, n) }
  action sFinish = { nondet tm = 0.to(2).oneOf()
    nondet o = 0.to(4).oneOf()
    nondet i = (-1).to(3).oneOf()
    nondet h = 0.to(1).oneOf()
    record_op("finish", tm, o, i, h) }
  action sNative = { nondet tm = 0.to(2).oneOf()
    nondet n = (-1).to(5).oneOf()
    record_op("native", tm, n, 0, 0) }
  action sTok(o: str): bool = { nondet tm = 0.to(2).oneOf()
    record_op(o, tm, 0, 0, 0) }

  action step = all {
    any {
      sAdmit, sAdmit, sFinish, sNative, sNative, sTok("take"), sTok("take"), sTok("release")
    },
    pc' = pc
  }

  // ---- invariants -----------------------------------------------------------------------------
  val safe: bool = and {
    // single completion per admission: at most one completion for each admission
    cmp >= 0, cmp <= adm, tok == adm,
    (ph == 1) implies (adm == cmp + 1),
    (ph != 1) implies (adm == cmp),
    ph >= 0, ph <= 2,
    // empty while idle or pending
    (ph == 0 or ph == 1) implies (res == 3 and idx == -1 and hp == 0),
    // cancellation and every other non-accepted result carry no payload
    (res != 0) implies (idx == -1 and hp == 0),
    (res == 1) implies (idx == -1 and hp == 0),
    // an accepted result satisfies its payload contract; a choice index is in bounds
    (ph == 2 and res == 0) implies payOk(kd, cnt, idx, hp),
    (ph == 2 and res == 0 and kd == 0) implies (idx >= 0 and idx <= cnt - 2 and cnt >= 2 and cnt <= 5),
    // refused or ignored operations change nothing
    (op == "admit" and code != 0) implies unch == 1,
    ((op == "finish" or op == "native") and code == 0) implies unch == 1,
    (op == "take" and code == 0) implies unch == 1,
    // consuming resets to empty and returns a payload-consistent value
    (op == "take" and code == 1) implies (ph == 0 and res == 3 and idx == -1 and hp == 0),
    (tres != 0) implies (tidx == -1 and thp == 0)
  }

  // ---- directed witnesses -------------------------------------------------------------------------
  pure def mk(n: str, w: int, x: int, y: int, z: int): Op = { o: n, w: w, x: x, y: y, z: z }

  action runScript(script: List[Op]): bool = all {
    pc < length(script),
    record_op(nth(script, pc).o, nth(script, pc).w, nth(script, pc).x, nth(script, pc).y, nth(script, pc).z),
    pc' = pc + 1
  }

  // nested rejection: a worker, an invalid and a nested entry leave the outer call unchanged
  pure val nestedScript: List[Op] = [
    mk("admit", 0, 1, 0, 2), mk("admit", 1, 0, 0, 2), mk("admit", 1, 1, 0, 3), mk("admit", 1, 1, 1, 0),
    mk("admit", 1, 0, 0, 5), mk("native", 0, 2, 0, 0), mk("take", 0, 0, 0, 0)
  ]
  action nested = runScript(nestedScript)
  val nestedDone: bool = and { pc == 7, op == "take", code == 1, tres == 1, tidx == -1, adm == 1, cmp == 1, ph == 0 }

  // duplicate completion: the second completion and a stale one are ignored
  pure val duplicateScript: List[Op] = [
    mk("admit", 1, 1, 0, 4), mk("native", 0, 1, 0, 0), mk("finish", 0, 1, -1, 0), mk("finish", 1, 0, 0, 0),
    mk("take", 1, 0, 0, 0), mk("take", 0, 0, 0, 0), mk("take", 0, 0, 0, 0)
  ]
  action duplicate = runScript(duplicateScript)
  val duplicateDone: bool = and { pc == 7, op == "take", code == 0, tres == 3, adm == 1, cmp == 1, ph == 0 }

  // cancel after success: the cancellation of a finished admission is ignored; the accepted
  // index is delivered exactly once
  pure val cancelAfterScript: List[Op] = [
    mk("admit", 1, 1, 0, 3), mk("native", 0, 1, 0, 0), mk("native", 0, 2, 0, 0), mk("take", 0, 0, 0, 0)
  ]
  action cancelAfter = runScript(cancelAfterScript)
  val cancelAfterDone: bool = and { pc == 4, op == "take", code == 1, tres == 0, tidx == 1, adm == 1, cmp == 1, ph == 0 }

  // reuse after failure: an allocation failure is consumed, the next admission is usable and a
  // completion carrying the previous token cannot finish it
  pure val reuseScript: List[Op] = [
    mk("admit", 1, 1, 1, 0), mk("finish", 0, 4, -1, 1), mk("take", 0, 0, 0, 0), mk("admit", 1, 1, 1, 0),
    mk("finish", 1, 0, -1, 1), mk("finish", 0, 0, -1, 1), mk("take", 0, 0, 0, 0)
  ]
  action reuse = runScript(reuseScript)
  val reuseDone: bool = and { pc == 7, op == "take", code == 1, tres == 0, tidx == -1, thp == 1, adm == 2, cmp == 2, ph == 0 }
}
