#+build darwin
package gekko_pixel_buffer

import NS "core:sys/darwin/Foundation"
import gpu "../gpu"
import dec "decisions"

foreign import pass_system "system:System"
@(private)
foreign pass_system {
	pthread_main_np :: proc "c" () -> i32 ---
}

Pass_Load :: enum u8 {Load, Clear}
Pass_Options :: struct {
	pixels: [2]int,
	parent: gpu.Pixel_Box,
	load: Pass_Load,
	clear: gpu.Clear_Color,
}
Pass_Cell :: distinct u64
Pass_ID :: distinct u64
Pass_Body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status
Host_Paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status

@(private, thread_local)
tls_in_pass: bool
@(private, thread_local)
tls_in_pool: bool

@(private)
Scope :: struct {
	renderer: ^gpu.Renderer,
	snapshot: gpu.Renderer,
	cmd: ^gpu.Command,
	target: ^gpu.Target,
	options: Pass_Options,
	enc: ^gpu.Encoder,
}

// Only the main thread reads or writes these. The cell's address is permanent,
// the serial is never reused, and the native borrows are cleared before return.
@(private)
pass_state: dec.Pass_State
@(private)
pass_cell: Pass_Cell
@(private)
scope: Scope
@(private)
PASS_DRAW_SEAMS :: #config(PIXEL_BUFFER_PASS_SEAMS, false)
when PASS_DRAW_SEAMS {
	@(private)
	pass_fail_before_issue: bool
	// Opening faults: nil descriptor, attachment mismatch, nil encoder, and
	// an encoder observation failing ownership after a real begin.
	@(private)
	pass_open_nil_descriptor, pass_open_attachment_mismatch: bool
	@(private)
	pass_open_nil_encoder, pass_open_foreign_encoder: bool
	@(private)
	pass_paint_command_not_ready, pass_force_observe_device: bool
}

// Counts entries into native observation (open preflight, paint command
// status). Capability admission rejections must leave it unchanged.
@(private)
pass_native_observations: u64

@(private)
pass_options_status :: proc(o: Pass_Options) -> Status {
	if o.load != .Load && o.load != .Clear {return .Input}
	b := o.parent
	if o.pixels.x < 1 || o.pixels.y < 1 || o.pixels.x > int(dec.MAX_AXIS) ||
	   o.pixels.y > int(dec.MAX_AXIS) || b.left < 0 || b.top < 0 ||
	   b.right < b.left || b.bottom < b.top || b.right > o.pixels.x || b.bottom > o.pixels.y {
		return .Target
	}
	if o.load == .Clear {
		for v in ([4]f64{o.clear.red, o.clear.green, o.clear.blue, o.clear.alpha}) {
			if !(v >= 0 && v <= 1) {return .Input}
		}
	}
	return .Ok
}

@(private)
pass_restore :: proc() {
	o := scope.options
	gpu.restore_full(scope.enc, o.pixels)
	if o.parent.left < o.parent.right && o.parent.top < o.parent.bottom {
		gpu.set_clip(scope.enc, o.pixels, o.parent)
	}
}

@(private)
pass_open :: proc() -> dec.Status {
	pass_native_observations += 1
	r, cmd, target, o := scope.renderer, scope.cmd, scope.target, scope.options
	if !gpu.ready(r) || r.queue->device() != r.device || !gpu.owns_command(r, cmd) ||
	   cmd->commandQueue() != r.queue || !gpu.owns_texture(r, target) {return .Device}
	if cmd->status() != .NotEnqueued {return .Phase}
	w, h := u64(target->width()), u64(target->height())
	if w != u64(o.pixels.x) || h != u64(o.pixels.y) ||
	   gpu.check_overlay(r, cmd, target, o.pixels) != .None || target->arrayLength() != 1 ||
	   target->parentTexture() != nil || target->buffer() != nil {return .Target}
	desc := gpu.overlay_pass(target)
	when PASS_DRAW_SEAMS {
		if pass_open_nil_descriptor {desc = nil}
	}
	if desc == nil {return .Encoding}
	attachment_mismatch := gpu.color_target(desc) != target
	when PASS_DRAW_SEAMS {
		if pass_open_attachment_mismatch {attachment_mismatch = true}
	}
	if attachment_mismatch {return .Target}
	if o.load == .Clear {
		color := desc->colorAttachments()->object(0)
		color->setLoadAction(.Clear)
		color->setClearColor(o.clear)
	}
	when PASS_DRAW_SEAMS {
		if pass_open_nil_encoder {return .Encoding}
	}
	scope.enc = gpu.begin_overlay(cmd, desc)
	if scope.enc == nil {return .Encoding}
	bump(&totals.encoder_begins)
	encoder_foreign := !gpu.owns_encoder(r, scope.enc)
	when PASS_DRAW_SEAMS {
		if pass_open_foreign_encoder {encoder_foreign = true}
	}
	if encoder_foreign {return .Device}
	pass_restore()
	return .Ok
}

// Main thread only. The host lends a live renderer, unsubmitted command and
// disjoint target, and guarantees exclusive encoding and target writes until
// this call returns. Load requires initialized target contents; Clear initializes
// the entire target. The host alone submits or definitely discards the command;
// discard it if this call fails. Keep the frame and painter resources alive
// until completion or discard, and each pool and its storage until retirement
// and destroy. Do not move, overwrite or destroy borrowed objects, pump nested
// events, open another encoder, or submit from a callback. The cell and ID are
// a synchronous borrow and must be forwarded together, without copying the
// cell or capturing either argument for later use.
with_pass :: proc(r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, options: Pass_Options, body: Pass_Body, user: rawptr) -> Status {
	if pthread_main_np() != 1 {return .Owner}
	if tls_in_pass || tls_in_pool {return .Busy}
	if r == nil || cmd == nil || target == nil || body == nil {return .Input}
	if st := pass_options_status(options); st != .Ok {return st}
	if st := dec.pass_reserve(&pass_state); st != .Ok {return status_of(st)}
	tls_in_pass = true
	defer tls_in_pass = false
	{
		// Drain while Closing and while the thread-local exclusion is still held:
		// release callbacks may try to reenter either public API.
		NS.scoped_autoreleasepool()
		scope = {r, r^, cmd, target, options, nil}
		opened := pass_open()
		if dec.pass_open_result(&pass_state, scope.enc != nil, opened) == .Ok {
			pass_cell = Pass_Cell(pass_state.active_serial)
			raw := body(&pass_cell, Pass_ID(pass_state.active_serial), user)
			dec.pass_body_exit(&pass_state, u64(pass_cell) == pass_state.active_serial, r^ == scope.snapshot, u8(raw))
		}
		pass_cell = 0
		if dec.pass_take_end(&pass_state) {
			gpu.end_overlay(scope.enc)
			bump(&totals.encoder_ends)
		}
	}
	scope = {}
	return status_of(dec.pass_finish_close(&pass_state))
}

@(private)
pass_enter :: proc(cell: ^Pass_Cell, id: Pass_ID, r: ^gpu.Renderer, kind: dec.Pass_Phase) -> Status {
	if pthread_main_np() != 1 {return .Owner}
	v := dec.Pass_Admission{main_thread = true}
	if pass_state.phase == .Body {
		v.cell_matches = cell == &pass_cell
		v.id_matches = id != 0 && u64(id) == pass_state.active_serial
		if v.cell_matches && v.id_matches {
			v.cell_intact = u64(pass_cell) == pass_state.active_serial
			v.renderer_matches = r != nil && r == scope.renderer
			if v.cell_intact && v.renderer_matches {v.renderer_intact = r^ == scope.snapshot}
		}
	}
	return status_of(dec.pass_child_enter(&pass_state, v, kind))
}

// Main thread only. A painter synchronously borrows the existing encoder. Set
// every binding you use and intersect internal scissors with parent. Leave
// default raster, depth, cull and fill state; never end, submit or retain the
// encoder borrow. The viewport and parent scissor are restored after the call,
// but pipeline, buffer, texture and sampler bindings are not restored.
paint_in_pass :: proc(cell: ^Pass_Cell, id: Pass_ID, r: ^gpu.Renderer, paint: Host_Paint, user: rawptr) -> Status {
	if st := pass_enter(cell, id, r, .Painting); st != .Ok {return st}
	b := scope.options.parent
	ready := false
	if paint != nil {
		pass_native_observations += 1
		ready = scope.cmd->status() == .NotEnqueued
		when PASS_DRAW_SEAMS {
			if pass_paint_command_not_ready {ready = false}
		}
	}
	d := dec.pass_prepare_paint(&pass_state, paint != nil, ready, b.left < b.right && b.top < b.bottom)
	raw := u8(d.status)
	if d.invoke {
		raw = u8(paint(r, scope.enc, scope.options.pixels, b, user))
		pass_restore()
	}
	return status_of(dec.pass_child_exit(&pass_state, raw))
}

// Main thread only. A skipped region leaves the ticket Ready. A visible region
// binds exactly one ticket to the host command until definite discard or
// terminal completion. Keep source contents immutable through retirement,
// including aliases, and exclude hidden backing aliases with the target.
draw_region_in_pass :: proc(cell: ^Pass_Cell, id: Pass_ID, r: ^gpu.Renderer, p: ^Pool, t: Ticket, alpha: Alpha, region: Region) -> (status: Status, encoded: bool) {
	if st := pass_enter(cell, id, r, .Drawing); st != .Ok {return st, false}
	st, issued := pass_draw(r, p, t, alpha, region)
	return status_of(dec.pass_child_exit(&pass_state, u8(st))), issued
}

@(private)
pass_draw :: proc(r: ^gpu.Renderer, p: ^Pool, t: Ticket, alpha: Alpha, region: Region) -> (Status, bool) {
	st, n := enter_admitted(p)
	if st != .Ok {return st, false}
	defer leave(p)
	ticket := to_dec_ticket(t)
	index, gate := dec.ticket_gate(&n.ledger, ticket)
	if gate != .Ok {return status_of(gate), false}
	if n.ledger.slots[index].phase != .Ready {return .Phase, false}
	lease := &n.leases[index]
	size: [2]u64
	fail := observe_draw(n, lease, r, scope.cmd, scope.target, alpha, &size, &scope)
	when PASS_DRAW_SEAMS {
		// Injects the foreign-encoder observation; .Device precedes the
		// command-phase and extent rows of observe_draw and any skip.
		if pass_force_observe_device {fail = .Device}
	}
	b := scope.options.parent
	req := dec.prepare_scoped_region(&n.ledger, ticket, fail, size.x, size.y, region.destination,
	                                 region.clip, u8(region.orientation),
	                                 {i64(b.left), i64(b.top), i64(b.right), i64(b.bottom)})
	if req.plan.visible {
		bump(&totals.draw_requests)
		gpu.restore_full(scope.enc, scope.options.pixels)
		when PASS_DRAW_SEAMS {
			if !emit_region(n, lease, scope.enc, alpha, req.plan, pass_fail_before_issue) {
				fail = .Encoding
			}
		} else {
			_ = emit_region(n, lease, scope.enc, alpha, req.plan)
		}
		pass_restore()
	}
	res, issued := dec.finish_region(&n.ledger, req, fail)
	if issued {
		scope.cmd->retain()
		lease.command = scope.cmd
		bump(&totals.command_retained)
	}
	return status_of(res.status), issued
}
