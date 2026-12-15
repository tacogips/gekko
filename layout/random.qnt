// Random exploration over layout/model.qnt. Each step draws a configuration from the shared
// table, a scale and a one-tick width jitter, so threshold crossings, scale changes and every
// failure kind occur in arbitrary order. Bounded evidence only: check.py records the seed.
module random {
  import model.* from "./model"

  action init: bool = m_init

  action step: bool = {
    nondet k = 0.to(table.length() - 1).oneOf()
    nondet sc = Set(1, 2).oneOf()
    nondet dv = Set(-1, 0, 1).oneOf()
    val base = table[k]
    m_update({ ...base, scale: sc, vw: if (base.vw + dv < -1) base.vw else base.vw + dv })
  }

  val safe: bool = m_safe
}
