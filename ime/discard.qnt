// Host reports are tokens: they survive nesting and holds until the context is told.
module discard {
  type State = {
    bound: bool, marked: bool, depth: int, holds: int,
    owed: bool, refused: bool, told: bool
  }

  var op: str
  var arg: int
  var state: State
  var sent: int
  var due: int
  var reportedEnd: bool

  pure val initial: State = {
    bound: true, marked: false, depth: 0, holds: 0,
    owed: false, refused: false, told: false
  }

  action init = all {
    op' = "init", arg' = 0, state' = initial,
    sent' = 0, due' = 0, reportedEnd' = false
  }

  // An independently recorded reason to tell the context accompanies each action.
  action publish(o: str, a: int, target: State, ending: bool): bool = {
    val debt = due == 1 or ending
    val ready = target.depth == 0 and target.holds == 0
    val report = if (o == "detach") debt else target.bound and ready and target.owed
    all {
      op' = o, arg' = a,
      state' = if (report) { ...target, owed: false } else target,
      sent' = if (report) 1 else 0,
      due' = if (debt and not(report)) 1 else 0,
      reportedEnd' = debt
    }
  }

  val inMessage = state.bound and state.depth > 0
  val canEdit = inMessage and not(state.owed or state.refused)
  val hostEnd = state.marked and state.bound and not(state.told)
  val hostEnded = { ...state, marked: false, told: false, owed: state.owed or hostEnd }

  val finish = state.depth == 1 and state.refused

  action step = any {
    all {
      state.bound and state.depth < 2,
      publish("enter", 0, { ...state, depth: state.depth + 1 }, false)
    },
    all {
      inMessage,
      publish("leave", 0, {
        ...state, depth: state.depth - 1,
        marked: state.marked and not(finish),
        owed: state.owed or finish, refused: state.refused and not(finish)
      }, false)
    },
    all { canEdit, publish("imMark", 0, { ...state, marked: true }, false) },
    all { canEdit, publish("imMark", 1, { ...state, marked: false }, false) },
    all { canEdit, publish("imMarkRefused", 0, { ...state, refused: true }, true) },
    all { canEdit, publish("imInsert", 0, { ...state, marked: false }, false) },
    all {
      canEdit,
      publish("imInsertRefused", 0, { ...state, refused: state.marked }, state.marked)
    },
    all { inMessage, publish("imUnmark", 0, { ...state, marked: false }, false) },
    all { inMessage, publish("imCancel", 0, { ...state, marked: false }, false) },
    all { state.marked, publish("hostUnmark", 0, hostEnded, hostEnd) },
    all { state.marked, publish("hostCancel", 0, hostEnded, hostEnd) },
    all { canEdit and state.marked, publish("hostRemark", 0, state, false) },
    all { state.bound and state.holds == 0, publish("hold", 0, { ...state, holds: 1 }, false) },
    all { state.holds == 1, publish("release", 0, { ...state, holds: 0 }, false) },
    all {
      state.bound and state.depth == 0,
      publish("detach", 0, { ...initial, bound: false, marked: state.marked, told: state.marked }, state.marked)
    },
    all {
      not(state.bound),
      publish("attach", 0, { ...initial, owed: state.marked and not(state.told) }, state.marked and not(state.told))
    },
    all { not(state.bound or state.marked), publish("hostMark", 0, { ...state, marked: true }, false) }
  }

  val safe = and {
    sent >= 0 and sent <= 1,
    sent == 1 implies (reportedEnd and state.depth == 0),
    (due == 1) == (state.owed or state.refused),
    (state.bound and state.depth == 0 and state.holds == 0) implies due == 0,
    (op == "imInsert" or op == "imUnmark" or op == "imCancel" or op == "imMark") implies sent == 0
  }

  val noDeferred = due == 0
  val noTold = not(state.told)
  val noRefusedEnd = not(state.refused)
}
