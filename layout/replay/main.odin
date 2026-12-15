package main

// Test-only replay runner for layout/model.qnt (directed.qnt and random.qnt traces). Not part of
// the shipping package.
//
// Built once against the pinned vendor/raven/quint-odin typed Driver and its strict itf.odin and
// json_strict.odin path (not the legacy replay API). Every trace file is replayed in process;
// state is reset only at trace boundaries. The runner drives the PUBLIC layout.update solely from
// the operation and its arguments (the `inp` record) and compares every model column on every
// row, including init, against what it observes in the real publication. It never restores state
// from the expected row.
//
// Byte-level observations, in addition to the model columns: a failed update must leave the whole
// publication backing and its used count bit-for-bit unchanged (checked with a byte snapshot,
// reported as the `preserved` field) and an init pre-fills the backing with a sentinel so that a
// partially written candidate would be seen.
//
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error. On success prints
// `REPLAY traces=T steps=S updates=U growth=G shrink=H codes=...`.

import "core:fmt"
import "core:mem"
import "core:os"
import layout ".."
import q "../../vendor/raven/quint-odin"

Cfg :: struct {
	cnt, w0, w1, w2, g0, g1, g2, gap, wrap, vw, vh, scale, wcap, mal: i64,
}

Row :: struct {
	mw, mh, l, t, w, h, line, pl, pt, pw, ph: i64,
}

Expected :: struct {
	op:  string,
	inp: Cfg,
	n:   i64,
	pub: []Row,
	err: i64,
	pc:  i64,
	pn:  i64,
	pv:  []Row,
}

Action :: struct {
	name: string,
	cfg:  Cfg,
}

BACKING :: 3
WORK :: 4

Sut :: struct {
	work:       [WORK]layout.Work,
	backing:    [BACKING]layout.Result,
	pub:        layout.Publication,
	op:         string,
	inp:        Cfg,
	err:        i64,
	pc:         i64,
	pn:         i64,
	pv:         [BACKING]Row,
	pv_n:       int,
	preserved:  bool,
	ready:      bool,
	pub_scale:  int, // scale of the last successful update, the one the published rows used
}

Stats :: struct {
	steps:    int,
	updates:  int,
	codes:    [20]int,
	growth:   int, // updates that published more nodes than before
	shrink:   int, // updates that published fewer nodes than before
}

stats: Stats

CFG_FIELDS := []string{"cnt", "w0", "w1", "w2", "g0", "g1", "g2", "gap", "wrap", "vw", "vh", "scale", "wcap", "mal"}
ROW_FIELDS := []string{"mw", "mh", "l", "t", "w", "h", "line", "pl", "pt", "pw", "ph"}
STATE_FIELDS := []string{"op", "inp", "n", "pub", "err", "pc", "pn", "pv"}

get_int :: proc(r: q.Record, name: string) -> (i64, q.Decode_Error) {
	v, e := q.require_field(r, name)
	if e != nil {
		return 0, e
	}
	x, ie := q.expect_int(v, i64)
	if ie != nil {
		return 0, q.in_field(ie, name)
	}
	return x, nil
}

decode_cfg :: proc(v: q.Value) -> (c: Cfg, e: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, CFG_FIELDS) or_return
	c.cnt = get_int(r, "cnt") or_return
	c.w0 = get_int(r, "w0") or_return
	c.w1 = get_int(r, "w1") or_return
	c.w2 = get_int(r, "w2") or_return
	c.g0 = get_int(r, "g0") or_return
	c.g1 = get_int(r, "g1") or_return
	c.g2 = get_int(r, "g2") or_return
	c.gap = get_int(r, "gap") or_return
	c.wrap = get_int(r, "wrap") or_return
	c.vw = get_int(r, "vw") or_return
	c.vh = get_int(r, "vh") or_return
	c.scale = get_int(r, "scale") or_return
	c.wcap = get_int(r, "wcap") or_return
	c.mal = get_int(r, "mal") or_return
	return c, nil
}

decode_row :: proc(v: q.Value) -> (row: Row, e: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, ROW_FIELDS) or_return
	row.mw = get_int(r, "mw") or_return
	row.mh = get_int(r, "mh") or_return
	row.l = get_int(r, "l") or_return
	row.t = get_int(r, "t") or_return
	row.w = get_int(r, "w") or_return
	row.h = get_int(r, "h") or_return
	row.line = get_int(r, "line") or_return
	row.pl = get_int(r, "pl") or_return
	row.pt = get_int(r, "pt") or_return
	row.pw = get_int(r, "pw") or_return
	row.ph = get_int(r, "ph") or_return
	return row, nil
}

decode_rows :: proc(v: q.Value, a: mem.Allocator) -> (rows: []Row, e: q.Decode_Error) {
	list := q.expect_list(v) or_return
	rows = q.alloc_slice(Row, len(list), a) or_return
	for item, i in list {
		row, re := decode_row(item)
		if re != nil {
			return nil, q.in_index(re, i)
		}
		rows[i] = row
	}
	return rows, nil
}

decode_action :: proc(r: q.Record, a: mem.Allocator) -> (act: Action, e: q.Decode_Error) {
	q.require_exact_fields(r, STATE_FIELDS) or_return
	v := q.require_field(r, "op") or_return
	act.name = q.expect_string(v) or_return
	switch act.name {
	case "init":
	case "update":
		iv := q.require_field(r, "inp") or_return
		act.cfg = decode_cfg(iv) or_return
	case:
		return {}, q.in_field(q.Decode_Fault{.Type_Mismatch, "unknown operation", 0}, "op")
	}
	return act, nil
}

decode_expected :: proc(r: q.Record, a: mem.Allocator) -> (x: Expected, e: q.Decode_Error) {
	q.require_exact_fields(r, STATE_FIELDS) or_return
	ov := q.require_field(r, "op") or_return
	x.op = q.expect_string(ov) or_return
	iv := q.require_field(r, "inp") or_return
	x.inp = decode_cfg(iv) or_return
	x.n = get_int(r, "n") or_return
	pv := q.require_field(r, "pub") or_return
	x.pub = decode_rows(pv, a) or_return
	x.err = get_int(r, "err") or_return
	x.pc = get_int(r, "pc") or_return
	x.pn = get_int(r, "pn") or_return
	vv := q.require_field(r, "pv") or_return
	x.pv = decode_rows(vv, a) or_return
	return x, nil
}

action_name :: proc(a: Action) -> string {
	return a.name
}

SENTINEL :: 0xAA

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if a.name != "init" {
		return false
	}
	s^ = {}
	mem.set(&s.backing, SENTINEL, size_of(s.backing))
	s.pub = layout.publication_make(s.backing[:])
	s.op = "init"
	s.inp = Cfg {
		scale = 1,
		wcap  = WORK,
	}
	s.pub_scale = 1
	s.preserved = true
	s.ready = true
	stats.steps += 1 // The initial state counts as a step, but not an update.
	return true
}

observe_rows :: proc(s: ^Sut, scale: int, out: []Row) {
	view := layout.view(s.pub)
	for r, i in view {
		out[i] = Row {
			mw   = r.measured[0],
			mh   = r.measured[1],
			l    = r.logical.left,
			t    = r.logical.top,
			w    = r.logical.width,
			h    = r.logical.height,
			line = i64(r.line),
			pl   = i64(r.snapped.left * f32(scale)),
			pt   = i64(r.snapped.top * f32(scale)),
			pw   = i64(r.snapped.width * f32(scale)),
			ph   = i64(r.snapped.height * f32(scale)),
		}
	}
}

TICK :: 256.0

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.ready || a.name != "update" {
		return false
	}
	c := a.cfg
	if c.cnt < 0 || c.cnt > 3 || c.wcap < 0 || c.wcap > WORK || c.scale < 0 || (c.mal == 1 && c.cnt < 2) {
		fmt.eprintfln("  action arguments outside the replay domain: %v", c)
		return false
	}
	// Observed pre-state.
	before_backing := s.backing
	before_used := s.pub.used
	s.pv_n = before_used
	for k in 0 ..< BACKING {
		s.pv[k] = {}
	}
	observe_rows(s, s.pub_scale, s.pv[:])
	s.pn = i64(before_used)

	nodes: [WORK]layout.Node
	nodes[0] = layout.Node{kind = .Row, parent = -1, wrap = c.wrap == 1, gap = f64(c.gap) / TICK}
	widths := [3]i64{c.w0, c.w1, c.w2}
	weights := [3]i64{c.g0, c.g1, c.g2}
	heights := [3]f64{10, 14, 18}
	for i in 0 ..< int(c.cnt) {
		nodes[1 + i] = layout.Node {
			kind   = .Leaf,
			parent = 0,
			x      = {intrinsic = f64(widths[i]) / TICK},
			y      = {intrinsic = heights[i]},
			grow   = int(weights[i]),
		}
	}
	if c.mal == 1 {
		nodes[2].parent = 1 // a child of a leaf, bypassing the builder
	}
	d := layout.update(
		layout.Request {
			nodes = nodes[:1 + int(c.cnt)],
			viewport = layout.Viewport{0, 0, f64(c.vw) / TICK, f64(c.vh) / TICK},
			scale = int(c.scale),
			primary = .X,
		},
		s.work[:int(c.wcap)],
		&s.pub,
	)
	s.op = "update"
	s.inp = c
	s.err = i64(d.code)
	s.pc += 1
	s.preserved = true
	if d.code != .None && (s.backing != before_backing || s.pub.used != before_used) {
		s.preserved = false
	}
	if d.code == .None {
		s.pub_scale = int(c.scale)
	}
	stats.steps += 1
	stats.updates += 1
	if int(d.code) < len(stats.codes) {
		stats.codes[int(d.code)] += 1
	}
	if d.code == .None && s.pub.used > before_used {
		stats.growth += 1
	}
	if d.code == .None && s.pub.used < before_used {
		stats.shrink += 1
	}
	return true
}

check :: proc(diffs: ^[dynamic]q.Field_Diff, good: ^bool, field: string, expected, actual: $T) {
	if !q.check_field(diffs, field, expected, actual) {
		good^ = false
	}
}

compare :: proc(s: ^Sut, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	check(diffs, &ok, "op", x.op, s.op)
	check(diffs, &ok, "inp", x.inp, s.inp)
	check(diffs, &ok, "n", x.n, i64(s.pub.used))
	actual := make([]Row, s.pub.used, context.temp_allocator)
	observe_rows(s, s.pub_scale, actual)
	if !q.check_list(diffs, "pub", x.pub, actual) {
		ok = false
	}
	check(diffs, &ok, "err", x.err, s.err)
	check(diffs, &ok, "pc", x.pc, s.pc)
	check(diffs, &ok, "pn", x.pn, s.pn)
	if !q.check_list(diffs, "pv", x.pv, s.pv[:s.pv_n]) {
		ok = false
	}
	check(diffs, &ok, "preserved", true, s.preserved)
	return ok
}

cleanup :: proc(s: ^Sut) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Sut, Expected, Action) {
		name            = "layout",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	traces := len(os.args) - 1
	code := q.run_cli(driver)
	if code == 0 {
		fmt.printfln(
			"REPLAY traces=%d steps=%d updates=%d growth=%d shrink=%d codes=%v",
			traces,
			stats.steps,
			stats.updates,
			stats.growth,
			stats.shrink,
			stats.codes,
		)
	}
	os.exit(code)
}
