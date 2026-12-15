#+test
#+build darwin
package gputest

// In-package tests on real Metal resources for the multisample and memoryless diagnostics,
// diagnostic_target, the synchronous absent-quad-pipeline scope and the completed-command
// borrow. Every full-size path uses {800, 600}. A missing prerequisite or a verified
// incapability is a failed test with its cause, never a skip or a substitute.
//
// Refusals snapshot the owners, native counters and fault plan before the call and require
// zero change afterwards. Cross-thread cases pause the owner in thread.join before any
// mutation resumes.

import "core:sync"
import "core:testing"
import "core:thread"
import MTL "vendor:darwin/Metal"
import "../gpu"
import lc "lifecycle"

@(private = "file")
FULL :: [2]int{800, 600}

@(private = "file")
start :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	return testing.expect_value(t, init(f), Status.Ok)
}

// Acquires one full-size diagnostic or fails the test with every fact needed to diagnose it.
@(private = "file")
require_diag :: proc(t: ^testing.T, f: ^Fixture, d: ^Diagnostic_Pass, kind: Diagnostic_Kind) -> bool {
	st := make_diagnostic_pass(f, d, FULL, kind)
	if st == .Ok {return true}
	name, _ := device_name(f, context.temp_allocator)
	testing.expectf(
		t,
		false,
		"diagnostic verification failed (not skipped): device=%q kind=%v size=%v status=%v stage=%v capability(0 unqueried,1 false,2 true)=%v",
		name,
		kind,
		FULL,
		st,
		f.diag_stage,
		f.diag_capability,
	)
	return false
}

@(private = "file")
expect_balanced :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) {
	n := native_counts(f)
	testing.expect_value(t, n.commands_made, n.commands_released, loc = loc)
	testing.expect_value(t, n.buffers_made, n.buffers_released, loc = loc)
	testing.expect_value(t, n.descriptors_made, n.descriptors_freed, loc = loc)
	testing.expect_value(t, n.encoders_opened, n.encoders_ended, loc = loc)
	testing.expect_value(t, n.blits_opened, n.blits_ended, loc = loc)
	testing.expect_value(t, n.textures_made, n.textures_released, loc = loc)
	testing.expect_value(t, f.rec.children, u64(0), loc = loc)
	testing.expect_value(t, f.rec.scope, lc.Scope.None, loc = loc)
	testing.expect_value(t, f.rec.scope_cmd_gen, u64(0), loc = loc)
	testing.expect_value(t, f.rec.observing_count, u64(0), loc = loc)
	testing.expect_value(t, observer_live_blocks(), u64(0), loc = loc)
}

@(private = "file")
Snapshot :: struct {
	f:        lc.Fixture,
	c:        lc.Color,
	k:        lc.Cmd,
	n:        Native_Counts,
	fault:    Fault_Plan,
	pipeline: rawptr,
	device:   rawptr,
	queue:    rawptr,
}

@(private = "file")
take_snapshot :: proc(f: ^Fixture, c: ^Color, k: ^Command) -> Snapshot {
	s := Snapshot {
		f        = f.rec,
		n        = f.native,
		fault    = f.fault,
		pipeline = rawptr(f.renderer.pipeline),
		device   = rawptr(f.renderer.device),
		queue    = rawptr(f.renderer.queue),
	}
	if c != nil {s.c = c.rec}
	if k != nil {s.k = k.rec}
	return s
}

@(private = "file")
expect_untouched :: proc(t: ^testing.T, f: ^Fixture, c: ^Color, k: ^Command, before: Snapshot, loc := #caller_location) {
	testing.expect_value(t, take_snapshot(f, c, k), before, loc = loc)
}

// ---- diagnostic kinds and diagnostic_target ----------------------------------------------

@(private = "file")
inspect_target :: proc(t: ^testing.T, d: ^Diagnostic_Pass, kind: Diagnostic_Kind) {
	tex := diagnostic_target(d)
	if !testing.expect(t, tex != nil, "diagnostic_target is nil for a live textured diagnostic") {return}
	testing.expect_value(t, int(tex->width()), FULL.x)
	testing.expect_value(t, int(tex->height()), FULL.y)
	testing.expect(t, tex->pixelFormat() == PIXEL)
	testing.expect(t, tex->usage() == MTL.TextureUsage{.RenderTarget})
	testing.expect_value(t, int(tex->mipmapLevelCount()), 1)
	if kind == .MSAA4 {
		testing.expect(t, tex->textureType() == ._2DMultisample)
		testing.expect(t, tex->storageMode() == .Private)
		testing.expect_value(t, int(tex->sampleCount()), 4)
	} else {
		testing.expect(t, tex->textureType() == ._2D)
		testing.expect(t, tex->storageMode() == .Memoryless)
		testing.expect_value(t, int(tex->sampleCount()), 1)
	}
}

// The descriptor is borrowed only while the command records and the owners stay unchanged.
@(private = "file")
inspect_descriptor :: proc(t: ^testing.T, d: ^Diagnostic_Pass, k: ^Command, kind: Diagnostic_Kind) {
	desc, st := diagnostic_pass(d, k)
	if !testing.expect_value(t, st, Status.Ok) {return}
	att := desc->colorAttachments()->object(0)
	testing.expect(t, att->texture() == diagnostic_target(d), "attachment is not the owned texture")
	if kind == .Memoryless {
		testing.expect(t, att->loadAction() == .DontCare)
		testing.expect(t, att->storeAction() == .DontCare)
	} else {
		testing.expect(t, att->loadAction() == .Load)
		testing.expect(t, att->storeAction() == .Store)
	}
}

@(test)
test_diagnostic_kinds_inspect_native_resources :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	for kind in ([2]Diagnostic_Kind{.MSAA4, .Memoryless}) {
		d: Diagnostic_Pass
		before := native_counts(&f)
		if !require_diag(t, &f, &d, kind) {continue}
		after := native_counts(&f)
		testing.expect_value(t, after.textures_made, before.textures_made + 1)
		testing.expect_value(t, after.descriptors_made, before.descriptors_made + 1)
		testing.expect_value(t, f.diag_capability, u8(2))
		testing.expect(t, d.rec.has_target)
		// The target needs no command at all.
		inspect_target(t, &d, kind)

		k: Command
		testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
		inspect_descriptor(t, &d, &k, kind)
		want := gpu.Pass_Error.Invalid_Target
		if kind == .Memoryless {want = gpu.Pass_Error.Unavailable}
		testing.expect_value(t, gpu.check_overlay(&f.renderer, handle(&k), diagnostic_target(&d), FULL), want)
		testing.expect_value(t, discard(&k), Status.Ok)

		// Release is idempotent, clears the target and permits reacquisition with a fresh generation.
		old_gen := d.rec.gen
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		testing.expect(t, diagnostic_target(&d) == nil)
		testing.expect(t, !d.rec.has_target)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		released := native_counts(&f)
		testing.expect_value(t, released.textures_released, before.textures_released + 1)
		testing.expect_value(t, released.descriptors_made - before.descriptors_made, released.descriptors_freed - before.descriptors_freed)
		if require_diag(t, &f, &d, kind) {
			testing.expect(t, d.rec.gen > old_gen)
			inspect_target(t, &d, kind)
			testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		}
	}
	testing.expect_value(t, release_color(&c), Status.Ok)
	expect_balanced(t, &f)
}

@(private = "file")
Target_Job :: struct {
	f:                ^Fixture,
	d:                ^Diagnostic_Pass,
	k:                ^Command,
	ran:              bool,
	target_nil:       bool,
	absent:           Status,
	absent_called:    bool,
	completed:        Status,
	completed_called: bool,
}

@(private = "file")
mark_absent :: proc(user: rawptr) {
	(^Target_Job)(user).absent_called = true
}

@(private = "file")
mark_completed :: proc(cmd: ^gpu.Command, user: rawptr) {
	(^Target_Job)(user).completed_called = true
}

@(private = "file")
target_worker :: proc(th: ^thread.Thread) {
	j := (^Target_Job)(th.data)
	j.target_nil = diagnostic_target(j.d) == nil
	j.absent = with_absent_quad_pipeline(j.f, j.k, mark_absent, j)
	j.completed = with_completed_command(j.k, mark_completed, j)
	j.ran = true
}

@(test)
test_diagnostic_target_rejects_invalid_owners :: proc(t: ^testing.T) {
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	testing.expect(t, diagnostic_target(nil) == nil)
	zero: Diagnostic_Pass
	testing.expect(t, diagnostic_target(&zero) == nil)

	d: Diagnostic_Pass
	if !require_diag(t, &f, &d, .MSAA4) {return}
	before := take_snapshot(&f, nil, nil)
	testing.expect(t, diagnostic_target(&d) != nil)
	testing.expect_value(t, take_snapshot(&f, nil, nil), before) // read only
	copied := d
	testing.expect(t, diagnostic_target(&copied) == nil)

	// Stale child and parent generations, an absent target and a texture that disagrees with the model.
	saved := d.rec
	d.rec.fixture_gen = f.rec.gen + 3
	testing.expect(t, diagnostic_target(&d) == nil)
	d.rec = saved
	d.rec.gen = f.rec.next_gen
	testing.expect(t, diagnostic_target(&d) == nil)
	d.rec = saved
	d.rec.has_target = false
	testing.expect(t, diagnostic_target(&d) == nil)
	d.rec = saved
	tex := d.texture
	d.texture = nil
	testing.expect(t, diagnostic_target(&d) == nil)
	d.texture = tex
	testing.expect(t, diagnostic_target(&d) != nil)
	f.rec.live = false // an inactive owner is never borrowed from
	testing.expect(t, diagnostic_target(&d) == nil)
	f.rec.live = true

	// Another thread cannot borrow, and neither scope starts there.
	c: Color
	testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	job := Target_Job{f = &f, d = &d, k = &k}
	th := thread.create(target_worker)
	th.data = &job
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, job.ran && job.target_nil)
	testing.expect_value(t, job.absent, Status.Owner)
	testing.expect_value(t, job.completed, Status.Owner)
	testing.expect(t, !job.absent_called && !job.completed_called)
	testing.expect(t, diagnostic_target(&d) != nil)
	testing.expect_value(t, discard(&k), Status.Ok)

	// .Missing owns no target. Released and unbound diagnostics lend nothing.
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	testing.expect(t, diagnostic_target(&d) == nil)
	testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, .Missing), Status.Ok)
	testing.expect(t, !d.rec.has_target)
	testing.expect(t, diagnostic_target(&d) == nil)
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	testing.expect_value(t, release_color(&c), Status.Ok)
	// A released diagnostic does not follow a destroyed fixture.
	testing.expect_value(t, destroy(&f), Status.Ok)
	testing.expect(t, diagnostic_target(&d) == nil)
	testing.expect(t, diagnostic_target(&copied) == nil)
}

@(test)
test_diagnostic_capability_failures_and_rollback :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	for kind in ([2]Diagnostic_Kind{.MSAA4, .Memoryless}) {
		d: Diagnostic_Pass
		base := native_counts(&f)
		gen := f.rec

		// Verified incapability: no counter is consumed, nothing is acquired, effects are zero.
		plan := Fault_Plan{capability = true, descriptor = 1, texture = 1, late_descriptor = 1, post_retain = 1}
		inject(&f, plan)
		testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, kind), Status.Unsupported)
		testing.expect_value(t, f.diag_stage, Diag_Stage.Capability)
		testing.expect_value(t, f.diag_capability, u8(1))
		testing.expect_value(t, native_counts(&f), base)
		testing.expect_value(t, f.rec, gen)
		testing.expect_value(t, d.rec, lc.Diag{})
		testing.expect(t, d.texture == nil && d.desc == nil && d.self == nil)
		testing.expect_value(t, f.fault, plan)
		// Retry: the pending faults then fire in acquisition order, each rolling back what exists.
		f.fault.capability = false
		stages := [4]Diag_Stage{.Early_Descriptor, .Texture, .Late_Descriptor, .Post_Retain}
		for stage in stages {
			testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, kind), Status.Unavailable)
			testing.expect_value(t, f.diag_stage, stage)
			testing.expect_value(t, f.rec, gen)
			testing.expect_value(t, d.rec, lc.Diag{})
			testing.expect(t, d.texture == nil && d.desc == nil && d.self == nil)
			n := native_counts(&f)
			// Textures and descriptors that were really acquired were released exactly once.
			testing.expect_value(t, n.textures_made - base.textures_made, n.textures_released - base.textures_released)
			testing.expect_value(t, n.descriptors_made - base.descriptors_made, n.descriptors_freed - base.descriptors_freed)
		}
		n := native_counts(&f)
		// Texture fault: none made. Late fault: texture only. Post-retain fault: texture and descriptor.
		testing.expect_value(t, n.textures_made - base.textures_made, u64(2))
		testing.expect_value(t, n.descriptors_made - base.descriptors_made, u64(1))
		testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, kind), Status.Ok)
		testing.expect_value(t, f.diag_stage, Diag_Stage.None)
		testing.expect_value(t, f.fault, Fault_Plan{})
		testing.expect_value(t, f.rec.children, gen.children + 1)
		after := native_counts(&f)
		testing.expect_value(t, after.textures_made - base.textures_made, u64(3))
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		testing.expect_value(t, f.rec.children, gen.children)

		// A nil device is reported without dispatch.
		device := f.renderer.device
		f.renderer.device = nil
		testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, kind), Status.Unavailable)
		testing.expect_value(t, f.diag_stage, Diag_Stage.Device)
		testing.expect_value(t, f.diag_capability, u8(0))
		f.renderer.device = device
	}
	expect_balanced(t, &f)
}

@(test)
test_diagnostic_argument_and_exhaustion_precedence :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	for kind in ([2]Diagnostic_Kind{.MSAA4, .Memoryless}) {
		d: Diagnostic_Pass
		// Invalid extent beats capability failure: no query runs, no counter is consumed.
		plan := Fault_Plan{capability = true, texture = 1}
		inject(&f, plan)
		before := take_snapshot(&f, nil, nil)
		sizes := [?][2]int{{0, 600}, {800, 0}, {-1, 5}, {16385, 1}, {1, 16385}, {-800, -600}}
		for size in sizes {
			testing.expect_value(t, make_diagnostic_pass(&f, &d, size, kind), Status.Bad_Input)
			testing.expect_value(t, f.diag_capability, u8(0))
			testing.expect_value(t, f.diag_stage, Diag_Stage.None)
			testing.expect_value(t, take_snapshot(&f, nil, nil), before)
		}
		testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, Diagnostic_Kind(200)), Status.Bad_Input)
		testing.expect_value(t, take_snapshot(&f, nil, nil), before)
		// With a valid extent the capability failure appears, and the pending texture fault survives it.
		testing.expect_value(t, make_diagnostic_pass(&f, &d, FULL, kind), Status.Unsupported)
		testing.expect_value(t, f.fault.texture, 1)
		inject(&f, {})
		// Boundary axes need no huge allocation for a one-pixel span.
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {16384, 1}, kind), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {1, 16384}, kind), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		// Occupied and unreleased slots are phase errors before any capability query.
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, kind), Status.Ok)
		f.diag_capability = 0
		inject(&f, {capability = true})
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, kind), Status.Phase)
		testing.expect_value(t, f.diag_capability, u8(0))
		inject(&f, {})
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	}

	// Generation exhaustion beats invalid extents and capability failures.
	g: Fixture
	if !start(t, &g) {return}
	defer destroy(&g)
	g.rec.next_gen = max(u64)
	inject(&g, {capability = true})
	for kind in ([2]Diagnostic_Kind{.MSAA4, .Memoryless}) {
		d: Diagnostic_Pass
		testing.expect_value(t, make_diagnostic_pass(&g, &d, {0, 0}, kind), Status.Overflow)
		testing.expect_value(t, make_diagnostic_pass(&g, &d, FULL, kind), Status.Overflow)
		testing.expect_value(t, g.diag_capability, u8(0))
		testing.expect_value(t, d.rec, lc.Diag{})
	}
	expect_balanced(t, &f)
	expect_balanced(t, &g)
}

@(private = "file")
Overlay_Ctx :: struct {
	f:           ^Fixture,
	c:           ^Color,
	d:           ^Diagnostic_Pass,
	k:           ^Command,
	calls:       int,
	target_ok:   bool,
	cmd_ok:      bool,
	overlay:     gpu.Pass_Error,
	inner_pass:  Status,
}

@(private = "file")
memoryless_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	ctx := (^Overlay_Ctx)(user)
	ctx.calls += 1
	// The descriptor of a recording command must never be carried into observation.
	_, ctx.inner_pass = diagnostic_pass(ctx.d, ctx.k)
	// The target, in contrast, is borrowed fresh inside the callback.
	tex := diagnostic_target(ctx.d)
	ctx.target_ok = tex != nil
	ctx.cmd_ok = cmd != nil
	ctx.overlay = gpu.check_overlay(&ctx.f.renderer, cmd, tex, FULL)
	return tex != nil
}

@(test)
test_memoryless_and_multisample_are_rejected_before_any_encoder :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	d: Diagnostic_Pass
	if !require_diag(t, &f, &d, .Memoryless) {return}

	k: Command
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	pin := c.rec.pin_cmd_gen
	before := native_counts(&f)
	ctx := Overlay_Ctx{f = &f, c = &c, d = &d, k = &k}
	counts, _, invoked, ok, st := observe(&k, memoryless_cb, &ctx)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, invoked && ok && ctx.calls == 1)
	testing.expect(t, ctx.target_ok && ctx.cmd_ok)
	testing.expect_value(t, ctx.inner_pass, Status.Phase)
	testing.expect_value(t, ctx.overlay, gpu.Pass_Error.Unavailable)
	testing.expect(t, counts.opens == 0 && counts.ends == 0)
	after := native_counts(&f)
	testing.expect_value(t, after.encoders_opened, before.encoders_opened)
	testing.expect_value(t, after.submits, before.submits)
	testing.expect_value(t, c.rec.pin_cmd_gen, pin)
	testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
	// The rejected command is discarded before the diagnostic is released.
	testing.expect_value(t, discard(&k), Status.Ok)

	// Direct empty-work preflight on a separate recording command with a fresh borrow.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	tex := diagnostic_target(&d)
	testing.expect(t, tex != nil)
	testing.expect_value(t, gpu.check_overlay(&f.renderer, handle(&k), tex, FULL), gpu.Pass_Error.Unavailable)
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)

	// Multisample is used directly: no observation is needed to reject it.
	if require_diag(t, &f, &d, .MSAA4) {
		testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
		tex = diagnostic_target(&d)
		testing.expect(t, tex != nil)
		testing.expect_value(t, gpu.check_overlay(&f.renderer, handle(&k), tex, FULL), gpu.Pass_Error.Invalid_Target)
		testing.expect_value(t, discard(&k), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	}
	testing.expect_value(t, release_color(&c), Status.Ok)
	expect_balanced(t, &f)
}

// ---- shared scope probes ---------------------------------------------------------------------

@(private = "file")
Blocked :: struct {
	begin:            Status,
	commit:           Status,
	wait:             Status,
	discard:          Status,
	close:            Status,
	stage:            Status,
	take:             Status,
	pass:             Status,
	open:             Status,
	end:              Status,
	make_color:       Status,
	release_color:    Status,
	destroy:          Status,
	init:             Status,
	make_diag:        Status,
	release_diag:     Status,
	diag_pass:        Status,
	nested_absent:    Status,
	nested_completed: Status,
	upload:           Status,
	name:             Status,
	clear_sync:       Status,
	observe:          Status,
	observe_invoked:  bool,
	handle_nil:       bool,
	interval_bad:     bool,
	renderer_ok:      bool,
	target_ok:        bool,
	diag_target_ok:   bool,
	memory_ok:        bool,
}

@(private = "file")
idle_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	return true
}

@(private = "file")
nested_absent_cb :: proc(user: rawptr) {
	(^int)(user)^ += 1
}

@(private = "file")
nested_completed_cb :: proc(cmd: ^gpu.Command, user: rawptr) {
	(^int)(user)^ += 1
}

// Calls every conflicting owner operation from inside an active scope. `other` is a color that
// no command pins or a pinned sibling color, `sibling` a second command (or the same one).
@(private = "file")
probe_blocked :: proc(f: ^Fixture, k, sibling: ^Command, c, other: ^Color, d: ^Diagnostic_Pass, b: ^Blocked, nested: ^int) {
	k3: Command
	b.begin = begin(f, &k3, other, FULL)
	b.commit = commit(k)
	b.wait = wait(k)
	b.discard = discard(k)
	b.close = close(k)
	b.stage = stage_bgra(k, FULL)
	_, b.take = take_bgra(k)
	_, b.pass = pass(k, .Load)
	_, b.open = open(k, .Load)
	b.end = end(k)
	tmp: Color
	b.make_color = make_color(f, &tmp, {4, 4}, .Shared)
	b.release_color = release_color(other)
	b.destroy = destroy(f)
	b.init = init(f)
	tmpd: Diagnostic_Pass
	b.make_diag = make_diagnostic_pass(f, &tmpd, FULL, .BGRA)
	b.release_diag = release_diagnostic_pass(d)
	_, b.diag_pass = diagnostic_pass(d, k)
	b.nested_absent = with_absent_quad_pipeline(f, k, nested_absent_cb, nested)
	b.nested_completed = with_completed_command(k, nested_completed_cb, nested)
	b.upload = read_upload_rgba8(f, nil, {4, 4}, nil)
	_, b.name = device_name(f, context.temp_allocator)
	b.clear_sync = clear_sync(f, other, FULL, {})
	_, _, b.observe_invoked, _, b.observe = observe(sibling, idle_cb, nil)
	b.handle_nil = handle(k) == nil
	_, _, iv_ok := gpu_interval(k)
	b.interval_bad = !iv_ok
	b.renderer_ok = renderer(f) != nil
	b.target_ok = target(c) != nil
	b.diag_target_ok = diagnostic_target(d) != nil
	s := memory(f)
	b.memory_ok = s.device_valid
}

@(private = "file")
expect_all_busy :: proc(t: ^testing.T, b: Blocked, loc := #caller_location) {
	testing.expect_value(t, b.begin, Status.Busy, loc = loc)
	testing.expect_value(t, b.commit, Status.Busy, loc = loc)
	testing.expect_value(t, b.wait, Status.Busy, loc = loc)
	testing.expect_value(t, b.discard, Status.Busy, loc = loc)
	testing.expect_value(t, b.close, Status.Busy, loc = loc)
	testing.expect_value(t, b.stage, Status.Busy, loc = loc)
	testing.expect_value(t, b.take, Status.Busy, loc = loc)
	testing.expect_value(t, b.pass, Status.Busy, loc = loc)
	testing.expect_value(t, b.open, Status.Busy, loc = loc)
	testing.expect_value(t, b.end, Status.Busy, loc = loc)
	testing.expect_value(t, b.make_color, Status.Busy, loc = loc)
	testing.expect_value(t, b.release_color, Status.Busy, loc = loc)
	testing.expect_value(t, b.destroy, Status.Busy, loc = loc)
	testing.expect_value(t, b.init, Status.Busy, loc = loc)
	testing.expect_value(t, b.make_diag, Status.Busy, loc = loc)
	testing.expect_value(t, b.release_diag, Status.Busy, loc = loc)
	testing.expect_value(t, b.diag_pass, Status.Busy, loc = loc)
	testing.expect_value(t, b.nested_absent, Status.Busy, loc = loc)
	testing.expect_value(t, b.nested_completed, Status.Busy, loc = loc)
	testing.expect_value(t, b.upload, Status.Busy, loc = loc)
	testing.expect_value(t, b.name, Status.Busy, loc = loc)
	testing.expect_value(t, b.clear_sync, Status.Busy, loc = loc)
	testing.expect_value(t, b.observe, Status.Busy, loc = loc)
	testing.expect(t, !b.observe_invoked, loc = loc)
	testing.expect(t, b.handle_nil && b.interval_bad, loc = loc)
	testing.expect(t, b.renderer_ok && b.target_ok && b.diag_target_ok && b.memory_ok, loc = loc)
}

// ---- absent quad pipeline --------------------------------------------------------------------

@(private = "file")
Absent_Mode :: enum u8 {
	Idle,
	Overlay,
	Observe_False,
	Observe_Setup_Failure,
	Observe_Unended,
}

@(private = "file")
Absent_Ctx :: struct {
	f:           ^Fixture,
	k:           ^Command,
	k2:          ^Command,
	c:           ^Color,
	c2:          ^Color,
	d:           ^Diagnostic_Pass,
	mode:        Absent_Mode,
	calls:       int,
	nested:      int,
	ready:       bool,
	pipeline:    rawptr,
	device:      rawptr,
	queue:       rawptr,
	scope:       lc.Scope,
	scope_gen:   u64,
	blocked:     Blocked,
	overlay:     gpu.Pass_Error,
	obs_status:  Status,
	obs_invoked: bool,
	obs_ok:      bool,
	obs_counts:  Counts,
}

@(private = "file")
absent_overlay_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	ctx := (^Absent_Ctx)(user)
	ctx.overlay = gpu.check_overlay(&ctx.f.renderer, cmd, target(ctx.c), FULL)
	return true
}

@(private = "file")
absent_false_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	return false
}

// Opens an encoder through the observed command and never ends it: instrumentation failure.
@(private = "file")
absent_unended_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	ctx := (^Absent_Ctx)(user)
	p := gpu.overlay_pass(target(ctx.c))
	if p == nil {return false}
	enc := gpu.begin_overlay(cmd, p)
	return enc != nil
}

@(private = "file")
absent_cb :: proc(user: rawptr) {
	ctx := (^Absent_Ctx)(user)
	f := ctx.f
	ctx.calls += 1
	ctx.ready = gpu.ready(&f.renderer)
	ctx.pipeline = rawptr(f.renderer.pipeline)
	ctx.device = rawptr(f.renderer.device)
	ctx.queue = rawptr(f.renderer.queue)
	ctx.scope = f.rec.scope
	ctx.scope_gen = f.rec.scope_cmd_gen
	probe_blocked(f, ctx.k, ctx.k2, ctx.c, ctx.c2, ctx.d, &ctx.blocked, &ctx.nested)
	switch ctx.mode {
	case .Idle:
	case .Overlay:
		ctx.obs_counts, _, ctx.obs_invoked, ctx.obs_ok, ctx.obs_status = observe(ctx.k, absent_overlay_cb, ctx)
	case .Observe_False:
		ctx.obs_counts, _, ctx.obs_invoked, ctx.obs_ok, ctx.obs_status = observe(ctx.k, absent_false_cb, ctx)
	case .Observe_Setup_Failure:
		inject(f, {proxy = 1})
		ctx.obs_counts, _, ctx.obs_invoked, ctx.obs_ok, ctx.obs_status = observe(ctx.k, absent_overlay_cb, ctx)
		inject(f, {})
	case .Observe_Unended:
		ctx.obs_counts, _, ctx.obs_invoked, ctx.obs_ok, ctx.obs_status = observe(ctx.k, absent_unended_cb, ctx)
	}
}

@(test)
test_absent_quad_pipeline_scope_runs_observed_and_restores :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c, c2: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	if !testing.expect_value(t, make_color(&f, &c2, FULL, .Private), Status.Ok) {return}
	d: Diagnostic_Pass
	if !require_diag(t, &f, &d, .Memoryless) {return}

	for mode in Absent_Mode {
		k, k2: Command
		testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
		testing.expect_value(t, begin(&f, &k2, &c2, FULL), Status.Ok)
		// Healthy renderer and a valid color before entry.
		testing.expect(t, gpu.ready(&f.renderer))
		testing.expect_value(t, gpu.check_overlay(&f.renderer, handle(&k), target(&c), FULL), gpu.Pass_Error.None)
		saved := rawptr(f.renderer.pipeline)
		testing.expect(t, saved != nil)
		device, queue := rawptr(f.renderer.device), rawptr(f.renderer.queue)
		before := native_counts(&f)
		pin := c.rec.pin_cmd_gen

		ctx := Absent_Ctx{f = &f, k = &k, k2 = &k2, c = &c, c2 = &c2, d = &d, mode = mode}
		testing.expect_value(t, with_absent_quad_pipeline(&f, &k, absent_cb, &ctx), Status.Ok)

		testing.expect_value(t, ctx.calls, 1)
		testing.expect(t, !ctx.ready)
		testing.expect(t, ctx.pipeline == nil)
		testing.expect(t, ctx.device == device && ctx.queue == queue)
		testing.expect_value(t, ctx.scope, lc.Scope.Absent)
		testing.expect(t, ctx.scope_gen != 0)
		expect_all_busy(t, ctx.blocked)
		testing.expect_value(t, ctx.blocked.observe, Status.Busy) // sibling observation
		testing.expect_value(t, ctx.nested, 0)

		// Restoration: the exact pipeline, a clean reservation, unchanged pins and pointers.
		testing.expect(t, rawptr(f.renderer.pipeline) == saved)
		testing.expect(t, gpu.ready(&f.renderer))
		testing.expect(t, rawptr(f.renderer.device) == device && rawptr(f.renderer.queue) == queue)
		testing.expect_value(t, f.rec.scope, lc.Scope.None)
		testing.expect_value(t, f.rec.scope_cmd_gen, u64(0))
		testing.expect_value(t, f.rec.observing_count, u64(0))
		testing.expect_value(t, c.rec.pin_cmd_gen, pin)
		after := native_counts(&f)
		testing.expect_value(t, after.submits, before.submits)

		switch mode {
		case .Idle:
			testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
		case .Overlay:
			testing.expect_value(t, ctx.obs_status, Status.Ok)
			testing.expect(t, ctx.obs_invoked && ctx.obs_ok)
			testing.expect_value(t, ctx.overlay, gpu.Pass_Error.Unavailable)
			testing.expect(t, ctx.obs_counts.opens == 0 && ctx.obs_counts.ends == 0)
			testing.expect_value(t, after.encoders_opened, before.encoders_opened)
			testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
		case .Observe_False:
			testing.expect_value(t, ctx.obs_status, Status.Ok)
			testing.expect(t, ctx.obs_invoked && !ctx.obs_ok)
			testing.expect(t, ctx.obs_counts.opens == 0)
			testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
		case .Observe_Setup_Failure:
			testing.expect_value(t, ctx.obs_status, Status.Observation)
			testing.expect(t, !ctx.obs_invoked && !ctx.obs_ok)
			testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
		case .Observe_Unended:
			testing.expect_value(t, ctx.obs_status, Status.Observation)
			testing.expect(t, ctx.obs_invoked)
			testing.expect_value(t, ctx.obs_counts.opens, u64(1))
			testing.expect_value(t, ctx.obs_counts.ends, u64(1))
			testing.expect_value(t, after.encoders_opened, before.encoders_opened + 1)
			testing.expect_value(t, after.encoders_ended, before.encoders_ended + 1)
			testing.expect_value(t, k.rec.phase, lc.Phase.Discard_Required)
		}
		if k.rec.phase == .Recording {
			// A fresh handle after restoration: still unsubmitted and valid (NotEnqueued).
			testing.expect_value(t, gpu.check_overlay(&f.renderer, handle(&k), target(&c), FULL), gpu.Pass_Error.None)
		} else {
			testing.expect(t, handle(&k) == nil)
		}
		testing.expect_value(t, discard(&k), Status.Ok)
		testing.expect_value(t, discard(&k2), Status.Ok)
		inject(&f, {})
	}
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, release_color(&c2), Status.Ok)
	expect_balanced(t, &f)
}

@(private = "file")
Counter :: struct {
	calls: int,
	f:     ^Fixture,
	k:     ^Command,
	inner: Status,
	inner_calls: int,
}

@(private = "file")
count_absent :: proc(user: rawptr) {
	(^Counter)(user).calls += 1
}

@(private = "file")
observe_sibling_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	ctr := (^Counter)(user)
	// A sibling is observing: neither scope may start on another command.
	ctr.inner = with_absent_quad_pipeline(ctr.f, ctr.k, nested_absent_cb, &ctr.inner_calls)
	return true
}

@(private = "file")
observe_self_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	ctr := (^Counter)(user)
	ctr.inner = with_absent_quad_pipeline(ctr.f, ctr.k, nested_absent_cb, &ctr.inner_calls)
	return true
}

@(test)
test_absent_quad_pipeline_admission_and_precedence :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c, c2: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	if !testing.expect_value(t, make_color(&f, &c2, FULL, .Shared), Status.Ok) {return}
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	ctr := Counter{f = &f, k = &k}
	before := take_snapshot(&f, &c, &k)

	// Nil callback, nil owners and wrong owners: eligibility first, then arguments.
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, nil, nil), Status.Bad_Input)
	expect_untouched(t, &f, &c, &k, before)
	testing.expect_value(t, with_absent_quad_pipeline(nil, &k, count_absent, &ctr), Status.Owner)
	testing.expect_value(t, with_absent_quad_pipeline(&f, nil, count_absent, &ctr), Status.Owner)
	g := f // copied fixture
	testing.expect_value(t, with_absent_quad_pipeline(&g, &k, nil, nil), Status.Owner) // wrong owner + nil callback
	kc := k // copied command
	testing.expect_value(t, with_absent_quad_pipeline(&f, &kc, nil, nil), Status.Owner)
	empty: Command
	testing.expect_value(t, with_absent_quad_pipeline(&f, &empty, count_absent, &ctr), Status.Phase)
	testing.expect_value(t, with_absent_quad_pipeline(&f, &empty, nil, nil), Status.Phase)
	// An equal-generation foreign fixture does not own the command.
	f2: Fixture
	if start(t, &f2) {
		defer destroy(&f2)
		testing.expect_value(t, f2.rec.gen, f.rec.gen)
		testing.expect_value(t, with_absent_quad_pipeline(&f2, &k, count_absent, &ctr), Status.Owner)
	}
	// Stale parent generation, broken pin and a mismatched native color.
	k.rec.fixture_gen = f.rec.gen + 3
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, count_absent, &ctr), Status.Owner)
	k.rec.fixture_gen = f.rec.gen
	c.rec.pin_cmd_gen = 0
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, count_absent, &ctr), Status.Owner)
	c.rec.pin_cmd_gen = k.rec.gen
	// The pipeline is already absent: phase beats a nil callback.
	pipeline := f.renderer.pipeline
	f.renderer.pipeline = nil
	before = take_snapshot(&f, &c, &k)
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, count_absent, &ctr), Status.Phase)
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, nil, nil), Status.Phase)
	expect_untouched(t, &f, &c, &k, before)
	f.renderer.pipeline = pipeline
	testing.expect_value(t, ctr.calls, 0)
	before = take_snapshot(&f, &c, &k)

	// Wrong phases (also with a nil callback) never invoke or change anything.
	phases := [?]string{"encoding", "sealed", "submitted", "completed", "failed", "discard_required"}
	for name in phases {
		testing.expect_value(t, discard(&k), Status.Ok)
		testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
		switch name {
		case "encoding":
			_, st := open(&k, .Load)
			testing.expect_value(t, st, Status.Ok)
		case "sealed":
			testing.expect_value(t, stage_bgra(&k, FULL), Status.Ok)
		case "submitted":
			testing.expect_value(t, commit(&k), Status.Ok)
		case "completed":
			testing.expect_value(t, commit(&k), Status.Ok)
			testing.expect_value(t, wait(&k), Status.Ok)
		case "failed":
			testing.expect_value(t, commit(&k), Status.Ok)
			inject(&f, {wait_error = true})
			testing.expect_value(t, wait(&k), Status.GPU_Error)
			inject(&f, {})
		case "discard_required":
			_, _, _, _, st := observe(&k, absent_unended_cb, &Absent_Ctx{c = &c})
			testing.expect_value(t, st, Status.Observation)
		}
		snap := take_snapshot(&f, &c, &k)
		testing.expect_value(t, with_absent_quad_pipeline(&f, &k, count_absent, &ctr), Status.Phase)
		testing.expect_value(t, with_absent_quad_pipeline(&f, &k, nil, nil), Status.Phase)
		expect_untouched(t, &f, &c, &k, snap)
		// Terminal phases are closed rather than discarded.
		if k.rec.phase == .Completed || k.rec.phase == .Failed {
			testing.expect_value(t, close(&k), Status.Ok)
		} else if k.rec.phase == .Submitted {
			testing.expect_value(t, wait(&k), Status.Ok)
			testing.expect_value(t, close(&k), Status.Ok)
		} else {
			testing.expect_value(t, discard(&k), Status.Ok)
		}
	}
	testing.expect_value(t, ctr.calls, 0)

	// A nested attempt during a designated or sibling observation.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	k2: Command
	testing.expect_value(t, begin(&f, &k2, &c2, FULL), Status.Ok)
	ctr.k = &k
	_, _, inv, _, st := observe(&k2, observe_sibling_cb, &ctr)
	testing.expect(t, inv)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, ctr.inner, Status.Busy) // sibling observer active
	ctr.k = &k2
	_, _, inv, _, st = observe(&k2, observe_self_cb, &ctr)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, ctr.inner, Status.Phase) // the observed command is not Recording
	testing.expect_value(t, ctr.inner_calls, 0)
	testing.expect_value(t, f.rec.observing_count, u64(0))

	// Pending faults survive refusals and still fire on an eligible retry.
	inject(&f, {command = 1})
	snap := take_snapshot(&f, &c, &k)
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, nil, nil), Status.Bad_Input)
	expect_untouched(t, &f, &c, &k, snap)
	ctr.calls = 0
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, count_absent, &ctr), Status.Ok)
	testing.expect_value(t, ctr.calls, 1)
	testing.expect_value(t, f.fault.command, 1)
	testing.expect_value(t, discard(&k), Status.Ok)
	k3: Command
	testing.expect_value(t, begin(&f, &k3, &c, FULL), Status.Unavailable) // the pending fault fires now
	testing.expect_value(t, f.fault.command, 0)
	inject(&f, {})

	testing.expect_value(t, discard(&k2), Status.Ok)
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, release_color(&c2), Status.Ok)
	expect_balanced(t, &f)
}

// ---- completed command borrow ----------------------------------------------------------------

@(private = "file")
Completed_Ctx :: struct {
	f:          ^Fixture,
	k:          ^Command,
	c:          ^Color,
	d:          ^Diagnostic_Pass,
	calls:      int,
	nested:     int,
	real:       bool,
	overlay:    gpu.Pass_Error,
	handle_nil: bool,
	phase:      lc.Phase,
	scope:      lc.Scope,
	blocked:    Blocked,
}

@(private = "file")
completed_cb :: proc(cmd: ^gpu.Command, user: rawptr) {
	ctx := (^Completed_Ctx)(user)
	ctx.calls += 1
	ctx.real = cmd == ctx.k.cmd && cmd != nil
	ctx.overlay = gpu.check_overlay(&ctx.f.renderer, cmd, target(ctx.c), FULL)
	ctx.handle_nil = handle(ctx.k) == nil
	ctx.phase = ctx.k.rec.phase
	ctx.scope = ctx.f.rec.scope
	probe_blocked(ctx.f, ctx.k, ctx.k, ctx.c, ctx.c, ctx.d, &ctx.blocked, &ctx.nested)
}

// Runs one completed borrow and checks everything the callback and the return must show.
@(private = "file")
expect_completed_borrow :: proc(t: ^testing.T, f: ^Fixture, k: ^Command, c: ^Color, d: ^Diagnostic_Pass, loc := #caller_location) {
	testing.expect(t, handle(k) == nil, loc = loc)
	phase, consumed, staged := k.rec.phase, k.rec.consumed, k.rec.staged
	staging, size, pin := k.staging, k.size, c.rec.pin_cmd_gen
	start_ts, end_ts := k.gpu_start, k.gpu_end
	counts := native_counts(f)
	ctx := Completed_Ctx{f = f, k = k, c = c, d = d}
	testing.expect_value(t, with_completed_command(k, completed_cb, &ctx), Status.Ok, loc = loc)
	testing.expect_value(t, ctx.calls, 1, loc = loc)
	testing.expect(t, ctx.real, "the callback received the real retained command", loc = loc)
	testing.expect_value(t, ctx.overlay, gpu.Pass_Error.Already_Submitted, loc = loc)
	testing.expect(t, ctx.handle_nil, loc = loc)
	testing.expect_value(t, ctx.phase, lc.Phase.Completed, loc = loc)
	testing.expect_value(t, ctx.scope, lc.Scope.Completed_Borrow, loc = loc)
	expect_all_busy(t, ctx.blocked, loc = loc)
	testing.expect_value(t, ctx.nested, 0, loc = loc)
	// The loan expired and changed nothing.
	testing.expect_value(t, f.rec.scope, lc.Scope.None, loc = loc)
	testing.expect_value(t, f.rec.scope_cmd_gen, u64(0), loc = loc)
	testing.expect_value(t, k.rec.phase, phase, loc = loc)
	testing.expect_value(t, k.rec.consumed, consumed, loc = loc)
	testing.expect_value(t, k.rec.staged, staged, loc = loc)
	testing.expect(t, k.staging == staging && k.size == size, loc = loc)
	testing.expect(t, k.gpu_start == start_ts && k.gpu_end == end_ts, loc = loc)
	testing.expect_value(t, c.rec.pin_cmd_gen, pin, loc = loc)
	testing.expect_value(t, native_counts(f), counts, loc = loc)
	testing.expect(t, handle(k) == nil, loc = loc)
}

@(test)
test_completed_command_borrow_variants :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Shared), Status.Ok) {return}
	d: Diagnostic_Pass
	if !require_diag(t, &f, &d, .MSAA4) {return}
	k: Command
	completed_calls := 0
	count_completed :: proc(cmd: ^gpu.Command, user: rawptr) {
		(^int)(user)^ += 1
	}

	// Before completion (recording, submitted) the borrow is a phase error and invokes nothing.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	snap := take_snapshot(&f, &c, &k)
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Phase)
	testing.expect_value(t, with_completed_command(&k, nil, nil), Status.Phase)
	expect_untouched(t, &f, &c, &k, snap)
	_, st := open(&k, .Clear, gpu.Clear_Color{0, 0, 1, 1})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, end(&k), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Phase)
	// Pending keeps the command submitted, so the borrow is still refused until the terminal wait.
	inject(&f, {wait_pending = true})
	testing.expect_value(t, wait(&k), Status.Pending)
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Phase)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, completed_calls, 0)

	// Argument and owner refusals on a completed command.
	snap = take_snapshot(&f, &c, &k)
	testing.expect_value(t, with_completed_command(&k, nil, nil), Status.Bad_Input)
	testing.expect_value(t, with_completed_command(nil, count_completed, &completed_calls), Status.Owner)
	kc := k
	testing.expect_value(t, with_completed_command(&kc, nil, nil), Status.Owner) // wrong owner beats nil callback
	empty: Command
	testing.expect_value(t, with_completed_command(&empty, nil, nil), Status.Phase)
	k.rec.fixture_gen = f.rec.gen + 3
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Owner)
	k.rec.fixture_gen = f.rec.gen
	c.rec.pin_cmd_gen = 0
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Owner)
	c.rec.pin_cmd_gen = k.rec.gen
	expect_untouched(t, &f, &c, &k, snap)
	testing.expect_value(t, completed_calls, 0)
	job := Target_Job{f = &f, d = &d, k = &k}
	th := thread.create(target_worker)
	th.data = &job
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, job.ran && !job.completed_called)
	testing.expect_value(t, job.completed, Status.Owner)
	expect_untouched(t, &f, &c, &k, snap)

	// Plain completion, repeated borrows, then the full-size direct validation of the completed command.
	expect_completed_borrow(t, &f, &k, &c, &d)
	expect_completed_borrow(t, &f, &k, &c, &d)
	// Consumption and timings survive the borrow.
	px, rs := take_bgra(&k)
	testing.expect_value(t, rs, Status.Ok)
	delete(px)
	testing.expect(t, k.rec.consumed)
	expect_completed_borrow(t, &f, &k, &c, &d)
	testing.expect(t, k.rec.consumed)
	_, _, _ = gpu_interval(&k)
	// Closing during the borrow is refused (checked inside the callback). Close afterwards works.
	testing.expect_value(t, close(&k), Status.Ok)
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Phase)
	testing.expect_value(t, completed_calls, 0)

	// Staged completion keeps its staging buffer.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	testing.expect_value(t, stage_bgra(&k, FULL), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect(t, k.staging != nil)
	expect_completed_borrow(t, &f, &k, &c, &d)
	px, rs = take_bgra(&k)
	testing.expect_value(t, rs, Status.Ok)
	delete(px)
	expect_completed_borrow(t, &f, &k, &c, &d)
	testing.expect_value(t, close(&k), Status.Ok)

	// A GPU error is terminal but not Completed: refused, then closed.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	inject(&f, {wait_error = true})
	testing.expect_value(t, wait(&k), Status.GPU_Error)
	snap = take_snapshot(&f, &c, &k)
	testing.expect_value(t, with_completed_command(&k, count_completed, &completed_calls), Status.Phase)
	expect_untouched(t, &f, &c, &k, snap)
	testing.expect_value(t, close(&k), Status.Ok)
	testing.expect_value(t, completed_calls, 0)

	// Pending faults survive refusals and still fire after the borrow.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	inject(&f, {command = 1})
	testing.expect_value(t, with_completed_command(&k, nil, nil), Status.Bad_Input)
	testing.expect_value(t, f.fault.command, 1)
	expect_completed_borrow(t, &f, &k, &c, &d)
	testing.expect_value(t, f.fault.command, 1)
	testing.expect_value(t, close(&k), Status.Ok)
	k2: Command
	testing.expect_value(t, begin(&f, &k2, &c, FULL), Status.Unavailable)
	inject(&f, {})

	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	testing.expect_value(t, release_color(&c), Status.Ok)
	expect_balanced(t, &f)
}

// ---- independent fixtures on separate threads -----------------------------------------------

@(private = "file")
Indep_Job :: struct {
	calls:  int,
	failed: int,
	done:   bool,
	diag:   bool,
}

@(private = "file")
indep_cb :: proc(user: rawptr) {
	(^Indep_Job)(user).calls += 1
}

@(private = "file")
indep_worker :: proc(th: ^thread.Thread) {
	j := (^Indep_Job)(th.data)
	f: Fixture
	if init(&f) != .Ok {j.failed += 1; return}
	defer destroy(&f)
	c: Color
	if make_color(&f, &c, FULL, .Private) != .Ok {j.failed += 1; return}
	defer release_color(&c)
	d: Diagnostic_Pass
	if make_diagnostic_pass(&f, &d, FULL, .Memoryless) == .Ok {
		j.diag = diagnostic_target(&d) != nil
		release_diagnostic_pass(&d)
	}
	for i in 0 ..< 8 {
		k: Command
		if begin(&f, &k, &c, FULL) != .Ok {j.failed += 1; continue}
		if with_absent_quad_pipeline(&f, &k, indep_cb, j) != .Ok {j.failed += 1}
		if gpu.ready(&f.renderer) == false {j.failed += 1}
		discard(&k)
		_ = i
	}
	j.done = true
}

@(test)
test_independent_fixtures_run_scopes_simultaneously :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	jobs: [2]Indep_Job
	threads: [2]^thread.Thread
	for i in 0 ..< 2 {
		threads[i] = thread.create(indep_worker)
		threads[i].data = &jobs[i]
	}
	for th in threads {thread.start(th)}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for j in jobs {
		testing.expect(t, j.done)
		testing.expect_value(t, j.failed, 0)
		testing.expect_value(t, j.calls, 8)
		testing.expect(t, j.diag)
	}
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

// ---- overlapping operations, siblings, nil user and failed exits ------------------------------

@(private = "file")
Overlap_Kind :: enum u8 {
	Absent,
	Completed,
}

@(private = "file")
Overlap :: struct {
	f:             ^Fixture,
	g:             ^Fixture, // a copied, therefore invalid, fixture
	k:             ^Command,
	k2:            ^Command, // a recording sibling on c2
	c:             ^Color,
	c2:            ^Color,
	c3:            ^Color, // a color no command pins
	calls:         int,
	nested:        int,
	dst:           [16]u8,
	copies_before: u64,
	copies_after:  u64,
	upload:        Status,
	upload_bad:    Status,
	name:          Status,
	name_bad:      Status,
	output_inside: int,
	nan_valid:     Status,
	nan_bad:       Status,
	fin_valid:     Status,
	fin_bad:       Status,
	sib_absent:    Status,
	sib_completed: Status,
	sib_observe:   Status,
	sib_invoked:   bool,
	sib_begin:     Status,
	same_begin:    Status,
	counts_before: Native_Counts,
	counts_after:  Native_Counts,
}

@(private = "file")
overlap_work :: proc(o: ^Overlap) {
	f := o.f
	o.calls += 1
	o.counts_before = f.native
	for i in 0 ..< len(o.dst) {o.dst[i] = 0xAB}
	o.copies_before = f.native.copies
	o.upload = read_upload_rgba8(f, nil, {2, 2}, o.dst[:])
	o.upload_bad = read_upload_rgba8(o.g, nil, {2, 2}, o.dst[:])
	o.copies_after = f.native.copies
	_, o.name = device_name(f, context.temp_allocator)
	_, o.name_bad = device_name(o.g, context.temp_allocator)
	o.output_inside = f.fault.output
	nan := transmute(f64)u64(0x7ff8000000000000)
	bad_clear := gpu.Clear_Color{nan, 0, 0, 1}
	ok_clear := gpu.Clear_Color{0, 0, 1, 1}
	o.nan_valid = clear_sync(f, o.c3, FULL, bad_clear)
	o.nan_bad = clear_sync(o.g, o.c3, FULL, bad_clear)
	o.fin_valid = clear_sync(f, o.c3, FULL, ok_clear)
	o.fin_bad = clear_sync(o.g, o.c3, FULL, ok_clear)
	o.sib_absent = with_absent_quad_pipeline(f, o.k2, nested_absent_cb, &o.nested)
	o.sib_completed = with_completed_command(o.k2, nested_completed_cb, &o.nested)
	_, _, o.sib_invoked, _, o.sib_observe = observe(o.k2, idle_cb, nil)
	k3: Command
	o.sib_begin = begin(f, &k3, o.c3, FULL)
	o.same_begin = begin(f, &k3, o.c, FULL)
	o.counts_after = f.native
}

@(private = "file")
overlap_absent_cb :: proc(user: rawptr) {
	overlap_work((^Overlap)(user))
}

@(private = "file")
overlap_completed_cb :: proc(cmd: ^gpu.Command, user: rawptr) {
	overlap_work((^Overlap)(user))
}

@(private = "file")
expect_overlap :: proc(t: ^testing.T, o: Overlap, loc := #caller_location) {
	testing.expect_value(t, o.calls, 1, loc = loc)
	testing.expect_value(t, o.upload, Status.Busy, loc = loc)
	testing.expect_value(t, o.upload_bad, Status.Owner, loc = loc)
	testing.expect_value(t, o.copies_after, o.copies_before, loc = loc)
	for b in o.dst {testing.expect_value(t, b, u8(0xAB), loc = loc)}
	testing.expect_value(t, o.name, Status.Busy, loc = loc)
	testing.expect_value(t, o.name_bad, Status.Owner, loc = loc)
	testing.expect_value(t, o.output_inside, 1, loc = loc) // the pending output fault is not consumed inside
	testing.expect_value(t, o.nan_valid, Status.Bad_Input, loc = loc) // non-finite beats Busy
	testing.expect_value(t, o.nan_bad, Status.Bad_Input, loc = loc) // and beats a bad owner
	testing.expect_value(t, o.fin_valid, Status.Busy, loc = loc)
	testing.expect_value(t, o.fin_bad, Status.Owner, loc = loc) // a bad owner beats Busy
	testing.expect_value(t, o.sib_absent, Status.Busy, loc = loc)
	testing.expect_value(t, o.sib_completed, Status.Busy, loc = loc)
	testing.expect_value(t, o.sib_observe, Status.Busy, loc = loc)
	testing.expect(t, !o.sib_invoked, loc = loc)
	testing.expect_value(t, o.sib_begin, Status.Busy, loc = loc)
	testing.expect_value(t, o.same_begin, Status.Busy, loc = loc)
	testing.expect_value(t, o.nested, 0, loc = loc)
	testing.expect_value(t, o.counts_after, o.counts_before, loc = loc)
}

@(test)
test_scopes_refuse_overlapping_operations_and_siblings :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c, c2, c3: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	if !testing.expect_value(t, make_color(&f, &c2, FULL, .Private), Status.Ok) {return}
	if !testing.expect_value(t, make_color(&f, &c3, FULL, .Private), Status.Ok) {return}

	for kind in Overlap_Kind {
		g := f // copied: never a valid owner
		k, k2: Command
		testing.expect_value(t, begin(&f, &k2, &c2, FULL), Status.Ok)
		testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
		if kind == .Completed {
			testing.expect_value(t, commit(&k), Status.Ok)
			testing.expect_value(t, wait(&k), Status.Ok)
		}
		o := Overlap{f = &f, g = &g, k = &k, k2 = &k2, c = &c, c2 = &c2, c3 = &c3}
		inject(&f, {output = 1})
		pin, pin2 := c.rec.pin_cmd_gen, c2.rec.pin_cmd_gen
		switch kind {
		case .Absent:
			testing.expect_value(t, with_absent_quad_pipeline(&f, &k, overlap_absent_cb, &o), Status.Ok)
		case .Completed:
			testing.expect_value(t, with_completed_command(&k, overlap_completed_cb, &o), Status.Ok)
		}
		expect_overlap(t, o)
		testing.expect_value(t, c.rec.pin_cmd_gen, pin)
		testing.expect_value(t, c2.rec.pin_cmd_gen, pin2)
		testing.expect_value(t, c3.rec.pin_cmd_gen, u64(0))
		testing.expect_value(t, f.rec.scope, lc.Scope.None)
		// The output fault survives every refusal and fires on the first eligible call.
		testing.expect_value(t, f.fault.output, 1)
		_, st := device_name(&f, context.temp_allocator)
		testing.expect_value(t, st, Status.Allocation)
		testing.expect_value(t, f.fault.output, 0)
		inject(&f, {})
		if kind == .Completed {
			testing.expect_value(t, close(&k), Status.Ok)
		} else {
			testing.expect_value(t, discard(&k), Status.Ok)
		}
		testing.expect_value(t, discard(&k2), Status.Ok)
	}
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, release_color(&c2), Status.Ok)
	testing.expect_value(t, release_color(&c3), Status.Ok)
	expect_balanced(t, &f)
}

// A sibling observation blocks a completed borrow without invoking it.
@(private = "file")
Sib_Ctx :: struct {
	k:         ^Command,
	completed: Status,
	calls:     int,
}

@(private = "file")
sib_observe_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	s := (^Sib_Ctx)(user)
	s.completed = with_completed_command(s.k, nested_completed_cb, &s.calls)
	return true
}

@(private = "file")
nil_user_calls: int

@(private = "file")
nil_user_absent :: proc(user: rawptr) {
	if user == nil {nil_user_calls += 1}
}

@(private = "file")
nil_user_completed :: proc(cmd: ^gpu.Command, user: rawptr) {
	if user == nil && cmd != nil {nil_user_calls += 1}
}

@(private = "file")
Exit_Fail :: struct {
	k:   ^Command,
	gen: u64,
}

// Makes the matching exit transition fail by staling the command generation inside the scope.
@(private = "file")
fail_absent_exit :: proc(user: rawptr) {
	e := (^Exit_Fail)(user)
	e.gen = e.k.rec.gen
	e.k.rec.gen += 7
}

@(private = "file")
fail_completed_exit :: proc(cmd: ^gpu.Command, user: rawptr) {
	e := (^Exit_Fail)(user)
	e.gen = e.k.rec.gen
	e.k.rec.gen += 7
}

@(test)
test_scope_nil_user_sibling_observer_and_failed_exit :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !start(t, &f) {return}
	defer destroy(&f)
	c, c2: Color
	if !testing.expect_value(t, make_color(&f, &c, FULL, .Private), Status.Ok) {return}
	if !testing.expect_value(t, make_color(&f, &c2, FULL, .Private), Status.Ok) {return}
	k, k2: Command

	// A nil user is valid: the callback runs once, synchronously, in both scopes.
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	nil_user_calls = 0
	testing.expect_value(t, with_absent_quad_pipeline(&f, &k, nil_user_absent, nil), Status.Ok)
	testing.expect_value(t, nil_user_calls, 1)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, with_completed_command(&k, nil_user_completed, nil), Status.Ok)
	testing.expect_value(t, nil_user_calls, 2)

	// While a sibling observes, the completed borrow is refused without invocation.
	testing.expect_value(t, begin(&f, &k2, &c2, FULL), Status.Ok)
	s := Sib_Ctx{k = &k}
	before := take_snapshot(&f, &c, &k)
	_, _, inv, _, st := observe(&k2, sib_observe_cb, &s)
	testing.expect(t, inv)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.completed, Status.Busy)
	testing.expect_value(t, s.calls, 0)
	after := take_snapshot(&f, &c, &k)
	testing.expect_value(t, after.c, before.c)
	testing.expect_value(t, after.k, before.k)
	testing.expect_value(t, f.rec.observing_count, u64(0))
	testing.expect_value(t, discard(&k2), Status.Ok)

	// An internal exit failure still restores the exact saved pipeline and is never reported Ok.
	testing.expect_value(t, close(&k), Status.Ok)
	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	saved := rawptr(f.renderer.pipeline)
	testing.expect(t, saved != nil)
	e := Exit_Fail{k = &k}
	st = with_absent_quad_pipeline(&f, &k, fail_absent_exit, &e)
	testing.expect(t, st != .Ok)
	testing.expect(t, rawptr(f.renderer.pipeline) == saved)
	testing.expect(t, gpu.ready(&f.renderer))
	// Repair the deliberately corrupted owner records so cleanup is balanced.
	k.rec.gen = e.gen
	f.rec.scope = .None
	f.rec.scope_cmd_gen = 0
	testing.expect_value(t, discard(&k), Status.Ok)

	testing.expect_value(t, begin(&f, &k, &c, FULL), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	e = Exit_Fail{k = &k}
	st = with_completed_command(&k, fail_completed_exit, &e)
	testing.expect(t, st != .Ok)
	testing.expect(t, rawptr(f.renderer.pipeline) == saved)
	k.rec.gen = e.gen
	f.rec.scope = .None
	f.rec.scope_cmd_gen = 0
	testing.expect_value(t, close(&k), Status.Ok)

	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, release_color(&c2), Status.Ok)
	expect_balanced(t, &f)
}
