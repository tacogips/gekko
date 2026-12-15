#+build darwin
#+test
package gekko_scene_paint

// Failing-allocator sweeps and native fault injection. The painter allocator fails its
// n-th allocation for n = 1, 2, ... until the operation succeeds, for init, cache misses,
// text work and output allocation, through both sinks. Every failure must return
// Allocation, publish nothing, return zero Pixels, leave the previous cache intact (warm) or
// the painter unbound (cold), and the eventual success must produce the reference bytes.

import "core:mem"
import "core:testing"
import ui "../ui"

SWEEP_LIMIT :: 400

two_labels :: proc() -> [2]Label {
	return {lbl("Hi"), lbl("東京", 6)}
}

@(test)
alloc_sweep_init :: proc(t: ^testing.T) {
	cfg := Config {
		max_quads  = 4,
		max_labels = 4,
	}
	reached := false
	for n in 1 ..= 4 {
		fa := Fail_Alloc {
			fail_at = n,
		}
		p: Painter
		e := init(&p, cfg, fail_alloc(&fa))
		if e == .None {
			reached = true
			testing.expect(t, n > 1, "the first allocation is the backing block and must fail at n = 1")
			testing.expect_value(t, fa.failed, 0)
			destroy(&p)
			break
		}
		testing.expect_value(t, e, Error.Allocation)
		testing.expect(t, p.state == nil, "failed init leaves zero state")
		testing.expect_value(t, fa.failed, 1)
	}
	testing.expect(t, reached, "init eventually succeeds")
}

@(test)
alloc_sweep_capture_cold_and_warm :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	first_labels := two_labels()
	next_labels := [?]Label{lbl("Zz"), lbl("Hi", 4)}
	s1 := mk_scene(&w, 1, first_labels[:])
	s2 := mk_scene(&w, 2, next_labels[:])
	ref1, ok1 := reference_image(t, s1)
	if !ok1 {return}
	defer image_destroy(&ref1)
	ref2, ok2 := reference_image(t, s2)
	if !ok2 {return}
	defer image_destroy(&ref2)

	fa: Fail_Alloc
	p: Painter
	if !init_ok(t, &p, 16, 4, fail_alloc(&fa)) {return}
	defer destroy(&p)
	st := st_of(&p)

	// Cold: every failure leaves the painter unbound and unpublished.
	reached := false
	for n in 1 ..= SWEEP_LIMIT {
		fa.count, fa.failed, fa.fail_at = 0, 0, n
		px, e := capture(&p, s1)
		if e == .None {
			testing.expect_value(t, fa.failed, 0)
			testing.expect(t, image_equal(image_of(px), ref1), "cold success equals the reference")
			release(&px)
			reached = true
			break
		}
		testing.expectf(t, e == .Allocation, "cold n=%d: %v", n, e)
		testing.expectf(t, fa.failed == 1, "cold n=%d: failures %d", n, fa.failed)
		testing.expect(t, px.data == nil && px.width == 0, "zero Pixels on failure")
		testing.expectf(t, st.mode == .Unbound && st.generation == 0 && st.active_n == 0 && st.target == nil && st.buffer == nil, "cold n=%d: published state after failure", n)
		if !testing.expect(t, n < SWEEP_LIMIT, "sweep bound") {return}
	}
	if !testing.expect(t, reached, "cold capture eventually succeeds") {return}
	testing.expect_value(t, st.generation, u64(1))
	testing.expect_value(t, st.active_n, 2)
	first_key := string(st.slots[st.active[0]].key.text)

	// Warm: a changed label set misses; failures keep the previous cache and generation.
	reached = false
	for n in 1 ..= SWEEP_LIMIT {
		fa.count, fa.failed, fa.fail_at = 0, 0, n
		px, e := capture(&p, s2)
		if e == .None {
			testing.expect(t, image_equal(image_of(px), ref2), "warm success equals the reference")
			release(&px)
			reached = true
			break
		}
		testing.expectf(t, e == .Allocation, "warm n=%d: %v", n, e)
		testing.expect(t, px.data == nil, "zero Pixels on failure")
		testing.expectf(t, st.mode == .Capture && st.generation == 1 && st.active_n == 2 && st.staged_n == 0, "warm n=%d: publication changed", n)
		testing.expectf(t, string(st.slots[st.active[0]].key.text) == first_key, "warm n=%d: cache changed", n)
		if !testing.expect(t, n < SWEEP_LIMIT, "sweep bound") {return}
	}
	testing.expect(t, reached, "warm capture eventually succeeds")
	testing.expect_value(t, st.generation, u64(2))
	fa.fail_at = 0
	if HOOKS {
		testing.expect_value(t, cnt(.Sprite_New) >= cnt(.Sprite_Free), true)
	}
}

@(test)
alloc_sweep_draw_cold_and_warm :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	first_labels := two_labels()
	next_labels := [?]Label{lbl("Zz"), lbl("Hi", 4)}
	s1 := mk_scene(&w, 1, first_labels[:])
	s2 := mk_scene(&w, 2, next_labels[:])
	ref1, ok1 := reference_image(t, s1)
	if !ok1 {return}
	defer image_destroy(&ref1)
	ref2, ok2 := reference_image(t, s2)
	if !ok2 {return}
	defer image_destroy(&ref2)

	fa: Fail_Alloc
	p: Painter
	if !init_ok(t, &p, 16, 4, fail_alloc(&fa)) {return}
	defer destroy(&p)
	st := st_of(&p)

	reached := false
	for n in 1 ..= SWEEP_LIMIT {
		fa.count, fa.failed, fa.fail_at = 0, 0, n
		img, e := draw_once(t, &fx, &p, s1)
		if e == .None {
			testing.expect(t, image_equal(img, ref1), "cold draw success equals the reference")
			image_destroy(&img)
			reached = true
			break
		}
		testing.expectf(t, e == .Allocation, "cold draw n=%d: %v", n, e)
		testing.expectf(t, st.mode == .Unbound && st.generation == 0 && st.active_n == 0, "cold draw n=%d: state after failure", n)
		if !testing.expect(t, n < SWEEP_LIMIT, "sweep bound") {return}
	}
	if !testing.expect(t, reached, "cold draw eventually succeeds") {return}
	testing.expect_value(t, st.mode, Mode.Draw)
	first_key := string(st.slots[st.active[0]].key.text)

	reached = false
	for n in 1 ..= SWEEP_LIMIT {
		fa.count, fa.failed, fa.fail_at = 0, 0, n
		img, e := draw_once(t, &fx, &p, s2)
		if e == .None {
			testing.expect(t, image_equal(img, ref2), "warm draw success equals the reference")
			image_destroy(&img)
			reached = true
			break
		}
		testing.expectf(t, e == .Allocation, "warm draw n=%d: %v", n, e)
		testing.expectf(t, st.mode == .Draw && st.generation == 1 && st.active_n == 2 && st.staged_n == 0, "warm draw n=%d: publication changed", n)
		testing.expectf(t, string(st.slots[st.active[0]].key.text) == first_key, "warm draw n=%d: cache changed", n)
		if !testing.expect(t, n < SWEEP_LIMIT, "sweep bound") {return}
	}
	testing.expect(t, reached, "warm draw eventually succeeds")
	fa.fail_at = 0
}

when SCENE_PAINT_TEST_HOOKS {
	// Warm native faults at every site that can occur after binding: nothing is published,
	// the previous cache survives, a retry succeeds and every counter balances at destroy.
	@(test)
	fault_sites_warm_capture :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		st := st_of(&p)
		hi := [?]Label{lbl("Hi")}
		zz := [?]Label{lbl("Zz")}
		base, ok := lc_copy(t, &p, mk_scene(&w, 1, hi[:]))
		if !ok {return}
		defer image_destroy(&base)

		Case :: struct {
			site:  Site,
			grow:  bool, // needs a larger extent so the site is reached
			fresh: bool, // needs a new label so the site is reached
			want:  Error,
		}
		cases := [?]Case {
			{.Command, false, false, .Metal},
			{.Encode, false, false, .Metal},
			{.Blit, false, false, .Metal},
			{.Completion, false, false, .GPU},
			{.Upload, false, true, .Metal},
			{.Target, true, false, .Metal},
			{.Buffer, true, false, .Metal},
		}
		for c in cases {
			labels := hi[:]
			if c.fresh {
				labels = zz[:]
			}
			scale, lw, lh := 1.0, 16.0, 12.0
			if c.grow {
				lw, lh = 64, 48
			}
			if c.site == .Buffer {
				// The staging buffer only grows and the Target case already grew it to 64x48,
				// so the Buffer site is reached only by a strictly larger extent.
				lw, lh = 128, 96
			}
			arm(c.site)
			px, e := capture(&p, mk_scene(&w, 2, labels, scale, lw, lh))
			// An armed site that was never reached would leak into later tests.
			testing.expectf(t, hooks_armed() == .None, "site %v: fault was never reached", c.site)
			hooks_arm(.None)
			testing.expectf(t, e == c.want, "site %v: %v", c.site, e)
			testing.expectf(t, px.data == nil, "site %v: stale output", c.site)
			release(&px)
			testing.expectf(t, st.generation == 1 && st.pixel_w == 16 && st.pixel_h == 12 && st.active_n == 1 && st.mode == .Capture && st.staged_n == 0, "site %v: publication changed", c.site)
			testing.expectf(t, string(st.slots[st.active[0]].key.text) == "Hi", "site %v: cache changed", c.site)
			// Retry of the same request succeeds.
			px, e = capture(&p, mk_scene(&w, 2, labels, scale, lw, lh))
			testing.expectf(t, e == .None, "site %v retry: %v", c.site, e)
			release(&px)
			// Return to the baseline scene for the next case.
			back, bok := lc_copy(t, &p, mk_scene(&w, 2, hi[:]))
			if !bok {return}
			testing.expect(t, image_equal(base, back), "baseline bytes recovered")
			image_destroy(&back)
			// Reset the published generation expectation for the next case.
			st.generation = 1
		}
		destroy(&p)
		testing.expect_value(t, cnt(.Pipeline_New), cnt(.Pipeline_Free))
		testing.expect_value(t, cnt(.Renderer_New), cnt(.Renderer_Free))
		testing.expect_value(t, cnt(.Target_New), cnt(.Target_Free))
		testing.expect_value(t, cnt(.Buffer_New), cnt(.Buffer_Free))
		testing.expect_value(t, cnt(.Sprite_New), cnt(.Sprite_Free))
		testing.expect(t, cnt(.Drop) > 0, "dropped commands were counted")
	}

	// Command ordering and effect counts: one encode, one blit, one commit and one wait per
	// capture, none for a rejected call, and no draw-path wait.
	@(test)
	effect_counts_per_call :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		fx: Fixture
		if !fixture_init(t, &fx) {return}
		defer fixture_destroy(&fx)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		hi := [?]Label{lbl("Hi")}
		cp: Painter
		if !init_ok(t, &cp) {return}
		defer destroy(&cp)
		px, e := capture(&cp, mk_scene(&w, 1, hi[:]))
		testing.expect_value(t, e, Error.None)
		release(&px)
		testing.expect_value(t, cnt(.Encode), 1)
		testing.expect_value(t, cnt(.Blit), 1)
		testing.expect_value(t, cnt(.Commit), 1)
		testing.expect_value(t, cnt(.Wait), 1)
		testing.expect_value(t, cnt(.Output_New), 1)
		testing.expect_value(t, cnt(.Pipeline_New), 1)
		testing.expect_value(t, cnt(.Renderer_New), 1)
		// A warm unchanged capture: no rebuild, no upload, no new native resource.
		px, e = capture(&cp, mk_scene(&w, 1, hi[:]))
		testing.expect_value(t, e, Error.None)
		release(&px)
		testing.expect_value(t, cnt(.Pipeline_New), 1)
		testing.expect_value(t, cnt(.Sprite_New), 1)
		testing.expect_value(t, cnt(.Target_New), 1)
		testing.expect_value(t, cnt(.Buffer_New), 1)
		testing.expect_value(t, cnt(.Output_New), 2)
		testing.expect_value(t, cnt(.Commit), 2)
		// A rejected call does nothing native.
		before := cnt(.Encode) + cnt(.Commit) + cnt(.Wait) + cnt(.Blit)
		_, e = capture(&cp, mk_scene(&w, 0, hi[:]))
		testing.expect_value(t, e, Error.Bad_Input)
		testing.expect_value(t, cnt(.Encode) + cnt(.Commit) + cnt(.Wait) + cnt(.Blit), before)

		// Draw: encodes only; it never waits, commits or blits.
		reset_hooks()
		dp: Painter
		if !init_ok(t, &dp) {return}
		defer destroy(&dp)
		s := mk_scene(&w, 1, hi[:])
		for _ in 0 ..< 3 {
			img, de := draw_once(t, &fx, &dp, s)
			testing.expect_value(t, de, Error.None)
			image_destroy(&img)
		}
		testing.expect_value(t, cnt(.Encode), 3)
		testing.expect_value(t, cnt(.Wait), 0)
		testing.expect_value(t, cnt(.Commit), 0)
		testing.expect_value(t, cnt(.Blit), 0)
		testing.expect_value(t, cnt(.Pipeline_New), 1)
		testing.expect_value(t, cnt(.Sprite_New), 1)
		testing.expect_value(t, cnt(.Hit), 2)
		testing.expect_value(t, cnt(.Retain), 2)
	}
}

// Real allocator accounting of the warm paths (independent of the hook counters): after a
// cold call, an unchanged warm draw allocates nothing through the painter allocator and an
// unchanged warm capture allocates exactly one owned pixel slice.
@(test)
alloc_warm_paths_tracked :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	hi := [?]Label{lbl("Hi"), lbl("東京", 6)}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)

	dp: Painter
	if !init_ok(t, &dp, 16, 4, ta) {return}
	img, derr := draw_once(t, &fx, &dp, mk_scene(&w, 1, hi[:]))
	if !testing.expect_value(t, derr, Error.None) {
		destroy(&dp)
		return
	}
	image_destroy(&img)
	before := track.total_allocation_count
	for i in 0 ..< 5 {
		im, e := draw_once(t, &fx, &dp, mk_scene(&w, u64(2 + i), hi[:]))
		testing.expect_value(t, e, Error.None)
		image_destroy(&im)
	}
	testing.expect_value(t, track.total_allocation_count - before, i64(0))
	destroy(&dp)

	cp: Painter
	if !init_ok(t, &cp, 16, 4, ta) {return}
	px, ok := capture_ok(t, &cp, mk_scene(&w, 1, hi[:]))
	if !ok {
		destroy(&cp)
		return
	}
	release(&px)
	before = track.total_allocation_count
	for i in 0 ..< 5 {
		p2, ok2 := capture_ok(t, &cp, mk_scene(&w, u64(2 + i), hi[:]))
		if ok2 {
			release(&p2)
		}
	}
	testing.expect_value(t, track.total_allocation_count - before, i64(5))
	destroy(&cp)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
