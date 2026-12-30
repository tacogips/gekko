#+build darwin
#+test
package gekko_scene_paint

// Lifecycle, publication and cache behavior through the real production paths: warm and
// cold binding, mode exclusivity, transactional failures, resize, stale and equal
// generations, sprite cache hits and misses, ownership of outputs and teardown. Pixel
// comparisons use composed output read back from the GPU. Tests that read counters or arm
// faults exist only when SCENE_PAINT_TEST_HOOKS is true.

import "core:math"
import "core:mem"
import "core:testing"
import ui "../ui"

// A private copy of captured pixels, owned with context.allocator.
lc_copy :: proc(t: ^testing.T, p: ^Painter, s: Scene) -> (img: Image, ok: bool) {
	px, cok := capture_ok(t, p, s)
	if !cok {
		return
	}
	defer release(&px)
	data := make([]byte, len(px.data))
	copy(data, px.data)
	return Image{data = data, w = px.width, h = px.height}, true
}

// ---- generations ------------------------------------------------------------------------------

@(test)
stale_generation_rejected :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	labels := [?]Label{lbl("Hi")}
	st := st_of(&p)

	first, ok := lc_copy(t, &p, mk_scene(&w, 5, labels[:]))
	if !ok {return}
	defer image_destroy(&first)
	testing.expect_value(t, st.generation, u64(5))
	keys := st.active_n

	px, e := capture(&p, mk_scene(&w, 4, labels[:]))
	testing.expect_value(t, e, Error.Stale)
	testing.expect(t, px.data == nil && px.width == 0 && px.format == .Invalid, "rejected capture returns zero Pixels")
	testing.expect_value(t, st.generation, u64(5))
	testing.expect_value(t, st.active_n, keys)

	// Zero is rejected as Bad_Input before the lower-than-published comparison.
	_, e = capture(&p, mk_scene(&w, 0, labels[:]))
	testing.expect_value(t, e, Error.Bad_Input)
	// The generation row precedes geometry.
	bad := mk_scene(&w, 3, nil)
	bad.width = math.nan_f64()
	_, e = capture(&p, bad)
	testing.expect_value(t, e, Error.Stale)
	testing.expect_value(t, st.generation, u64(5))

	// Equality repaints byte for byte.
	second, ok2 := lc_copy(t, &p, mk_scene(&w, 5, labels[:]))
	if !ok2 {return}
	defer image_destroy(&second)
	testing.expect(t, image_equal(first, second), "equal generation repaints identically")

	// The full u64 range works without narrowing.
	third, ok3 := lc_copy(t, &p, mk_scene(&w, max(u64), labels[:]))
	if !ok3 {return}
	defer image_destroy(&third)
	testing.expect_value(t, st.generation, max(u64))
	_, e = capture(&p, mk_scene(&w, max(u64) - 1, labels[:]))
	testing.expect_value(t, e, Error.Stale)
	_, e = capture(&p, mk_scene(&w, 1, labels[:]))
	testing.expect_value(t, e, Error.Stale)
	testing.expect_value(t, st.generation, max(u64))
	again, ok4 := lc_copy(t, &p, mk_scene(&w, max(u64), labels[:]))
	if !ok4 {return}
	image_destroy(&again)
}

@(test)
equal_generation_changed_label_republishes :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	off, ok := lc_copy(t, &p, mk_scene(&w, 1, nil))
	if !ok {return}
	defer image_destroy(&off)
	a := [?]Label{lbl("Hi")}
	b := [?]Label{lbl("Wo")}
	ia, oka := lc_copy(t, &p, mk_scene(&w, 1, a[:]))
	if !oka {return}
	defer image_destroy(&ia)
	ib, okb := lc_copy(t, &p, mk_scene(&w, 1, b[:]))
	if !okb {return}
	defer image_destroy(&ib)
	testing.expect(t, diff_inside(ia, off, 0, 0, 16, 12) > 0, "label ink at equal generation")
	testing.expect(t, diff_inside(ia, ib, 0, 0, 16, 12) > 0, "same generation, changed label, changed pixels")
	testing.expect_value(t, st_of(&p).generation, u64(1))
	testing.expect_value(t, string(st_of(&p).slots[st_of(&p).active[0]].key.text), "Wo")
}

// ---- modes ----------------------------------------------------------------------------------------

@(test)
mode_exclusivity_and_opposite_mode :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	s := mk_scene(&w, 1, nil)

	// Capture first: draw is Not_Ready until destroy.
	p1: Painter
	if !init_ok(t, &p1) {return}
	defer destroy(&p1)
	img, ok := lc_copy(t, &p1, s)
	if !ok {return}
	defer image_destroy(&img)
	ff, fok := frame_for(t, &fx, s)
	if !fok {return}
	testing.expect_value(t, draw(&p1, ff.frame, s), Error.Not_Ready)
	fixture_drop(&ff)

	// Draw first: capture is Not_Ready.
	p2: Painter
	if !init_ok(t, &p2) {return}
	defer destroy(&p2)
	drawn, derr := draw_once(t, &fx, &p2, s)
	if !testing.expect_value(t, derr, Error.None) {return}
	defer image_destroy(&drawn)
	_, e := capture(&p2, s)
	testing.expect_value(t, e, Error.Not_Ready)
	testing.expect_value(t, st_of(&p2).mode, Mode.Draw)
	testing.expect(t, image_equal(img, drawn), "the same scene composes identically through both sinks")
}

@(test)
draw_rejection_preserves_publication :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	st := st_of(&p)

	good := [?]Label{lbl("Hi")}
	img, e := draw_once(t, &fx, &p, mk_scene(&w, 3, good[:]))
	if !testing.expect_value(t, e, Error.None) {return}
	defer image_destroy(&img)
	testing.expect_value(t, st.generation, u64(3))
	testing.expect_value(t, st.mode, Mode.Draw)

	// Stale, malformed text, and capture-mode attempts each leave everything as it was.
	stale, es := draw_once(t, &fx, &p, mk_scene(&w, 2, good[:]))
	testing.expect_value(t, es, Error.Stale)
	testing.expect(t, stale.data == nil, "no image for a rejected draw")
	bad := [?]Label{lbl("Hi"), lbl("a\nb")}
	_, et := draw_once(t, &fx, &p, mk_scene(&w, 4, bad[:]))
	testing.expect_value(t, et, Error.Text)
	testing.expect_value(t, st.generation, u64(3))
	testing.expect_value(t, st.active_n, 1)
	testing.expect_value(t, string(st.slots[st.active[0]].key.text), "Hi")
	testing.expect_value(t, st.staged_n, 0)
	// An undamaged retry still works and reuses the cache.
	again, er := draw_once(t, &fx, &p, mk_scene(&w, 3, good[:]))
	testing.expect_value(t, er, Error.None)
	defer image_destroy(&again)
	testing.expect(t, image_equal(img, again), "retry composes identically")
}

// ---- empty and degenerate scenes -----------------------------------------------------------------

@(test)
empty_and_degenerate_frames :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	// Admission counts all five labels, even when their ink is invisible.
	if !init_ok(t, &p, labels = 5) {return}
	defer destroy(&p)

	// An initialized window with nothing committed clears; so does an empty commit.
	empty: ui.Window
	ui.window_init(&empty)
	defer scene_destroy(&empty)
	img, ok := lc_copy(t, &p, mk_scene(&empty, 1, nil))
	if !ok {return}
	defer image_destroy(&img)
	for y in 0 ..< img.h {
		for x in 0 ..< img.w {
			if pixel_at(img, x, y) != ([4]int{0, 0, 0, 255}) {
				testing.expectf(t, false, "clear-only pixel (%d,%d) = %v", x, y, pixel_at(img, x, y))
				return
			}
		}
	}
	committed: ui.Window
	if !commit_fills(&committed, STD_VIEWPORT, nil) {return}
	defer scene_destroy(&committed)
	img2, ok2 := lc_copy(t, &p, mk_scene(&committed, 1, nil))
	if !ok2 {return}
	defer image_destroy(&img2)
	testing.expect(t, image_equal(img, img2), "empty commit clears like the initial empty scene")

	// A transparent clear stays fully transparent where nothing draws.
	s := mk_scene(&empty, 1, nil)
	s.clear = {0, 0, 0, 0}
	img3, ok3 := lc_copy(t, &p, s)
	if !ok3 {return}
	defer image_destroy(&img3)
	testing.expect_value(t, pixel_at(img3, 0, 0), [4]int{0, 0, 0, 0})
	testing.expect_value(t, pixel_at(img3, 15, 11), [4]int{0, 0, 0, 0})

	// Labels that draw nothing leave the fills byte-identical to the label-free frame.
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	off, ok4 := lc_copy(t, &p, mk_scene(&w, 1, nil))
	if !ok4 {return}
	defer image_destroy(&off)
	zero_clip := lbl("Hi")
	zero_clip.clip = {0, 0, 0, 0}
	offscreen := lbl("Hi")
	offscreen.clip = {100, 100, 8, 8}
	offscreen_pen := lbl("Hi")
	offscreen_pen.baseline = {-500, -500}
	transparent := lbl("Hi", 2, {1, 1, 1, 0})
	empty_text := lbl("")
	invisible := [?]Label{zero_clip, offscreen, offscreen_pen, transparent, empty_text}
	img4, ok5 := lc_copy(t, &p, mk_scene(&w, 1, invisible[:]))
	if !ok5 {return}
	defer image_destroy(&img4)
	testing.expect(t, image_equal(off, img4), "invisible labels add no ink")
	// Invisible labels still validate and cache their sprites: three unique keys here
	// (the first three labels share one).
	testing.expect_value(t, st_of(&p).active_n, 3)
}

@(test)
inclusive_capacity_boundaries :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	// Exactly max_quads surviving fills and exactly max_labels labels are accepted.
	p: Painter
	if !init_ok(t, &p, 2, 2) {return}
	defer destroy(&p)
	two := [?]Label{lbl("a"), lbl("b", 8)}
	img, ok := lc_copy(t, &p, mk_scene(&w, 1, two[:]))
	if !ok {return}
	image_destroy(&img)
	// Zero capacities permit exactly the empty lists.
	z: Painter
	if !init_ok(t, &z, 0, 0) {return}
	defer destroy(&z)
	empty: ui.Window
	ui.window_init(&empty)
	defer scene_destroy(&empty)
	img2, ok2 := lc_copy(t, &z, mk_scene(&empty, 1, nil))
	if !ok2 {return}
	image_destroy(&img2)
	_, e := capture(&z, mk_scene(&w, 2, nil))
	testing.expect_value(t, e, Error.Capacity) // two fills, zero quad slots
	testing.expect_value(t, st_of(&z).generation, u64(1))
}

@(test)
scale_64_boundary_accepts :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	// Effective scale exactly 64 with a label, and just above 64 without labels.
	ls := [?]Label{lbl("Hi")}
	px, e := capture(&p, mk_scene(&w, 1, ls[:], 64))
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, px.width, 1024)
	testing.expect_value(t, px.height, 768)
	release(&px)
	px, e = capture(&p, mk_scene(&w, 2, nil, 64.1))
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, px.width, 1026)
	release(&px)
	_, e = capture(&p, mk_scene(&w, 3, ls[:], 64.1))
	testing.expect_value(t, e, Error.Bad_Input)
}

// ---- resize and buffers -------------------------------------------------------------------------------

@(test)
resize_small_large_small_recovers_bytes :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	ls := [?]Label{lbl("Hi")}
	st := st_of(&p)

	small1, e1 := capture(&p, mk_scene(&w, 1, ls[:]))
	if !testing.expect_value(t, e1, Error.None) {return}
	defer release(&small1)
	keep := make([]byte, len(small1.data))
	defer delete(keep)
	copy(keep, small1.data)
	len_small := st.buffer_len
	testing.expect_value(t, st.pixel_w, 16)

	large, e2 := capture(&p, mk_scene(&w, 2, ls[:], 1, 64, 48))
	if !testing.expect_value(t, e2, Error.None) {return}
	defer release(&large)
	testing.expect_value(t, large.width, 64)
	testing.expect_value(t, large.height, 48)
	testing.expect_value(t, large.stride, 256)
	testing.expect_value(t, st.pixel_w, 64)
	testing.expect_value(t, st.target_w, 64)
	testing.expect(t, st.buffer_len > len_small, "the buffer grew")
	grown := st.buffer_len

	small2, e3 := capture(&p, mk_scene(&w, 3, ls[:]))
	if !testing.expect_value(t, e3, Error.None) {return}
	defer release(&small2)
	testing.expect_value(t, st.target_w, 16)
	testing.expect_value(t, st.buffer_len, grown) // never shrinks
	testing.expect_value(t, len(small2.data), len(keep))
	same := true
	for i in 0 ..< len(keep) {
		if keep[i] != small2.data[i] || keep[i] != small1.data[i] {
			same = false
			break
		}
	}
	testing.expect(t, same, "small -> large -> small recovers the original bytes and the old output stays readable")
	testing.expect(t, raw_data(small1.data) != raw_data(small2.data), "outputs are independent")
}

// ---- repeat -------------------------------------------------------------------------------------------

@(test)
repeated_redraw_is_byte_identical :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	ls := [?]Label{lbl("Hi"), lbl("東京", 6)}
	s := mk_scene(&w, 1, ls[:], 2)
	base, ok := lc_copy(t, &p, s)
	if !ok {return}
	defer image_destroy(&base)
	for i in 0 ..< 100 {
		s.generation = u64(1 + i / 10)
		px, e := capture(&p, s)
		if !testing.expect_value(t, e, Error.None) {return}
		same := len(px.data) == len(base.data)
		if same {
			for j in 0 ..< len(base.data) {
				if px.data[j] != base.data[j] {
					same = false
					break
				}
			}
		}
		release(&px)
		if !testing.expectf(t, same, "redraw %d differs", i) {return}
	}
	testing.expect_value(t, st_of(&p).active_n, 2)
}

@(test)
draw_warm_redraws_identical_and_match_capture :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	ls := [?]Label{lbl("Hi")}
	s := mk_scene(&w, 1, ls[:], 2)
	ref, ok := reference_image(t, s)
	if !ok {return}
	defer image_destroy(&ref)
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	for i in 0 ..< 20 {
		img, e := draw_once(t, &fx, &p, s)
		if !testing.expect_value(t, e, Error.None) {return}
		eq := image_equal(img, ref)
		image_destroy(&img)
		if !testing.expectf(t, eq, "warm draw %d differs from the capture of the same scene", i) {return}
	}
}

// ---- outstanding frames and abandonment -------------------------------------------------------------------

@(test)
draw_multiple_outstanding_frames_with_changing_sprites :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)

	texts := [3]string{"Ab", "Cd", "Ef"}
	scenes: [3]Scene
	labels: [3][1]Label
	frames: [3]Fixture_Frame
	for i in 0 ..< 3 {
		labels[i][0] = lbl(texts[i], 1 + f64(i))
		scenes[i] = mk_scene(&w, u64(i + 1), labels[i][:])
		ff, ok := frame_for(t, &fx, scenes[i])
		if !ok {return}
		frames[i] = ff
		// Each draw displaces the previous sprite while earlier commands are still unsubmitted.
		if !testing.expect_value(t, draw(&p, frames[i].frame, scenes[i]), Error.None) {
			fixture_drop(&frames[i])
			return
		}
	}
	testing.expect_value(t, st_of(&p).generation, u64(3))
	// Submit and read back in reverse order; each against its own expected image.
	for k in 0 ..< 3 {
		i := 2 - k
		img, ok := fixture_finish(t, &fx, &frames[i])
		if !ok {return}
		ref, rok := reference_image(t, scenes[i])
		if !rok {
			image_destroy(&img)
			return
		}
		testing.expectf(t, image_equal(img, ref), "outstanding frame %d differs from its own expected image", i)
		image_destroy(&img)
		image_destroy(&ref)
	}
}

@(test)
draw_abandon_then_reuse :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	ls := [?]Label{lbl("Hi")}
	s := mk_scene(&w, 1, ls[:])
	ff, ok := frame_for(t, &fx, s)
	if !ok {return}
	testing.expect_value(t, draw(&p, ff.frame, s), Error.None)
	// The owner abandons the encoded command without submitting it.
	fixture_drop(&ff)
	testing.expect_value(t, st_of(&p).generation, u64(1))
	if HOOKS {
		testing.expect_value(t, cnt(.Miss), 1)
	}
	// The accepted cache entry is independent of the abandoned command and is reused.
	img, e := draw_once(t, &fx, &p, s)
	if !testing.expect_value(t, e, Error.None) {return}
	defer image_destroy(&img)
	if HOOKS {
		testing.expect_value(t, cnt(.Hit), 1)
		testing.expect_value(t, cnt(.Miss), 1)
	}
	ref, rok := reference_image(t, s)
	if !rok {return}
	defer image_destroy(&ref)
	testing.expect(t, image_equal(img, ref), "reuse after abandonment composes correctly")
}

// ---- teardown and ownership --------------------------------------------------------------------------------------

@(test)
destroy_release_reinit_ownership :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	ls := [?]Label{lbl("Hi")}
	p: Painter
	if !init_ok(t, &p) {return}
	px, e := capture(&p, mk_scene(&w, 7, ls[:]))
	if !testing.expect_value(t, e, Error.None) {return}
	keep := make([]byte, len(px.data))
	defer delete(keep)
	copy(keep, px.data)
	testing.expect_value(t, px.format, Format.BGRA8_Unorm)
	testing.expect_value(t, px.stride, 4 * px.width)

	// Another capture with a different scene leaves the first output untouched.
	other := [?]Label{lbl("Zz")}
	px2, e2 := capture(&p, mk_scene(&w, 8, other[:]))
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, raw_data(px.data) != raw_data(px2.data), "independent buffers")
	same := true
	for i in 0 ..< len(keep) {
		if keep[i] != px.data[i] {
			same = false
		}
	}
	testing.expect(t, same, "output survives another capture")

	// The output survives destruction of the painter; destroy is idempotent.
	destroy(&p)
	destroy(&p)
	testing.expect(t, p.state == nil, "zeroed")
	for i in 0 ..< len(keep) {
		if keep[i] != px.data[i] {
			same = false
		}
	}
	testing.expect(t, same, "output survives destroy")
	release(&px)
	release(&px)
	release(nil)
	testing.expect(t, px.data == nil && px.width == 0, "released output is zero")
	release(&px2)

	// Reinitialization resets the generation stream.
	testing.expect_value(t, init(&p, Config{max_quads = 4, max_labels = 2}), Error.None)
	px3, e3 := capture(&p, mk_scene(&w, 1, ls[:]))
	testing.expect_value(t, e3, Error.None)
	release(&px3)
	testing.expect_value(t, st_of(&p).generation, u64(1))
	destroy(&p)
}

@(test)
leak_no_residue_after_destroy :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	p: Painter
	if !init_ok(t, &p, 16, 4, alloc) {return}
	testing.expect_value(t, len(track.allocation_map), 1) // the single backing block

	two := [?]Label{lbl("Hi"), lbl("東京", 6)}
	px, e := capture(&p, mk_scene(&w, 1, two[:]))
	testing.expect_value(t, e, Error.None)
	// A hit, then a displacement of both sprites by a different set.
	px_hit, e2 := capture(&p, mk_scene(&w, 2, two[:]))
	testing.expect_value(t, e2, Error.None)
	release(&px_hit)
	changed := [?]Label{lbl("Zz")}
	px_changed, e3 := capture(&p, mk_scene(&w, 3, changed[:]))
	testing.expect_value(t, e3, Error.None)
	release(&px_changed)
	// A rejected call after partial staging must leave nothing behind.
	rejected := [?]Label{lbl("Ok"), lbl("a\nb")}
	_, e4 := capture(&p, mk_scene(&w, 4, rejected[:]))
	testing.expect_value(t, e4, Error.Text)

	destroy(&p)
	// Only the output the caller still owns remains.
	testing.expect_value(t, len(track.allocation_map), 1)
	release(&px)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ---- cache, counters and injected faults (instrumented builds only) ----------------------------------------------------

when SCENE_PAINT_TEST_HOOKS {
	hm :: proc() -> [2]int {
		return {cnt(.Hit), cnt(.Miss)}
	}

	@(test)
	cache_key_tint_change_misses :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		white := [?]Label{lbl("Hi")}
		half := [?]Label{lbl("Hi", 2, {1, 1, 1, 0.5})}
		run :: proc(t: ^testing.T, p: ^Painter, w: ^ui.Window, gen: u64, ls: []Label) {
			px, e := capture(p, mk_scene(w, gen, ls))
			testing.expect_value(t, e, Error.None)
			release(&px)
		}
		run(t, &p, &w, 1, white[:])
		testing.expect_value(t, hm(), [2]int{0, 1})
		run(t, &p, &w, 2, white[:])
		testing.expect_value(t, hm(), [2]int{1, 1})
		run(t, &p, &w, 3, half[:])
		testing.expect_value(t, hm(), [2]int{1, 2}) // a tint change is a different key
		run(t, &p, &w, 4, half[:])
		testing.expect_value(t, hm(), [2]int{2, 2})
		run(t, &p, &w, 5, white[:])
		testing.expect_value(t, hm(), [2]int{2, 3}) // the displaced white sprite is gone
		testing.expect_value(t, st_of(&p).active_n, 1)
		testing.expect_value(t, cnt(.Sprite_New), 3)
		testing.expect_value(t, cnt(.Sprite_Free), 2)
	}

	@(test)
	cache_key_components_each_miss :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		step :: proc(t: ^testing.T, p: ^Painter, w: ^ui.Window, gen: u64, l: Label, scale: f64, want_hit, want_miss: int, what: string) {
			before := hm()
			ls := [1]Label{l}
			px, e := capture(p, mk_scene(w, gen, ls[:], scale))
			testing.expect_value(t, e, Error.None)
			release(&px)
			after := hm()
			testing.expectf(t, after[0] - before[0] == want_hit && after[1] - before[1] == want_miss, "%s: hits %d misses %d", what, after[0] - before[0], after[1] - before[1])
		}
		base := lbl("ab")
		step(t, &p, &w, 1, base, 1, 0, 1, "first use")
		// Changing same-length bytes in place is a different key.
		same_len := base
		same_len.text = "ac"
		step(t, &p, &w, 2, same_len, 1, 0, 1, "text bytes")
		fam := same_len
		fam.family = "Helvetica"
		step(t, &p, &w, 3, fam, 1, 0, 1, "family")
		size := fam
		size.size_pt = 11
		step(t, &p, &w, 4, size, 1, 0, 1, "size")
		scaled := size
		step(t, &p, &w, 5, scaled, 2, 0, 1, "effective scale")
		// Position, clip and generation are not part of the key.
		moved := scaled
		moved.baseline = {5, 9}
		step(t, &p, &w, 5, moved, 2, 1, 0, "baseline only")
		clipped := moved
		clipped.clip = {1, 1, 8, 8}
		step(t, &p, &w, 6, clipped, 2, 1, 0, "clip and generation only")
	}

	@(test)
	cache_signed_zero_keys_equal :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		neg := math.copy_sign(f32(0), -1)
		testing.expect(t, math.sign(neg) == -1 || neg == 0, "negative zero constructed")
		a := [?]Label{lbl("Hi", 2, {1, 0, 0, 1})}
		b := [?]Label{lbl("Hi", 2, {1, neg, neg, 1})}
		px, e := capture(&p, mk_scene(&w, 1, a[:]))
		testing.expect_value(t, e, Error.None)
		release(&px)
		px, e = capture(&p, mk_scene(&w, 2, b[:]))
		testing.expect_value(t, e, Error.None)
		release(&px)
		testing.expect_value(t, hm(), [2]int{1, 1})
	}

	@(test)
	cache_duplicate_labels_share_sprite :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		off, ok := lc_copy(t, &p, mk_scene(&w, 1, nil))
		if !ok {return}
		defer image_destroy(&off)
		reset_hooks()
		left := lbl("Hi", 1)
		left.clip = {0, 0, 8, 12}
		right := lbl("Hi", 9)
		right.clip = {8, 0, 8, 12}
		both := [?]Label{left, right}
		on, ok2 := lc_copy(t, &p, mk_scene(&w, 2, both[:]))
		if !ok2 {return}
		defer image_destroy(&on)
		testing.expect_value(t, hm(), [2]int{1, 1}) // one sprite, looked up twice
		testing.expect_value(t, cnt(.Sprite_New), 1)
		testing.expect_value(t, st_of(&p).active_n, 1)
		// Each label still has its own ordered draw and clip.
		testing.expect(t, diff_inside(on, off, 0, 0, 8, 12) > 0, "left label drew")
		testing.expect(t, diff_inside(on, off, 8, 0, 16, 12) > 0, "right label drew")
	}

	@(test)
	lifecycle_resize_failure_preserves_publication :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		ls := [?]Label{lbl("Hi")}
		st := st_of(&p)

		first, ok := lc_copy(t, &p, mk_scene(&w, 1, ls[:]))
		if !ok {return}
		defer image_destroy(&first)
		target, buffer, blen := st.target, st.buffer, st.buffer_len
		gen, pw, ph, keys := st.generation, st.pixel_w, st.pixel_h, st.active_n

		// A larger frame whose replacement target cannot be created publishes nothing.
		arm(.Target)
		px, e := capture(&p, mk_scene(&w, 2, ls[:], 1, 64, 48))
		testing.expect_value(t, e, Error.Metal)
		testing.expect(t, px.data == nil && px.width == 0, "no stale or partial output")
		// Same for the readback buffer.
		arm(.Buffer)
		_, e = capture(&p, mk_scene(&w, 2, ls[:], 1, 64, 48))
		testing.expect_value(t, e, Error.Metal)
		for s in ([?]Site{.Command, .Encode, .Blit, .Completion}) {
			arm(s)
			_, e = capture(&p, mk_scene(&w, 2, ls[:], 1, 64, 48))
			testing.expectf(t, e == (s == .Completion ? Error.GPU : Error.Metal), "site %v: %v", s, e)
		}
		testing.expect(t, st.target == target && st.buffer == buffer && st.buffer_len == blen, "resources unchanged")
		testing.expect_value(t, st.generation, gen)
		testing.expect_value(t, st.pixel_w, pw)
		testing.expect_value(t, st.pixel_h, ph)
		testing.expect_value(t, st.active_n, keys)
		testing.expect_value(t, st.staged_n, 0)
		testing.expect_value(t, st.mode, Mode.Capture)

		// The old size still works and reproduces the first bytes.
		retry, ok2 := lc_copy(t, &p, mk_scene(&w, 1, ls[:]))
		if !ok2 {return}
		defer image_destroy(&retry)
		testing.expect(t, image_equal(first, retry), "old-size retry after failed resize")
		// And the larger size now succeeds.
		big, ok3 := lc_copy(t, &p, mk_scene(&w, 2, ls[:], 1, 64, 48))
		if !ok3 {return}
		image_destroy(&big)
		testing.expect_value(t, st.target_w, 64)
		hooks_reset()
		destroy(&p)
	}

	@(test)
	cold_failures_roll_back_to_unbound :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		ls := [?]Label{lbl("Hi")}
		for s in ([?]Site{.Renderer, .Pipeline, .Upload, .Target, .Buffer, .Command, .Encode, .Blit, .Completion}) {
			reset_hooks()
			p: Painter
			if !init_ok(t, &p) {return}
			st := st_of(&p)
			arm(s)
			px, e := capture(&p, mk_scene(&w, 1, ls[:]))
			want := Error.Metal
			if s == .Completion {
				want = .GPU
			}
			testing.expectf(t, e == want, "cold site %v: %v", s, e)
			testing.expect(t, px.data == nil, "no output")
			testing.expectf(t, st.mode == .Unbound && st.generation == 0 && st.pixel_w == 0 && st.active_n == 0 && st.target == nil && st.buffer == nil, "site %v: cold failure leaves unbound, unpublished", s)
			// A successful retry binds and publishes.
			px, e = capture(&p, mk_scene(&w, 1, ls[:]))
			testing.expectf(t, e == .None && st.mode == .Capture && st.generation == 1, "site %v retry: %v", s, e)
			release(&px)
			destroy(&p)
			// Balanced acquisitions and releases once everything is destroyed.
			testing.expectf(t, cnt(.Pipeline_New) == cnt(.Pipeline_Free), "site %v: pipelines %d/%d", s, cnt(.Pipeline_New), cnt(.Pipeline_Free))
			testing.expectf(t, cnt(.Renderer_New) == cnt(.Renderer_Free), "site %v: renderers", s)
			testing.expectf(t, cnt(.Target_New) == cnt(.Target_Free), "site %v: targets", s)
			testing.expectf(t, cnt(.Buffer_New) == cnt(.Buffer_Free), "site %v: buffers", s)
			testing.expectf(t, cnt(.Sprite_New) == cnt(.Sprite_Free), "site %v: sprites", s)
		}
	}

	@(test)
	draw_cold_failure_then_success_then_warm_failure :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		fx: Fixture
		if !fixture_init(t, &fx) {return}
		defer fixture_destroy(&fx)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		ls := [?]Label{lbl("Hi")}
		s := mk_scene(&w, 1, ls[:])
		p: Painter
		if !init_ok(t, &p) {return}
		st := st_of(&p)

		// Cold failure at each acquisition or encoding site leaves the painter unbound.
		for site in ([?]Site{.Pipeline, .Upload, .Encode}) {
			ff, ok := frame_for(t, &fx, s)
			if !ok {return}
			arm(site)
			testing.expectf(t, draw(&p, ff.frame, s) == .Metal, "draw site %v", site)
			testing.expectf(t, st.mode == .Unbound && st.generation == 0 && st.active_n == 0, "site %v leaves unbound", site)
			testing.expect_value(t, cnt(.Retain), cnt(.Release))
			fixture_drop(&ff)
		}
		testing.expect_value(t, cnt(.Pipeline_New), cnt(.Pipeline_Free))
		// The first successful draw binds.
		img, e := draw_once(t, &fx, &p, s)
		if !testing.expect_value(t, e, Error.None) {return}
		defer image_destroy(&img)
		testing.expect_value(t, st.mode, Mode.Draw)
		// Warm failures keep the binding and the publication.
		for site in ([?]Site{.Upload, .Encode}) {
			changed := [?]Label{lbl("Zz")}
			s2 := mk_scene(&w, 2, changed[:])
			ff, ok := frame_for(t, &fx, s2)
			if !ok {return}
			arm(site)
			testing.expectf(t, draw(&p, ff.frame, s2) == .Metal, "warm site %v", site)
			testing.expectf(t, st.mode == .Draw && st.generation == 1 && st.active_n == 1, "warm failure at %v preserved binding", site)
			testing.expect_value(t, string(st.slots[st.active[0]].key.text), "Hi")
			fixture_drop(&ff)
		}
		again, e2 := draw_once(t, &fx, &p, s)
		testing.expect_value(t, e2, Error.None)
		defer image_destroy(&again)
		testing.expect(t, image_equal(img, again), "recovered")
		destroy(&p)
		testing.expect_value(t, cnt(.Retain), cnt(.Release))
		testing.expect_value(t, cnt(.Pipeline_New), cnt(.Pipeline_Free))
		testing.expect_value(t, cnt(.Sprite_New), cnt(.Sprite_Free))
	}

	@(test)
	capture_cold_failure_then_draw_success :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		fx: Fixture
		if !fixture_init(t, &fx) {return}
		defer fixture_destroy(&fx)
		w: ui.Window
		if !commit_std(&w) {return}
		defer scene_destroy(&w)
		s := mk_scene(&w, 1, nil)
		p: Painter
		if !init_ok(t, &p) {return}
		defer destroy(&p)
		arm(.Blit)
		_, e := capture(&p, s)
		testing.expect_value(t, e, Error.Metal)
		testing.expect_value(t, st_of(&p).mode, Mode.Unbound)
		// The opposite mode may now claim the painter.
		img, derr := draw_once(t, &fx, &p, s)
		testing.expect_value(t, derr, Error.None)
		image_destroy(&img)
		testing.expect_value(t, st_of(&p).mode, Mode.Draw)
		_, e = capture(&p, s)
		testing.expect_value(t, e, Error.Not_Ready)
	}
}

when SCENE_PAINT_TEST_HOOKS {
	@(test)
	weight_in_cache_key :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		for collide in ([?]bool{false,true}) {
			reset_hooks()
			hooks_collide(collide)
			p: Painter
			if !init_ok(t, &p) {return}
			defer destroy(&p)
			w: ui.Window
			if !commit_std(&w) {return}
			defer scene_destroy(&w)
			labels := [2]Label{lbl("G"),lbl("G")}
			labels[1].weight = .Bold
			px,e := capture(&p,mk_scene(&w,1,labels[:]))
			release(&px)
			testing.expect_value(t,e,Error.None)
			testing.expect(t, hm() == [2]int{0,2} && cnt(.Sprite_New) == 2, "distinct weights must allocate two sprites")
			px,e = capture(&p,mk_scene(&w,2,labels[:]))
			release(&px)
			testing.expect_value(t,e,Error.None)
			testing.expect_value(t,hm(),[2]int{2,2})
		}
	}
}
