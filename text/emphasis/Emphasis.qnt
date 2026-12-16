// Finite model of the stateful parts of text/emphasis.odin: the span grouping helper and
// the resource protocol of one synchronous rasterize call (text/emphasis/design.md,
// "Quint transitions and replay"). The Odin replay (text/emphasis_test.odin, driven by
// check.py through flattened ITF traces) executes the REAL private grouping helper and the
// REAL private emph_impl from the decoded operation and its inputs alone and compares every
// expected column on every step, including the initial state. Expected values are never
// inputs to production.
//
// Style ids (see Vectors.lean): 0 clear, 1 opaque, 2 opaque oblique, 3 opaque oblique+bold,
// 4 half-opacity bold, 5 clear with flags, 6 opaque bold. Strikes per visible span: 1, or 2
// with bold.
//
// Fault sites (Emph_Fault): 0 none, 1 space, 2 measure, 5 pixels, 6 draw context, 7 scratch
// (only reachable with forced index copy), 8 late mapping failure after two glyphs. Error
// codes (Error enum): 0 None, 6 Allocation, 7 Native, 8 Inconsistent_Ranges.
//
// ---- exact commands (check.py adapts these; run from the repository root) ---------------------
//   typecheck : .raven/raven quint check text/emphasis/Emphasis.qnt
//   directed  : quint test text/emphasis/Emphasis.qnt --backend rust --seed 12345 \
//                 --max-samples 1 --out-itf <dir>/{test}.itf.json
//   random    : quint run text/emphasis/Emphasis.qnt --backend rust --invariant safe \
//                 --max-samples 100 --n-traces 100 --max-steps 32 --seed 12345 \
//                 --out-itf <dir>/trace_{seq}.itf.json
//
// Not modeled: Core Text, glyph positions, pixels, allocator internals, Metal.
module Emphasis {
  type Ev = { k: str, r: str, s: int }
  type Span = { from: int, to: int, key: int }
  type Live = { space: bool, meas: bool, pix: bool, draw: bool, scr: bool,
                failed: bool, pub: bool, ret: bool, ok: bool }

  pure def strikesOf(s: int): int =
    if (s == 0 or s == 5) 0 else if (s == 3 or s == 4 or s == 6) 2 else 1

  // ---- grouping --------------------------------------------------------------------------
  var op: str
  var arg: int
  var arg2: int
  var g_active: bool
  var g_cursor: int
  var g_pend: bool
  var g_start: int
  var g_key: int
  var g_spans: List[Span]
  var g_strikes: int
  // Reference partition. Cut after each change to the next key, independently
  // of the streaming helper's pending key, cursor and strikes.
  var run_open: bool
  var styles: List[int]
  var emitted: List[Span]
  var prior_owner: bool

  pure def partition(xs: List[int], flush: bool): List[Span] = {
    val parts = xs.foldl(([], 0, 0), (a, key) => {
      val end = a._3 + 1
      val cut = if (end == xs.length()) flush else xs.nth(end) != key
      if (cut) (a._1.append({ from: a._2, to: end, key: key }), end, end)
      else (a._1, a._2, end)
    })
    parts._1
  }

  action close_history(flush: bool): bool = all {
    emitted' = emitted.concat(partition(styles, flush)), styles' = [],
  }

  // ---- lifecycle -------------------------------------------------------------------------
  var owner: bool
  var res: int
  var events: List[Ev]

  pure def e(k: str, r: str, s: int): Ev = { k: k, r: r, s: s }

  pure def scr(copy: bool, x: List[Ev]): List[Ev] = if (copy) x else []

  // Complete event list and error of one rasterize call.
  pure def life(copy: bool, f: int): (List[Ev], int) =
    if (f == 1) ([e("F", "none", 1), e("T", "none", 7)], 7)
    else if (f == 2) ([e("A", "space", 0), e("F", "none", 2), e("R", "space", 0), e("T", "none", 7)], 7)
    else if (f == 5)
      ([e("A", "space", 0), e("A", "meas", 0), e("R", "meas", 0), e("F", "none", 5),
        e("R", "space", 0), e("T", "none", 6)], 6)
    else if (f == 6)
      ([e("A", "space", 0), e("A", "meas", 0), e("R", "meas", 0), e("A", "pix", 0), e("F", "none", 6),
        e("R", "space", 0), e("R", "pix", 0), e("T", "none", 7)], 7)
    else if (f == 7 and copy)
      ([e("A", "space", 0), e("A", "meas", 0), e("R", "meas", 0), e("A", "pix", 0),
        e("A", "draw", 0), e("F", "none", 7), e("R", "draw", 0), e("R", "space", 0),
        e("R", "pix", 0), e("T", "none", 6)], 6)
    else if (f == 8)
      (List(e("A", "space", 0), e("A", "meas", 0), e("R", "meas", 0), e("A", "pix", 0), e("A", "draw", 0))
         .concat(scr(copy, [e("A", "scr", 0)]))
         .append(e("F", "none", 8))
         .concat(scr(copy, [e("R", "scr", 0)]))
         .concat([e("R", "draw", 0), e("R", "space", 0), e("R", "pix", 0), e("T", "none", 8)]), 8)
    else
      (List(e("A", "space", 0), e("A", "meas", 0), e("R", "meas", 0), e("A", "pix", 0), e("A", "draw", 0))
         .concat(scr(copy, [e("A", "scr", 0), e("R", "scr", 0)]))
         .concat([e("R", "draw", 0), e("R", "space", 0), e("P", "pix", 0), e("T", "none", 0)]), 0)

  // ---- prefix fold of the resource protocol ----------------------------------------------
  pure def live0: Live =
    { space: false, meas: false, pix: false, draw: false, scr: false,
      failed: false, pub: false, ret: false, ok: true }

  pure def bad(s: Live): Live = { ...s, ok: false }

  pure def fold_ev(s: Live, x: Ev): Live =
    if (not(s.ok) or s.ret or (s.pub and x.k != "T")) bad(s)
    else if (x.k == "A") {
      if (s.failed) bad(s)
      else if (x.r == "space") { if (s.space) bad(s) else { ...s, space: true } }
      else if (x.r == "meas") { if (s.space and not(s.meas) and not(s.pix)) { ...s, meas: true } else bad(s) }
      else if (x.r == "pix") { if (s.space and not(s.meas) and not(s.pix)) { ...s, pix: true } else bad(s) }
      else if (x.r == "draw") { if (s.space and s.pix and not(s.draw)) { ...s, draw: true } else bad(s) }
      else if (x.r == "scr") { if (s.draw and not(s.scr)) { ...s, scr: true } else bad(s) }
      else bad(s)
    } else if (x.k == "R") {
      if (x.r == "meas") { if (s.meas) { ...s, meas: false } else bad(s) }
      else if (x.r == "scr") { if (s.scr) { ...s, scr: false } else bad(s) }
      else if (x.r == "draw") { if (s.draw and not(s.scr)) { ...s, draw: false } else bad(s) }
      else if (x.r == "space") { if (s.space and not(s.draw) and not(s.meas)) { ...s, space: false } else bad(s) }
      else if (x.r == "pix") { if (s.pix and not(s.draw)) { ...s, pix: false } else bad(s) }
      else bad(s)
    } else if (x.k == "F") {
      if (s.failed) bad(s) else { ...s, failed: true }
    } else if (x.k == "P") {
      if (s.pix and not(s.failed) and not(s.draw) and not(s.space) and not(s.scr)) { ...s, pix: false, pub: true }
      else bad(s)
    } else if (x.k == "T") {
      if (s.space or s.meas or s.draw or s.scr or s.pix) bad(s)
      else { ...s, ret: true }
    } else bad(s)

  // Every prefix is folded: an invalid event anywhere poisons the final state.
  pure def trace_ok(evs: List[Ev], err: int): bool = {
    val z = evs.foldl(live0, (s, x) => fold_ev(s, x))
    z.ok and z.ret and (z.pub == (err == 0)) and (z.failed == (err != 0)) and (if (evs.length() == 0) false else evs.nth(evs.length() - 1).s == err)
  }

  // ---- actions ---------------------------------------------------------------------------
  action init = all {
    op' = "init", arg' = 0, arg2' = 0,
    g_active' = false, g_cursor' = 0, g_pend' = false, g_start' = 0, g_key' = 0,
    g_spans' = [], g_strikes' = 0,
    owner' = false, res' = 0, events' = [],
    prior_owner' = false, run_open' = false, styles' = [], emitted' = [],
  }

  action keep_life = all { prior_owner' = owner, owner' = owner, res' = res, events' = [] }
  action keep_group = all {
    prior_owner' = owner, run_open' = run_open, styles' = styles, emitted' = emitted,
    g_active' = g_active, g_cursor' = g_cursor, g_pend' = g_pend, g_start' = g_start,
    g_key' = g_key, g_spans' = g_spans, g_strikes' = g_strikes,
  }

  action begin_run = all {
    close_history(false),
    run_open' = true,
    op' = "begin_run", arg' = 0, arg2' = 0,
    g_active' = true, g_cursor' = 0, g_pend' = false, g_start' = 0, g_key' = 0,
    g_spans' = g_spans, g_strikes' = g_strikes,
    keep_life,
  }

  action push(style: int): bool = all {
    g_active,
    styles' = styles.append(style), emitted' = emitted,
    run_open' = run_open,
    op' = "push", arg' = style, arg2' = 0,
    g_active' = true, g_cursor' = g_cursor + 1,
    if (not(g_pend)) all {
      g_pend' = true, g_start' = g_cursor, g_key' = style,
      g_spans' = g_spans, g_strikes' = g_strikes,
    } else if (g_key == style) all {
      g_pend' = true, g_start' = g_start, g_key' = g_key,
      g_spans' = g_spans, g_strikes' = g_strikes,
    } else all {
      g_pend' = true, g_start' = g_cursor, g_key' = style,
      g_spans' = g_spans.append({ from: g_start, to: g_cursor, key: g_key }),
      g_strikes' = g_strikes + strikesOf(g_key),
    },
    keep_life,
  }

  action finish = all {
    g_active,
    close_history(true),
    run_open' = false,
    op' = "finish", arg' = 0, arg2' = 0,
    g_active' = false, g_cursor' = 0, g_pend' = false, g_start' = 0, g_key' = 0,
    if (g_pend) all {
      g_spans' = g_spans.append({ from: g_start, to: g_cursor, key: g_key }),
      g_strikes' = g_strikes + strikesOf(g_key),
    } else all {
      g_spans' = g_spans, g_strikes' = g_strikes,
    },
    keep_life,
  }

  action abort = all {
    g_active,
    close_history(false),
    run_open' = false,
    op' = "abort", arg' = 0, arg2' = 0,
    g_active' = false, g_cursor' = 0, g_pend' = false, g_start' = 0, g_key' = 0,
    g_spans' = g_spans, g_strikes' = g_strikes,
    keep_life,
  }

  // copy = forced index copy; f = fault site.
  action rasterize(copy: bool, f: int): bool = all {
    not(owner),
    op' = "rasterize", arg' = if (copy) 1 else 0, arg2' = f,
    keep_group,
    events' = life(copy, f)._1,
    res' = life(copy, f)._2,
    owner' = (life(copy, f)._2 == 0),
  }

  action destroy = all {
    op' = "destroy", arg' = 0, arg2' = 0,
    keep_group,
    events' = if (owner) [e("R", "pix", 0)] else [],
    res' = 0,
    owner' = false,
  }

  action step = {
    nondet s = oneOf(Set(0, 1, 2, 3, 4, 5, 6))
    nondet m = oneOf(Set(true, false))
    nondet f = oneOf(Set(0, 1, 2, 5, 6, 7, 8))
    any { begin_run, push(s), finish, abort, rasterize(m, f), destroy }
  }

  // ---- invariants ------------------------------------------------------------------------
  val group_ok = {
    val spans = emitted.concat(partition(styles, false))
    val all_blocks = partition(styles, true)
    val pending = styles.length() > 0
    val last = if (pending) all_blocks.nth(all_blocks.length() - 1) else { from: 0, to: 0, key: 0 }
    g_active == run_open and g_cursor == styles.length() and g_pend == pending and (pending implies g_active)
      and g_start == last.from and g_key == last.key and g_spans == spans
      and g_strikes == spans.foldl(0, (total, sp) => total + (if (sp.key == 0 or sp.key == 5) 0 else if (sp.key == 1 or sp.key == 2) 1 else 2))
      and g_spans.foldl(true, (a, sp) => a and sp.from >= 0 and sp.from < sp.to)
  }

  val life_ok =
    if (op == "rasterize") not(prior_owner) and trace_ok(events, res) and owner == (res == 0)
    else if (op == "destroy") {
      val before = { ...live0, pix: prior_owner }
      val after = events.foldl(before, (s, x) => fold_ev(s, x))
      not(owner) and res == 0 and after == live0
        and events == (if (prior_owner) [e("R", "pix", 0)] else [])
    } else owner == prior_owner and events == []

  val safe = group_ok and life_ok

  // ---- directed scripts (every name yields one ITF trace) ---------------------------------
  run emptyInitialTest = init.then(begin_run).then(finish)
  run singletonTest = init.then(begin_run).then(push(2)).then(finish)
  run repeatedTest = init.then(begin_run).then(push(2)).then(push(2)).then(push(2)).then(finish)
  run alternatingTest =
    init.then(begin_run).then(push(1)).then(push(2)).then(push(1)).then(push(3)).then(finish)
  run transparentTest =
    init.then(begin_run).then(push(5)).then(push(0)).then(push(5)).then(push(4)).then(finish)
  run crossRunTest =
    init.then(begin_run).then(push(2)).then(finish).then(begin_run).then(push(2)).then(finish)
  run abortTest =
    init.then(begin_run).then(push(1)).then(push(2)).then(abort).then(begin_run).then(push(2)).then(finish)
  run successTest = init.then(rasterize(false, 0)).then(destroy)
  run copySuccessTest = init.then(rasterize(true, 0)).then(destroy).then(destroy)
  run lateFailureTest =
    init.then(rasterize(true, 8)).then(rasterize(false, 8)).then(rasterize(false, 0)).then(destroy)
  run earlyFailuresTest =
    init.then(rasterize(false, 1)).then(rasterize(false, 2)).then(rasterize(false, 5))
      .then(rasterize(false, 6)).then(rasterize(true, 7)).then(rasterize(false, 0))
  run retryAndDestroyTest =
    init.then(rasterize(true, 7)).then(rasterize(true, 0)).then(destroy).then(rasterize(false, 6))
      .then(rasterize(true, 0)).then(destroy).then(destroy)
}
