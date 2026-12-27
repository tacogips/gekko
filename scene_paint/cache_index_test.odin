#+build darwin
#+test
#+vet !unused-imports
package gekko_scene_paint

// The sprite cache lookup: its cost on warm frames, and its behaviour when every key collides.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:testing"
import ui "../ui"

when SCENE_PAINT_TEST_HOOKS {
	@(private = "file")
	Lookup_Counts :: struct {
		compare, probe, spare, hits, misses: int,
	}

	@(private = "file")
	lookup_counts :: proc() -> Lookup_Counts {
		return {cnt(.Key_Compare), cnt(.Key_Probe), cnt(.Spare_Scan), cnt(.Hit), cnt(.Miss)}
	}

	// What a lookup fixture owns. Release it with lookup_destroy, which accepts a partial setup.
	@(private = "file")
	Lookup_Fixture :: struct {
		w:         ui.Window,
		texts:     []string,
		labels:    []Label,
		allocator: runtime.Allocator, // of texts, every key and labels
	}

	@(private = "file")
	lookup_destroy :: proc(fx: ^Lookup_Fixture) {
		for s in fx.texts {delete(s, fx.allocator)}
		delete(fx.texts, fx.allocator)
		delete(fx.labels, fx.allocator)
		scene_destroy(&fx.w)
		fx^ = {}
	}

	// Commits the scene and makes n distinct labels. An empty result is success; otherwise it
	// names what could not be set up, and nothing may be drawn.
	@(private = "file")
	lookup_prepare :: proc(fx: ^Lookup_Fixture, n: int, viewport: ui.Rect, allocator: runtime.Allocator) -> (problem: string) {
		fx.allocator = allocator
		fills := std_fills()
		if !commit_fills(&fx.w, viewport, fills[:]) {
			return "the scene did not commit"
		}
		err: runtime.Allocator_Error
		if fx.texts, err = make([]string, n, allocator); err != nil {
			return "no key list"
		}
		if fx.labels, err = make([]Label, n, allocator); err != nil {
			return "no label list"
		}
		expected: [32]u8
		for i in 0 ..< n {
			fx.texts[i] = fmt.aprintf("k%d", i, allocator = allocator)
			if fx.texts[i] != fmt.bprintf(expected[:], "k%d", i) {
				return "a key was not stored"
			}
			fx.labels[i] = lbl(fx.texts[i])
		}
		return ""
	}

	// Every setup step can fail, is reported by name and leaves nothing behind.
	@(test)
	cache_fixture_setup_failures_are_explicit :: proc(t: ^testing.T) {
		Case :: struct {
			viewport: ui.Rect,
			fail_at:  int, // the allocation that fails, 0 none
			want:     string,
		}
		cases := [?]Case {
			{{0, 0, -1, -1}, 0, "the scene did not commit"},
			{STD_VIEWPORT, 1, "no key list"},
			{STD_VIEWPORT, 2, "no label list"},
			{STD_VIEWPORT, 3, "a key was not stored"},
			{STD_VIEWPORT, 0, ""},
		}
		for c, i in cases {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			// lifetime: fa and track outlive the fixture, which is destroyed in this iteration.
			fa := Fail_Alloc{backing = mem.tracking_allocator(&track), fail_at = c.fail_at}
			fx: Lookup_Fixture
			problem := lookup_prepare(&fx, 8, c.viewport, fail_alloc(&fa))
			testing.expectf(t, problem == c.want, "case %d: %q, want %q", i, problem, c.want)
			testing.expectf(t, fa.failed == (1 if c.fail_at != 0 else 0), "case %d: %d injected failures", i, fa.failed)
			lookup_destroy(&fx)
			testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			                "case %d: %d leaks, %d bad frees", i, len(track.allocation_map), len(track.bad_free_array))
		}
	}

	// n distinct labels, captured cold and then warm and unchanged.
	@(private = "file")
	lookup_fixture :: proc(t: ^testing.T, n: int) {
		fx: Lookup_Fixture
		defer lookup_destroy(&fx)
		problem := lookup_prepare(&fx, n, STD_VIEWPORT, context.allocator)
		if !testing.expectf(t, problem == "", "lookup fixture: %s", problem) {return}
		p: Painter
		if !init_ok(t, &p, 16, n) {return}
		defer destroy(&p)

		reset_hooks()
		cold_px, ce := capture(&p, mk_scene(&fx.w, 1, fx.labels))
		if !testing.expect_value(t, ce, Error.None) {return}
		defer release(&cold_px)
		cold := lookup_counts()
		testing.expect_value(t, cold.misses, n)
		testing.expect_value(t, cold.hits, 0)

		reset_hooks()
		warm_px, we := capture(&p, mk_scene(&fx.w, 2, fx.labels))
		if !testing.expect_value(t, we, Error.None) {return}
		defer release(&warm_px)
		warm := lookup_counts()
		log.infof("LOOKUP n=%d cold compare=%d probe=%d spare=%d warm compare=%d probe=%d spare=%d", n,
			cold.compare, cold.probe, cold.spare, warm.compare, warm.probe, warm.spare)
		testing.expect_value(t, warm.hits, n)
		testing.expect_value(t, warm.misses, 0)
		testing.expect_value(t, cnt(.Sprite_New), 0)
		testing.expect_value(t, cnt(.Sprite_Free), 0)
		testing.expect(t, image_equal(image_of(warm_px), image_of(cold_px)), "the warm pixels equal the cold ones")
		// Linear in n: a small constant per label, never the n*(n+1)/2 of a list search.
		testing.expectf(t, warm.compare <= 2 * n, "warm comparisons %d for %d keys", warm.compare, n)
		testing.expectf(t, warm.probe <= 4 * n, "warm probes %d for %d keys", warm.probe, n)
		testing.expectf(t, cold.compare <= 2 * n, "cold comparisons %d for %d keys", cold.compare, n)
		testing.expectf(t, cold.spare <= 2 * n, "cold spare-slot steps %d for %d keys", cold.spare, n)
	}

	@(test)
	cache_lookup_is_linear_at_2048 :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		lookup_fixture(t, 2048)
	}

	@(test)
	cache_lookup_is_linear_at_1024 :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		lookup_fixture(t, 1024)
	}
}

when SCENE_PAINT_TEST_HOOKS {
	// Every key in one probe chain: duplicates share a sprite, displaced owners are released
	// once, a failed stage leaves the previous cache findable and a retry succeeds. The pixels
	// are those of a painter whose hashes do not collide.
	@(test)
	cache_colliding_keys_keep_pixels_and_ownership :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		defer reset_hooks()
		w: ui.Window
		defer scene_destroy(&w)
		if !testing.expect(t, commit_std(&w), "the scene did not commit") {return}
		first := [?]Label{lbl("A", 1), lbl("B", 5), lbl("A", 9), lbl("C", 12)}
		second := [?]Label{lbl("B", 5), lbl("D", 1)}
		third := [?]Label{lbl("E", 9), lbl("B", 5)}
		s1 := mk_scene(&w, 1, first[:])
		s2 := mk_scene(&w, 2, second[:])
		s3 := mk_scene(&w, 3, third[:])
		ref1, ok1 := reference_image(t, s1)
		ref2, ok2 := reference_image(t, s2)
		ref3, ok3 := reference_image(t, s3)
		defer {image_destroy(&ref1); image_destroy(&ref2); image_destroy(&ref3)}
		if !ok1 || !ok2 || !ok3 {return}

		hooks_collide(true)
		p: Painter
		if !init_ok(t, &p, 16, 4) {return}
		st := st_of(&p)
		made, freed := 0, 0
		// One capture with its pixel check; the counters are those of this call alone.
		step :: proc(t: ^testing.T, p: ^Painter, s: Scene, ref: Image, made, freed: ^int, loc := #caller_location) -> bool {
			hooks_reset()
			hooks_collide(true)
			px, e := capture(p, s)
			made^ += cnt(.Sprite_New)
			freed^ += cnt(.Sprite_Free)
			if !testing.expect_value(t, e, Error.None, loc = loc) {return false}
			defer release(&px)
			testing.expect(t, image_equal(image_of(px), ref), "pixels equal the reference", loc = loc)
			return true
		}
		if !step(t, &p, s1, ref1, &made, &freed) {destroy(&p); return}
		testing.expect_value(t, cnt(.Miss), 3)
		testing.expect_value(t, cnt(.Hit), 1) // the duplicate A
		testing.expect_value(t, st.active_n, 3)
		if !step(t, &p, s2, ref2, &made, &freed) {destroy(&p); return}
		testing.expect_value(t, cnt(.Sprite_New), 1) // D
		testing.expect_value(t, cnt(.Sprite_Free), 2) // A and C
		testing.expect_value(t, st.active_n, 2)

		// E is staged, then the encode fails: E is released and the published keys stay found.
		hooks_reset()
		hooks_collide(true)
		arm(.Encode)
		px, e := capture(&p, s3)
		made += cnt(.Sprite_New)
		freed += cnt(.Sprite_Free)
		testing.expect_value(t, e, Error.Metal)
		testing.expect(t, px.data == nil)
		testing.expect_value(t, cnt(.Sprite_New), 1)
		testing.expect_value(t, cnt(.Sprite_Free), 1)
		testing.expect_value(t, st.active_n, 2)
		if !step(t, &p, s2, ref2, &made, &freed) {destroy(&p); return}
		testing.expect_value(t, cnt(.Miss), 0)
		testing.expect_value(t, cnt(.Sprite_New), 0)

		// A failure part way through staging, then the retry.
		hooks_reset()
		hooks_collide(true)
		arm(.Upload)
		again := s1
		again.generation = 4
		px, e = capture(&p, again) // A and C miss; A's upload fails
		made += cnt(.Sprite_New)
		freed += cnt(.Sprite_Free)
		testing.expect_value(t, e, Error.Metal)
		testing.expect_value(t, cnt(.Sprite_New), cnt(.Sprite_Free))
		later := s3
		later.generation = 4
		if !step(t, &p, later, ref3, &made, &freed) {destroy(&p); return}
		testing.expect_value(t, cnt(.Miss), 1)
		again.generation = 5
		if !step(t, &p, again, ref1, &made, &freed) {destroy(&p); return}

		hooks_reset()
		destroy(&p)
		freed += cnt(.Sprite_Free)
		testing.expect_value(t, made, freed) // one release per sprite
	}
}
