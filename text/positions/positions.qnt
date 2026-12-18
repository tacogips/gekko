// Borrowed parent [5,10), requested local [1,3]. Integers are exact points.
// Event ids encode (parent index, logical leading, offset). 7 is out of range.
// 0,1 meet at 6. 2,3 disagree at 8. 4 conflicts with 0. 5,6 are irrelevant.
module positions {
  var op: str
  var eventId: int
  var fault: bool
  var history: List[int]
  var poisoned: bool
  // Slots in order L6,T6,L8,T8. -1 absent, -2 duplicate.
  var slots: List[int]
  var done: bool
  var error: bool
  var calls: List[int]
  // Flattened local index, primary, secondary, has_secondary (0/1).
  var output: List[int]

  pure def record(old: int, x: int): int = if (old == -1) x else -2

  action init = all {
    op' = "init", eventId' = -1, fault' = false, history' = [],
    poisoned' = false, slots' = [-1,-1,-1,-1], done' = false,
    error' = false, calls' = [], output' = []
  }

  action push(id: int): bool = {
    val i = [6,5,8,7,6,9,6,10].nth(id)
    val lead = [true,false,true,false,true,true,false,true].nth(id)
    val x = [10,10,30,20,11,40,12,50].nth(id)
    val key = i - 5 + (if (lead) 0 else 1)
    val j = (if (key == 1) 0 else 2) + (if (lead) 0 else 1)
    all {
      not(done), history.length() < 8, op' = "push", eventId' = id,
      fault' = false, history' = history.append(id),
      poisoned' = (poisoned or i < 5 or i >= 10),
      slots' = if (key == 1 or key == 3) slots.replaceAt(j, record(slots.nth(j), x)) else slots,
      done' = false, error' = false, calls' = [], output' = []
    }
  }

  // Fault injects a nonfinite scalar result at parent 8.
  action finish(inject: bool): bool = {
    val a = not(poisoned) and slots.nth(0) >= 0 and slots.nth(0) == slots.nth(1)
    val b = not(poisoned) and slots.nth(2) >= 0 and slots.nth(2) == slots.nth(3)
    val first = if (a) [1,slots.nth(0),slots.nth(0),0] else [1,10,10,0]
    val second = if (b) [3,slots.nth(2),slots.nth(2),0] else [3,20,30,1]
    all {
      not(done), op' = "finish", eventId' = -1, fault' = inject,
      history' = history, poisoned' = poisoned, slots' = slots, done' = true,
      calls' = (if (a) [] else [6]).concat(if (b) [] else [8]),
      error' = (inject and not(b)),
      output' = if (inject and not(b)) [] else first.concat(second)
    }
  }

  action step = any {
    { nondet id = 0.to(7).oneOf()
      push(id) },
    finish(false), finish(true),
    all { done, init }
  }

  pure def countId(xs: List[int], id: int): int =
    xs.foldl(0, (n, v) => if (v == id) n + 1 else n)

  pure def expected(n: int, x: int): int =
    if (n == 0) -1 else if (n == 1) x else -2

  val safe = {
    val l = countId(history, 0)
    val t = countId(history, 1)
    val c = countId(history, 4)
    val bad = countId(history, 7) > 0
    val fast = l == 1 and t == 1 and c == 0 and not(bad)
    and {
      history.length() <= 8, poisoned == bad,
      slots == [expected(l+c, if (c == 1) 11 else 10), expected(t,10),
        expected(countId(history,2),30), expected(countId(history,3),20)],
      done == (op == "finish"), error == (done and fault),
      calls == (if (done) (if (fast) [8] else [6,8]) else []),
      output == (if (done and not(fault)) [1,10,10,0,3,20,30,1] else [])
    }
  }

  run reverseTest = init.then(push(3)).then(push(1)).then(push(2)).then(push(0))
    .then(finish(false)).then(all { assert(safe and calls == [8]), init })
  run duplicateTest = init.then(push(0)).then(push(1)).then(push(0))
    .then(finish(true)).then(all { assert(safe and error and calls == [6,8]), init })
  run conflictTest = init.then(push(1)).then(push(4)).then(finish(false))
    .then(all { assert(safe and calls == [6,8]), init })
}
