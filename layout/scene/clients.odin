package main

// Client trees for the two frozen references (behavior references only; nothing here imports an
// application). Each builder owns the *policy* (what to include, what to clip, visibility and
// classification). The geometry comes from layout.update.

import layout ".."
import "core:math"

TICK :: 256

// ---- Emaki drawing window ---------------------------------------------------------------------

EM_CONTROLS :: 16
EM_NODES :: 21
EM_ROOT :: 0
EM_TOOLBAR :: 1
EM_ROW :: 2
EM_CTL0 :: 3
EM_STATUS :: 19
EM_CANVAS :: 20
EM_MAX_COORD :: 1.0e7

em_widths := [EM_CONTROLS]f64{56, 56, 56, 56, 56, 56, 74, 74, 74, 68, 68, 68, 68, 54, 54, 54}

em_size_ok :: proc(w, h: f64) -> bool {
	ok :: proc(v: f64) -> bool {
		return !math.is_nan(v) && !math.is_inf(v) && v > 0 && v <= EM_MAX_COORD
	}
	return ok(w) && ok(h)
}

emaki_tree :: proc(n: ^[EM_NODES]layout.Node) {
	n[EM_ROOT] = layout.Node{kind = .Column, parent = -1, align = .Stretch}
	n[EM_TOOLBAR] = layout.Node {
		kind   = .Column,
		parent = EM_ROOT,
		insets = {8, 8, 8, 8},
		gap    = 6,
		align  = .Stretch,
	}
	n[EM_ROW] = layout.Node{kind = .Row, parent = EM_TOOLBAR, wrap = true, gap = 6}
	for i in 0 ..< EM_CONTROLS {
		n[EM_CTL0 + i] = layout.Node{kind = .Leaf, parent = EM_ROW, x = {intrinsic = em_widths[i]}, y = {intrinsic = 30}}
	}
	n[EM_STATUS] = layout.Node{kind = .Leaf, parent = EM_TOOLBAR, y = {intrinsic = 24}}
	n[EM_CANVAS] = layout.Node{kind = .Leaf, parent = EM_ROOT, grow = 1}
}

// The client's view of one layout, in ticks. visible follows the reference rule
// `x + w <= W`; canvas_valid is positive area.
Emaki_View :: struct {
	cells:        [EM_CONTROLS][4]i64,
	visible:      [EM_CONTROLS]bool,
	rows:         int,
	status:       [4]i64,
	toolbar_h:    i64,
	canvas:       [4]i64,
	canvas_valid: bool,
}

rect4 :: proc(r: layout.Tick_Rect) -> [4]i64 {
	return {r.left, r.top, r.width, r.height}
}

emaki_view :: proc(res: []layout.Result) -> (v: Emaki_View) {
	w := res[EM_ROOT].logical.width
	for i in 0 ..< EM_CONTROLS {
		c := res[EM_CTL0 + i].logical
		v.cells[i] = rect4(c)
		v.visible[i] = c.left + c.width <= w
	}
	v.rows = res[EM_CTL0 + EM_CONTROLS - 1].line + 1
	v.status = rect4(res[EM_STATUS].logical)
	v.toolbar_h = res[EM_TOOLBAR].logical.height
	v.canvas = rect4(res[EM_CANVAS].logical)
	v.canvas_valid = v.canvas[3] > 0 && v.canvas[2] > 0
	return
}

// ---- Bukko library window ---------------------------------------------------------------------

BK_TOOLBAR_H :: 44
BK_PAD :: 8
BK_CLEAR_W :: 28
BK_MODE_W :: 64
BK_CONTROL_H :: 28
BK_COUNT_W :: 150
BK_MIN_INPUT_W :: 60
BK_PREVIEW_FULL_H :: 112
BK_PREVIEW_COMPACT_H :: 44
BK_COMPACT_BELOW_W :: 480
BK_MAX_WINDOW :: 1 << 20
BK_MAX_NODES :: 16

Bukko_Region :: enum u8 {
	None,
	Input,
	Clear,
	Cards,
	List,
	Toolbar,
	Body,
	Preview,
}

Int_Rect :: struct {
	x, y, w, h: i64,
}

// Raw size validation, flooring included: both dimensions in [1, 2^20].
bk_size :: proc(w, h: f64) -> (iw, ih: i64, ok: bool) {
	if !(w >= 1) || !(h >= 1) || math.is_inf(w) || math.is_inf(h) || math.is_nan(w) || math.is_nan(h) {
		return 0, 0, false
	}
	if w > BK_MAX_WINDOW || h > BK_MAX_WINDOW {
		return 0, 0, false
	}
	return i64(math.floor(w)), i64(math.floor(h)), true
}

// Indices of the optional nodes in the built tree (-1 when omitted).
Bukko_Tree :: struct {
	nodes:   [BK_MAX_NODES]layout.Node,
	count:   int,
	toolbar: int,
	input:   int,
	clear:   int,
	cards:   int,
	list:    int,
	count_n: int,
	body:    int,
	preview: int,
	compact: bool,
}

bk_append :: proc(t: ^Bukko_Tree, n: layout.Node) -> int {
	t.nodes[t.count] = n
	t.count += 1
	return t.count - 1
}

bk_spacer :: proc(parent: int, w: f64) -> layout.Node {
	return layout.Node{kind = .Leaf, parent = parent, x = {mode = .Explicit, explicit_size = w}}
}

bk_control :: proc(parent: int, w: f64) -> layout.Node {
	return layout.Node {
		kind = .Leaf,
		parent = parent,
		x = {mode = .Explicit, explicit_size = w},
		y = {mode = .Explicit, explicit_size = BK_CONTROL_H},
	}
}

// The toolbar holds nothing when the room for the input is below its minimum. The input grows;
// the optional count is included exactly when the input keeps its minimum beside it.
bukko_tree :: proc(iw: i64) -> (t: Bukko_Tree) {
	t.compact = iw < BK_COMPACT_BELOW_W
	t.toolbar, t.input, t.clear, t.cards, t.list, t.count_n, t.body, t.preview = -1, -1, -1, -1, -1, -1, -1, -1
	bk_append(&t, layout.Node{kind = .Column, parent = -1, align = .Stretch})
	t.toolbar = bk_append(
		&t,
		layout.Node {
			kind = .Row,
			parent = 0,
			insets = {BK_PAD, 0, BK_PAD, 0},
			align = .Center,
			y = {mode = .Explicit, explicit_size = BK_TOOLBAR_H},
		},
	)
	fixed := i64(BK_PAD + 4 + BK_CLEAR_W + BK_PAD + 2 * BK_MODE_W + BK_PAD)
	room := iw - fixed
	if room >= BK_MIN_INPUT_W {
		t.input = bk_append(
			&t,
			layout.Node{kind = .Leaf, parent = t.toolbar, grow = 1, y = {mode = .Explicit, explicit_size = BK_CONTROL_H}},
		)
		bk_append(&t, bk_spacer(t.toolbar, 4))
		t.clear = bk_append(&t, bk_control(t.toolbar, BK_CLEAR_W))
		bk_append(&t, bk_spacer(t.toolbar, BK_PAD))
		t.cards = bk_append(&t, bk_control(t.toolbar, BK_MODE_W))
		t.list = bk_append(&t, bk_control(t.toolbar, BK_MODE_W))
		if room - BK_COUNT_W - BK_PAD >= BK_MIN_INPUT_W {
			bk_append(&t, bk_spacer(t.toolbar, BK_PAD))
			t.count_n = bk_append(&t, bk_control(t.toolbar, BK_COUNT_W))
		}
	}
	t.body = bk_append(&t, layout.Node{kind = .Leaf, parent = 0, grow = 1})
	ph := f64(BK_PREVIEW_COMPACT_H if t.compact else BK_PREVIEW_FULL_H)
	t.preview = bk_append(&t, layout.Node{kind = .Leaf, parent = 0, y = {mode = .Explicit, explicit_size = ph}})
	return
}

// Decoration: reference clipping of a rectangle to the window, canonical empty rectangle.
bk_clip :: proc(r: Int_Rect, w, h: i64) -> Int_Rect {
	x0, y0 := max(r.x, 0), max(r.y, 0)
	x1, y1 := min(r.x + r.w, w), min(r.y + r.h, h)
	if x0 >= x1 || y0 >= y1 {
		return {}
	}
	return Int_Rect{x0, y0, x1 - x0, y1 - y0}
}

whole_points :: proc(r: layout.Tick_Rect) -> Int_Rect {
	return Int_Rect{r.left / TICK, r.top / TICK, r.width / TICK, r.height / TICK}
}

Bukko_View :: struct {
	compact:                                   bool,
	toolbar, input, clear, cards, list, count: Int_Rect,
	body, preview:                             Int_Rect,
}

bk_pick :: proc(res: []layout.Result, idx: int, w, h: i64) -> Int_Rect {
	if idx < 0 {
		return {}
	}
	return bk_clip(whole_points(res[idx].logical), w, h)
}

bukko_view :: proc(t: ^Bukko_Tree, res: []layout.Result, w, h: i64) -> (v: Bukko_View) {
	v.compact = t.compact
	v.toolbar = bk_pick(res, t.toolbar, w, h)
	v.input = bk_pick(res, t.input, w, h)
	v.clear = bk_pick(res, t.clear, w, h)
	v.cards = bk_pick(res, t.cards, w, h)
	v.list = bk_pick(res, t.list, w, h)
	v.count = bk_pick(res, t.count_n, w, h)
	if h > BK_TOOLBAR_H {
		body := whole_points(res[t.body].logical)
		if body.h == 0 {
			body = {}
		}
		v.body = body
		v.preview = bk_pick(res, t.preview, w, h)
	}
	return
}

rect_contains_int :: proc(r: Int_Rect, x, y: i64) -> bool {
	return x >= r.x && y >= r.y && x < r.x + r.w && y < r.y + r.h
}

// Classification is separate from decoration: the count falls through to the toolbar.
bukko_classify :: proc(v: ^Bukko_View, w, h, x, y: i64) -> Bukko_Region {
	if x < 0 || y < 0 || x >= w || y >= h {
		return .None
	}
	switch {
	case rect_contains_int(v.input, x, y):
		return .Input
	case rect_contains_int(v.clear, x, y):
		return .Clear
	case rect_contains_int(v.cards, x, y):
		return .Cards
	case rect_contains_int(v.list, x, y):
		return .List
	case rect_contains_int(v.toolbar, x, y):
		return .Toolbar
	case rect_contains_int(v.body, x, y):
		return .Body
	case rect_contains_int(v.preview, x, y):
		return .Preview
	}
	return .None
}
