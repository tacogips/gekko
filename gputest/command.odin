#+build darwin
package gputest

// Command lifecycle: begin, borrowed pass and encoder setup, staged readback, commit,
// wait, discard and close. begin, handle, pass, open, end, commit, wait, discard and close
// make no Odin heap or temporary allocation: owners store their data inline and every
// native temporary is scoped to a short autorelease pool or explicitly retained.

import "core:math"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import "../gpu"
import m "../metal"
import lc "lifecycle"

#assert(size_of(gpu.Clear_Color) == 4 * size_of(f64))

// ---- gates and records ---------------------------------------------------------------------

@(private)
is_cleanup :: proc(op: lc.Op) -> bool {
	return op == .Discard || op == .Close
}

@(private)
cmd_records :: proc(k: ^Command) -> lc.Records {
	r := lc.Records{k = &k.rec}
	if k.fixture != nil {r.f = &k.fixture.rec}
	if k.color != nil {r.c = &k.color.rec}
	return r
}

@(private)
cmd_input :: proc(k: ^Command, op: lc.Op) -> lc.Input {
	return lc.Input{op = op, expected_gen = k.rec.gen, expected_parent_gen = k.rec.fixture_gen}
}

// Resolves an owner before any link is followed. `done` reports that the call is already
// answered: an unbound or empty owner makes cleanup a harmless no-op and anything else a phase error.
@(private)
cmd_gate :: proc(k: ^Command, op: lc.Op) -> (r: lc.Records, inp: lc.Input, st: Status, done: bool) {
	if k == nil {return {}, {}, .Owner, true}
	if k.self == nil {
		return {}, {}, .Ok if is_cleanup(op) else .Phase, true
	}
	if owner_bad(k.self, k, k.thread) {return {}, {}, .Owner, true}
	if k.rec.phase == .Empty {
		return {}, {}, .Ok if is_cleanup(op) else .Phase, true
	}
	return cmd_records(k), cmd_input(k, op), .Ok, false
}

@(private)
clear_finite :: proc(c: gpu.Clear_Color) -> bool {
	v := transmute([4]f64)c
	for x in v {
		if math.is_nan(x) || math.is_inf(x) {return false}
	}
	return true
}

@(private)
load_outcome :: proc(load: Load_Action, clear: gpu.Clear_Color) -> lc.Outcome {
	switch load {
	case .Load:
		return .Success
	case .Clear:
		return .Success if clear_finite(clear) else .Bad_Input
	}
	return .Bad_Input
}

// ---- begin -----------------------------------------------------------------------------------

// Independently retains a real command from the renderer queue, validates it through
// gpu.check_overlay, pins the color exclusively and returns a recording owner.
begin :: proc(f: ^Fixture, k: ^Command, c: ^Color, size: [2]int) -> Status {
	if f == nil || k == nil || c == nil {return .Owner}
	inp := lc.Input {
		op                  = .Begin,
		expected_gen        = k.rec.gen,
		expected_parent_gen = c.rec.gen,
		identity_mismatch   = owner_bad(f.self, f, f.thread) || owner_bad(c.self, c, c.thread) ||
		                      owner_bad(k.self, k, k.thread) || (c.self != nil && c.fixture != f),
	}
	// Argument preflight before any native call. Eligibility still takes precedence.
	plan := plan_readback(size.x, size.y)
	switch {
	case !axis_ok(size.x, size.y):
		inp.outcome = .Bad_Input
	case plan.decision != .Ok:
		inp.outcome = .Overflow
	case c.texture != nil && size != c.size:
		inp.outcome = .Bad_Input
	}
	recs := lc.Records{f = &f.rec, c = &c.rec, k = &k.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}

	cmd: ^gpu.Command
	{
		NS.scoped_autoreleasepool()
		// Native extents are unsigned: bound them before narrowing or calling check_overlay.
		tex := c.texture
		if tex == nil || !native_extent_ok(u64(tex->width()), u64(tex->height())) {
			inp.outcome = .Bad_Input
		} else if f.fault.device_mixup {
			inp.outcome = .Device_Mismatch
		} else if should_fail(&f.fault.command) {
			inp.outcome = .Unavailable
		} else if q := f.renderer.queue->commandBuffer(); q == nil {
			inp.outcome = .Unavailable
		} else {
			q->retain()
			cmd = q
			f.native.commands_made += 1
			switch e := gpu.check_overlay(&f.renderer, cmd, tex, size); e {
			case .None:
			case .Invalid_Target:
				inp.outcome = .Bad_Input
			case .Unavailable:
				inp.outcome = .Device_Mismatch
			case .Already_Submitted:
				inp.outcome = .Unavailable
			}
		}
	}
	st, _ := lc.transition(recs, inp)
	if st != .Ok {
		if cmd != nil {
			cmd->release()
			f.native.commands_released += 1
		}
		return st
	}
	k.self = k
	k.thread = thread_id()
	k.fixture = f
	k.color = c
	k.cmd = cmd
	k.pass = nil
	k.enc = nil
	k.staging = nil
	k.plan = plan
	k.size = size
	k.gpu_start, k.gpu_end = 0, 0
	return .Ok
}

// ---- handle, pass and open ------------------------------------------------------------------

// The real command in .Recording, .Encoding and .Sealed. Escaped handles cannot be revoked.
handle :: proc(k: ^Command) -> ^gpu.Command {
	r, inp, _, done := cmd_gate(k, .Handle)
	if done {return nil}
	st, _ := lc.transition(r, inp)
	return k.cmd if st == .Ok else nil
}

@(private)
ensure_descriptor :: proc(k: ^Command) -> bool {
	if k.pass != nil {return true}
	if should_fail(&k.fixture.fault.descriptor) {return false}
	NS.scoped_autoreleasepool()
	p := gpu.overlay_pass(k.color.texture)
	if p == nil {return false}
	p->retain()
	k.pass = p
	k.fixture.native.descriptors_made += 1
	return true
}

// Resets attachment 0 to the pinned texture with store enabled and the requested load.
@(private)
configure_descriptor :: proc(k: ^Command, load: Load_Action, clear: gpu.Clear_Color) {
	NS.scoped_autoreleasepool()
	att := k.pass->colorAttachments()->object(0)
	att->setTexture(k.color.texture)
	att->setStoreAction(.Store)
	switch load {
	case .Load:
		att->setLoadAction(.Load)
	case .Clear:
		att->setLoadAction(.Clear)
		att->setClearColor(clear)
	}
}

// Lends the command's descriptor for the caller to open its own encoders. It stays valid
// until the next owner mutation. The borrower must return with no encoder active.
pass :: proc(k: ^Command, load: Load_Action, clear: gpu.Clear_Color = {}) -> (^gpu.Pass, Status) {
	r, inp, gs, done := cmd_gate(k, .Pass)
	if done {return nil, gs}
	inp.outcome = load_outcome(load, clear)
	if st := dry_run(r, inp); st != .Ok {return nil, st}
	if !ensure_descriptor(k) {inp.outcome = .Unavailable}
	st, _ := lc.transition(r, inp)
	if st != .Ok {return nil, st}
	configure_descriptor(k, load, clear)
	return k.pass, .Ok
}

// Opens and tracks one fixture encoder: a preserving overlay for .Load, or a clear/store
// pass with the full viewport and scissor restored for .Clear.
open :: proc(k: ^Command, load: Load_Action, clear: gpu.Clear_Color = {}) -> (^gpu.Encoder, Status) {
	r, inp, gs, done := cmd_gate(k, .Open)
	if done {return nil, gs}
	inp.outcome = load_outcome(load, clear)
	if st := dry_run(r, inp); st != .Ok {return nil, st}
	enc: ^gpu.Encoder
	if inp.outcome == .Success {
		NS.scoped_autoreleasepool()
		if !ensure_descriptor(k) || should_fail(&k.fixture.fault.encoder) {
			inp.outcome = .Unavailable
		} else {
			configure_descriptor(k, load, clear)
			switch load {
			case .Load:
				enc = gpu.begin_overlay(k.cmd, k.pass)
			case .Clear:
				enc = gpu.begin_clear(&k.fixture.renderer, k.cmd, k.pass, k.size, clear)
				if enc != nil {gpu.restore_full(enc, k.size)}
			}
			if enc == nil {
				inp.outcome = .Unavailable
			} else {
				enc->retain()
				k.fixture.native.encoders_opened += 1
			}
		}
	}
	st, _ := lc.transition(r, inp)
	if st != .Ok {
		if enc != nil {
			gpu.end_overlay(enc)
			enc->release()
			k.fixture.native.encoders_ended += 1
		}
		return nil, st
	}
	k.enc = enc
	return enc, .Ok
}

// Ends the fixture-owned encoder exactly once.
end :: proc(k: ^Command) -> Status {
	r, inp, gs, done := cmd_gate(k, .End)
	if done {return gs}
	if st := dry_run(r, inp); st != .Ok {return st}
	if k.enc != nil {
		gpu.end_overlay(k.enc)
		k.enc->release()
		k.enc = nil
		k.fixture.native.encoders_ended += 1
	}
	st, _ := lc.transition(r, inp)
	return st
}

// ---- staging, submission and readback --------------------------------------------------------

// Lends a diagnostic descriptor for validation only, until the call returns to the caller's
// next owner mutation. Requires the same fixture and a .Recording command. The descriptor of a
// .Missing pass carries no attachment texture.
diagnostic_pass :: proc(d: ^Diagnostic_Pass, k: ^Command) -> (^gpu.Pass, Status) {
	if d == nil || k == nil {return nil, .Owner}
	// Unbound or released owners are a phase error and are never dereferenced.
	if d.self == nil || !d.rec.live || k.self == nil {return nil, .Phase}
	if owner_bad(d.self, d, d.thread) || owner_bad(k.self, k, k.thread) {return nil, .Owner}
	if k.rec.phase == .Empty {return nil, .Phase}
	if k.fixture != d.fixture {return nil, .Owner}
	inp := lc.Input {
		op                  = .Diag_Pass,
		expected_gen        = d.rec.gen,
		expected_parent_gen = d.rec.fixture_gen,
	}
	r := lc.Records{f = &d.fixture.rec, d = &d.rec, k = &k.rec}
	if st, _ := lc.transition(r, inp); st != .Ok {return nil, st}
	return d.desc, .Ok
}

// Stages a final aligned copy of the color into a shared buffer before commit. Works for
// shared and private colors alike, seals further rendering and holds the buffer until close.
// A failure before the blit opens (.Unavailable or .Allocation) leaves the command
// recoverable, so the valid render work can still be committed and waited.
stage_bgra :: proc(k: ^Command, size: [2]int) -> Status {
	r, inp, gs, done := cmd_gate(k, .Stage)
	if done {return gs}
	plan := plan_readback(size.x, size.y)
	switch {
	case !axis_ok(size.x, size.y) || size != k.size:
		inp.outcome = .Bad_Input
	case plan.decision != .Ok:
		inp.outcome = .Overflow
	}
	if st := dry_run(r, inp); st != .Ok {return st}

	buf: ^MTL.Buffer
	if inp.outcome == .Success {
		NS.scoped_autoreleasepool()
		f := k.fixture
		if should_fail(&f.fault.buffer) {
			inp.outcome = .Allocation
		} else {
			buf = f.renderer.device->newBufferWithLength(NS.UInteger(plan.staged), MTL.ResourceOptions{})
			if buf == nil || int(buf->length()) < plan.staged {
				if buf != nil {buf->release()}
				buf = nil
				inp.outcome = .Allocation
			} else {
				f.native.buffers_made += 1
			}
		}
		if buf != nil {
			blit: ^MTL.BlitCommandEncoder
			if !should_fail(&f.fault.blit) {blit = k.cmd->blitCommandEncoder()}
			if blit == nil {
				buf->release()
				f.native.buffers_released += 1
				buf = nil
				inp.outcome = .Unavailable
			} else {
				// From here only prevalidated, nonfallible calls.
				blit->copyFromTexture(
					k.color.texture, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(size.x), NS.UInteger(size.y), 1},
					buf, 0, NS.UInteger(plan.stride), NS.UInteger(plan.staged),
				)
				blit->endEncoding()
				f.native.blits_opened += 1
				f.native.blits_ended += 1
			}
		}
	}
	st, _ := lc.transition(r, inp)
	if st != .Ok {
		if buf != nil {
			buf->release()
			k.fixture.native.buffers_released += 1
		}
		return st
	}
	k.staging = rawptr(buf)
	k.plan = plan
	return .Ok
}

// The staging buffer behind the opaque field. Never escapes the package.
@(private)
staging_buffer :: proc(k: ^Command) -> ^MTL.Buffer {
	return (^MTL.Buffer)(k.staging)
}

// Submits the command. Never waits. Accepts .Recording or .Sealed with no active borrow.
commit :: proc(k: ^Command) -> Status {
	r, inp, gs, done := cmd_gate(k, .Commit)
	if done {return gs}
	if st := dry_run(r, inp); st != .Ok {return st}
	k.cmd->commit()
	k.fixture.native.submits += 1
	st, _ := lc.transition(r, inp)
	return st
}

// Waits on a submitted command. .Pending keeps the pin and permits another wait.
wait :: proc(k: ^Command) -> Status {
	return observe_completion(k, true)
}

// Observe a submitted command once without waiting for the GPU. Pending
// retains all resources. Keep the command and fixture alive until terminal.
poll :: proc(k: ^Command) -> Status {
	return observe_completion(k, false)
}

@(private)
observe_completion :: proc(k: ^Command, block: bool) -> Status {
	r, inp, gs, done := cmd_gate(k, .Wait)
	if done {return gs}
	if st := dry_run(r, inp); st != .Ok {return st}
	if block {
		k.cmd->waitUntilCompleted()
		k.fixture.native.waits += 1
	}
	#partial switch k.cmd->status() {
	case .Completed:
		inp.outcome = .Success
	case .Error:
		inp.outcome = .GPU_Error
	case:
		inp.outcome = .Pending
	}
	f := k.fixture
	if inp.outcome == .Success && f.fault.wait_error {
		f.fault.wait_error = false
		inp.outcome = .GPU_Error
	} else if inp.outcome == .Success && f.fault.wait_pending {
		f.fault.wait_pending = false
		inp.outcome = .Pending
	}
	st, _ := lc.transition(r, inp)
	if st == .Ok {
		k.gpu_start = f64(k.cmd->GPUStartTime())
		k.gpu_end = f64(k.cmd->GPUEndTime())
	}
	return st
}

// Returns an owned, tightly packed, top-down BGRA slice without conversion, freed with
// delete(bytes, allocator). Unstaged shared colors read directly. Unstaged private colors
// give .Not_Staged without consumption. Allocation failure publishes nothing and allows retry.
take_bgra :: proc(k: ^Command, allocator := context.allocator) -> ([]u8, Status) {
	r, inp, gs, done := cmd_gate(k, .Take)
	if done {return nil, gs}
	if st := dry_run(r, inp); st != .Ok {return nil, st}

	plan := k.plan
	out: []u8
	if should_fail(&k.fixture.fault.output) {
		inp.outcome = .Allocation
	} else {
		bytes, err := make([]u8, plan.packed, allocator)
		if err != nil {
			inp.outcome = .Allocation
		} else {
			out = bytes
		}
	}
	if inp.outcome == .Success {
		w, h := k.size.x, k.size.y
		if k.staging != nil {
			stg := staging_buffer(k)
			src := ([^]u8)(stg->contents())
			if src == nil || int(stg->length()) < plan.staged {
				inp.outcome = .Unavailable
			} else if !compact_rows(out, src[:plan.staged], w, h, plan) {
				inp.outcome = .Unavailable
			}
		} else {
			region := MTL.Region{origin = {}, size = {NS.UInteger(w), NS.UInteger(h), 1}}
			k.color.texture->getBytes_bytesPerRow_fromRegion_mipmapLevel(raw_data(out), NS.UInteger(plan.row), region, 0)
		}
	}
	st, _ := lc.transition(r, inp)
	if st != .Ok {
		if out != nil {delete(out, allocator)}
		return nil, st
	}
	k.fixture.native.copies += 1
	return out, .Ok
}

// GPU start and end seconds after a completed wait, valid only for finite positive
// increasing timestamps.
gpu_interval :: proc(k: ^Command) -> (t0, t1: f64, ok: bool) {
	r, inp, _, done := cmd_gate(k, .Interval)
	if done {return}
	if st, _ := lc.transition(r, inp); st != .Ok {return}
	s, e := k.gpu_start, k.gpu_end
	if math.is_nan(s) || math.is_inf(s) || math.is_nan(e) || math.is_inf(e) {return}
	if !(s > 0) || !(e > s) {return}
	return s, e, true
}

// ---- discard and close ----------------------------------------------------------------------------

@(private)
release_command :: proc(k: ^Command) {
	f := k.fixture
	if k.enc != nil {
		gpu.end_overlay(k.enc)
		k.enc->release()
		k.enc = nil
		f.native.encoders_ended += 1
	}
	if k.staging != nil {
		staging_buffer(k)->release()
		k.staging = nil
		f.native.buffers_released += 1
	}
	if k.pass != nil {
		k.pass->release()
		k.pass = nil
		f.native.descriptors_freed += 1
	}
	if k.cmd != nil {
		k.cmd->release()
		k.cmd = nil
		f.native.commands_released += 1
	}
	k.color = nil
	k.plan = {}
	k.size = {}
}

// Discards only unsubmitted work, ending any fixture-owned encoder once. Empty cleanup is harmless.
discard :: proc(k: ^Command) -> Status {
	r, inp, gs, done := cmd_gate(k, .Discard)
	if done {return gs}
	if st := dry_run(r, inp); st != .Ok {return st}
	release_command(k)
	st, _ := lc.transition(r, inp)
	return st
}

// Closes terminal work, releasing staging, descriptor, command reference and color pin.
close :: proc(k: ^Command) -> Status {
	r, inp, gs, done := cmd_gate(k, .Close)
	if done {return gs}
	if st := dry_run(r, inp); st != .Ok {return st}
	release_command(k)
	st, _ := lc.transition(r, inp)
	return st
}

// ---- composites -----------------------------------------------------------------------------------

// Begin, clear/store, end, commit, wait and close on a separate command. Every failure is
// propagated; presubmit failures discard, and submitted work is waited through terminal status.
clear_sync :: proc(f: ^Fixture, c: ^Color, size: [2]int, clear: gpu.Clear_Color) -> Status {
	// Reject non-finite clears before even starting a command.
	if load_outcome(.Clear, clear) != .Success {return .Bad_Input}
	k: Command
	if st := begin(f, &k, c, size); st != .Ok {return st}
	if _, st := open(&k, .Clear, clear); st != .Ok {
		discard(&k)
		return st
	}
	if st := end(&k); st != .Ok {
		discard(&k)
		return st
	}
	if st := commit(&k); st != .Ok {
		discard(&k)
		return st
	}
	// A submitted command must reach a terminal status before the stack-local owner goes out
	// of scope: dropping a pinned owner would leave the color pinned to freed memory.
	// waitUntilCompleted is terminal by contract, so .Pending is only a transient result.
	result := wait(&k)
	for result == .Pending {
		result = wait(&k)
	}
	cl := close(&k)
	return result if result != .Ok else cl
}

// One quad emission with its additive per-run statistics. Pass a borrowed active encoder.
emit_quads_counted :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, logical: [2]f64, pixels: [2]int, quads: []gpu.Quad) -> Quad_Stats {
	local: m.Encode_Stats
	gpu.emit_quads(r, enc, logical, pixels, quads, &local)
	return Quad_Stats{draws = local.draws, visible = local.visible, bytes = local.bytes}
}
