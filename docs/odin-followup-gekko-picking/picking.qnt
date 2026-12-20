module picking {
  var ds: List[int]
  var best: int
  var valid: bool

  action init = all { ds' = [], best' = -1, valid' = true }
  action step = {
    nondet d = Set(-1, 0, 1, 2).oneOf()
    all {
      ds' = ds.append(d),
      valid' = (valid and d >= 0),
      best' = if (not(valid) or d < 0) -1
              else if (best < 0) ds.length()
              else if (d < ds[best]) ds.length() else best
    }
  }
  val safe = all {
    valid == ds.indices().forall(i => ds[i] >= 0),
    if (valid and ds.length() > 0)
      ds.indices().contains(best) and ds.indices().forall(i =>
        ds[best] < ds[i] or (ds[best] == ds[i] and best <= i))
    else best == -1
  }
}
