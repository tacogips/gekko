// Full screen of one window: requests, the delegate calls of AppKit, the health tick, the host
// hook, replaced content and the stop gate. Design: docs/migration/gekko-full-screen.md.
//
// AppKit is not trusted: every delegate call may come in every state, and the native facts of a
// tick are free. The replay (tests/full_screen/replay) drives window/full_screen.odin on the fake
// backend from `op` and `arg` alone and compares `state`, `answer`, `toggled` and `heard`.
//
// op, arg:
//   init 0       a live window
//   request 0-2  enter, leave, toggle
//   event 0-5    will enter, did enter, will leave, did leave, enter failed, leave failed
//   tick 0-3     health tick; bit 0: the native window is full screen, bit 1: it may enter
//   push, pop 0  another hook of the window starts, returns
//   replace 0    the content is replaced
//   stop 0       the stop gate (request_close, native close, failure)
//   open 0       a new window in the same storage
module full_screen {
  type State = {
    live: bool,
    now: int,     // 0 no, 1 entering, 2 yes, 3 leaving
    ask: int,     // 0 none, 1 enter, 2 leave
    sent: bool,   // toggleFullScreen: was called for this request
    ticks: int,   // ticks since then without a delegate call
    told: int,    // what the hook last heard
    failed: bool, // a failure the hook has not heard
    depth: int
  }

  pure val LIMIT = 3 // the replay builds with FULL_SCREEN_TICKS = 3
  pure val fresh: State = { live: true, now: 0, ask: 0, sent: false, ticks: 0, told: 0, failed: false, depth: 0 }

  var op: str
  var arg: int
  var state: State
  var answer: int   // 0 unavailable, 1 busy, 2 already, 3 accepted; 0 for other operations
  var toggled: int  // calls of toggleFullScreen: in this step
  var heard: int    // 0 nothing, otherwise 1 + state + 4 when a failure was told
  // Ghosts of the safety property, judged from both sides of the step.
  var lost: bool    // a request ended without the change and without a failure
  var wrong: bool   // a forbidden toggle or hook call

  pure def stable(n: int): bool = n == 0 or n == 2
  pure def toward(ask: int, n: int): bool = if (ask == 1) (n == 1 or n == 2) else (n == 3 or n == 0)

  action init = all {
    op' = "init", arg' = 0, state' = fresh, answer' = 0, toggled' = 0, heard' = 0,
    lost' = false, wrong' = false
  }

  // `goal` is the recorded state; `tell` says that this step may call the hook.
  action publish(o: str, a: int, goal: State, ans: int, calls: int, full: bool, tell: bool): bool = {
    val says = tell and goal.live and goal.depth == 0 and (goal.failed or goal.told != goal.now)
    val after = if (says) { ...goal, told: goal.now, failed: false } else goal
    all {
      op' = o, arg' = a, state' = after, answer' = ans, toggled' = calls,
      heard' = if (says) 1 + goal.now + (if (goal.failed) 4 else 0) else 0,
      lost' = ((o == "event" or o == "tick") and state.live and state.ask != 0 and after.ask == 0
        and not(toward(state.ask, goal.now)) and not(goal.failed)),
      wrong' = ((calls != 0 and (not(state.live) or state.depth != 0 or state.ask == 0 or state.sent
          or not(stable(state.now)) or full != (state.ask == 2)))
        or (says and (not(state.live) or state.depth != 0)))
    }
  }

  action request(want: int): bool = {
    val target = if (want == 0) 1 else if (want == 1) 2 else if (state.now == 0) 1 else 2
    val ans = if (not(state.live)) 0
      else if (state.ask != 0 or not(stable(state.now))) 1
      else if ((target == 1) == (state.now == 2)) 2
      else 3
    publish("request", want,
      if (ans == 3) { ...state, ask: target, sent: false, ticks: 0 } else state, ans, 0, false, false)
  }

  pure def settle(s: State, n: int, failure: bool): State = {
    ...s, now: n, ask: 0, sent: false, ticks: 0,
    failed: s.failed or failure or (s.ask != 0 and not(toward(s.ask, n)))
  }

  pure def delegate(s: State, e: int): State = {
    val n = if (e == 0) 1 else if (e == 1) 2 else if (e == 2) 3 else 0
    if (not(s.live)) s
    else if (e <= 3) { if (n == s.now) s else settle(s, n, false) }
    else if (e == 4) { if (s.now == 1 or (s.ask == 1 and s.sent)) settle(s, 0, true) else s }
    else { if (s.now == 3 or (s.ask == 2 and s.sent)) settle(s, 2, true) else s }
  }

  action event(e: int): bool = publish("event", e, delegate(state, e), 0, 0, false, true)

  action tick(facts: int): bool = {
    val full = facts == 1 or facts == 3
    val can = facts >= 2
    val quiet = state.live and state.depth == 0
    val due = quiet and state.ask != 0 and not(state.sent)
    val go = due and (if (state.ask == 1) not(full) and can else full)
    val late = quiet and state.sent and state.ticks + 1 >= LIMIT
    val goal = if (go) { ...state, sent: true, ticks: 0 }
      else if (due or late) { ...state, ask: 0, sent: false, ticks: 0, failed: true }
      else if (quiet and state.sent) { ...state, ticks: state.ticks + 1 }
      else state
    publish("tick", facts, goal, 0, if (go) 1 else 0, full, true)
  }

  action step = any {
    { nondet want = 0.to(2).oneOf() request(want) },
    { nondet e = 0.to(5).oneOf() event(e) },
    { nondet facts = 0.to(3).oneOf() tick(facts) },
    all { state.live, state.depth == 0, publish("push", 0, { ...state, depth: 1 }, 0, 0, false, false) },
    all { state.depth == 1, publish("pop", 0, { ...state, depth: 0 }, 0, 0, false, false) },
    all {
      state.live, state.depth == 0,
      publish("replace", 0, { ...state, told: state.now, failed: false }, 0, 0, false, false)
    },
    all {
      state.live,
      publish("stop", 0, { ...state, live: false, ask: 0, sent: false, ticks: 0, failed: false }, 0, 0, false, false)
    },
    all { not(state.live), state.depth == 0, publish("open", 0, fresh, 0, 0, false, false) }
  }

  val safe = and {
    not(lost),
    not(wrong),
    // One request at a time, only from a settled state, and only for the other state.
    state.ask != 0 implies (state.live and state.now == (if (state.ask == 1) 0 else 2)),
    state.sent implies state.ask != 0,
    state.ticks < LIMIT,
    not(state.live) implies (toggled == 0 and heard == 0 and answer == 0),
    // Nothing stays untold once a delegate call or a tick finds no hook on the stack.
    ((op == "event" or op == "tick") and state.live and state.depth == 0)
      implies (state.told == state.now and not(state.failed))
  }

  // Each must be violated: the model reaches the situations that matter.
  val noToggle = toggled == 0
  val noExpiry = not(op == "tick" and heard == 5 and arg == 2)
  val noKeptFailure = not(state.failed and state.depth == 1)
  val noStopInMotion = state.live or state.now != 1

  run enterAndLeaveTest = init
    .then(request(2)).expect(answer == 3 and toggled == 0)
    .then(tick(2)).expect(toggled == 1 and heard == 0)
    .then(request(1)).expect(answer == 1)
    .then(event(0)).expect(heard == 2 and state.ask == 0)
    .then(request(1)).expect(answer == 1)
    .then(event(1)).expect(heard == 3)
    .then(request(0)).expect(answer == 2)
    .then(request(1)).expect(answer == 3)
    .then(tick(1)).expect(toggled == 1)
    .then(event(2)).expect(heard == 4)
    .then(event(3)).expect(heard == 1 and safe)

  run failuresTest = init
    .then(request(0)).then(tick(2)).then(event(0))
    .then(event(4)).expect(heard == 5 and state.now == 0)
    .then(request(0)).then(tick(2))
    .then(event(4)).expect(heard == 5)
    .then(event(1)).expect(heard == 3)
    .then(event(2))
    .then(event(5)).expect(heard == 7 and state.now == 2 and safe)

  run silentTest = init
    .then(request(0)).then(tick(2)).expect(toggled == 1)
    .then(tick(2)).then(tick(2)).expect(heard == 0 and state.ask == 1)
    .then(tick(2)).expect(heard == 5 and state.ask == 0)
    .then(event(0)).expect(heard == 2 and safe)

  run refusedLateTest = init
    .then(request(0)).then(tick(0)).expect(toggled == 0 and heard == 5)
    .then(request(0)).then(tick(3)).expect(toggled == 0 and heard == 5 and safe)

  run nestedTest = init
    .then(publish("push", 0, { ...state, depth: 1 }, 0, 0, false, false))
    .then(request(0)).expect(answer == 3)
    .then(tick(2)).expect(toggled == 0)
    .then(event(0)).then(event(4)).expect(heard == 0 and state.failed)
    .then(publish("pop", 0, { ...state, depth: 0 }, 0, 0, false, false))
    .then(tick(2)).expect(heard == 5 and toggled == 0 and safe)

  run stopTest = init
    .then(request(0)).then(tick(2)).then(event(0))
    .then(publish("stop", 0, { ...state, live: false, ask: 0, sent: false, ticks: 0, failed: false }, 0, 0, false, false))
    .then(event(1)).expect(heard == 0 and state.now == 1)
    .then(tick(3)).expect(toggled == 0)
    .then(request(1)).expect(answer == 0)
    .then(publish("open", 0, fresh, 0, 0, false, false)).expect(state.now == 0 and safe)
}
