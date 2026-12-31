#+build darwin
#+private
package window

// Darwin backend of Config.unattended (decisions: unattended.odin). The window, MTKView,
// Metal renderer, GPU completion accounting and the draw hooks are the production ones;
// what differs is everything that would touch the desktop:
//
//   * the window is never ordered, fronted, made key or shown, and has no first responder
//   * the application is an inert Accessory singleton that never activates or runs a loop
//   * no tracking area, event posting, wake event, health timer or AppKit-driven display
//   * display only marks a request pending; the session's own main-thread loop consumes
//     one eligible request per turn through MTKView draw and the normal draw delegate
//
// Presentation. The unordered view's own drawable is probed first; if it is available the
// frame is encoded against it and presented normally. If it stays unavailable for
// UNATTENDED_PROBE_MISSES consecutive cycles, the session selects, once, an owned device
// texture matching the sampled drawable extent. That path omits presentDrawable and claims
// no display presentation; GPU work, command submission and completion are still real.

import "base:intrinsics"
import "core:sync"
import "core:time"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import CA "vendor:darwin/QuartzCore"
import gm "../metal"

unattended_backend := Backend {
	preflight    = ak_unattended_preflight,
	acquire      = ak_unattended_acquire,
	release      = ak_unattended_release,
	quiesce      = ak_quiesce,
	detach       = ak_detach,
	close_native = ak_close_native,
	prepare_loop = ak_unattended_prepare,
	front        = ak_unattended_front,
	sample       = ak_sample,
	display      = ak_unattended_display,
	run_loop     = ak_unattended_run_loop,
	loop_stop    = ak_unattended_stop,
	loop_wake    = ak_unattended_wake,
	native       = ak_native,
	renderer     = ak_renderer,
	frame_begin  = ak_unattended_frame_begin,
	frame_attach = ak_unattended_attach,
	frame_commit = ak_frame_commit,
	frame_abandon = ak_frame_abandon,
	modal_busy   = ak_modal_busy,
	close_now    = ak_close_now,
	terminate    = ak_terminate,
}

// Outer pool and a per-run copy of the backend, as the nonactivating mode does.
run_unattended :: proc(config: Config, hooks: Hooks, user: rawptr) -> Result {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	backend := unattended_backend
	// lifetime: preflight writes only during run_session, while this result is live.
	preflight: Result
	backend.data = &preflight
	cfg := config
	cfg.backend = &backend
	result := run_session(cfg, hooks, user)
	if preflight.failure != .None && result.failure == preflight.failure && result.diag_len == 0 {
		result.diag, result.diag_len = preflight.diag, preflight.diag_len
	}
	return result
}

// ---- application singleton ---------------------------------------------------------

ak_unattended_preflight :: proc(b: ^Backend) -> Failure {
	result := ak_unattended_start()
	if b.data != nil {
		(cast(^Result)b.data)^ = result
	}
	return result.failure
}

// Existing applications use the singleton rule. A fresh application needs a
// successful policy write and one inert observation after that write.
ak_unattended_start :: proc() -> Result {
	if !bool(NS.Thread.isMainThreadStatic()) {
		return Result{failure = .Not_Main_Thread}
	}
	app := existing_app()
	facts := unattended_facts_of(app)
	switch unattended_singleton_decide(unattended_singleton_probe(facts)) {
	case .Reject_Nested:
		return Result{failure = .Nested_Run}
	case .Reject_Config:
	case .Reuse:
		return {}
	case .Create:
		created := AK.Application.sharedApplication()
		set_ok := false
		if created != nil {
			app = (^NS.Object)(created)
			// An LSUIElement bundle already starts as Accessory, where AppKit may return
			// false from a redundant setActivationPolicy:Accessory call.
			facts = unattended_facts_of(app)
			if facts.policy == UNATTENDED_POLICY_ACCESSORY {
				set_ok = true
			} else {
				// A fresh app can briefly refuse the write while AppKit is starting.
				for _ in 0 ..< 3 {
					set_ok = intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(RESIDENT_POLICY_ACCESSORY))
					if set_ok {break}
				}
				facts = unattended_facts_of(app)
			}
		}
		if unattended_created_ok(set_ok, facts) {
			return {}
		}
	}
	refused := Result{failure = .Bad_Config}
	refused.diag_len = len(unattended_facts_text(refused.diag[:], facts))
	return refused
}

// ---- slots -----------------------------------------------------------------------

// The health timer slot is deliberately unused: the session loop polls GPU errors itself.
ak_unattended_acquire :: proc(b: ^Backend, w: ^Window, slot: Slot) -> bool {
	if slot == .Timer {
		return true
	}
	return ak_acquire(b, w, slot)
}

// The owned offscreen target goes before the window and renderer, after the drain barrier.
ak_unattended_release :: proc(b: ^Backend, w: ^Window, slot: Slot) {
	if slot == .View && w.native_state.u_target != nil {
		w.native_state.u_target->release()
		w.native_state.u_target = nil
	}
	ak_release(b, w, slot)
}

// ---- forbidden entries -------------------------------------------------------------

ak_unattended_front :: proc(b: ^Backend, w: ^Window) -> bool {
	unattended_forbidden_hit()
	return false
}

// No wake event: the loop never waits on an application queue.
ak_unattended_prepare :: proc(b: ^Backend, w: ^Window) -> bool {
	return true
}

ak_unattended_stop :: proc(b: ^Backend, w: ^Window) {}

ak_unattended_wake :: proc(b: ^Backend, w: ^Window) -> bool {
	return true
}

// Marks work pending; it neither draws nor asks AppKit to.
ak_unattended_display :: proc(b: ^Backend, w: ^Window) {
	w.native_state.u_pending = true
}

// ---- loop ---------------------------------------------------------------------------

// One self-owned main-thread loop. Each turn has its own pool. Progress is a growing
// submission count; repeated requests alone never reset the deadline.
ak_unattended_run_loop :: proc(b: ^Backend, w: ^Window) {
	last_sub := sync.atomic_load(&w.gpu.submitted)
	progress := time.tick_now()
	for {
		pool := NS.AutoreleasePool.alloc()->init()
		again := ak_unattended_turn(w, &last_sub, &progress)
		pool->drain()
		if !again {
			break
		}
	}
}

ak_unattended_input :: proc(w: ^Window, progress: time.Tick) -> Turn_Input {
	return Turn_Input {
		live    = w.phase == .Live && w.callbacks,
		stopped = w.stopped,
		pending = w.native_state.u_pending,
		dirty   = w.dirty,
		guarded = w.startup_frame_guard,
		in_draw = w.in_draw,
		nested  = w.depth > 0,
		waiting = w.frame_deferral == .Waiting,
		stalled = unattended_stall_expired(i64(time.tick_since(progress))),
	}
}

// One client service call under the session context. The active flag is cleared on every
// return so a later turn can deliver again; a nested entry is excluded by the eligibility
// decision, never by the callee.
ak_unattended_deliver :: proc(w: ^Window) {
	ns := &w.native_state
	ns.u_service_active = true
	defer ns.u_service_active = false
	context = w.ctx
	w.hooks.unattended_service(w, w.user)
}

ak_unattended_turn :: proc(w: ^Window, last_sub: ^u32, progress: ^time.Tick) -> bool {
	ns := &w.native_state
	window_poll(w)
	window_side_pump(w)
	side_unattended_turn(w)
	replacing := replace_pending(w)
	window_replace_step(w)
	if replace_pending(w) && !w.stopped {
		time.sleep(time.Millisecond)
		return true
	}
	sub := sync.atomic_load(&w.gpu.submitted)
	if sub != last_sub^ || replacing {
		last_sub^ = sub
		progress^ = time.tick_now()
	}
	input := ak_unattended_input(w, progress^)
	action := unattended_turn_decide(input)
	if w.hooks.unattended_service != nil && action != .Exit && action != .Stall {
		errs := sync.atomic_load(&w.gpu.err_state)
		if errs == 1 {
			// A diagnostic is being written by a completion thread: neither service nor
			// draw this turn. The published state is routed through window_poll next turn.
			time.sleep(time.Millisecond)
			return true
		}
		si := Service_Input {
			hook        = true,
			enabled     = w.config.unattended,
			init_ok     = w.init_ok,
			loop_active = w.loop_active,
			live        = input.live,
			stopped     = input.stopped,
			failed      = w.failure != .None,
			expired     = input.stalled,
			guarded     = input.guarded,
			in_draw     = input.in_draw,
			nested      = input.nested,
			active      = ns.u_service_active,
			gpu_error   = errs != 0,
		}
		if unattended_service_eligible(si) {
			ak_unattended_deliver(w)
			window_poll(w)
			// Stop, failure and expiry now outrank any pending work; polling and the
			// client's requests never renew the progress origin.
			input = ak_unattended_input(w, progress^)
			action = unattended_turn_decide(input)
		}
	}
	switch action {
	case .Exit:
		return false
	case .Stall:
		window_fail(w, .Stalled, "no commit within the unattended stall bound")
		return false
	case .Drop:
		ns.u_pending = false
	case .Draw:
		ns.u_pending = false
		ns.u_last = .Idle
		calls := ns.u_delegate_calls
		intrinsics.objc_send(nil, ns.view, "draw")
		if ns.u_delegate_calls == calls && !w.stopped {
			// MTKView declined to call its delegate: run the same delegate procedure.
			ns.u_direct_draws += 1
			ak_draw_in_view(&ns.view_delegate, ns.view)
		}
		if w.stopped {
			return false
		}
		if ns.u_last == .Skipped && w.frame_deferral != .Waiting {
			ns.u_pending = true // transient miss: retry after a brief sleep
			time.sleep(time.Millisecond)
		}
	case .Idle:
		time.sleep(time.Millisecond)
	}
	return true
}

// ---- frame ----------------------------------------------------------------------------

// The hidden GPU readback fixture needs a texture it can sample on every machine.
WINDOW_UNATTENDED_OFFSCREEN_TEST :: #config(WINDOW_UNATTENDED_OFFSCREEN_TEST, false)

// Mirrors ak_frame_begin; the target is the view's real drawable or the owned texture.
ak_unattended_frame_begin :: proc(b: ^Backend, w: ^Window, f: ^Frame) -> Frame_Decision {
	if w.appearance.valid && !bd_recheck(w) {
		return .Fail
	}
	ns := &w.native_state
	ns.cmd = nil
	ns.drawable = nil
	view := ns.view
	if view == nil || ns.window == nil || ns.renderer.state != .Ready {
		return .Skip
	}
	bounds := view->bounds()
	ds := view->drawableSize()
	lw, lh := f64(bounds.size.width), f64(bounds.size.height)
	scale := f64(ns.window->backingScaleFactor())
	p: Frame_Probe
	p.logical_ok = finite(lw) && finite(lh) && lw > 0 && lh > 0

	rpd: ^MTL.RenderPassDescriptor
	tex: ^MTL.Texture
	drawable: ^CA.MetalDrawable

	when WINDOW_UNATTENDED_OFFSCREEN_TEST {
		ns.u_path = .Offscreen
	}
	if ns.u_path != .Offscreen {
		vr := view->currentRenderPassDescriptor()
		dr := view->currentDrawable()
		ok := false
		if vr != nil && dr != nil {
			if t := dr->texture(); t != nil {
				ok = vr->colorAttachments()->object(0)->texture() == t
			}
		}
		if ns.u_path == .Unselected {
			ns.u_path = unattended_select_path(.Unselected, ok, &ns.u_misses)
		}
		switch ns.u_path {
		case .Unselected:
			return .Skip // probe miss: dirty retained and retried
		case .Drawable:
			rpd = vr
			drawable = dr
			p.has_pass = vr != nil
			p.has_drawable = dr != nil
			if dr != nil {
				tex = dr->texture()
				p.has_texture = tex != nil
				if tex != nil && vr != nil {
					p.attach_matches = vr->colorAttachments()->object(0)->texture() == tex
				}
			}
		case .Offscreen:
		}
	}
	if ns.u_path == .Offscreen {
		pw, ph, extent_ok := pixel_extent(f64(ds.width), f64(ds.height))
		if !extent_ok {
			return .Skip
		}
		if ns.u_target == nil || int(ns.u_target->width()) != pw || int(ns.u_target->height()) != ph {
			// A target still in use by the GPU is never replaced.
			if gpu_outstanding(&w.gpu) {
				return .Skip
			}
			td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(gm.PIXEL_FORMAT, NS.UInteger(pw), NS.UInteger(ph), false)
			if td == nil {
				window_fail(w, .Frame_Contract, "offscreen target descriptor failed")
				return .Fail
			}
			td->setUsage({.RenderTarget, .ShaderRead})
			td->setStorageMode(.Private)
			fresh := ns.renderer.device->newTextureWithDescriptor(td)
			if fresh == nil {
				window_fail(w, .Frame_Contract, "offscreen target allocation failed")
				return .Fail
			}
			if ns.u_target != nil {
				ns.u_target->release()
			}
			ns.u_target = fresh
		}
		tex = ns.u_target
		rpd = MTL.RenderPassDescriptor.renderPassDescriptor()
		if rpd != nil {
			att := rpd->colorAttachments()->object(0)
			att->setTexture(tex)
			att->setLoadAction(.Clear)
			att->setStoreAction(.Store)
			att->setClearColor(MTL.ClearColor{0, 0, 0, 1})
			p.attach_matches = att->texture() == tex
		}
		p.has_pass = rpd != nil
		p.has_drawable = true // the owned target stands in for it
		p.has_texture = tex != nil
	}
	if tex != nil {
		tw, th := tex->width(), tex->height()
		if u64(tw) > u64(max(int)) || u64(th) > u64(max(int)) {
			return .Skip
		}
		p.tex_w, p.tex_h = int(tw), int(th)
		p.device_ok = tex->device() == ns.renderer.device
		p.format_ok = tex->pixelFormat() == gm.PIXEL_FORMAT
		p.samples_ok = tex->sampleCount() == 1
		p.stale = !finite(f64(ds.width)) || !finite(f64(ds.height)) ||
			abs(f64(p.tex_w) - f64(ds.width)) > 1 || abs(f64(p.tex_h) - f64(ds.height)) > 1
	}
	decision := frame_decide(p)
	if decision != .Draw {
		return decision
	}
	cmd := ns.renderer.queue->commandBuffer()
	if cmd == nil {
		window_fail(w, .Command_Buffer, "command buffer allocation failed")
		return .Fail
	}
	if cmd->status() != .NotEnqueued || cmd->device() != ns.renderer.device {
		window_fail(w, .Frame_Contract, "command buffer is not a fresh buffer of the renderer device")
		return .Fail
	}
	ns.cmd = cmd
	ns.drawable = drawable
	f.command_buffer = cmd
	f.pass = rpd
	f.metrics = Metrics{width = lw, height = lh, scale = scale, pixel_w = p.tex_w, pixel_h = p.tex_h}
	return .Draw
}

// Presents only the view's real drawable. The offscreen path presents nothing.
ak_unattended_attach :: proc(b: ^Backend, w: ^Window) -> bool {
	ns := &w.native_state
	if ns.cmd == nil || w.stopped || ns.cmd->status() != .NotEnqueued {
		return false
	}
	if ns.u_path == .Drawable {
		if ns.drawable == nil {
			return false
		}
		ns.cmd->presentDrawable(ns.drawable)
	}
	return true
}
