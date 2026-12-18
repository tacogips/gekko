// 0 empty text. All other fixtures use a, U+1F600, U+0301, b.
// 11 passes nil table, 12 a table with no units.
module sweep {
  var op: str
  var arg: int
  var phase: str
  var pos: int
  var cursor: int
  var units: List[int]
  var error: str

  pure def table(id: int): List[int] =
    if (id == 0) [0] else if (id >= 11) [] else [0,1,3,4,5]

  pure def native(id: int): List[int] =
    if (id == 0) [0]
    else if (id == 1) [0,1,3,4,5]
    else if (id == 2) [0,4,5]
    else if (id == 3) [0,2,5]
    else if (id == 4) [0,1,1,5]
    else if (id == 5) [0,4,3,5]
    else if (id == 6) [0,-1,5]
    else if (id == 7) [0,6,5]
    else if (id == 8) []
    else if (id == 9) [1,5]
    else if (id == 10) [0,4]
    else [0,5]

  action init = all {
    op' = "init", arg' = -1, phase' = "idle", pos' = 0,
    cursor' = 0, units' = [], error' = "None"
  }

  action load(id: int): bool = {
    val t = table(id)
    val ns = native(id)
    val valid = if (t.length() == 0 or ns.length() == 0) false
      else ns.nth(0) == 0 and ns.nth(ns.length()-1) == t.nth(t.length()-1)
    all {
      op' = "load", arg' = id, pos' = 0, cursor' = 0, units' = [],
      phase' = if (valid) "scan" else "failed",
      error' = if (id == 11) "Bad_Input" else if (valid) "None" else "Inconsistent_Ranges"
    }
  }

  // One comparison. On a match only the native position advances.
  action tick = {
    val ns = native(arg)
    val t = table(arg)
    val u = ns.nth(pos)
    val ordered = if (pos == 0) u >= 0 else u > ns.nth(pos-1)
    val exhausted = cursor == t.length()
    val advance = if (exhausted) false else ordered and t.nth(cursor) < u
    val hit = if (exhausted) false else ordered and t.nth(cursor) == u
    all {
      op' = "tick", arg' = arg,
      cursor' = if (advance) cursor+1 else cursor,
      pos' = if (hit) pos+1 else pos,
      units' = if (advance) units else if (not(hit)) []
        else if (cursor == 2) units else units.append(u),
      phase' = if (advance) "scan" else if (not(hit)) "failed"
        else if (pos+1 == ns.length()) "done" else "scan",
      error' = if (advance or hit) "None" else "Inconsistent_Ranges"
    }
  }

  action step = if (phase == "scan") tick else {
    nondet id = 0.to(12).oneOf()
    load(id)
  }

  val safe = and {
    cursor >= 0 and cursor <= table(arg).length(),
    pos >= 0 and pos <= native(arg).length(),
    if (phase == "idle") arg == -1 and units == [] and error == "None"
    else if (phase == "scan") pos < native(arg).length() and error == "None"
      and (cursor < table(arg).length() or (arg == 7 and pos == 1))
      and units.indices().forall(i => Set(0,1,4,5).contains(units.nth(i))
        and (if (i == 0) units.nth(i) == 0 else units.nth(i-1) < units.nth(i)))
    else if (phase == "failed") units == [] and arg >= 3
      and error == (if (arg == 11) "Bad_Input" else "Inconsistent_Ranges")
      and (arg != 7 or cursor == 5)
    else phase == "done" and pos == native(arg).length() and error == "None"
      and cursor == table(arg).length()-1 and Set(0,1,2).contains(arg)
      and units == (if (arg == 0) [0] else if (arg == 1) [0,1,4,5] else [0,4,5])
  }
}
