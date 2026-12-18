// One owned result slot. The replay driver supplies bytes from the fixture ID.
// 0 empty, 1 abc, 2 a😀b, 3 e + U+0301 + x, 4 invalid FF,
// 5 LF, 6 a NUL b, 7 Japanese flag, 8 MAX_TEXT_BYTES+1 ASCII bytes.
module boundary {
  var op: str
  var arg: int
  var failAlloc: bool
  var owner: int
  var units: List[int]
  var error: str
  var live: int
  var calls: int
  var frees: int
  var successes: int

  pure def expected(id: int): List[int] =
    if (id == 0) [0]
    else if (id == 1 or id == 6) [0, 1, 2, 3]
    else if (id == 2) [0, 1, 3, 4]
    else if (id == 3) [0, 2, 3]
    else if (id == 7) [0, 4]
    else []

  action init = all {
    op' = "init", arg' = -1, failAlloc' = false, owner' = -1,
    units' = [], error' = "None", live' = 0, calls' = 0,
    frees' = 0, successes' = 0
  }

  // Replacement releases the old result before calling, even on failure.
  action load(id: int, fault: bool): bool = {
    val err = if (id == 4) "Invalid_UTF8" else if (id == 5) "Hard_Break"
      else if (id == 8) "Too_Large" else if (fault) "Allocation" else "None"
    val ok = err == "None"
    all {
      op' = "load", arg' = id, failAlloc' = fault, error' = err,
      owner' = if (ok) id else -1, units' = if (ok) expected(id) else [],
      live' = if (ok) 1 else 0, calls' = calls + 1,
      frees' = frees + live, successes' = successes + (if (ok) 1 else 0)
    }
  }

  action clear = all {
    op' = "clear", arg' = -1, failAlloc' = false, owner' = -1,
    units' = [], error' = "None", live' = 0, calls' = calls,
    frees' = frees + live, successes' = successes
  }

  action read = all {
    live == 1, op' = "read", arg' = -1, failAlloc' = false,
    owner' = owner, units' = units, error' = "None", live' = live,
    calls' = calls, frees' = frees, successes' = successes
  }

  action step = any {
    { nondet id = 0.to(8).oneOf()
      load(id, false) },
    { nondet id = 0.to(3).oneOf()
      load(id, true) },
    clear,
    read
  }

  val safe = and {
    live == successes - frees, frees >= 0, calls >= successes,
    live == 0 or live == 1,
    if (live == 0) owner == -1 and units == []
    else Set(0, 1, 2, 3, 6, 7).contains(owner) and units == expected(owner)
      and units.nth(0) == 0 and error == "None",
    if (op == "load")
      (if (failAlloc) error == "Allocation" and live == 0
       else if (arg == 4) error == "Invalid_UTF8" and live == 0
       else if (arg == 5) error == "Hard_Break" and live == 0
       else if (arg == 8) error == "Too_Large" and live == 0
       else owner == arg and live == 1)
    else arg == -1 and not(failAlloc) and error == "None"
      and (if (op == "read") live == 1 else live == 0)
  }

  run lifecycleTest = init.then(load(2, false)).then(read)
    .then(load(3, false)).then(load(1, true)).then(load(4, false))
    .then(clear).then(clear).then(load(0, false)).then(clear)
    .then(all { assert(safe and calls == 5 and successes == 3 and frees == 3), clear })
}
