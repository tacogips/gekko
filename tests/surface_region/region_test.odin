#+build darwin
#+test
package surface_region_tests

import "base:intrinsics"
import "core:mem"
import "core:testing"
import "core:time"
import gpu "../../gpu"
import "../../gputest"
import "../../surface"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// A drawn source for the expectation: where it lies and its first device pixel.
Layer :: struct {
	bounds: gpu.Rect,
	clips:  []gpu.Rect,
	first:  [2]int, // hand-derived in each test
	size:   [2]int,
	tag:    int,
}

expect_layers :: proc(t: ^testing.T, label: string, px: []u8, size: [2]int, logical: [2]f64, layers: []Layer) {
	wrong := 0
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			want := BACK
			for l in layers {
				clipped := false
				for c in l.clips {clipped ||= inside(c, logical, size, x, y)}
				if clipped && inside(l.bounds, logical, size, x, y) {
					want = texel(min(x - l.first.x, l.size.x - 1), min(y - l.first.y, l.size.y - 1), l.tag)
				}
			}
			got := at(px, size.x, x, y)
			if got != want {
				if wrong == 0 {testing.expectf(t, false, "%s: pixel (%d,%d) got %v want %v", label, x, y, got, want)}
				wrong += 1
			}
		}
	}
	testing.expectf(t, wrong == 0, "%s: %d wrong pixels", label, wrong)
}

// One frame of sharp layers through production, compared at every pixel.
draw_layers :: proc(t: ^testing.T, r: ^Rig, label: string, size: [2]int, logical: [2]f64, layers: []Layer) {
	NS.scoped_autoreleasepool()
	targets: [2]surface.Target
	defer for &target in targets {surface.release(&target)}
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	f: Frame
	defer frame_finish(t, &f)
	if !frame_begin(t, r, &f, size, logical) {return}
	for l, i in layers {
		if !source_make(t, r, &targets[i], l.size, l.tag) {return}
		err := surface.composite_region(&r.comp, &targets[i], f.open, {l.bounds, l.clips}, box.block)
		testing.expect_value(t, err, surface.Error.None)
	}
	if !frame_commit(t, &f) {return}
	px := frame_collect(t, &f)
	defer delete(px)
	if len(px) == 0 {return}
	mailbox_wait(t, &box, u32(len(layers)))
	expect_layers(t, label, px, size, logical, layers)
}

@(test)
position_and_clips :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	one := gpu.Rect{0, 0, 40, 30}
	// 2x: point (5, 4) is pixel (10, 8); 12 x 9 points are 24 x 18 pixels.
	whole := Layer{{5, 4, 12, 9}, {{5, 4, 12, 9}}, {10, 8}, {24, 18}, 1}
	draw_layers(t, &r, "whole", {80, 60}, {40, 30}, {whole})
	clips := whole
	clips.clips = {{5, 4, 3, 9}, {10, 6, 4, 2.25}, {14, 12, 100, 100}, {38, 28, 1, 1}}
	draw_layers(t, &r, "clips", {80, 60}, {40, 30}, {clips})
	// Partly left of and above the target: the source keeps its origin.
	draw_layers(t, &r, "outside", {80, 60}, {40, 30}, {{{-3, -2, 12, 9}, {one}, {-6, -4}, {24, 18}, 1}})
}

@(test)
overlapping_sources :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	full := []gpu.Rect{{0, 0, 40, 30}}
	below := Layer{{2, 2, 20, 16}, full, {4, 4}, {40, 32}, 1}
	above := Layer{{10, 8, 20, 16}, full, {20, 16}, {40, 32}, 2}
	draw_layers(t, &r, "below then above", {80, 60}, {40, 30}, {below, above})
	draw_layers(t, &r, "above then below", {80, 60}, {40, 30}, {above, below})
}

@(test)
fractional_scale_stays_sharp :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	full := []gpu.Rect{{0, 0, 40, 30}}
	// 1.5x: 7 points are 10.5 pixels. The left edge 3.3 is 4.95 -> pixel 5 and the right one
	// 15.45 -> pixel 15; from 3 the edges are 4.5 -> 4 and 15 -> 15. 5 points are 7.5 pixels.
	for source in ([?][2]int{{10, 7}, {11, 8}}) {
		draw_layers(t, &r, "ten wide", {60, 45}, {40, 30}, {{{3.3, 2, 7, 5}, full, {5, 3}, source, 1}})
		draw_layers(t, &r, "eleven wide", {60, 45}, {40, 30}, {{{3, 2, 7, 5}, full, {4, 3}, source, 1}})
	}
}

@(test)
scaled_source_is_filtered :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	NS.scoped_autoreleasepool()
	target: surface.Target
	defer surface.release(&target)
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	// 16 x 12 texels on 8 x 6 pixels: each pixel is the mean of a 2 x 2 block. On 32 x 24: the
	// weights are quarters. The oracle interpolates in f64 with clamped neighbors.
	for extent in ([?][2]int{{8, 6}, {32, 24}}) {
		f: Frame
		defer frame_finish(t, &f)
		if !source_make(t, &r, &target, {16, 12}, 1) || !frame_begin(t, &r, &f, {40, 30}, {40, 30}) {return}
		bounds := gpu.Rect{3, 2, f64(extent.x), f64(extent.y)}
		err := surface.composite_region(&r.comp, &target, f.open, {bounds, {{0, 0, 40, 30}}}, box.block)
		testing.expect_value(t, err, surface.Error.None)
		if !frame_commit(t, &f) {return}
		px := frame_collect(t, &f)
		defer delete(px)
		if len(px) == 0 {return}
		worst := f64(0)
		for y in 0 ..< 30 {
			for x in 0 ..< 40 {
				got := at(px, 40, x, y)
				if x < 3 || y < 2 || x >= 3 + extent.x || y >= 2 + extent.y {
					testing.expect_value(t, got, BACK)
					continue
				}
				u := (f64(x - 3) + 0.5) * 16 / f64(extent.x) - 0.5
				v := (f64(y - 2) + 0.5) * 12 / f64(extent.y) - 0.5
				want := bilinear(u, v, {16, 12}, 1)
				for ch in 0 ..< 4 {worst = max(worst, abs(f64(got[ch]) - want[ch]))}
			}
		}
		testing.expectf(t, worst <= 1, "filtered %v: worst difference %v levels", extent, worst)
	}
	mailbox_wait(t, &box, 2)
}

bilinear :: proc(u, v: f64, size: [2]int, tag: int) -> (out: [4]f64) {
	x0, y0 := int(u + 1) - 1, int(v + 1) - 1 // floor for u, v > -1
	fx, fy := u - f64(x0), v - f64(y0)
	for j in 0 ..< 2 {
		for i in 0 ..< 2 {
			p := texel(clamp(x0 + i, 0, size.x - 1), clamp(y0 + j, 0, size.y - 1), tag)
			w := (fx if i == 1 else 1 - fx) * (fy if j == 1 else 1 - fy)
			for ch in 0 ..< 4 {out[ch] += w * f64(p[ch])}
		}
	}
	return
}

@(test)
late_completion_reports_once :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	NS.scoped_autoreleasepool()
	target: surface.Target
	defer surface.release(&target)
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	renderer := gputest.renderer(&r.fixture)
	event := renderer.device->newSharedEvent()
	if !testing.expect(t, event != nil) {return}
	defer event->release()
	blocker := renderer.queue->commandBuffer()
	if !testing.expect(t, blocker != nil) {return}
	blocker->encodeWaitForEvent(event, 1)
	blocker->commit()
	f: Frame
	defer frame_finish(t, &f)
	defer {
		event->setSignaledValue(1)
		blocker->waitUntilCompleted()
	}
	if !source_make(t, &r, &target, {8, 8}, 1) || !frame_begin(t, &r, &f, {16, 16}, {16, 16}) {return}
	layer := Layer{{4, 4, 8, 8}, {{0, 0, 16, 16}}, {4, 4}, {8, 8}, 1}
	testing.expect_value(t, surface.composite_region(&r.comp, &target, f.open, {layer.bounds, layer.clips}, box.block), surface.Error.None)
	if !frame_commit(t, &f) {return}
	time.sleep(20 * time.Millisecond)
	testing.expect_value(t, intrinsics.atomic_load(&box.calls), u32(0))
	testing.expect_value(t, gputest.poll(&f.cmd), gputest.Status.Pending)
	event->setSignaledValue(1)
	px := frame_collect(t, &f)
	defer delete(px)
	if len(px) == 0 {return}
	mailbox_wait(t, &box, 1)
	expect_layers(t, "late", px, {16, 16}, {16, 16}, {layer})
}

@(test)
abandoned_frame_stays_silent :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	target: surface.Target
	defer surface.release(&target)
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	{
		NS.scoped_autoreleasepool()
		f: Frame
		defer frame_finish(t, &f)
		if !source_make(t, &r, &target, {8, 8}, 1) || !frame_begin(t, &r, &f, {16, 16}, {16, 16}) {return}
		for _ in 0 ..< 2 {
			err := surface.composite_region(&r.comp, &target, f.open, {{4, 4, 8, 8}, {{0, 0, 16, 16}}}, box.block)
			testing.expect_value(t, err, surface.Error.None)
		}
	}
	start := time.tick_now()
	for surface.hooks_disposed() < 2 && time.tick_since(start) < 2 * time.Second {time.sleep(time.Millisecond)}
	testing.expect_value(t, surface.hooks_disposed(), 2)
	testing.expect(t, intrinsics.atomic_load(&box.calls) == 0, "an abandoned frame reported completion")
	// Reuse the same source in a submitted frame once disposal is reported.
	NS.scoped_autoreleasepool()
	f: Frame
	defer frame_finish(t, &f)
	if !frame_begin(t, &r, &f, {16, 16}, {16, 16}) {return}
	layer := Layer{{4, 4, 8, 8}, {{0, 0, 16, 16}}, {4, 4}, {8, 8}, 1}
	testing.expect_value(t, surface.composite_region(&r.comp, &target, f.open, {layer.bounds, layer.clips}, box.block), surface.Error.None)
	if !frame_commit(t, &f) {return}
	px := frame_collect(t, &f)
	defer delete(px)
	if len(px) == 0 {return}
	mailbox_wait(t, &box, 1)
	expect_layers(t, "after an abandoned frame", px, {16, 16}, {16, 16}, {layer})
}

@(test)
quads_cover_the_same_pixels :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	NS.scoped_autoreleasepool()
	target: surface.Target
	defer surface.release(&target)
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	f: Frame
	defer frame_finish(t, &f)
	if !source_make(t, &r, &target, {13, 9}, 1) || !frame_begin(t, &r, &f, {61, 47}, {40, 30}) {return}
	bounds := gpu.Rect{3.37, 5.21, 8.1, 5.9}
	clip := gpu.Rect{4.9, 5.7, 30, 4.13}
	testing.expect_value(t, surface.composite_region(&r.comp, &target, f.open, {bounds, {clip}}, box.block), surface.Error.None)
	// The first quad must hide every region pixel. The second one is painted only when the
	// region gave the whole target back.
	corner := gpu.Rect{36, 26, 4, 4}
	quads := [2]gpu.Quad{{bounds, clip, {1, 1, 1, 1}}, {corner, corner, {1, 1, 1, 1}}}
	gpu.emit_quads(gputest.renderer(&r.fixture), f.open.encoder, f.open.logical, f.size, quads[:], nil)
	if !frame_commit(t, &f) {return}
	px := frame_collect(t, &f)
	defer delete(px)
	if len(px) == 0 {return}
	wrong := 0
	for y in 0 ..< f.size.y {
		for x in 0 ..< f.size.x {
			white := inside(bounds, f.open.logical, f.size, x, y) && inside(clip, f.open.logical, f.size, x, y)
			white ||= inside(corner, f.open.logical, f.size, x, y)
			want := [4]u8{255, 255, 255, 255} if white else BACK
			if at(px, f.size.x, x, y) != want {wrong += 1}
		}
	}
	testing.expectf(t, wrong == 0, "quads and region disagree at %d pixels", wrong)
	mailbox_wait(t, &box, 1)
}

@(test)
repeated_frames_allocate_nothing :: proc(t: ^testing.T) {
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	NS.scoped_autoreleasepool()
	target: surface.Target
	defer surface.release(&target)
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	if !source_make(t, &r, &target, {8, 8}, 1) {return}
	made := surface.hooks_counts()
	for i in 0 ..< 5 {
		f: Frame
		defer frame_finish(t, &f)
		if !frame_begin(t, &r, &f, {16, 16}, {16, 16}) {return}
		{
			// Any Odin allocation inside the call panics.
			context.allocator = mem.panic_allocator()
			context.temp_allocator = mem.panic_allocator()
			for _ in 0 ..< 3 {
				err := surface.composite_region(&r.comp, &target, f.open, {{4, 4, 8, 8}, {{0, 0, 16, 16}}}, box.block)
				if err != .None {testing.expect_value(t, err, surface.Error.None)}
			}
		}
		// A valid clip entirely outside the target still attaches the completion.
		err := surface.composite_region(&r.comp, &target, f.open, {{4, 4, 8, 8}, {{20, 20, 4, 4}}}, box.block)
		testing.expect_value(t, err, surface.Error.None)
		if !frame_commit(t, &f) {return}
		delete(frame_collect(t, &f))
		mailbox_wait(t, &box, u32(4 * (i + 1)))
	}
	now := surface.hooks_counts()
	testing.expect_value(t, now[.Pipeline_New] - made[.Pipeline_New], 1)
	testing.expect_value(t, now[.Texture_New] - made[.Texture_New], 0)
	testing.expect_value(t, now[.Region_Draw], 15)
}

@(test)
refusals_encode_nothing :: proc(t: ^testing.T) {
	r, other: Rig
	if !rig_init(t, &r) {return}
	defer rig_destroy(t, &r)
	if !rig_init(t, &other) {return}
	defer rig_destroy(t, &other)
	NS.scoped_autoreleasepool()
	target, stranger, empty, painted: surface.Target
	defer {surface.release(&target); surface.release(&stranger); surface.release(&painted)}
	box: Mailbox
	if !mailbox_init(t, &box) {return}
	defer box.block->release()
	f: Frame
	defer frame_finish(t, &f)
	if !source_make(t, &r, &target, {8, 8}, 1) || !source_make(t, &other, &stranger, {8, 8}, 1) ||
	   !source_make(t, &r, &painted, {8, 8}, 1) || !frame_begin(t, &r, &f, {16, 16}, {16, 16}) {return}
	good := surface.Region{{4, 4, 8, 8}, {{0, 0, 16, 16}}}
	nan, inf := transmute(f64)u64(0x7ff8000000000000), transmute(f64)u64(0x7ff0000000000000)

	check :: proc(t: ^testing.T, r: ^Rig, target: ^surface.Target, frame: surface.Open_Frame, region: surface.Region, done: ^NS.Block, want: surface.Error, loc := #caller_location) {
		testing.expect_value(t, surface.composite_region(&r.comp, target, frame, region, done), want, loc)
	}
	// Missing arguments.
	check(t, &r, nil, f.open, good, box.block, .Invalid_Argument)
	check(t, &r, &target, f.open, good, nil, .Invalid_Argument)
	for i in 0 ..< 3 {
		o := f.open
		switch i {
		case 0: o.command = nil
		case 1: o.encoder = nil
		case 2: o.target = nil
		}
		check(t, &r, &target, o, good, box.block, .Invalid_Argument)
	}
	testing.expect_value(t, surface.composite_region(nil, &target, f.open, good, box.block), surface.Error.Invalid_Argument)
	uninitialized: surface.Compositor
	testing.expect_value(t, surface.composite_region(&uninitialized, &target, f.open, good, box.block), surface.Error.Invalid_Use)
	// Clips: none, too many, empty, negative, non-finite.
	check(t, &r, &target, f.open, {good.bounds, nil}, box.block, .Invalid_Argument)
	many: [surface.MAX_REGION_CLIPS + 1]gpu.Rect
	for &c in many {c = {0, 0, 16, 16}}
	check(t, &r, &target, f.open, {good.bounds, many[:]}, box.block, .Invalid_Argument)
	bad := [?]gpu.Rect{{0, 0, 0, 4}, {0, 0, 4, 0}, {0, 0, -1, 4}, {nan, 0, 4, 4}, {0, inf, 4, 4}, {0, 0, inf, 4}, {0, 0, 4, nan}, {1e308, 0, 1e308, 4}}
	for c in bad {
		check(t, &r, &target, f.open, {good.bounds, {{0, 0, 16, 16}, c}}, box.block, .Invalid_Argument)
		check(t, &r, &target, f.open, {c, good.clips}, box.block, .Invalid_Argument)
	}
	check(t, &r, &target, f.open, {{0, 0, 1e9, 4}, good.clips}, box.block, .Invalid_Argument)
	for l in ([?][2]f64{{0, 16}, {16, -1}, {nan, 16}, {16, inf}}) {
		o := f.open
		o.logical = l
		check(t, &r, &target, o, good, box.block, .Invalid_Argument)
	}
	// Sources: empty, of another compositor, being painted, prepared but not committed.
	check(t, &r, &empty, f.open, good, box.block, .Invalid_Use)
	check(t, &r, &stranger, f.open, good, box.block, .Incompatible)
	p: surface.Producer
	defer surface.discard(&p)
	_, _, err := surface.begin(&r.comp, &painted, {}, &p)
	testing.expect_value(t, err, surface.Error.None)
	check(t, &r, &painted, f.open, good, box.block, .Invalid_Use)
	pbox: Mailbox
	if !mailbox_init(t, &pbox) {return}
	defer pbox.block->release()
	producer_cmd, end_err := surface.end_attach(&p, pbox.block)
	if !testing.expect_value(t, end_err, surface.Error.None) {return}
	check(t, &r, &painted, f.open, good, box.block, .Invalid_Use)
	surface.commit(&p)
	producer_cmd->waitUntilCompleted()
	mailbox_wait(t, &pbox, 1)
	testing.expect_value(t, painted.writers, 0)
	_, _, err = surface.begin(&r.comp, &painted, {}, &p)
	testing.expect_value(t, err, surface.Error.None)
	surface.discard(&p)
	testing.expect_value(t, painted.writers, 0)
	_, _, err = surface.begin(&r.comp, &painted, {}, &p)
	testing.expect_value(t, err, surface.Error.None)
	surface.hooks_arm(.Attach)
	_, err = surface.end_attach(&p, pbox.block)
	testing.expect_value(t, err, surface.Error.Encoding)
	testing.expect_value(t, painted.writers, 0)
	// Destinations: another renderer's command, a wrong format, the source itself, a view of it.
	g: Frame
	defer frame_finish(t, &g)
	if !frame_begin(t, &other, &g, {16, 16}, {16, 16}) {return}
	check(t, &r, &target, g.open, good, box.block, .Incompatible)
	device := gputest.renderer(&r.fixture).device
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 16, 16, false)
	if !testing.expect(t, td != nil) {return}
	td->setUsage({.RenderTarget})
	rgba := device->newTextureWithDescriptor(td)
	if !testing.expect(t, rgba != nil) {return}
	defer rgba->release()
	view := target.tex->newTextureViewWithPixelFormat(.BGRA8Unorm)
	if !testing.expect(t, view != nil) {return}
	defer view->release()
	for dest in ([?]^gpu.Target{rgba, target.tex, view}) {
		o := f.open
		o.target = dest
		check(t, &r, &target, o, good, box.block, .Incompatible)
	}
	unretained := gputest.renderer(&r.fixture).queue->commandBufferWithUnretainedReferences()
	submitted := gputest.renderer(&r.fixture).queue->commandBuffer()
	if !testing.expect(t, unretained != nil && submitted != nil) {return}
	submitted->commit()
	submitted->waitUntilCompleted()
	for command in ([?]^gpu.Command{unretained, submitted}) {
		o := f.open
		o.command = command
		check(t, &r, &target, o, good, box.block, .Incompatible)
	}
	// Native failures: no pipeline, no completion handler.
	surface.hooks_arm(.Pipeline)
	check(t, &r, &target, f.open, good, box.block, .Compilation)
	surface.hooks_arm(.Attach)
	check(t, &r, &target, f.open, good, box.block, .Encoding)

	counts := surface.hooks_counts()
	testing.expect_value(t, counts[.Region_Attach], 0)
	testing.expect_value(t, counts[.Region_Draw], 0)
	if !frame_commit(t, &f) {return}
	px := frame_collect(t, &f)
	defer delete(px)
	if len(px) == 0 {return}
	expect_layers(t, "refused", px, {16, 16}, {16, 16}, nil)
	testing.expect_value(t, intrinsics.atomic_load(&box.calls), u32(0))
	// The compositor still works after every refusal.
	draw_layers(t, &r, "after refusals", {16, 16}, {16, 16}, {{{4, 4, 8, 8}, {{0, 0, 16, 16}}, {4, 4}, {8, 8}, 1}})
}
