package main

// Demo scene model and interaction state, free of AppKit so tests can drive it.
// The model owns a ui.Window, persistent IDs, the drag anchor and a fixed quad
// buffer. It must keep a stable address from model_init until model_close.

import br ".."
import metal "../../metal"
import ui "../../ui"

MAX_QUADS :: 32
LOG_CAP :: 64

Drag :: struct {
	active: bool,
	owner:  ui.ID,
	press:  ui.Point,
	origin: ui.Point, // card origin when the press began
}

Build_Error :: enum {
	None,
	Bad_View, // collapsed or unrepresentable bounds
	Frame, // the ui builder rejected an operation or the commit
	Closed,
}

Model :: struct {
	win:            ui.Window,
	id_a, id_b:     ui.ID, // focusable targets
	id_card:        ui.ID, // draggable, not focusable
	card:           ui.Point, // working card origin
	card_placed:    bool,
	published_card: ui.Point, // origin of the last committed scene
	published_w:    f64,
	published_h:    f64,
	published:      bool,
	card_visible:   bool,
	reorder:        bool, // card painted before B (identity is unchanged)
	drag:           Drag,
	dirty:          bool, // a rebuild and redraw are wanted
	quads:          [MAX_QUADS]metal.Quad,
	log:            [LOG_CAP]ui.Effect,
	log_count:      int,
	last_frame_err: ui.Frame_Error,
}

// Layout in logical points derived from the view size.
Layout :: struct {
	u:       f32,
	a:       ui.Rect,
	b:       ui.Rect,
	panel:   ui.Rect,
	card:    ui.Rect,
	blocker: ui.Rect,
}

default_card :: proc(lw, lh: f64) -> ui.Point {
	u := f32(min(lw, lh) / 8)
	return {4.5 * u, 2 * u}
}

layout_for :: proc(lw, lh: f64, card: ui.Point) -> Layout {
	u := f32(min(lw, lh) / 8)
	return Layout {
		u = u,
		a = {u, u, 2.5 * u, 2 * u},
		b = {4 * u, u, 3 * u, 3 * u},
		panel = {3.5 * u, 0.5 * u, 4 * u, 4 * u},
		card = {card.x, card.y, 2 * u, 1.5 * u},
		blocker = {0, 2.5 * u, f32(lw), 0.5 * u},
	}
}

PANEL_COLOR :: ui.Color{0.16, 0.17, 0.22, 1}
A_COLOR :: ui.Color{0.85, 0.3, 0.3, 1}
B_COLOR :: ui.Color{0.25, 0.45, 0.9, 1}
CARD_COLOR :: ui.Color{0.95, 0.8, 0.2, 0.85}
BLOCKER_COLOR :: ui.Color{0.1, 0.1, 0.1, 0.6}
FOCUS_COLOR :: ui.Color{1, 1, 1, 1}

model_init :: proc(m: ^Model, allocator := context.allocator) -> bool {
	m^ = {}
	ui.window_init(&m.win, allocator)
	ok: bool
	if m.id_a, ok = ui.window_allocate_id(&m.win); !ok {return false}
	if m.id_b, ok = ui.window_allocate_id(&m.win); !ok {return false}
	if m.id_card, ok = ui.window_allocate_id(&m.win); !ok {return false}
	m.card_visible = true
	m.dirty = true
	return true
}

// Closes the UI with the sink still live (it may emit Cancel and Blur), then
// clears the model. Safe to call twice.
model_close :: proc(m: ^Model) {
	if !m.win.initialized {
		return
	}
	ui.window_close(&m.win, sink, m)
	m.drag = {}
	m.dirty = false
}

@(private)
record :: proc(m: ^Model, e: ui.Effect) {
	if m.log_count < LOG_CAP {
		m.log[m.log_count] = e
		m.log_count += 1
	}
}

// Effect sink. Never mutates the window; it only updates drag state and flags.
sink :: proc(user: rawptr, w: ^ui.Window, e: ui.Effect) {
	m := (^Model)(user)
	record(m, e)
	switch e.kind {
	case .Down:
		if e.id == m.id_card && !m.drag.active {
			m.drag = Drag{true, e.id, e.point, m.card}
		}
	case .Move, .Up:
		if m.drag.active && e.id == m.drag.owner {
			d := e.point - m.drag.press
			m.card = m.drag.origin + d
			m.dirty = true
			if e.kind == .Up {
				m.drag = {}
			}
		}
	case .Cancel:
		if m.drag.active && e.id == m.drag.owner {
			m.drag = {}
			m.card = m.published_card
		}
		m.dirty = true
	case .Focus, .Blur:
		m.dirty = true
	case .None:
	}
}

// ---- input entry points ----------------------------------------------------
// Points are in view coordinates (top left origin, y down), narrowed to f32.

model_down :: proc(m: ^Model, p: ui.Point) {
	fx := ui.input_down(&m.win, p)
	ui.deliver(&m.win, fx, sink, m)
}

model_move :: proc(m: ^Model, p: ui.Point) {
	fx := ui.input_move(&m.win, p)
	ui.deliver(&m.win, fx, sink, m)
}

model_up :: proc(m: ^Model, p: ui.Point) {
	fx := ui.input_up(&m.win, p)
	ui.deliver(&m.win, fx, sink, m)
}

// Tracking interruption.
model_cancel :: proc(m: ^Model) {
	fx := ui.input_cancel(&m.win)
	ui.deliver(&m.win, fx, sink, m)
}

// windowDidResignKey: cancels capture before focus, then ignores input.
model_resign :: proc(m: ^Model) {
	fx := ui.deactivate(&m.win)
	ui.deliver(&m.win, fx, sink, m)
	m.dirty = true
}

// windowDidBecomeKey.
model_become_key :: proc(m: ^Model) {
	ui.activate(&m.win)
	m.dirty = true
}

// ---- build and frame -------------------------------------------------------

@(private)
fail_build :: proc(m: ^Model, e: ui.Frame_Error) -> Build_Error {
	m.last_frame_err = e
	ui.abort_frame(&m.win)
	return .Frame
}

@(private)
add_outline :: proc(m: ^Model, r: ui.Rect, t: f32) -> ui.Frame_Error {
	// Four pass-through decorations around r, inflated by t.
	l, tp, rr, bt := r.left - t, r.top - t, r.left + r.width + t, r.top + r.height + t
	w, h := rr - l, bt - tp
	if e := ui.add_decoration(&m.win, {l, tp, w, t}, .Ordinary, FOCUS_COLOR); e != .None {return e}
	if e := ui.add_decoration(&m.win, {l, bt - t, w, t}, .Ordinary, FOCUS_COLOR); e != .None {return e}
	if e := ui.add_decoration(&m.win, {l, tp, t, h}, .Ordinary, FOCUS_COLOR); e != .None {return e}
	return ui.add_decoration(&m.win, {rr - t, tp, t, h}, .Ordinary, FOCUS_COLOR)
}

@(private)
add_card :: proc(m: ^Model, r: ui.Rect) -> ui.Frame_Error {
	return ui.add_target(&m.win, m.id_card, r, .Ordinary, false, CARD_COLOR)
}

// Builds a candidate scene from the current bounds and publishes it. On any
// failure the previous committed scene, capture and focus stay in force.
model_build :: proc(m: ^Model, lw, lh: f64) -> Build_Error {
	if !m.win.initialized || m.win.close_after {
		return .Closed
	}
	// Finite, positive and representable in f32; anything else is rejected before
	// any state changes.
	if !(lw > 0) || !(lh > 0) || lw > f64(max(f32)) || lh > f64(max(f32)) {
		return .Bad_View
	}
	// Candidate origin: stored in m.card only after the commit succeeds.
	card := m.card if m.card_placed else default_card(lw, lh)
	lay := layout_for(lw, lh, card)
	view := ui.Rect{0, 0, f32(lw), f32(lh)}
	if e := ui.begin_frame(&m.win, view); e != .None {
		m.last_frame_err = e
		if e == .Invalid_Viewport {
			return .Bad_View
		}
		return .Frame
	}
	if e := ui.push_clip(&m.win, lay.panel); e != .None {return fail_build(m, e)}
	if e := ui.add_decoration(&m.win, lay.panel, .Ordinary, PANEL_COLOR); e != .None {return fail_build(m, e)}
	if e := ui.pop_clip(&m.win); e != .None {return fail_build(m, e)}
	if e := ui.add_target(&m.win, m.id_a, lay.a, .Ordinary, true, A_COLOR); e != .None {return fail_build(m, e)}
	if e := ui.push_clip(&m.win, lay.panel); e != .None {return fail_build(m, e)}
	if m.card_visible && m.reorder {
		if e := add_card(m, lay.card); e != .None {return fail_build(m, e)}
	}
	if e := ui.add_target(&m.win, m.id_b, lay.b, .Ordinary, true, B_COLOR); e != .None {return fail_build(m, e)}
	if m.card_visible && !m.reorder {
		if e := add_card(m, lay.card); e != .None {return fail_build(m, e)}
	}
	if e := ui.pop_clip(&m.win); e != .None {return fail_build(m, e)}
	if e := ui.add_blocker(&m.win, lay.blocker, .Ordinary, BLOCKER_COLOR); e != .None {return fail_build(m, e)}
	focus := ui.window_focus(&m.win)
	if focus == m.id_a {
		if e := add_outline(m, lay.a, lay.u * 0.1); e != .None {return fail_build(m, e)}
	} else if focus == m.id_b {
		if e := add_outline(m, lay.b, lay.u * 0.1); e != .None {return fail_build(m, e)}
	}

	fx, err := ui.commit_frame(&m.win)
	if err != .None {
		m.last_frame_err = err
		return .Frame // commit_frame already discarded staging
	}
	m.card, m.card_placed = card, true
	if m.card_visible {
		m.published_card = m.card
	}
	m.published_w, m.published_h = lw, lh
	m.published = true
	m.dirty = false
	// Old routes are still alive: removal effects name retired IDs.
	ui.deliver(&m.win, fx, sink, m)
	return .None
}

// Rebuilds when dirty or resized, then projects into the model's quad buffer.
// A rejected rebuild leaves the previous scene and still projects it.
model_frame :: proc(m: ^Model, lw, lh: f64) -> (count: int, berr: Build_Error, perr: br.Project_Error) {
	if m.dirty || !m.published || m.published_w != lw || m.published_h != lh {
		berr = model_build(m, lw, lh)
	}
	count, perr = br.project(&m.win, m.quads[:])
	return
}

card_rect :: proc(m: ^Model) -> ui.Rect {
	return layout_for(m.published_w, m.published_h, m.published_card).card
}
