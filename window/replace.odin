package window

import "core:time"
import gm "../metal"

Replacement :: struct {
	hooks: Hooks,
	user: rawptr, // lifetime: caller owns through refused or through the new content's close
	key_mode: Key_Mode,
	installer: Class_Installer,
	prepare: proc(w: ^Window, user: rawptr, renderer: ^gm.Renderer) -> bool,
	refused: proc(w: ^Window, user: rawptr, why: Replace_Refusal),
}

Replace_Error :: enum u8 {None, Not_Main_Thread, Not_Live, Busy, Bad_Hooks, Unsupported}
Replace_Refusal :: enum u8 {Rejected, Timed_Out, Stopped, View, Close_Hook}

@(private)
Replace_State :: struct {
	next: Replacement,
	since: time.Tick,
	active, applying, text_dispatch: bool,
	filter: bool,
	buttons: [3]bool, // primary, secondary, middle
	keys: [1024]u64,
	pinch: bool,
}

// Queues a replacement; only a later owner turn can enter prepare or init.
replace_content :: proc(w: ^Window, r: Replacement) -> Replace_Error {
	if !side_on_thread(w) do return .Not_Main_Thread
	if w == nil || !deliverable(w) do return .Not_Live
	if w.is_retained || w.resident do return .Unsupported
	host := side_host(w)
	if w.replace.active || w.replace.applying || side_busy(host) do return .Busy
	cfg := w.config
	cfg.key_mode, cfg.installer = r.key_mode, r.installer
	if r.refused == nil || r.key_mode > .Text_Client || !config_valid(cfg, r.hooks) ||
	   !close_backend_ok(w.b, r.hooks) || !visibility_backend_ok(w.b, cfg, r.hooks) ||
	   !clock_backend_ok(w.b, cfg, r.hooks) || !motion_backend_ok(w.b, cfg, r.hooks) ||
	   !full_screen_backend_ok(w.b, cfg, r.hooks) ||
	   w.side.host != nil && (r.hooks.close_request != nil || r.hooks.full_screen != nil || r.hooks.unattended_service != nil) {
		return .Bad_Hooks
	}
	w.replace.next = r
	w.replace.since = time.tick_now()
	w.replace.active = true
	replace_wake(w)
	return .None
}

replace_pending :: proc(w: ^Window) -> bool {
	return w != nil && w.replace.active
}

@(private)
replace_refuse :: proc(w: ^Window, why: Replace_Refusal) {
	r := w.replace.next
	w.replace.next = {}
	w.replace.active = false
	w.depth += 1
	context = w.ctx
	r.refused(w, r.user, why)
	dispatch_end(w)
	if dirty_draw_eligible(w) do w.b.display(w.b, w)
}

@(private)
window_replace_end :: proc(w: ^Window) {
	if w.replace.active do replace_refuse(w, .Stopped)
}

@(private)
window_replace_step :: proc(w: ^Window) {
	if !w.replace.active || w.replace.applying || callback_active(w) || w.in_draw do return
	host := side_host(w)
	p := host.side.pane
	if side_busy(host) || callback_active(host) || p != nil && callback_active(p) do return
	w.replace.applying = true
	defer w.replace.applying = false
	if w.stopped {
		window_replace_end(w)
		return
	}
	if gpu_outstanding(&w.gpu) || g_close.quitting || w.close.asking || w.close.pending != 0 ||
	   w.b.modal_busy != nil && w.b.modal_busy(w.b, w) {
		if drain_deadline_expired(time.tick_since(w.replace.since)) do replace_refuse(w, .Timed_Out)
		return
	}
	window_poll(w)
	if w.stopped {
		window_replace_end(w)
		return
	}
	r := w.replace.next
	prepared, ok := replace_view_prepare(w, r)
	if !ok {
		replace_refuse(w, .View)
		return
	}
	if w.stopped {
		replace_view_drop(&prepared)
		replace_refuse(w, .Stopped)
		return
	}
	reserve := r.hooks.close_request != nil && w.close.order == 0
	if !replace_close_prepare(w, r, reserve, &prepared) {
		replace_view_drop(&prepared)
		replace_refuse(w, .Close_Hook)
		return
	}
	if reserve do g_close.reserved += 1
	accepted := true
	if r.prepare != nil {
		w.depth += 1
		context = w.ctx
		accepted = r.prepare(w, r.user, w.b.renderer(w.b, w))
		w.depth -= 1
	}
	window_poll(w)
	if w.stopped || !accepted {
		if reserve do g_close.reserved -= 1
		replace_view_drop(&prepared)
		replace_refuse(w, .Stopped if w.stopped else .Rejected)
		return
	}
	// prepare can run AppKit. Do not commit through a question opened by that call.
	if g_close.quitting || w.close.asking || w.close.pending != 0 || w.b.modal_busy != nil && w.b.modal_busy(w.b, w) ||
	   !replace_close_install(w, &prepared) {
		if reserve do g_close.reserved -= 1
		replace_view_drop(&prepared)
		replace_refuse(w, .Close_Hook)
		return
	}

	had_focus := side_has_focus(w)
	w.callbacks = false
	window_frame_clock_end(w)
	w.depth += 1
	if w.init_entered && w.hooks.quiesce != nil {
		context = w.ctx
		w.hooks.quiesce(w.user, .Replaced)
	}
	if w.init_entered && w.hooks.close != nil {
		call_close(w, w.ctx, w.b.native(w.b, w), .Replaced)
	}
	w.close_calls = 1 // the old content has ended even if either hook stopped the window
	w.init_entered = false
	w.depth -= 1
	if w.stopped {
		if reserve do g_close.reserved -= 1
		replace_view_drop(&prepared)
		replace_refuse(w, .Stopped)
		return
	}

	capture_clear(w)
	window_cursor_end(w)
	replace_view_exchange(w, &prepared, had_focus)
	if w.stopped {
		if reserve do g_close.reserved -= 1
		replace_refuse(w, .Stopped)
		return
	}
	w.config.key_mode, w.config.installer = r.key_mode, r.installer
	w.hooks, w.user = r.hooks, r.user
	if r.hooks.close_request == nil {
		close_unregister(w)
	} else if reserve {
		g_close.reserved -= 1
		_ = close_register(w) // room was held before prepare
	}
	w.close = {order = w.close.order}
	w.close_calls, w.init_ok = 0, false
	w.frame_deferral, w.deferred_display = .None, false
	w.vis = {}
	window_full_screen_content(w)
	w.native_state.focus = {}
	w.text_subviews = false
	w.metrics_valid = false
	w.replace.next, w.replace.active = {}, false
	w.replace.filter, w.replace.buttons, w.replace.keys, w.replace.pinch = true, {}, {}, false
	// Reuse the startup init bookkeeping, without re-fronting or acquiring anything.
	w.phase = .Starting
	if !window_init_hook(w) do return
	w.phase, w.callbacks, w.startup_frame_guard = .Live, true, true
	m, sampled := w.b.sample(w.b, w)
	if sampled && metrics_valid(m) && !w.stopped {
		window_publish_metrics(w, side_fake_metrics(w, m))
	} else if !w.stopped {
		window_fail(w, .Metrics, "replacement metrics are invalid")
	}
	if !w.stopped {
		if w.b.fake {
			if had_focus do window_deliver_focus(w, true)
		} else {
			focus_sync(w)
		}
	}
	w.startup_frame_guard, w.deferred_display = false, false
	if !w.stopped {
		w.dirty = true
		replace_draw(w)
		if dirty_draw_eligible(w) do w.b.display(w.b, w)
	}
}

@(private)
replace_pointer_allowed :: proc(w: ^Window, kind: Pointer_Kind, button := 0) -> bool {
	s := &w.replace
	if !s.filter do return true
	#partial switch kind {
	case .Down:
		s.buttons[button] = true
	case .Drag:
		return s.buttons[button]
	case .Up:
		held := s.buttons[button]
		s.buttons[button] = false
		return held
	case:
	}
	return true
}

@(private)
replace_key_allowed :: proc(w: ^Window, e: Key) -> bool {
	s := &w.replace
	if !s.filter || e.kind == .Flags_Changed do return true
	i, bit := int(e.key_code) / 64, u64(1) << (e.key_code % 64)
	held := (s.keys[i] & bit) != 0
	if e.kind == .Up {
		s.keys[i] &~= bit
		return held
	}
	if e.is_repeat do return held
	s.keys[i] |= bit
	return true
}

@(private)
replace_pinch_allowed :: proc(w: ^Window, phase: Pinch_Phase) -> bool {
	s := &w.replace
	if !s.filter do return true
	switch phase {
	case .None:
		return true
	case .Began:
		s.pinch = true
		return true
	case .Changed:
		return s.pinch
	case .Ended, .Cancelled:
		held := s.pinch
		s.pinch = false
		return held
	}
	return false
}
