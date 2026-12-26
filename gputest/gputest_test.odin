#+test
#+build darwin
package gputest

// In-package tests: private fault seams, plan predicates, ownership and cleanup balance.
// Native coverage requires a working renderer. A failed fixture must fail the suite.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:testing"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import "../gpu"
import "../metal"
import lc "lifecycle"

@(private = "file")
live_fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	return testing.expect_value(t, init(f), Status.Ok)
}

@(test)
test_renderer_init_diagnostic_and_retry :: proc(t: ^testing.T) {
	// Model a busy renderer without giving the fixture any native ownership.
	f: Fixture
	f.renderer.state = .Draining
	testing.expect_value(t, init(&f), Status.Unavailable)
	testing.expect(t, f.renderer.state == .Draining)
	f.renderer.state = .Empty
	if live_fixture(t, &f) {
		testing.expect_value(t, destroy(&f), Status.Ok)
	}
}

@(test)
test_axis_and_plan :: proc(t: ^testing.T) {
	testing.expect(t, axis_ok(1, 1))
	testing.expect(t, axis_ok(16384, 16384))
	testing.expect(t, !axis_ok(16385, 1))
	testing.expect(t, !axis_ok(1, 16385))
	testing.expect(t, !axis_ok(0, 1))
	testing.expect(t, !axis_ok(-1, 1))
	p := plan_readback(64, 2)
	testing.expect_value(t, p.decision, Readback_Decision.Ok)
	testing.expect_value(t, p.stride, 256)
	testing.expect_value(t, p.staged, 512)
	testing.expect_value(t, p.packed, 512)
	p = plan_readback(1, 3)
	testing.expect_value(t, p.stride, 256)
	testing.expect_value(t, p.staged, 768)
	testing.expect_value(t, p.packed, 12)
	testing.expect_value(t, plan_readback(0, 1).decision, Readback_Decision.Invalid)
	testing.expect_value(t, plan_readback(1, 0).decision, Readback_Decision.Invalid)
	testing.expect_value(t, plan_readback(max(int), 1).decision, Readback_Decision.Add)
	// The checked alignment addition needs 4*w + 255, even for one row.
	testing.expect_value(t, plan_readback(1, 1, 256).decision, Readback_Decision.Add)
	testing.expect_value(t, plan_readback(1, 1, 258).decision, Readback_Decision.Add)
	testing.expect_value(t, plan_readback(1, 2, 259).decision, Readback_Decision.Height)
	testing.expect_value(t, plan_readback(1, 1, 259).decision, Readback_Decision.Ok)
}

@(test)
test_native_extent_unsigned_max :: proc(t: ^testing.T) {
	testing.expect(t, native_extent_ok(1, 1))
	testing.expect(t, !native_extent_ok(max(u64), 1))
	testing.expect(t, !native_extent_ok(1, max(u64)))
	testing.expect(t, !native_extent_ok(0, 1))
}

@(test)
test_compact_and_capacity :: proc(t: ^testing.T) {
	p := plan_readback(2, 2)
	src := make([]u8, p.staged, context.temp_allocator)
	for i in 0 ..< len(src) {src[i] = u8(i)}
	dst := make([]u8, p.packed, context.temp_allocator)
	testing.expect(t, compact_rows(dst, src, 2, 2, p))
	testing.expect_value(t, dst[0], 0)
	testing.expect_value(t, dst[7], 7)
	testing.expect_value(t, dst[8], u8(p.stride))
	short := make([]u8, p.packed - 1, context.temp_allocator)
	testing.expect(t, !compact_rows(short, src, 2, 2, p))
	testing.expect(t, capacity_fits(10, 10))
	testing.expect(t, !capacity_fits(9, 10))
	testing.expect_value(t, last_pixel_offset(2, 2, p.stride), p.stride + 4)
}

@(test)
test_unbound_owners :: proc(t: ^testing.T) {
	f: Fixture
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Phase)
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, destroy(&f), Status.Ok)
	testing.expect(t, renderer(&f) == nil)
	testing.expect(t, target(&c) == nil)
	testing.expect_value(t, init(nil), Status.Owner)
}

@(test)
test_copied_owner_rejected :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	g := f // copy: self points at the original
	testing.expect_value(t, destroy(&g), Status.Owner)
	testing.expect(t, renderer(&g) == nil)
	testing.expect(t, renderer(&f) != nil)
}

@(test)
test_color_fault_and_cleanup :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	inject(&f, {texture = 1})
	testing.expect_value(t, make_color(&f, &c, {8, 8}, .Shared), Status.Unavailable)
	testing.expect(t, target(&c) == nil)
	testing.expect_value(t, make_color(&f, &c, {16385, 1}, .Shared), Status.Bad_Input)
	testing.expect_value(t, make_color(&f, &c, {8, 8}, .Private), Status.Ok)
	testing.expect(t, target(&c) != nil)
	testing.expect_value(t, make_color(&f, &c, {8, 8}, .Private), Status.Phase)
	testing.expect_value(t, destroy(&f), Status.Busy)
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, release_color(&c), Status.Ok)
	n := native_counts(&f)
	testing.expect_value(t, n.textures_made, n.textures_released)
	testing.expect_value(t, destroy(&f), Status.Ok)
}

@(test)
test_diagnostic_pass_fault_and_balance :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	d: Diagnostic_Pass
	inject(&f, {descriptor = 1})
	testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, .RGBA), Status.Unavailable)
	for kind in Diagnostic_Kind {
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, kind), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
		copy_d := d
		testing.expect_value(t, release_diagnostic_pass(&copy_d), Status.Owner)
	}
	n := native_counts(&f)
	testing.expect_value(t, n.descriptors_made, n.descriptors_freed)
	testing.expect_value(t, n.textures_made, n.textures_released)
}

@(test)
test_command_clear_readback_and_balance :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	for storage in ([2]Storage{.Shared, .Private}) {
		c: Color
		testing.expect_value(t, make_color(&f, &c, {5, 3}, storage), Status.Ok)
		k: Command
		testing.expect_value(t, begin(&f, &k, &c, {5, 3}), Status.Ok)
		_, st := open(&k, .Clear, gpu.Clear_Color{0, 0, 1, 1})
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, end(&k), Status.Ok)
		testing.expect_value(t, stage_bgra(&k, {5, 3}), Status.Ok)
		testing.expect_value(t, commit(&k), Status.Ok)
		testing.expect_value(t, wait(&k), Status.Ok)
		px, rs := take_bgra(&k)
		testing.expect_value(t, rs, Status.Ok)
		testing.expect_value(t, len(px), 5 * 3 * 4)
		if len(px) == 60 {
			testing.expect_value(t, px[0], 255) // BGRA blue channel first
			testing.expect_value(t, px[2], 0)
		}
		delete(px)
		testing.expect_value(t, close(&k), Status.Ok)
		testing.expect_value(t, release_color(&c), Status.Ok)
	}
	n := native_counts(&f)
	testing.expect_value(t, n.commands_made, n.commands_released)
	testing.expect_value(t, n.buffers_made, n.buffers_released)
	testing.expect_value(t, n.encoders_opened, n.encoders_ended)
	testing.expect_value(t, n.blits_opened, n.blits_ended)
	testing.expect_value(t, n.textures_made, n.textures_released)
}

@(test)
test_command_faults_discard :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Private), Status.Ok)
	defer release_color(&c)

	k: Command
	inject(&f, {command = 1})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Unavailable)

	inject(&f, {encoder = 1})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, st := open(&k, .Clear, gpu.Clear_Color{})
	testing.expect_value(t, st, Status.Unavailable)
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)

	inject(&f, {buffer = 1})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, st = open(&k, .Clear, gpu.Clear_Color{})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, end(&k), Status.Ok)
	testing.expect_value(t, stage_bgra(&k, {4, 4}), Status.Allocation)
	inject(&f, {blit = 1})
	testing.expect_value(t, stage_bgra(&k, {4, 4}), Status.Unavailable)
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)

	inject(&f, {})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, st = open(&k, .Clear, gpu.Clear_Color{})
	testing.expect_value(t, end(&k), Status.Ok)
	testing.expect_value(t, stage_bgra(&k, {4, 4}), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	inject(&f, {wait_pending = true})
	testing.expect_value(t, wait(&k), Status.Pending)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)

	inject(&f, {})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, st = open(&k, .Clear, gpu.Clear_Color{})
	testing.expect_value(t, end(&k), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	inject(&f, {wait_error = true})
	testing.expect_value(t, wait(&k), Status.GPU_Error)
	testing.expect_value(t, close(&k), Status.Ok)

	n := native_counts(&f)
	testing.expect_value(t, n.commands_made, n.commands_released)
	testing.expect_value(t, n.buffers_made, n.buffers_released)
	testing.expect_value(t, n.textures_made - 0, n.textures_released + 1) // color still live until defer
}

@(test)
test_device_mixup_and_size_mismatch :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {8, 8}), Status.Bad_Input)
	inject(&f, {device_mixup = true})
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Device_Mismatch)
	inject(&f, {})
	testing.expect_value(t, close(&k), Status.Ok)
}

@(test)
test_command_rejects_off_thread_and_after_close :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	testing.expect_value(t, end(&k), Status.Phase) // no encoder open

	// Every operation from another thread is refused with .Owner and changes nothing.
	job := Off_Thread{f = &f, c = &c, k = &k}
	th := thread.create(off_thread_worker)
	th.data = &job
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, job.ran)
	testing.expect_value(t, job.begin, Status.Owner)
	testing.expect_value(t, job.make_color, Status.Owner)
	testing.expect_value(t, job.release_color, Status.Owner)
	testing.expect_value(t, job.destroy, Status.Owner)
	testing.expect_value(t, job.pass, Status.Owner)
	testing.expect_value(t, job.open, Status.Owner)
	testing.expect_value(t, job.end, Status.Owner)
	testing.expect_value(t, job.stage, Status.Owner)
	testing.expect_value(t, job.observe, Status.Owner)
	testing.expect_value(t, job.commit, Status.Owner)
	testing.expect_value(t, job.wait, Status.Owner)
	testing.expect_value(t, job.discard, Status.Owner)
	testing.expect_value(t, job.close, Status.Owner)
	testing.expect_value(t, job.take, Status.Owner)
	testing.expect(t, job.handle_nil && job.renderer_nil && job.target_nil && job.interval_bad)

	// The owner thread's state is untouched by the rejected calls.
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Phase)
	testing.expect_value(t, close(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)
	// After close nothing is live on the command: operations are phase errors, cleanup is a no-op.
	testing.expect_value(t, end(&k), Status.Phase)
	testing.expect_value(t, stage_bgra(&k, {4, 4}), Status.Phase)
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect(t, handle(&k) == nil)
}

@(private = "file")
Off_Thread :: struct {
	f:             ^Fixture,
	c:             ^Color,
	k:             ^Command,
	ran:           bool,
	begin:         Status,
	make_color:    Status,
	release_color: Status,
	destroy:       Status,
	pass:          Status,
	open:          Status,
	end:           Status,
	stage:         Status,
	observe:       Status,
	commit:        Status,
	wait:          Status,
	discard:       Status,
	close:         Status,
	take:          Status,
	handle_nil:    bool,
	renderer_nil:  bool,
	target_nil:    bool,
	interval_bad:  bool,
}

@(private = "file")
noop_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	return true
}

@(private = "file")
off_thread_worker :: proc(th: ^thread.Thread) {
	j := (^Off_Thread)(th.data)
	k2: Command
	other: Color
	j.begin = begin(j.f, &k2, j.c, {4, 4})
	j.make_color = make_color(j.f, &other, {4, 4}, .Shared)
	j.release_color = release_color(j.c)
	j.destroy = destroy(j.f)
	_, j.pass = pass(j.k, .Clear, gpu.Clear_Color{})
	_, j.open = open(j.k, .Clear, gpu.Clear_Color{})
	j.end = end(j.k)
	j.stage = stage_bgra(j.k, {4, 4})
	_, _, _, _, j.observe = observe(j.k, noop_cb, nil)
	j.commit = commit(j.k)
	j.wait = wait(j.k)
	j.discard = discard(j.k)
	j.close = close(j.k)
	_, j.take = take_bgra(j.k)
	j.handle_nil = handle(j.k) == nil
	j.renderer_nil = renderer(j.f) == nil
	j.target_nil = target(j.c) == nil
	_, _, iv_ok := gpu_interval(j.k)
	j.interval_bad = !iv_ok
	j.ran = true
}

// These leak checks inspect a process-wide counter, including objects retained
// beyond the callback and released by a worker on another thread.
@(private)
observer_test_lock: sync.Mutex

// Observer blocks can be released on a different thread. Tests that assert
// the process-wide live count need exclusive access across the entire case.
// Worker threads within each case continue to run concurrently.
@(private)
observer_test_mu: sync.Mutex

@(test)
test_observer_scopes :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	Probe :: struct {
		called: int,
	}
	probe: Probe
	cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
		(^Probe)(user).called += 1
		return cmd != nil
	}
	events: [8]Event
	counts, n, invoked, ok, st := observe(&k, cb, &probe, events[:])
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, invoked && ok)
	testing.expect_value(t, probe.called, 1)
	testing.expect_value(t, n, 0)
	testing.expect(t, counts == Counts{})
	testing.expect_value(t, observer_live_blocks(), u64(0))
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)
}

@(test)
test_internal_allocator_is_heap :: proc(t: ^testing.T) {
	a := internal_allocator()
	testing.expect(t, a.procedure == runtime.heap_allocator().procedure)
}

@(test)
test_should_fail_counts :: proc(t: ^testing.T) {
	n := 3
	testing.expect(t, !should_fail(&n))
	testing.expect(t, !should_fail(&n))
	testing.expect(t, should_fail(&n))
	testing.expect(t, !should_fail(&n))
	z := 0
	testing.expect(t, !should_fail(&z))
}

// ---- observer scenes -------------------------------------------------------------------------
//
// Each scene runs one scripted callback against a real command and checks the combined
// outcome: status, real encoder balance, lifecycle phase and control-block release.

@(private = "file")
Mode :: enum {
	Unended, // opens an encoder and returns without ending it
	Open_Fail, // the encoder proxy cannot be allocated after a real open
	Balanced_Fail, // opens and ends one pass, then reports failure
	Overlap, // requests a second encoder while one is active
	Duplicate_End, // ends the encoder twice
	Use_After_End, // sends an intercepted message after the end
	Forward_Probe, // queries forwarding targets while open, off thread and ended
}

@(private = "file")
Scene :: struct {
	f:           ^Fixture,
	desc:        ^gpu.Pass,
	mode:        Mode,
	second_nil:  bool,
	open_nil:    bool,
	cmd_open:    bool, // forwarding target of the command proxy while open on its thread
	enc_open:    bool,
	cmd_off:     bool, // forwarding target is nil from another thread
	enc_off:     bool,
	enc_ended:   bool, // forwarding target is nil after endEncoding
	proxy:       rawptr, // retained command proxy
	eproxy:      rawptr, // retained encoder proxy
}

// The forwarding target of a proxy for an arbitrary selector. Nil means rejected. Unhandled
// selectors are never sent to a rejected proxy, so the target is queried directly.
@(private = "file")
fwd_target :: proc(proxy: rawptr) -> rawptr {
	sel := intrinsics.objc_find_selector("device")
	return rawptr(intrinsics.objc_send(^NS.Object, (^NS.Object)(proxy), "forwardingTargetForSelector:", sel))
}

@(private = "file")
Fwd_Probe :: struct {
	cmd:     rawptr,
	enc:     rawptr,
	cmd_res: rawptr,
	enc_res: rawptr,
}

@(private = "file")
fwd_worker :: proc(th: ^thread.Thread) {
	p := (^Fwd_Probe)(th.data)
	p.cmd_res = fwd_target(p.cmd)
	p.enc_res = fwd_target(p.enc)
}

@(private = "file")
scene_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	s := (^Scene)(user)
	enc := gpu.begin_overlay(cmd, s.desc)
	s.open_nil = enc == nil
	switch s.mode {
	case .Unended:
		return enc != nil
	case .Open_Fail:
		return false
	case .Balanced_Fail:
		if enc != nil {gpu.end_overlay(enc)}
		return false
	case .Overlap:
		second := gpu.begin_overlay(cmd, s.desc)
		s.second_nil = second == nil
		if enc != nil {gpu.end_overlay(enc)}
		return enc != nil
	case .Duplicate_End:
		if enc == nil {return false}
		gpu.end_overlay(enc)
		gpu.end_overlay(enc)
		return true
	case .Use_After_End:
		if enc == nil {return false}
		gpu.end_overlay(enc)
		// Only an intercepted selector may reach a rejected proxy: it is counted as misuse and
		// never forwarded. An unhandled selector would have no receiver at all.
		bytes: [4]u8
		enc->setVertexBytes(bytes[:], 0)
		return true
	case .Forward_Probe:
		if enc == nil {return false}
		s.cmd_open = fwd_target(rawptr(cmd)) != nil
		s.enc_open = fwd_target(rawptr(enc)) != nil
		probe := Fwd_Probe{cmd = rawptr(cmd), enc = rawptr(enc)}
		th := thread.create(fwd_worker)
		th.data = &probe
		thread.start(th)
		thread.join(th)
		thread.destroy(th)
		s.cmd_off = probe.cmd_res == nil
		s.enc_off = probe.enc_res == nil
		gpu.end_overlay(enc)
		s.enc_ended = fwd_target(rawptr(enc)) == nil
		// Keep both proxies alive past the scope and the callback's pool.
		(^NS.Object)(cmd)->retain()
		(^NS.Object)(enc)->retain()
		s.proxy = rawptr(cmd)
		s.eproxy = rawptr(enc)
		return true
	}
	return false
}

@(private = "file")
Scene_Want :: struct {
	status:  Status,
	phase:   lc.Phase,
	invoked: bool,
	cb_ok:   bool,
	opens:   u64,
}

// Runs one scene on a fresh fixture and checks the observe outcome against `want`. Nothing stays
// live afterwards except proxies a scene deliberately retained; `scene` receives its findings.
@(private = "file")
run_scene :: proc(t: ^testing.T, mode: Mode, proxy_fault: int, want: Scene_Want, scene: ^Scene = nil) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	if !testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok) {return}
	defer release_color(&c)
	k: Command
	if !testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok) {return}
	desc, pst := pass(&k, .Clear, gpu.Clear_Color{0, 0, 0, 1})
	testing.expect_value(t, pst, Status.Ok)
	inject(&f, {proxy = proxy_fault})
	local := Scene{f = &f, desc = desc, mode = mode}
	events: [16]Event
	counts, n, invoked, cb_ok, st := observe(&k, scene_cb, &local, events[:])
	testing.expect_value(t, st, want.status)
	testing.expect_value(t, invoked, want.invoked)
	testing.expect_value(t, cb_ok, want.cb_ok)
	testing.expect_value(t, counts.opens, want.opens)
	testing.expect_value(t, counts.ends, want.opens)
	testing.expect_value(t, k.rec.phase, want.phase)
	// Written events: the prefix is exactly the counted opens and ends.
	testing.expect(t, n >= int(counts.opens + counts.ends))
	nc := native_counts(&f)
	testing.expect_value(t, nc.encoders_opened, nc.encoders_ended)
	if want.phase == .Discard_Required {
		testing.expect_value(t, commit(&k), Status.Phase)
		testing.expect(t, handle(&k) == nil)
	}
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, discard(&k), Status.Ok)
	if scene != nil {scene^ = local}
}

@(test)
test_observer_command_proxy_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	run_scene(t, .Unended, 1, Scene_Want{status = .Observation, phase = .Recording, invoked = false, cb_ok = false, opens = 0})
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observer_encoder_proxy_failure_after_real_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	// The second proxy allocation (the first encoder proxy) fails after the real encoder opened:
	// the real encoder is ended exactly once and the scope is faulted.
	s: Scene
	run_scene(t, .Open_Fail, 2, Scene_Want{status = .Observation, phase = .Discard_Required, invoked = true, cb_ok = false, opens = 1}, &s)
	testing.expect(t, s.open_nil)
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observer_unended_encoder_unwinds :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	// The callback returns with its encoder proxy drained from the nested pool and never ended.
	run_scene(t, .Unended, 0, Scene_Want{status = .Observation, phase = .Discard_Required, invoked = true, cb_ok = true, opens = 1})
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observer_balanced_callback_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	run_scene(t, .Balanced_Fail, 0, Scene_Want{status = .Ok, phase = .Discard_Required, invoked = true, cb_ok = false, opens = 1})
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observer_overlapping_open_is_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	s: Scene
	run_scene(t, .Overlap, 0, Scene_Want{status = .Observation, phase = .Discard_Required, invoked = true, cb_ok = true, opens = 1}, &s)
	testing.expect(t, s.second_nil && !s.open_nil)
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observer_duplicate_end_and_use_after_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	run_scene(t, .Duplicate_End, 0, Scene_Want{status = .Observation, phase = .Discard_Required, invoked = true, cb_ok = true, opens = 1})
	run_scene(t, .Use_After_End, 0, Scene_Want{status = .Observation, phase = .Discard_Required, invoked = true, cb_ok = true, opens = 1})
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(private = "file")
Release_Job :: struct {
	proxy:  rawptr,
	eproxy: rawptr,
}

@(private = "file")
release_worker :: proc(th: ^thread.Thread) {
	j := (^Release_Job)(th.data)
	{
		NS.scoped_autoreleasepool()
		(^NS.Object)(j.eproxy)->release()
		(^NS.Object)(j.proxy)->release()
	}
}

@(test)
test_observer_forwarding_rejection_and_cross_thread_release :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	s: Scene
	run_scene(t, .Forward_Probe, 0, Scene_Want{status = .Ok, phase = .Recording, invoked = true, cb_ok = true, opens = 1}, &s)
	if s.proxy == nil || s.eproxy == nil {
		testing.expect(t, false, "probe scene did not retain its proxies")
		return
	}
	// Open on the owner thread forwards; off thread and after the end it does not.
	testing.expect(t, s.cmd_open && s.enc_open)
	testing.expect(t, s.cmd_off && s.enc_off)
	testing.expect(t, s.enc_ended)
	// The scope is closed now and the fixture is gone, yet the retained proxies are valid objects:
	// they hold the control block and reject every forwarding query.
	testing.expect(t, fwd_target(s.proxy) == nil)
	testing.expect(t, fwd_target(s.eproxy) == nil)
	testing.expect(t, observer_live_blocks() > 0)
	// Final release on a worker thread after the fixture was destroyed and the pool drained.
	job := Release_Job{proxy = s.proxy, eproxy = s.eproxy}
	th := thread.create(release_worker)
	th.data = &job
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	{
		NS.scoped_autoreleasepool()
	}
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

@(test)
test_observe_checks_owner_and_phase_before_arguments :: proc(t: ^testing.T) {
	sync.mutex_lock(&observer_test_mu)
	defer sync.mutex_unlock(&observer_test_mu)
	sync.mutex_lock(&observer_test_lock)
	defer sync.mutex_unlock(&observer_test_lock)
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	// Unbound owner and wrong phase win over a missing callback.
	_, _, inv, _, st := observe(&k, nil, nil)
	testing.expect_value(t, st, Status.Phase)
	testing.expect(t, !inv)
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	_, _, inv, _, st = observe(&k, nil, nil)
	testing.expect_value(t, st, Status.Phase)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)
	// With a live recording command a missing callback is a bad argument and starts no scope.
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, _, inv, _, st = observe(&k, nil, nil)
	testing.expect_value(t, st, Status.Bad_Input)
	testing.expect(t, !inv)
	testing.expect_value(t, k.rec.phase, lc.Phase.Recording)
	testing.expect_value(t, discard(&k), Status.Ok)
	testing.expect_value(t, observer_live_blocks(), u64(0))
}

// ---- handle, completion, descriptor reuse and intervals ----------------------------------------

@(private = "file")
Mailbox :: struct {
	state: u32, // 0 pending, 1 completed, 2 any other terminal result
	calls: u32,
	block: ^NS.Block,
}

@(private = "file")
mailbox_done :: proc "c" (user: rawptr, cmd: ^gpu.Command) {
	context = runtime.default_context()
	mb := (^Mailbox)(user)
	ok := gpu.completed(cmd)
	intrinsics.atomic_add(&mb.calls, 1)
	intrinsics.atomic_store_explicit(&mb.state, 1 if ok else 2, .Release)
}

@(test)
test_handle_encoding_sealed_and_completion_handler :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Private), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	real := handle(&k)
	testing.expect(t, real != nil && real == k.cmd)
	_, st := open(&k, .Clear, gpu.Clear_Color{0, 0, 1, 1})
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, handle(&k) == real) // .Encoding
	testing.expect_value(t, end(&k), Status.Ok)
	testing.expect_value(t, stage_bgra(&k, {4, 4}), Status.Ok)
	testing.expect(t, handle(&k) == real) // .Sealed

	mb: Mailbox
	mb.block = NS.Block_createLocalWithParam(&mb, mailbox_done)
	if !testing.expect(t, mb.block != nil, "completion block allocation") {
		discard(&k)
		return
	}
	defer mb.block->release()
	testing.expect(t, gpu.on_complete(handle(&k), mb.block))
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect(t, handle(&k) == nil) // .Submitted
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect(t, handle(&k) == nil) // .Completed
	start := time.tick_now()
	for time.tick_since(start) < 500 * time.Millisecond {
		if intrinsics.atomic_load_explicit(&mb.state, .Acquire) != 0 {break}
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, intrinsics.atomic_load(&mb.calls), u32(1))
	testing.expect_value(t, intrinsics.atomic_load(&mb.state), u32(1))
	px, rs := take_bgra(&k)
	testing.expect_value(t, rs, Status.Ok)
	if len(px) == 64 {
		testing.expect_value(t, px[0], 255)
	}
	delete(px)
	testing.expect_value(t, close(&k), Status.Ok)
	testing.expect(t, handle(&k) == nil)
}

@(test)
test_descriptor_reuse_across_clear_and_load_passes :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	made := native_counts(&f).descriptors_made
	d1, s1 := pass(&k, .Clear, gpu.Clear_Color{1, 0, 0, 1})
	testing.expect_value(t, s1, Status.Ok)
	testing.expect(t, d1 != nil)
	testing.expect_value(t, d1->colorAttachments()->object(0)->loadAction(), MTL.LoadAction.Clear)
	d2, s2 := pass(&k, .Load)
	testing.expect_value(t, s2, Status.Ok)
	testing.expect(t, d1 == d2) // the same descriptor slot is reconfigured, never reallocated
	testing.expect_value(t, d2->colorAttachments()->object(0)->loadAction(), MTL.LoadAction.Load)
	testing.expect(t, d2->colorAttachments()->object(0)->texture() == target(&c))
	_, s3 := open(&k, .Clear, gpu.Clear_Color{0, 1, 0, 1})
	testing.expect_value(t, s3, Status.Ok)
	testing.expect_value(t, end(&k), Status.Ok)
	_, s4 := open(&k, .Load)
	testing.expect_value(t, s4, Status.Ok)
	testing.expect_value(t, end(&k), Status.Ok)
	d3, s5 := pass(&k, .Clear, gpu.Clear_Color{0, 0, 1, 1})
	testing.expect(t, s5 == .Ok && d3 == d1)
	testing.expect_value(t, native_counts(&f).descriptors_made - made, u64(1))
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	testing.expect_value(t, close(&k), Status.Ok)
	n := native_counts(&f)
	testing.expect_value(t, n.descriptors_made, n.descriptors_freed)
}

@(test)
test_gpu_interval_validity :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, _, ok := gpu_interval(&k)
	testing.expect(t, !ok, "interval while recording")
	testing.expect_value(t, commit(&k), Status.Ok)
	_, _, ok = gpu_interval(&k)
	testing.expect(t, !ok, "interval before the wait")
	testing.expect_value(t, wait(&k), Status.Ok)
	nan, inf := math.nan_f64(), math.inf_f64(1)
	spans := [?][2]f64{{1, 2}, {0, 2}, {2, 2}, {3, 2}, {nan, 2}, {1, nan}, {inf, 2}, {1, inf}, {-1, 2}, {1, -inf}}
	for sp, i in spans {
		k.gpu_start, k.gpu_end = sp[0], sp[1]
		a, b, iv_ok := gpu_interval(&k)
		testing.expectf(t, iv_ok == (i == 0), "span %d %v: ok=%v", i, sp, iv_ok)
		if iv_ok {testing.expect(t, a == 1 && b == 2)}
	}
	testing.expect_value(t, close(&k), Status.Ok)

	// A failed wait never yields an interval either.
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	inject(&f, {wait_error = true})
	testing.expect_value(t, wait(&k), Status.GPU_Error)
	k.gpu_start, k.gpu_end = 1, 2
	_, _, ok = gpu_interval(&k)
	testing.expect(t, !ok, "interval after a failed wait")
	testing.expect_value(t, close(&k), Status.Ok)
}

@(test)
test_clear_sync_success_and_failures :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)

	testing.expect_value(t, clear_sync(&f, &c, {4, 4}, gpu.Clear_Color{0, 0, 1, 1}), Status.Ok)
	k: Command
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	testing.expect_value(t, commit(&k), Status.Ok)
	testing.expect_value(t, wait(&k), Status.Ok)
	px, rs := take_bgra(&k)
	testing.expect_value(t, rs, Status.Ok)
	if len(px) == 64 {
		testing.expect_value(t, px[0], 255)
		testing.expect_value(t, px[2], 0)
	}
	delete(px)
	testing.expect_value(t, close(&k), Status.Ok)

	// A failure of each step leaves nothing pinned or leaked.
	inject(&f, {command = 1})
	testing.expect_value(t, clear_sync(&f, &c, {4, 4}, gpu.Clear_Color{}), Status.Unavailable)
	inject(&f, {encoder = 1})
	testing.expect_value(t, clear_sync(&f, &c, {4, 4}, gpu.Clear_Color{}), Status.Unavailable)
	inject(&f, {wait_error = true})
	testing.expect_value(t, clear_sync(&f, &c, {4, 4}, gpu.Clear_Color{}), Status.GPU_Error)
	inject(&f, {wait_pending = true})
	testing.expect_value(t, clear_sync(&f, &c, {4, 4}, gpu.Clear_Color{}), Status.Ok)
	inject(&f, {})
	testing.expect_value(t, clear_sync(&f, &c, {5, 4}, gpu.Clear_Color{}), Status.Bad_Input)
	n := native_counts(&f)
	testing.expect_value(t, n.commands_made, n.commands_released)
	testing.expect_value(t, n.encoders_opened, n.encoders_ended)
	testing.expect_value(t, n.descriptors_made, n.descriptors_freed)
	testing.expect_value(t, release_color(&c), Status.Ok) // not pinned by any failed attempt
}

@(test)
test_diagnostic_pass_unbound_and_released :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Ok)
	defer release_color(&c)
	k: Command
	d: Diagnostic_Pass
	_, st := diagnostic_pass(&d, &k)
	testing.expect_value(t, st, Status.Phase) // both unbound
	testing.expect_value(t, begin(&f, &k, &c, {4, 4}), Status.Ok)
	_, st = diagnostic_pass(&d, &k)
	testing.expect_value(t, st, Status.Phase) // unbound diagnostic
	testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, .BGRA), Status.Ok)
	desc, st2 := diagnostic_pass(&d, &k)
	testing.expect(t, st2 == .Ok && desc != nil)
	k2: Command
	_, st = diagnostic_pass(&d, &k2)
	testing.expect_value(t, st, Status.Phase) // unbound command, not an owner error
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	_, st = diagnostic_pass(&d, &k)
	testing.expect_value(t, st, Status.Phase) // released diagnostic is never followed
	testing.expect_value(t, discard(&k), Status.Ok)
	_, st = diagnostic_pass(&d, &k)
	testing.expect_value(t, st, Status.Phase)
}

@(test)
test_target_after_release_and_destroy :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t, &f) {return}
	c: Color
	testing.expect_value(t, make_color(&f, &c, {4, 4}, .Private), Status.Ok)
	testing.expect(t, target(&c) != nil)
	testing.expect_value(t, release_color(&c), Status.Ok)
	testing.expect_value(t, destroy(&f), Status.Ok)
	// The fixture is gone and the color was released: neither may be followed.
	testing.expect(t, target(&c) == nil)
	testing.expect_value(t, release_color(&c), Status.Ok)
}

@(test)
poll_keeps_submitted_command_until_completion :: proc(t: ^testing.T) {
	f: Fixture
	if !live_fixture(t,&f) {return}
	defer destroy(&f)
	c: Color
	testing.expect_value(t,make_color(&f,&c,{4,4},.Private),Status.Ok)
	defer release_color(&c)
	k: Command
	testing.expect_value(t,begin(&f,&k,&c,{4,4}),Status.Ok)
	testing.expect_value(t,poll(&k),Status.Phase)
	_, st := open(&k,.Clear,gpu.Clear_Color{})
	testing.expect_value(t,st,Status.Ok)
	testing.expect_value(t,end(&k),Status.Ok)
	testing.expect_value(t,stage_bgra(&k,{4,4}),Status.Ok)
	testing.expect_value(t,commit(&k),Status.Ok)
	waits := native_counts(&f).waits
	inject(&f,{wait_pending=true})
	testing.expect_value(t,poll(&k),Status.Pending)
	testing.expect_value(t,close(&k),Status.Phase)
	first := time.tick_now()
	for {
		st = poll(&k)
		if st != .Pending {break}
		if time.tick_since(first) > 5*time.Second {
			testing.expect(t,false,"GPU polling timed out")
			st = wait(&k)
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t,st,Status.Ok)
	testing.expect_value(t,native_counts(&f).waits,waits)
	testing.expect_value(t,poll(&k),Status.Phase)
	px, status := take_bgra(&k)
	defer delete(px)
	testing.expect_value(t,status,Status.Ok)
	testing.expect_value(t,len(px),64)
	testing.expect_value(t,close(&k),Status.Ok)
}

@(test)
test_destroy_retains_renderer_on_uncertain_drain :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	f: Fixture
	if !live_fixture(t, &f) {return}
	defer destroy(&f)
	defer metal.drain_fault_arm(.None) // runs before the destroy above
	prior := f.renderer.queue->commandBuffer()
	prior->commit()
	held := f.renderer
	held.state = .Draining
	gen := f.rec.gen
	released := metal.released_references()

	for fault in ([?]metal.Drain_Fault{.No_Fence, .Failed_Fence}) {
		metal.drain_fault_arm(fault)
		testing.expect_value(t, destroy(&f), Status.Pending)
		testing.expect(t, f.renderer == held, "the four handles stay owned and unchanged")
		testing.expect(t, f.rec.live && f.rec.gen == gen, "the same owner and generation stay for a retry")
		testing.expect_value(t, metal.released_references(), released)
		testing.expect(t, renderer(&f) == nil, "a draining renderer is not lent")
		c: Color
		testing.expect_value(t, make_color(&f, &c, {4, 4}, .Shared), Status.Pending)
		d: Diagnostic_Pass
		testing.expect_value(t, make_diagnostic_pass(&f, &d, {4, 4}, .BGRA), Status.Pending)
		drawn, _ := metal.encode_quads(&f.renderer, nil, nil, 8, 6, nil)
		testing.expect(t, !drawn, "a draining renderer does not draw")
		testing.expect(t, init(&f) != .Ok, "a retained fixture is not initialized again")
	}

	metal.drain_fault_arm(.None)
	testing.expect_value(t, destroy(&f), Status.Ok)
	testing.expect(t, f.renderer == gpu.Renderer{})
	testing.expect_value(t, metal.released_references(), released + 4)
	testing.expect_value(t, destroy(&f), Status.Ok)
	testing.expect_value(t, metal.released_references(), released + 4)
	testing.expect_value(t, init(&f), Status.Ok)
}
