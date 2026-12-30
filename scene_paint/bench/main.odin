#+build darwin
package main

// Warm-reuse benchmark of the scene painter. Reports draw CPU time (encode only, into a
// private render-target fixture frame; the fixture commits and waits outside the timed
// region) and end-to-end synchronous capture time, for unchanged scenes and for scenes
// whose first label changes every iteration, at 1x and 2x. Cold setup is timed separately.
//
//   odin build scene_paint/bench -o:speed -out:"$(bin/raven home)/scene-paint-bench"
//   odin build scene_paint/bench -o:speed -define:SCENE_PAINT_TEST_HOOKS=true -out:"$(bin/raven home)/scene-paint-bench-counted"
//   "$(bin/raven home)/scene-paint-bench" [--iters N] [--warmup N]
//
// The plain build measures speed (no instrumentation). The counted build additionally
// asserts the warm-path contract from the painter's event counters and exits nonzero on
// any violation. One `BENCH {json}` line per case, then `BENCH_DONE counted=<0|1>`.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import paint ".."
import metal "../../metal"
import ui "../../ui"
import window "../../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

BENCH_COUNTS :: #config(SCENE_PAINT_TEST_HOOKS, false)

LW :: 400.0
LH :: 240.0
QUADS :: 33
LABELS :: 8

Fixture :: struct {
	r:              metal.Renderer,
	target:         ^MTL.Texture,
	scale:          f64,
	pw, ph:         int,
	// Device identity recorded in every row (name and memory architecture), copied into fixed
	// storage so it needs no allocation.
	device_buf:     [160]u8,
	device_len:     int,
	device_unified: bool,
}

// Counted runs route every Odin allocation, including the painter's, through one tracking
// allocator so warm-path allocations are counted at the allocator, not by an instrument.
tracker: mem.Tracking_Allocator

record_device :: proc(fx: ^Fixture, name: string, unified: bool) {
	fx.device_len = copy(fx.device_buf[:], name)
	fx.device_unified = unified
}

// The name borrows the fixture's storage.
device_identity :: proc(fx: ^Fixture) -> (name: string, unified: bool) {
	return string(fx.device_buf[:fx.device_len]), fx.device_unified
}

// Setup fault seam, set by setup_test.odin or GEKKO_SETUP_FAULT. A normal run leaves it .None.
Setup_Fault :: enum {
	None,
	Descriptor, // the target texture descriptor is nil
	Target, // the target texture is nil
}

@(thread_local)
setup_fault: Setup_Fault
// Frames this thread started to encode, so a test can require that a failed setup drew nothing.
@(thread_local)
draw_calls: int

fixture_init :: proc(fx: ^Fixture, scale: f64) -> bool {
	if status, err := metal.renderer_init_checked(&fx.r); status != .Ready {
		fmt.eprintln("renderer:", err)
		delete(err)
		return false
	}
	{
		NS.scoped_autoreleasepool()
		record_device(fx, fx.r.device->name()->odinString(), bool(fx.r.device->hasUnifiedMemory()))
	}
	fx.scale = scale
	fx.pw, fx.ph = int(LW * scale), int(LH * scale)
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(fx.pw), NS.UInteger(fx.ph), false)
	if td == nil || setup_fault == .Descriptor {
		return false
	}
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	fx.target = nil if setup_fault == .Target else fx.r.device->newTextureWithDescriptor(td)
	return fx.target != nil
}

fixture_destroy :: proc(fx: ^Fixture) {
	metal.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	// Exiting here keeps the only handles until the process ends; returning would drop them.
	if !metal.renderer_destroy_checked(&fx.r) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
	if fx.target != nil {fx.target->release()}
}

build_scene :: proc(w: ^ui.Window) -> bool {
	ui.window_init(w)
	if ui.begin_frame(w, {0, 0, LW, LH}) != .None {return false}
	if ui.add_decoration(w, {0, 0, LW, LH}, .Ordinary, {0.1, 0.1, 0.2, 1}) != .None {return false}
	for i in 1 ..< QUADS {
		x := f32(i % 8) * 48
		y := f32(i / 8) * 40
		if ui.add_decoration(w, {x, y, 40, 32}, .Ordinary, {0.8, 0.3, 0.1, 0.4}) != .None {return false}
	}
	_, err := ui.commit_frame(w)
	return err == .None
}

make_labels :: proc(labels: []paint.Label) {
	for i in 0 ..< len(labels) {
		x := f64(i % 2) * 190 + 8
		y := f64(i / 2) * 50 + 30
		labels[i] = paint.Label {
			text     = "Hello 東京",
			size_pt  = 16,
			tint     = {1, 1, 1, 1},
			baseline = {x, y},
			clip     = {f32(x) - 4, f32(y) - 20, 180, 30},
		}
	}
}

us_since :: proc(t0: time.Tick) -> f64 {
	return time.duration_microseconds(time.tick_diff(t0, time.tick_now()))
}

draw_once :: proc(fx: ^Fixture, p: ^paint.Painter, s: paint.Scene) -> (us: f64, ok: bool) {
	NS.scoped_autoreleasepool()
	draw_calls += 1
	cmd := fx.r.queue->commandBuffer()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	if cmd == nil || rpd == nil {return 0, false}
	rpd->colorAttachments()->object(0)->setTexture(fx.target)
	f := window.Frame {
		renderer       = &fx.r,
		command_buffer = cmd,
		pass           = rpd,
		metrics        = {width = LW, height = LH, scale = fx.scale, pixel_w = fx.pw, pixel_h = fx.ph},
		sequence       = 1,
	}
	t0 := time.tick_now()
	err := paint.draw(p, f, s)
	us = us_since(t0)
	if err != .None {
		fmt.eprintln("draw error:", err)
		return us, false
	}
	cmd->commit()
	cmd->waitUntilCompleted()
	return us, cmd->status() == .Completed
}

capture_once :: proc(p: ^paint.Painter, s: paint.Scene) -> (us: f64, ok: bool) {
	draw_calls += 1
	t0 := time.tick_now()
	img, err := paint.capture(p, s)
	us = us_since(t0)
	paint.release(&img)
	if err != .None {
		fmt.eprintln("capture error:", err)
	}
	return us, err == .None
}

median_p95 :: proc(v: []f64) -> (med, p95: f64) {
	if len(v) == 0 {return 0, 0}
	slice.sort(v)
	return v[len(v) / 2], v[min(len(v) - 1, (len(v) * 95 + 99) / 100 - 1)]
}

machine :: proc() -> string {
	if m := os.get_env_alloc("BENCH_MACHINE", context.temp_allocator); len(m) > 0 {
		return m
	}
	return "unknown"
}

report :: proc(fx: ^Fixture, kind, change: string, scale: f64, iters: int, v: []f64, cold_us: f64) {
	med, p95 := median_p95(v)
	name, unified := device_identity(fx)
	fmt.printfln(
		`BENCH {{"machine":%q,"device":%q,"unified_memory":%t,"kind":%q,"scene":%q,"scale":%v,"width":%d,"height":%d,"quads":%d,"labels":%d,"iterations":%d,"median_us":%.2f,"p95_us":%.2f,"cold_first_us":%.2f}}`,
		machine(),
		name,
		unified,
		kind,
		change,
		scale,
		int(LW * scale),
		int(LH * scale),
		QUADS,
		LABELS,
		iters,
		med,
		p95,
		cold_us,
	)
}

failed: bool

// Allocator-level totals of the counted run (zero in the uninstrumented build).
alloc_totals :: proc() -> (allocs, frees: i64) {
	when BENCH_COUNTS {
		return tracker.total_allocation_count, tracker.total_free_count
	} else {
		return 0, 0
	}
}

expect_delta :: proc(what: string, got, want: i64) {
	if got != want {
		fmt.eprintfln("BENCH counted violation: %s = %d, want %d", what, got, want)
		failed = true
	}
}

expect_zero :: proc(what: string, n: int) {
	if n != 0 {
		fmt.eprintfln("BENCH counted violation: %s = %d", what, n)
		failed = true
	}
}

run_scale :: proc(scale: f64, iters, warmup: int, texts: []string) -> bool {
	w: ui.Window
	if !build_scene(&w) {return false}
	defer ui.window_close(&w)
	fx: Fixture
	// Registered on the empty owner: a failed setup still tears down a renderer that reached Ready.
	defer fixture_destroy(&fx)
	if !fixture_init(&fx, scale) {return false}

	labels: [LABELS]paint.Label
	make_labels(labels[:])
	gen := u64(0)
	scene :: proc(w: ^ui.Window, scale: f64, gen: ^u64, labels: []paint.Label) -> paint.Scene {
		gen^ += 1
		return {scene = w, generation = gen^, width = LW, height = LH, scale = scale, clear = {0, 0, 0, 1}, labels = labels}
	}

	// ---- draw ----
	dp: paint.Painter
	if paint.init(&dp, {max_quads = 64, max_labels = LABELS}) != .None {return false}
	defer paint.destroy(&dp)
	cold, ok := draw_once(&fx, &dp, scene(&w, scale, &gen, labels[:]))
	if !ok {return false}
	for _ in 0 ..< warmup {
		if _, ok = draw_once(&fx, &dp, scene(&w, scale, &gen, labels[:])); !ok {return false}
	}
	v := make([]f64, iters)
	defer delete(v)
	when BENCH_COUNTS {
		paint.hooks_reset()
	}
	a0, f0 := alloc_totals()
	for i in 0 ..< iters {
		v[i], ok = draw_once(&fx, &dp, scene(&w, scale, &gen, labels[:]))
		if !ok {return false}
	}
	a1, f1 := alloc_totals()
	_, _, _, _ = a0, f0, a1, f1
	when BENCH_COUNTS {
		// Unchanged warm draw: no allocation and no free through any Odin allocator.
		expect_delta("draw allocations", a1 - a0, 0)
		expect_delta("draw frees", f1 - f0, 0)
		c := paint.hooks_counts()
		expect_zero("draw Pipeline_New", c[.Pipeline_New])
		expect_zero("draw Pipeline_Free", c[.Pipeline_Free])
		expect_zero("draw Sprite_New", c[.Sprite_New])
		expect_zero("draw Wait", c[.Wait])
		expect_zero("draw Miss", c[.Miss])
		expect_zero("draw Output_New", c[.Output_New])
	}
	report(&fx, "draw", "unchanged", scale, iters, v, cold)

	for i in 0 ..< iters {
		labels[0].text = texts[i % len(texts)]
		v[i], ok = draw_once(&fx, &dp, scene(&w, scale, &gen, labels[:]))
		if !ok {return false}
	}
	report(&fx, "draw", "changing_label", scale, iters, v, cold)

	// ---- capture ----
	make_labels(labels[:])
	cp: paint.Painter
	if paint.init(&cp, {max_quads = 64, max_labels = LABELS}) != .None {return false}
	defer paint.destroy(&cp)
	cold, ok = capture_once(&cp, scene(&w, scale, &gen, labels[:]))
	if !ok {return false}
	for _ in 0 ..< warmup {
		if _, ok = capture_once(&cp, scene(&w, scale, &gen, labels[:])); !ok {return false}
	}
	when BENCH_COUNTS {
		paint.hooks_reset()
	}
	ca0, cf0 := alloc_totals()
	for i in 0 ..< iters {
		v[i], ok = capture_once(&cp, scene(&w, scale, &gen, labels[:]))
		if !ok {return false}
	}
	ca1, cf1 := alloc_totals()
	_, _, _, _ = ca0, cf0, ca1, cf1
	when BENCH_COUNTS {
		// Unchanged warm capture: exactly one owned pixel slice per call, each released.
		expect_delta("capture allocations", ca1 - ca0, i64(iters))
		expect_delta("capture frees", cf1 - cf0, i64(iters))
		cc := paint.hooks_counts()
		if cc[.Output_New] != iters {
			fmt.eprintfln("BENCH counted violation: capture Output_New = %d, want %d", cc[.Output_New], iters)
			failed = true
		}
		expect_zero("capture Pipeline_New", cc[.Pipeline_New])
		expect_zero("capture Pipeline_Free", cc[.Pipeline_Free])
		expect_zero("capture Renderer_New", cc[.Renderer_New])
		expect_zero("capture Sprite_New", cc[.Sprite_New])
		expect_zero("capture Target_New", cc[.Target_New])
		expect_zero("capture Buffer_New", cc[.Buffer_New])
		if cc[.Wait] != iters {
			fmt.eprintfln("BENCH counted violation: capture Wait = %d, want %d", cc[.Wait], iters)
			failed = true
		}
	}
	report(&fx, "capture", "unchanged", scale, iters, v, cold)

	for i in 0 ..< iters {
		labels[0].text = texts[i % len(texts)]
		v[i], ok = capture_once(&cp, scene(&w, scale, &gen, labels[:]))
		if !ok {return false}
	}
	report(&fx, "capture", "changing_label", scale, iters, v, cold)
	return true
}

main :: proc() {
	iters, warmup := 100, 20
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--iters":
			i += 1
			if i < len(args) {iters, _ = strconv.parse_int(args[i])}
		case "--warmup":
			i += 1
			if i < len(args) {warmup, _ = strconv.parse_int(args[i])}
		case:
			fmt.eprintln("BENCH: unknown argument", args[i])
			os.exit(2)
		}
	}
	if iters < 1 || warmup < 0 {
		os.exit(2)
	}
	switch os.get_env("GEKKO_SETUP_FAULT", context.temp_allocator) {
	case "descriptor":
		setup_fault = .Descriptor
	case "target":
		setup_fault = .Target
	}
	when BENCH_COUNTS {
		mem.tracking_allocator_init(&tracker, context.allocator)
		context.allocator = mem.tracking_allocator(&tracker)
	}
	ok := run_all(iters, warmup)
	code := 0 if ok && !failed else 1
	when BENCH_COUNTS {
		// Standalone executable accounting: nothing may leak and nothing may be freed badly.
		if len(tracker.allocation_map) != 0 || len(tracker.bad_free_array) != 0 {
			fmt.eprintfln(
				"BENCH counted violation: %d leaked allocations, %d bad frees",
				len(tracker.allocation_map),
				len(tracker.bad_free_array),
			)
			code = 1
		}
		mem.tracking_allocator_destroy(&tracker)
	}
	if code == 0 {
		fmt.printfln("BENCH_DONE counted=%d", 1 if BENCH_COUNTS else 0)
	}
	os.exit(code)
}

run_all :: proc(iters, warmup: int) -> bool {
	// Distinct changing texts, fixed bytes for the whole run.
	texts := make([]string, 16)
	for i in 0 ..< len(texts) {
		texts[i] = fmt.aprintf("Changing %d 東", i)
	}
	defer {
		for t in texts {delete(t)}
		delete(texts)
	}
	for scale in ([2]f64{1, 2}) {
		if !run_scale(scale, iters, warmup, texts) {
			fmt.eprintln("BENCH: setup or frame failure at scale", scale)
			return false
		}
	}
	return true
}
