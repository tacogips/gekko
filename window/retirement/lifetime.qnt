// A successful init, two possible submissions. Callback entry reserves one
// outstanding command. Completion publishes its last access in either order.
// Stages 0 live, 1 detached/waiting, 2 inside dependent release, 3 destroyed.
module lifetime {
  type S = {
    stage: int, sub: int, active: int, fin: int, errors: int,
    debt: int, timed: int, notices: int, releases: int, destroys: int
  }
  var op: str
  var arg: int
  var fx: int
  var stage: int
  var sub: int
  var active: int
  var fin: int
  var errors: int
  var debt: int
  var timed: int
  var notices: int
  var releases: int
  var destroys: int
  var prev: int
  var frozen: int
  var priorTimed: int
  var priorFin: int

  val cur: S = {
    stage: stage, sub: sub, active: active, fin: fin, errors: errors,
    debt: debt, timed: timed, notices: notices, releases: releases, destroys: destroys
  }
  action init = all {
    op' = "init", arg' = 0, fx' = 0, stage' = 0, sub' = 0, active' = 0,
    fin' = 0, errors' = 0, debt' = 0, timed' = 0, notices' = 0,
    releases' = 0, destroys' = 0, prev' = 0, frozen' = 0, priorTimed' = 0, priorFin' = 0
  }
  action emit(o: str, a: int, n: S, f: int): bool = all {
    op' = o, arg' = a, fx' = f, stage' = n.stage, sub' = n.sub,
    active' = n.active, fin' = n.fin, errors' = n.errors, debt' = n.debt,
    timed' = n.timed, notices' = n.notices, releases' = n.releases,
    destroys' = n.destroys, prev' = stage, frozen' = sub,
    priorTimed' = timed, priorFin' = fin
  }

  action submit =
    if (stage == 0 and sub < 2) emit("submit", 0, { ...cur, sub: sub + 1 }, 0)
    else emit("submit", 0, cur, 0)
  action close =
    if (stage == 0)
      emit("close", 0, { ...cur, stage: 1, debt: sub, notices: notices + 1 }, 0)
    else emit("close", 0, cur, 0)
  action enter = all {
    active + fin < sub,
    emit("enter", 0, { ...cur, active: active + 1 }, 0)
  }
  action finish(k: int): bool = all {
    active > 0,
    emit("finish", k, { ...cur, active: active - 1, fin: fin + 1, errors: errors + k }, 0)
  }
  // Bit 0 expiry, bit 1 host consent. A positive sample masks consent.
  action sample(k: int): bool = all {
    stage > 0,
    if (stage != 1) emit("sample", k, cur, 0)
    else if (fin < sub)
      emit("sample", k, { ...cur, debt: sub - fin, timed: if (k % 2 == 1) 1 else timed }, 0)
    else if (k >= 2)
      emit("sample", k, { ...cur, debt: 0, stage: 2, releases: releases + 1 }, 1)
    else emit("sample", k, { ...cur, debt: 0 }, 0)
  }
  action returned = all {
    stage > 0,
    if (stage == 2)
      emit("returned", 0, { ...cur, stage: 3, destroys: destroys + 1 }, 2)
    else emit("returned", 0, cur, 0)
  }
  action step = {
    nondet k = 0.to(3).oneOf()
    any { submit, close, enter, finish(k % 2), sample(k), returned }
  }

  val safe: bool = and {
    prev <= stage and stage <= prev + 1 and stage <= 3,
    0 <= active and 0 <= errors and errors <= fin and active + fin <= sub and sub <= 2,
    fin == priorFin + (if (op == "finish") 1 else 0),
    prev > 0 implies sub == frozen,
    stage > 0 implies (sub - fin <= debt and debt <= sub),
    priorTimed <= timed and timed <= 1,
    timed > priorTimed implies (prev == 1 and op == "sample" and arg % 2 == 1 and fin < sub),
    (prev == 1 and op == "sample" and arg % 2 == 1 and fin < sub) implies timed == 1,
    notices == (if (stage > 0) 1 else 0),
    releases == (if (stage >= 2) 1 else 0),
    destroys == (if (stage == 3) 1 else 0),
    stage >= 2 implies (debt == 0 and sub == fin and active == 0),
    (fx == 1) == (prev == 1 and op == "sample" and arg >= 2 and fin == sub),
    (fx == 2) == (prev == 2 and op == "returned"),
    (stage == 2 and prev == 1) == (fx == 1),
    (stage == 3 and prev == 2) == (fx == 2),
    (prev == 1 and op == "sample" and arg < 2) implies stage == 1
  }

  run lateTest = init.then(submit).then(submit).then(enter).then(enter)
    .then(close).then(sample(1)).expect(safe and active == 2 and timed == 1)
    .then(finish(0)).then(sample(2)).expect(safe and debt == 1 and fx == 0)
    .then(finish(1)).then(sample(0)).expect(safe and errors == 1 and debt == 0 and stage == 1)
    .then(sample(2)).expect(safe and fx == 1)
    .then(returned).then(returned).expect(safe and timed == 1 and destroys == 1)
  run hostTest = init.then(submit).then(enter).then(finish(0)).then(close)
    .then(sample(0)).then(close).then(submit).expect(safe and releases == 0 and sub == 1)
    .then(sample(2)).then(returned).expect(safe and stage == 3 and timed == 0)
}
