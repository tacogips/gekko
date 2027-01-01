package window

import "base:runtime"
import "core:math"
import "core:time"

Side_Edge :: enum u8 {Right, Left}
Side_Target :: enum u8 {Content, Side}
Side_Entry :: enum u8 {Direct, Forward, Backward}
Side_Rect :: struct {x, y, w, h: f64}
Side_Layout :: struct {content, divider, side: Side_Rect, fits: bool}
Side_Error :: enum u8 {None, Not_Main_Thread, Not_Live, Busy, Already_Open, Unsupported, Bad_Config, Failed}

Side_Config :: struct {
	edge: Side_Edge,
	width, min_width, content_min, divider: f64,
	divider_color: [4]f32,
	overlay, hidden, focus: bool,
	key_mode: Key_Mode,
	installer: Class_Installer,
	backend: ^Backend, // lifetime: fake caller owns it through closed
	moved: proc(side: ^Window, user: rawptr, width: f64, done: bool),
	closed: proc(user: rawptr, result: Result),
}

@(private)
Side_State :: struct {
	// lifetime: content owns pane; pane borrows content through cleanup.
	pane, host: ^Window,
	config: Side_Config,
	layout: Side_Layout,
	total: Side_Rect,
	shown, changing, dragging, opened, focusing: bool,
	drag_x, drag_width: f64,
	target: Side_Target,
	entry: Side_Entry,
	allocator: runtime.Allocator,
	native: Side_Native,
}

@(private)
side_host :: proc(w: ^Window) -> ^Window {
	if w != nil && w.side.host != nil do return w.side.host
	return w
}

@(private)
side_layout :: proc(w, h: f64, c: Side_Config, shown := true) -> Side_Layout {
	l := Side_Layout{content = {0, 0, w, h}}
	avail := w - c.divider
	if !shown || avail < 2 || h <= 0 do return l
	want := max(c.width, c.min_width)
	width := min(want, avail - 1) if c.overlay else max(min(want, avail - c.content_min), min(c.min_width, avail / 2))
	width = max(1, math.floor(width))
	l.fits = true
	l.side = {w - width, 0, width, h}
	l.divider = {l.side.x - c.divider, 0, c.divider, h}
	if c.edge == .Left {
		l.side.x = 0
		l.divider.x = width
	}
	if !c.overlay {
		l.content.w = avail - width
		if c.edge == .Left do l.content.x = width + c.divider
	}
	return l
}

@(private)
side_drag_width :: proc(c: Side_Config, total, start, delta: f64) -> f64 {
	offset := -delta if c.edge == .Right else delta
	return clamp(start + offset, c.min_width, max(c.min_width, total - c.divider - c.content_min))
}

@(private)
side_busy :: proc(w: ^Window) -> bool {
	p := w.side.pane
	return w.side.changing || w.in_draw || w.in_resize || (p != nil && (p.in_draw || p.in_resize))
}

@(private)
side_alive :: proc(w: ^Window) -> bool {
	return w != nil && !w.stopped && (w.phase == .Live || w.phase == .Starting && w.init_entered)
}

@(private)
side_on_thread :: proc(w: ^Window) -> bool {
	return (w != nil && w.b != nil && w.b.fake) || side_native_main()
}

// The caller owns user through closed, or through the return on failure.
// The returned handle is borrowed until closed begins.
side_open :: proc(w: ^Window, c: Side_Config, h: Hooks, user: rawptr) -> (^Window, Side_Error, Failure) {
	if !side_on_thread(w) do return nil, .Not_Main_Thread, .None
	if !side_alive(w) do return nil, .Not_Live, .None
	if w.side.host != nil || w.is_retained || w.resident do return nil, .Unsupported, .None
	if side_busy(w) || replace_pending(w) || w.replace.applying && w.phase != .Starting do return nil, .Busy, .None
	if w.side.pane != nil do return nil, .Already_Open, .None
	if !w.side.opened && side_native_marked(w) do return nil, .Busy, .None
	cfg := c
	if cfg.min_width == 0 do cfg.min_width = 200
	if cfg.content_min == 0 do cfg.content_min = 320
	if cfg.divider == 0 do cfg.divider = 6
	for n in ([4]f64{cfg.width, cfg.min_width, cfg.content_min, cfg.divider}) {
		if !finite(n) || n <= 0 do return nil, .Bad_Config, .None
	}
	for n in cfg.divider_color {
		if !finite(f64(n)) || n < 0 || n > 1 do return nil, .Bad_Config, .None
	}
	if !w.b.fake && cfg.backend != nil || w.b.fake && (cfg.backend == nil || !cfg.backend.fake) ||
	   cfg.edge > .Left || cfg.key_mode > .Text_Client || h.close_request != nil || h.full_screen != nil || h.unattended_service != nil {
		return nil, .Bad_Config, .None
	}
	be := cfg.backend if w.b.fake else side_native_backend(w.config.unattended)
	config := Config{
		width = w.config.width, height = w.config.height, unattended = w.config.unattended,
		key_mode = cfg.key_mode, installer = cfg.installer,
	}
	if !config_valid(config, h) do return nil, .Bad_Config, .None
	allocator := context.allocator
	p, alloc_err := new(Window, allocator)
	if alloc_err != nil || p == nil do return nil, .Failed, .None
	if !window_begin(p, config, h, user, be) {
		why := p.failure
		free(p, allocator)
		return nil, .Failed, why
	}
	wrapped := side_native_wrapped(w)
	w.side.pane = p
	w.side.config = cfg
	w.side.shown = !cfg.hidden
	w.side.allocator = allocator
	w.side.changing = true
	p.side.host = w
	if w.b.fake {
		m, ok := w.b.sample(w.b, w)
		w.side.total = {0, 0, m.width, m.height} if ok else {0, 0, config.width, config.height}
	}
	w.depth += 1
	for p.acquired != SLOTS_ALL && window_acquire_next(p) {}
	if p.acquired == SLOTS_ALL {
		side_relayout(w)
		window_enter_init(p)
	}
	w.depth -= 1
	if p.stopped || w.stopped {
		window_stop(p, .Requested)
		side_relayout(w)
		window_unwind_begin(p)
		window_drain_blocking(p)
		window_cleanup(p)
		why := p.failure
		w.side.pane = nil
		w.side.shown = false
		if !wrapped do side_native_unwrap(w)
		side_relayout(w)
		window_geometry_changed(w)
		w.side.changing = false
		free(p, allocator)
		return nil, .Failed, why
	}
	w.side.changing = false
	w.side.opened = true
	if cfg.focus && w.phase == .Live do side_focus(w, .Side)
	return p, .None, .None
}

side_of :: proc(w: ^Window) -> ^Window {
	host := side_host(w)
	return host.side.pane if host != nil else nil
}

side_frame :: proc(window: ^Window) -> (Side_Layout, bool) {
	w := side_host(window)
	if w == nil || w.side.pane == nil do return {}, false
	return w.side.layout, true
}

side_entry :: proc(window: ^Window) -> Side_Entry {
	w := side_host(window)
	return w.side.entry if w != nil else .Direct
}

side_close :: proc(side: ^Window) {
	if !side_on_thread(side) || side == nil || side.side.host == nil do return
	window_stop(side, .Requested)
}

side_show :: proc(side: ^Window, shown: bool, focus := false) -> bool {
	if !side_on_thread(side) || side == nil || side.side.host == nil || !deliverable(side) do return false
	w := side.side.host
	if side_busy(w) || !side_alive(w) do return false
	w.side.shown = shown
	side_relayout(w)
	if shown && focus do side_focus(w, .Side)
	return true
}

side_set :: proc(side: ^Window, width: f64, overlay: bool) -> bool {
	if !side_on_thread(side) || side == nil || side.side.host == nil || !deliverable(side) || !finite(width) || width <= 0 do return false
	w := side.side.host
	if side_busy(w) || !side_alive(w) do return false
	w.side.config.width = width
	w.side.config.overlay = overlay
	side_relayout(w)
	return true
}

@(private)
side_visible :: proc(w: ^Window) -> bool {
	return w != nil && w.side.pane != nil && deliverable(w.side.pane) && w.side.layout.fits
}

side_focus :: proc(w: ^Window, to: Side_Target) -> bool {
	return side_focus_as(w, to, .Direct)
}

side_focus_next :: proc(w: ^Window, backward := false) -> bool {
	host := side_host(w)
	if !side_on_thread(host) || !side_visible(host) do return false
	to: Side_Target = .Side
	if w == host.side.pane || side_has_focus(host.side.pane) do to = .Content
	return side_focus_as(host, to, .Backward if backward else .Forward)
}

@(private)
side_focus_as :: proc(window: ^Window, to: Side_Target, entry: Side_Entry) -> bool {
	w := side_host(window)
	if !side_on_thread(w) || w == nil || !deliverable(w) || to > .Side || to == .Side && !side_visible(w) do return false
	dest := w if to == .Content else w.side.pane
	w.side.entry = entry
	w.side.target = to
	was_focusing := w.side.focusing
	w.side.focusing = true
	defer w.side.focusing = was_focusing
	w.depth += 1
	defer dispatch_end(w)
	if w.b.fake {
		other := w.side.pane if to == .Content else w
		if other != nil do window_deliver_focus(other, false)
		window_deliver_focus(dest, true)
		return true
	}
	return side_native_focus(dest)
}

@(private)
side_has_focus :: proc(w: ^Window) -> bool {
	if w.b.fake {
		host := side_host(w)
		return (host.side.target == .Side) == (w != host)
	}
	return side_native_has_focus(w)
}

@(private)
side_tab :: proc(w: ^Window, e: Key) -> bool {
	return w.config.key_mode != .Text_Client && e.kind == .Down && !e.is_repeat && e.key_code == 48 &&
		(e.modifiers - {.Shift}) == {} && side_focus_next(w, .Shift in e.modifiers)
}

@(private)
side_relayout :: proc(w: ^Window) {
	if w.side.host != nil || w.side.pane == nil && !side_native_wrapped(w) do return
	was_changing := w.side.changing
	w.side.changing = true
	defer w.side.changing = was_changing
	if !w.b.fake do w.side.total = side_native_bounds(w)
	s := &w.side
	p := s.pane
	prev := s.layout
	s.layout = side_layout(s.total.w, s.total.h, s.config, p != nil && s.shown && !p.stopped)
	if !s.layout.fits {
		s.dragging = false
		if p != nil && side_has_focus(p) && deliverable(w) do side_focus(w, .Content)
	}
	if !w.b.fake do side_native_layout(w)
	if prev.content != s.layout.content do window_geometry_changed(w)
	if p != nil && (prev.side != s.layout.side || prev.fits != s.layout.fits) {
		window_geometry_changed(p)
		window_visibility_poll(p, false)
		window_frame_clock_sync(p)
	}
}

@(private)
side_drag_event :: proc(w: ^Window, kind: Pointer_Kind, x: f64) {
	if !side_visible(w) || side_busy(w) || !finite(x) do return
	s := &w.side
	#partial switch kind {
	case .Down:
		s.dragging, s.drag_x, s.drag_width = true, x, s.layout.side.w
		return
	case .Drag, .Up:
		if !s.dragging do return
	case:
		return
	}
	p := s.pane
	s.dragging = kind != .Up
	width := side_drag_width(s.config, s.total.w, s.drag_width, x - s.drag_x)
	p.depth += 1
	side_set(p, width, s.config.overlay)
	if !p.stopped && s.config.moved != nil {
		context = p.ctx
		s.config.moved(p, p.user, width, kind == .Up)
	}
	dispatch_end(p)
}

@(private)
window_side_stop :: proc(w: ^Window) {
	if w.side.host != nil {
		host := w.side.host
		if !side_busy(host) {
			side_relayout(host)
		} else if !w.b.fake {
			side_native_hide(w)
		}
		replace_wake(w.side.host)
	} else if w.side.pane != nil {
		window_stop(w.side.pane, w.reason)
	}
}

@(private)
window_side_pump :: proc(w: ^Window, ending := false) {
	p := w.side.pane
	if p == nil || !p.stopped || side_busy(w) || callback_active(w) || callback_active(p) do return
	modal := w.b.modal_busy != nil && w.b.modal_busy(w.b, w)
	if modal && !ending do return
	w.side.changing = true
	if modal && !w.b.fake do side_native_wait_modal(w)
	side_relayout(w)
	window_replace_end(p)
	window_unwind_begin(p)
	if ending {
		window_drain_blocking(p)
	} else if !window_drain_done(p) {
		if !p.drain_timed_out && drain_deadline_expired(time.tick_since(p.stop_tick)) do window_drain_timeout(p)
		w.side.changing = false
		return
	}
	if !window_cleanup(p) {
		w.side.changing = false
		return
	}
	closed, user, allocator := w.side.config.closed, p.user, w.side.allocator
	result := window_result(p)
	w.side.pane = nil
	w.side.shown = false
	side_relayout(w)
	if closed != nil {
		context = p.ctx
		closed(user, result)
	}
	free(p, allocator)
	w.side.changing = false
}

@(private)
window_side_end :: proc(w: ^Window) {
	window_side_pump(w, true)
}

// Fake fixtures supply full-size sample tuples; keep native metrics as the source of truth.
@(private)
side_fake_metrics :: proc(w: ^Window, m: Metrics) -> Metrics {
	if !w.b.fake do return m
	host := side_host(w)
	if host.side.pane == nil do return m
	r := host.side.layout.content if w == host else host.side.layout.side
	if r.w <= 0 || r.h <= 0 do return m
	pw, ph, ok := pixel_extent(r.w * m.scale, r.h * m.scale)
	if !ok do return m
	return {width = r.w, height = r.h, scale = m.scale, pixel_w = pw, pixel_h = ph}
}
