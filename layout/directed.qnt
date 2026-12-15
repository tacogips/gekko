// Directed scenario over layout/model.qnt. `step` replays the fixed script once; the terminal
// state has pc equal to the script length. The scenario starts with a failure before any success
// and then covers: success -> invalid geometry -> insufficient workspace -> insufficient output
// -> malformed tree -> successful smaller replacement -> regrowth, the exact-fit threshold (2560
// and 2559 ticks), scale changes, a late precision failure after staged candidates, recovery at
// scale 1, an empty tree and a final regrowth.
module directed {
  import model.* from "./model"

  // indices into `table`
  pure val script: List[int] = [
    3,   // failure before any success: nothing published
    0,   // success, three nodes
    3,   // invalid geometry (width)
    5,   // insufficient workspace
    6,   // insufficient output
    7,   // malformed tree
    4,   // invalid geometry (height)
    1,   // successful smaller replacement
    2,   // regrowth with wrapping and growth
    10,  // exact fit: one line
    11,  // one tick short: the second child wraps
    13,  // sub-pixel shares at 2x
    14,  // the same input at 1x
    8,   // late precision failure at 2x: previous result survives
    9,   // the same sizes succeed at 1x
    8,   // fail again
    12,  // empty root replaces three nodes with one
    15,  // regrowth, wrapping with unequal weights
    0,   // back to the first input
  ]

  action init: bool = m_init

  action step: bool = all {
    pc < script.length(),
    m_update(table[script[pc]]),
  }

  val safe: bool = m_safe
}
