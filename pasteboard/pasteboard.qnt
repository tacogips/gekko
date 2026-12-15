// Finite model of the observable pasteboard contents across public calls
// (pasteboard/design.md, "Proof and replay correspondence"). The package has no session;
// the only state is the board, because clear and publication are separate native effects.
//
// Contents ids: 0 absent (no UTF-8 type), 1 present but empty, 2..5 four distinct
// nonempty byte values. `cur` is the model's contents after the step and `pcur` before it.
// Result codes follow the package Error order: 0 None, 2 Invalid_UTF8, 3 Too_Large,
// 4 Allocation, 5 Native (1, Wrong_Thread, is exercised by native tests, not here).
//
// Operations (arg):
//   init 0          fresh, cleared disposable board (only as the first state)
//   write v         v in 1..5, valid write replaces the contents with v
//   write_bad k     0 invalid UTF-8, 1 oversized: rejected before any clear, contents kept
//   write_fail v    controlled, non-interfering failed publication: the clear happened,
//                   the set failed, so the board is left absent (no rollback)
//   read 0          returns presence rpres and the observed value id rdata
//   read_fail 0     nonempty contents and an unusable allocator: Allocation, contents kept
//   external v      independent external replacement by another party (v 0 = cleared)
// The model has no persistent failure other than the controlled write_fail.
module pasteboard {
  var op: str
  var arg: int
  var cur: int
  var pcur: int
  var res: int
  var rpres: int
  var rdata: int
  var pc: int

  pure def badRes(k: int): int = if (k == 0) 2 else 3

  action doInit = all {
    op' = "init", arg' = 0, cur' = 0, pcur' = 0, res' = 0, rpres' = 0, rdata' = 0
  }

  action doWrite(v: int): bool = all {
    v >= 1, v <= 5,
    op' = "write", arg' = v, cur' = v, pcur' = cur, res' = 0, rpres' = 0, rdata' = 0
  }

  action doWriteBad(k: int): bool = all {
    k >= 0, k <= 1,
    op' = "write_bad", arg' = k, cur' = cur, pcur' = cur, res' = badRes(k), rpres' = 0, rdata' = 0
  }

  action doWriteFail(v: int): bool = all {
    v >= 1, v <= 5,
    op' = "write_fail", arg' = v, cur' = 0, pcur' = cur, res' = 5, rpres' = 0, rdata' = 0
  }

  action doRead: bool = all {
    op' = "read", arg' = 0, cur' = cur, pcur' = cur, res' = 0,
    rpres' = if (cur == 0) 0 else 1, rdata' = cur
  }

  action doReadFail: bool = all {
    cur >= 2,
    op' = "read_fail", arg' = 0, cur' = cur, pcur' = cur, res' = 4, rpres' = 0, rdata' = 0
  }

  action doExternal(v: int): bool = all {
    v >= 0, v <= 5,
    op' = "external", arg' = v, cur' = v, pcur' = cur, res' = 0, rpres' = 0, rdata' = 0
  }

  val safe: bool = and {
    cur >= 0, cur <= 5, pcur >= 0, pcur <= 5,
    res >= 0, res <= 5,
    rpres == 0 or rpres == 1,
    rdata >= 0, rdata <= 5,
    // A read reports exactly the model contents and never changes them.
    (op == "read") implies (
      res == 0 and cur == pcur and rdata == cur and rpres == (if (cur == 0) 0 else 1)
    ),
    // A failed allocation reports Allocation, only for nonempty contents, and keeps them.
    (op == "read_fail") implies (res == 4 and cur == pcur and cur >= 2 and rpres == 0),
    // A valid write publishes exactly its value.
    (op == "write") implies (res == 0 and cur == arg and cur >= 1),
    // Preflight rejection issues no mutation and reports the matching error.
    (op == "write_bad") implies (cur == pcur and res == (if (arg == 0) 2 else 3)),
    // After a clear whose publication failed the board is absent.
    (op == "write_fail") implies (res == 5 and cur == 0),
    // An external replacement sets the contents it names.
    (op == "external") implies (res == 0 and cur == arg),
    // Only the first state is init.
    (op == "init") implies (cur == 0 and res == 0)
  }

  action init = all { doInit, pc' = 0 }

  action stepWrite = {
    nondet v = 1.to(5).oneOf()
    doWrite(v)
  }

  action stepBad = {
    nondet k = 0.to(1).oneOf()
    doWriteBad(k)
  }

  action stepFail = {
    nondet v = 1.to(5).oneOf()
    doWriteFail(v)
  }

  action stepExternal = {
    nondet v = 0.to(5).oneOf()
    doExternal(v)
  }

  // Seeded nondeterministic relation.
  action step = all {
    pc' = pc,
    any { stepWrite, stepBad, stepFail, doRead, doReadFail, stepExternal }
  }

  // Deterministic script reaching every outcome. pc counts the steps taken.
  action directedStep = all {
    pc' = pc + 1,
    any {
      all { pc == 0, doRead },
      all { pc == 1, doWrite(1) },
      all { pc == 2, doRead },
      all { pc == 3, doWrite(2) },
      all { pc == 4, doRead },
      all { pc == 5, doWriteBad(0) },
      all { pc == 6, doWriteBad(1) },
      all { pc == 7, doReadFail },
      all { pc == 8, doRead },
      all { pc == 9, doWriteFail(3) },
      all { pc == 10, doRead },
      all { pc == 11, doWrite(4) },
      all { pc == 12, doExternal(5) },
      all { pc == 13, doRead },
      all { pc == 14, doExternal(0) },
      all { pc == 15, doWrite(3) },
      all { pc == 16, doExternal(1) },
      all { pc == 17, doRead },
      all { pc == 18, doWriteFail(2) },
      all { pc == 19, doWrite(5) }
    }
  }
}
