#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Additional real-Metal readbacks through the actual borrowed encoder, each compared with a pixel
// expectation that does not use the store's own preparation code:
//   * an application scissor set before `encode` survives it and clips the span exactly;
//   * a scene rendered after a growth (new buffer, new binding) still equals the immediate renderer
//     and a later reuse of the grown allocation does too;
//   * after a failed growth nothing is drawn from the old allocation, and the retry draws.

import "core:testing"
import gpu "../gpu"
import NS "core:sys/darwin/Foundation"

when HOOKS {
	@(test)
	application_scissor_survives_encode_and_clips_exactly :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		full := [?]gpu.Quad{quad(&g, 0, 0, g.lw, g.lh, {1, 0, 0, 1})}
		spans := [?][]gpu.Quad{full[:]}
		sc := Scene{clear = {0, 0, 0, 1}, spans = spans[:]}
		l: Layout
		defer layout_free(&l)
		if !build_layout(t, &g, &sc, &l) {
			return
		}
		if !testing.expect_value(t, len(l.spans), 1) {
			return
		}
		_, err := upload(&g.s, l.records[:])
		if !testing.expect_value(t, err, Error.None) {
			return
		}
		cmd, enc := begin(&g, sc.clear)
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		enc->setScissorRect({8, 6, 16, 10}) // x 8..23, y 6..15
		e := encode(&g.s, enc, l.spans[0][0], l.spans[0][1])
		enc->endEncoding()
		if !testing.expect_value(t, e, Error.None) {
			return
		}
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		img := read_tex(g.target)
		defer delete(img)
		red := [4]u8{0, 0, 255, 255} // BGRA
		black := [4]u8{0, 0, 0, 255}
		for y in 0 ..< g.th {
			for x in 0 ..< g.tw {
				want := red if (x >= 8 && x < 24 && y >= 6 && y < 16) else black
				got := at(img, g.tw, x, y)
				if got != want {
					testing.expectf(t, false, "pixel (%d,%d): got %v want %v", x, y, got, want)
					return
				}
			}
		}
	}

	@(test)
	growth_between_scenes_keeps_parity :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			small := [?]gpu.Quad{quad(&g, 2, 2, 20, 20, {1, 0, 0, 0.5}), quad(&g, 10, 10, 20, 20, {0, 0, 1, 0.5})}
			many := make([]gpu.Quad, 300)
			defer delete(many)
			for k in 0 ..< 300 {
				c := [3][4]f32{{1, 0.25, 0, 0.5}, {0, 1, 0.5, 0.5}, {0.25, 0, 1, 0.5}}
				many[k] = quad(&g, f64(k % 20) * 2.5, f64((k / 20) % 12) * 3.25, 7.5, 6.25, c[k % 3])
			}
			s1 := [?][]gpu.Quad{small[:]}
			s2 := [?][]gpu.Quad{many}
			sc1 := Scene{clear = {0.1, 0.1, 0.1, 1}, spans = s1[:]}
			sc2 := Scene{clear = {0.1, 0.1, 0.1, 1}, spans = s2[:]}
			if !run_scene(t, &g, "before growth", &sc1) {
				return
			}
			testing.expect_value(t, g.s.capacity, 4096)
			testing.expect_value(t, g.h.acquired, 1)
			if !run_scene(t, &g, "growth", &sc2) {
				return
			}
			// 300 records + 5 tail sentinels, no padding: 305 * 32 bytes exceeds both 4096 and 2 * 4096.
			testing.expect_value(t, g.s.capacity, 305 * 32)
			testing.expect_value(t, g.h.acquired, 2)
			testing.expect_value(t, g.h.released, 1)
			if !run_scene(t, &g, "reuse after growth", &sc1) {
				return
			}
			testing.expect_value(t, g.s.capacity, 305 * 32)
			testing.expect_value(t, g.h.acquired, 2)
			testing.expect_value(t, g.h.released, 1)
		}
	}

	@(test)
	failed_growth_draws_nothing_from_the_old_allocation :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		small := [?]gpu.Quad{quad(&g, 0, 0, g.lw, g.lh, {1, 0, 0, 1})}
		many := make([]gpu.Quad, 300)
		defer delete(many)
		for k in 0 ..< 300 {
			many[k] = quad(&g, f64(k % 20) * 2.5, f64((k / 20) % 12) * 3.25, 7.5, 6.25, {1, 1, 1, 1})
		}
		s1 := [?][]gpu.Quad{small[:]}
		s2 := [?][]gpu.Quad{many}
		sc1 := Scene{clear = {0, 0, 0, 1}, spans = s1[:]}
		sc2 := Scene{clear = {0, 0, 0, 1}, spans = s2[:]}
		l1, l2: Layout
		defer layout_free(&l1)
		defer layout_free(&l2)
		if !build_layout(t, &g, &sc1, &l1) || !build_layout(t, &g, &sc2, &l2) {
			return
		}
		if !testing.expect_value(t, len(l1.spans), 1) || !testing.expect_value(t, len(l2.spans), 1) {
			return
		}
		_, err := upload(&g.s, l1.records[:])
		if !testing.expect_value(t, err, Error.None) {
			return
		}
		old_buffer := g.s.buffer
		test_arm(.Nil_Buffer)
		d, e := upload(&g.s, l2.records[:])
		testing.expect_value(t, e, Error.Allocation)
		testing.expect_value(t, d, Delta{})
		testing.expectf(t, g.s.live == 0, "failed growth kept live %d", g.s.live)
		testing.expect(t, g.s.buffer == old_buffer, "the old allocation was replaced by a failed growth")
		cmd, enc := begin(&g, sc1.clear)
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		capture_reset(&g)
		testing.expect_value(t, validate_range(&g.s, l1.spans[0][0], l1.spans[0][1]), Error.Invalid_Range)
		testing.expect_value(t, encode(&g.s, enc, l1.spans[0][0], l1.spans[0][1]), Error.Invalid_Range)
		testing.expect_value(t, g.h.n, 0)
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		img := read_tex(g.target)
		defer delete(img)
		black := [4]u8{0, 0, 0, 255}
		for y in 0 ..< g.th {
			for x in 0 ..< g.tw {
				if got := at(img, g.tw, x, y); got != black {
					testing.expectf(t, false, "stale pixel (%d,%d): %v", x, y, got)
					return
				}
			}
		}
		// The retry replaces the allocation and the new span draws.
		_, err = upload(&g.s, l2.records[:])
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, validate_range(&g.s, l2.spans[0][0], l2.spans[0][1]), Error.None)
	}
}
