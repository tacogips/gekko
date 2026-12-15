#+build darwin
#+test
#+vet !unused-imports
package gekko_atlas

// Independent verification of the production atlas on real Metal. Nothing here reuses a
// production decision: the expected encoder program is rebuilt from the INPUT draws and the
// captured native calls alone (ind_verify_events), and every pixel expectation comes from a
// small model written in this file (expected_opaque in atlas_test.odin only walks the draw list
// and the page pattern; the translucent model below applies the premultiplied source-over
// equation per draw). Names referenced by check.py's mutation controls:
// independent_event_replay, independent_pixels_batch_boundaries, independent_translucent_partial_clip,
// independent_rect_pages_nonsquare_target, independent_out_of_order_spans,
// independent_corner_scissors, independent_upload_pitch_ceiling.

import "core:fmt"
import "core:math"
import "core:testing"
import m "../metal"
import NS "core:sys/darwin/Foundation"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	// ---- helpers ---------------------------------------------------------------------------------------

	// Prepared holds slices, which cannot be compared with ==, so a zero view is tested field by field.
	ind_view_is_zero :: proc(v: Prepared) -> bool {
		return v.mark == 0 && v.owner == nil && v.pipeline == nil && v.device == nil && v.enc == nil &&
			v.pixels == [2]int{} && v.textures == nil && v.draws == nil
	}

	ind_span_done :: proc(
		t: ^testing.T,
		label: string,
		span: int,
		spans: [][2]int,
		next, cursor, batch_n: int,
		restored: bool,
	) -> bool {
		end := spans[span][0] + spans[span][1]
		return testing.expectf(
			t,
			next == end && cursor == batch_n && restored,
			"%s: span %d ended with next=%d (want %d), drawn %d of %d records, scissor restored=%v",
			label,
			span,
			next,
			end,
			cursor,
			batch_n,
			restored,
		)
	}

	// ind_verify_events replays the captured native calls against the input draws. It proves, without
	// consulting any production batching decision, that every record is uploaded exactly once and in
	// input order, drawn under the page texture and the scissor its input names, with no redundant
	// texture or scissor write, maximal equal-scissor runs, a restored scissor at the end of each
	// span, and that the measured totals equal what the production code reported.
	ind_verify_events :: proc(t: ^testing.T, g: ^Rig, label: string, draws: []Draw, spans: [][2]int, stats: Stats) -> bool {
		full := [4]u32{0, 0, u32(g.tw), u32(g.th)}
		span := -1
		next, batch_start, batch_n, cursor := 0, 0, 0, 0
		rec_i, rec_left := 0, 0
		sc := full
		prev_sc: [4]u32
		have_prev := false
		page := -1
		got: Stats
		for i in 0 ..< g.h.n {
			e := g.events[i]
			switch Ev(e.kind) {
			case .Pipeline:
				if span >= 0 && !ind_span_done(t, label, span, spans, next, cursor, batch_n, sc == full) {
					return false
				}
				span += 1
				if !testing.expectf(t, span < len(spans), "%s: more pipeline binds than spans", label) {
					return false
				}
				next = spans[span][0]
				batch_start, batch_n, cursor = 0, 0, 0
				sc, page, have_prev = full, -1, false
				got.pipeline_binds += 1
			case .Constants:
				recs := int(e.v[0])
				if !testing.expectf(t, span >= 0 && cursor == batch_n, "%s: upload before the previous batch finished", label) {
					return false
				}
				if !testing.expectf(
					t,
					recs >= 1 && recs <= ATLAS_BATCH_CAP && e.v[1] == i64(48 * recs),
					"%s: upload of %d records / %d bytes",
					label,
					recs,
					e.v[1],
				) {
					return false
				}
				if !testing.expectf(t, next + recs <= spans[span][0] + spans[span][1], "%s: upload past the end of span %d", label, span) {
					return false
				}
				if !testing.expectf(t, rec_left == 0, "%s: %d records of the previous upload were not captured", label, rec_left) {
					return false
				}
				rec_i, rec_left = next, recs
				batch_start, batch_n, cursor = next, recs, 0
				next += recs
				have_prev = false
				got.flushes += 1
				got.draws += u64(recs)
				got.constant_bytes += u64(e.v[1])
			case .Texture:
				pg := int(e.v[0])
				if !testing.expectf(
					t,
					pg >= 0 && pg < len(g.pages) && e.ptr == rawptr(g.pages[pg].tex) && pg != page,
					"%s: texture bind of page %d (bound %d) is wrong or redundant",
					label,
					pg,
					page,
				) {
					return false
				}
				if page != -1 {
					got.page_switches += 1
				}
				page = pg
				got.texture_binds += 1
			case .Scissor:
				ns := [4]u32{u32(e.v[0]), u32(e.v[1]), u32(e.v[0] + e.v[2]), u32(e.v[1] + e.v[3])}
				if !testing.expectf(t, ns != sc, "%s: redundant scissor write %v", label, ns) {
					return false
				}
				sc = ns
				got.scissor_sets += 1
			case .Draw:
				count := int(e.v[2])
				first := 0
				shape := false
				switch e.v[4] {
				case 0:
					first = int(e.v[0]) / 4
					shape = e.v[0] % 4 == 0 && e.v[1] == 4 && count == 1 && e.v[3] == 0
				case 1:
					shape = e.v[0] == 0 && e.v[1] == 4 && e.v[3] == 0 && count >= 1
				case 2:
					first = int(e.v[3])
					shape = e.v[0] == 0 && e.v[1] == 4 && count >= 2
				}
				if !testing.expectf(
					t,
					shape && first == cursor && first + count <= batch_n,
					"%s: draw %v does not continue the batch at record %d of %d",
					label,
					e.v[:5],
					cursor,
					batch_n,
				) {
					return false
				}
				if !testing.expectf(t, !have_prev || draws[batch_start + first].scissor != prev_sc, "%s: non-maximal equal-scissor run at record %d", label, batch_start + first) {
					return false
				}
				for j in first ..< first + count {
					d := draws[batch_start + j]
					if !testing.expectf(
						t,
						d.scissor == sc && int(d.page) == page,
						"%s: record %d drawn under scissor %v page %d, input wants scissor %v page %d",
						label,
						batch_start + j,
						sc,
						page,
						d.scissor,
						d.page,
					) {
						return false
					}
				}
				prev_sc, have_prev = draws[batch_start + first].scissor, true
				cursor += count
				got.draw_calls += 1
				got.instances += u64(count)
			case .Restore:
				if !testing.expectf(t, sc != full && cursor == batch_n, "%s: restore without a narrowed scissor or before the last draw", label) {
					return false
				}
				sc = full
				got.restores += 1
			case .Replace:
			case .Record:
				// The live constants of each record equal the input draw it was packed from, in order.
				d: Draw
				if rec_left > 0 && rec_i < len(draws) {
					d = draws[rec_i]
				}
				same :=
					rec_left > 0 && rec_i < len(draws) && e.v[0] == i64(d.origin.x) && e.v[1] == i64(d.origin.y) &&
					e.v[2] == i64(d.size.x) && e.v[3] == i64(d.size.y) && e.v[4] == i64(d.atlas.x) &&
					e.v[5] == i64(d.atlas.y) && e.v[6] == i64(d.scissor[0]) && e.v[7] == i64(d.scissor[1]) &&
					e.v[8] == i64(d.scissor[2]) && e.v[9] == i64(d.scissor[3])
				if !testing.expectf(t, same, "%s: captured record %d is %v, input draw is %v", label, rec_i, e.v[:10], d) {
					return false
				}
				rec_i += 1
				rec_left -= 1
			}
		}
		if !testing.expectf(t, rec_left == 0, "%s: %d captured records missing after the last upload", label, rec_left) {
			return false
		}
		if !testing.expectf(t, span == len(spans) - 1, "%s: %d pipeline binds for %d spans", label, span + 1, len(spans)) {
			return false
		}
		if !ind_span_done(t, label, span, spans, next, cursor, batch_n, sc == full) {
			return false
		}
		return testing.expectf(t, got == stats, "%s: measured %v, production reported %v", label, got, stats)
	}

	// A premultiplied translucent texel: every color channel is at most alpha.
	ind_tex :: proc(pg, x, y: int) -> [4]u8 {
		a := 40 + (x * 7 + y * 5 + pg * 31) % 200
		return {u8(a * (1 + x % 3) / 3), u8(a * (1 + y % 3) / 3), u8(a / 2), u8(a)}
	}

	ind_images_equal :: proc(a, b: []u8) -> bool {
		if len(a) != len(b) {
			return false
		}
		for i in 0 ..< len(a) {
			if a[i] != b[i] {
				return false
			}
		}
		return true
	}

	// ---- encoder program -------------------------------------------------------------------------------

	@(test)
	independent_event_replay :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		counts := [?]int{1, 2, 3, 84, 85, 86, 169, 170, 171, 255, 256, 300}
		for n, k in counts {
			draws := scene(&g, u32(1000 + 17 * k), n, 1)
			defer delete(draws)
			for cfg in 0 ..< 3 {
				spans: [dynamic][2]int
				defer delete(spans)
				switch cfg {
				case 0:
					append(&spans, [2]int{0, n})
				case 1:
					if n < 3 {
						continue
					}
					a := n / 3
					b := a + (n - a) / 2
					append(&spans, [2]int{0, a}, [2]int{a, b - a}, [2]int{b, n - b})
				case 2:
					if n > 86 {
						continue
					}
					for i in 0 ..< n {
						append(&spans, [2]int{i, 1})
					}
				}
				label := fmt.tprintf("n=%d cfg=%d", n, cfg)
				capture_reset(&g)
				stats, ok := run_span(t, &g, draws, spans[:])
				if !ok {
					return
				}
				if !ind_verify_events(t, &g, label, draws, spans[:], stats) {
					return
				}
			}
		}
	}

	// ---- pixels ----------------------------------------------------------------------------------------

	@(test)
	independent_pixels_batch_boundaries :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		counts := [?]int{84, 85, 86, 170, 171, 255}
		for n, k in counts {
			draws := scene(&g, u32(7000 + 31 * k), n, 1)
			defer delete(draws)
			want := expected_opaque(&g, draws, {0, 0, 0, 0})
			defer delete(want)
			whole := [1][2]int{{0, n}}
			img, _, ok := render(t, &g, draws, whole[:], {0, 0, 0, 0})
			if !ok {
				return
			}
			defer delete(img)
			if !diff_images(t, fmt.tprintf("n=%d whole span", n), img, want, g.tw) {
				return
			}
			if n > 85 {
				split := [2][2]int{{0, 85}, {85, n - 85}}
				img2, _, ok2 := render(t, &g, draws, split[:], {0, 0, 0, 0})
				if !ok2 {
					return
				}
				defer delete(img2)
				if !diff_images(t, fmt.tprintf("n=%d split at the cap", n), img2, want, g.tw) {
					return
				}
			}
		}
	}

	@(test)
	independent_translucent_partial_clip :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		for pg in 0 ..< len(g.pages) {
			buf: [4 * PAGE_DIM * PAGE_DIM]u8
			for y in 0 ..< PAGE_DIM {
				for x in 0 ..< PAGE_DIM {
					px := ind_tex(pg, x, y)
					copy(buf[4 * (y * PAGE_DIM + x):], px[:])
				}
			}
			if !testing.expect_value(t, upload(&g.p, &g.pages[pg], {0, 0, PAGE_DIM, PAGE_DIM}, buf[:], 0, 4 * PAGE_DIM), Error.None) {
				return
			}
		}
		scissors := SCISSORS
		draws := make([dynamic]Draw)
		defer delete(draws)
		// 100 disjoint sprites of one page (crosses the 85 record cap) with scissors alternating in
		// runs, then overlapping translucent layers A/B/A and two corner sprites.
		for k in 0 ..< 100 {
			append(
				&draws,
				Draw {
					page = 0,
					atlas = {i32(k % 12), i32((k * 5) % 12)},
					size = {4, 4},
					origin = {i32((k % 10) * 6 - 2), i32((k / 10) * 6 - 2)},
					scissor = scissors[(k / 7) % 2],
				},
			)
		}
		layers := [?]Draw {
			{page = 1, atlas = {1, 1}, size = {9, 7}, origin = {20, 20}, scissor = scissors[2]},
			{page = 2, atlas = {3, 2}, size = {8, 8}, origin = {24, 18}, scissor = scissors[3]},
			{page = 1, atlas = {1, 1}, size = {9, 7}, origin = {20, 20}, scissor = scissors[2]},
			{page = 0, atlas = {0, 0}, size = {16, 16}, origin = {-6, -6}, scissor = scissors[0]},
			{page = 0, atlas = {0, 0}, size = {16, 16}, origin = {54, 54}, scissor = scissors[0]},
		}
		append(&draws, ..layers[:])
		// Model: premultiplied source-over, One / OneMinusSourceAlpha, rounded to UNorm8 per draw.
		// The clear (r .2, g .4, b .6, a .4) is exact in UNorm8: BGRA 153, 102, 51, 102.
		model := make([][4]f64, g.tw * g.th)
		defer delete(model)
		covers := make([]int, g.tw * g.th)
		defer delete(covers)
		for i in 0 ..< len(model) {
			model[i] = {153, 102, 51, 102}
		}
		for d in draws {
			for y in int(d.scissor[1]) ..< int(d.scissor[3]) {
				for x in int(d.scissor[0]) ..< int(d.scissor[2]) {
					lx, ly := x - int(d.origin.x), y - int(d.origin.y)
					if lx < 0 || ly < 0 || lx >= int(d.size.x) || ly >= int(d.size.y) {
						continue
					}
					src := ind_tex(int(d.page), int(d.atlas.x) + lx, int(d.atlas.y) + ly)
					cell := &model[y * g.tw + x]
					for c in 0 ..< 4 {
						cell[c] = math.round(clamp(f64(src[c]) + cell[c] * (1 - f64(src[3]) / 255), 0, 255))
					}
					covers[y * g.tw + x] += 1
				}
			}
		}
		whole := [1][2]int{{0, len(draws)}}
		split := [2][2]int{{0, 85}, {85, len(draws) - 85}}
		img, _, ok := render(t, &g, draws[:], whole[:], {0.2, 0.4, 0.6, 0.4})
		if !ok {
			return
		}
		defer delete(img)
		img2, _, ok2 := render(t, &g, draws[:], split[:], {0.2, 0.4, 0.6, 0.4})
		if !ok2 {
			return
		}
		defer delete(img2)
		testing.expect(t, ind_images_equal(img, img2), "a span split at the batch cap changed the image")
		// Tolerance: one level of float rounding per covering draw, none for untouched pixels.
		for y in 0 ..< g.th {
			for x in 0 ..< g.tw {
				px := at(img, g.tw, x, y)
				for c in 0 ..< 4 {
					tol := f64(covers[y * g.tw + x])
					if abs(f64(px[c]) - model[y * g.tw + x][c]) > tol {
						testing.expectf(t, false, "pixel (%d,%d) channel %d is %d, model %.0f (+-%.0f, %d draws)", x, y, c, px[c], model[y * g.tw + x][c], tol, covers[y * g.tw + x])
						return
					}
				}
			}
		}
	}

	@(test)
	independent_rect_pages_nonsquare_target :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		extra: [2]Texture
		defer {
			for i in 0 ..< len(extra) {
				release(&extra[i])
			}
		}
		if !rig_up(t, &g, 100, 37) {
			return
		}
		dims := [2][2]int{{24, 8}, {5, 31}}
		for pg in 0 ..< len(extra) {
			if !testing.expect_value(t, create(&g.p, &extra[pg], dims[pg]), Error.None) {
				return
			}
			tex := borrow_texture(&extra[pg])
			testing.expectf(
				t,
				tex != nil && int(tex->width()) == dims[pg].x && int(tex->height()) == dims[pg].y &&
				tex->pixelFormat() == m.PIXEL_FORMAT && tex->storageMode() == .Shared && .ShaderRead in tex->usage() &&
				tex->mipmapLevelCount() == 1 && tex->sampleCount() == 1 && tex->textureType() == ._2D &&
				tex->device() == g.p.device && extra[pg].size == dims[pg],
				"page %d: native properties differ from the request",
				pg,
			)
			buf := make([]u8, 4 * dims[pg].x * dims[pg].y)
			defer delete(buf)
			for y in 0 ..< dims[pg].y {
				for x in 0 ..< dims[pg].x {
					px := pat(pg, x, y)
					copy(buf[4 * (y * dims[pg].x + x):], px[:])
				}
			}
			if !testing.expect_value(t, upload(&g.p, &extra[pg], {0, 0, dims[pg].x, dims[pg].y}, buf, 0, 4 * dims[pg].x), Error.None) {
				return
			}
		}
		full := [4]u32{0, 0, 100, 37}
		draws := [?]Draw {
			{page = 0, atlas = {0, 0}, size = {24, 8}, origin = {0, 0}, scissor = full}, // whole page
			{page = 0, atlas = {23, 7}, size = {1, 1}, origin = {50, 10}, scissor = full}, // last texel of the page
			{page = 0, atlas = {20, 4}, size = {4, 4}, origin = {96, 34}, scissor = full}, // clipped right-bottom
			{page = 1, atlas = {0, 24}, size = {5, 7}, origin = {95, 30}, scissor = full}, // exact corner fit
			{page = 1, atlas = {4, 0}, size = {1, 31}, origin = {50, 3}, scissor = full}, // last column, no bleed
			{page = 1, atlas = {0, 0}, size = {5, 31}, origin = {-2, -10}, scissor = full}, // negative origin
			{page = 0, atlas = {0, 0}, size = {24, 8}, origin = {90, -4}, scissor = full}, // clipped right-top
		}
		NS.scoped_autoreleasepool()
		cmd, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		view, err := preflight(&g.p, enc, g.target, {g.tw, g.th}, extra[:], draws[:])
		if !testing.expect_value(t, err, Error.None) {
			enc->endEncoding()
			return
		}
		testing.expect_value(t, emit_prepared(&view, 0, len(draws)), Error.None)
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		got := read_tex(g.target)
		defer delete(got)
		want := expected_opaque(&g, draws[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "rectangular pages on a 100x37 target", got, want, g.tw)
	}

	@(test)
	independent_out_of_order_spans :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		draws := scene(&g, 5150, 40, 1)
		defer delete(draws)
		// Spans of one view may be emitted in any order and repeated; each is an independent pass of
		// the same prepared records.
		spans := [?][2]int{{20, 10}, {0, 20}, {30, 10}, {5, 3}, {5, 3}}
		img, stats, ok := render(t, &g, draws, spans[:], {0, 0, 0, 0})
		if !ok {
			return
		}
		defer delete(img)
		ordered := make([dynamic]Draw)
		defer delete(ordered)
		for s in spans {
			append(&ordered, ..draws[s[0]:s[0] + s[1]])
		}
		want := expected_opaque(&g, ordered[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "out-of-order and repeated spans", img, want, g.tw)
		testing.expect_value(t, stats.pipeline_binds, u64(len(spans)))
		testing.expect_value(t, stats.draws, u64(len(ordered)))
	}

	@(test)
	independent_corner_scissors :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		// One-pixel scissors at the four extreme corners; each large sprite reaches its pixel from a
		// different local coordinate. Mixed scissors in one batch, then the same draws one per span.
		draws := [?]Draw {
			{page = 0, atlas = {0, 0}, size = {16, 16}, origin = {-3, -3}, scissor = {0, 0, 1, 1}},
			{page = 1, atlas = {0, 0}, size = {16, 16}, origin = {50, -5}, scissor = {63, 0, 64, 1}},
			{page = 1, atlas = {0, 0}, size = {16, 16}, origin = {-4, 50}, scissor = {0, 63, 1, 64}},
			{page = 2, atlas = {0, 0}, size = {16, 16}, origin = {55, 56}, scissor = {63, 63, 64, 64}},
			{page = 0, atlas = {0, 0}, size = {16, 16}, origin = {-3, -3}, scissor = {0, 0, 2, 2}},
		}
		want := expected_opaque(&g, draws[:], {0, 0, 0, 0})
		defer delete(want)
		whole := [1][2]int{{0, len(draws)}}
		img, _, ok := render(t, &g, draws[:], whole[:], {0, 0, 0, 0})
		if !ok {
			return
		}
		defer delete(img)
		diff_images(t, "corner scissors, one batch", img, want, g.tw)
		singles: [len(draws)][2]int
		for i in 0 ..< len(draws) {
			singles[i] = {i, 1}
		}
		img2, _, ok2 := render(t, &g, draws[:], singles[:], {0, 0, 0, 0})
		if !ok2 {
			return
		}
		defer delete(img2)
		diff_images(t, "corner scissors, one span per draw", img2, want, g.tw)
	}

	// ---- upload ----------------------------------------------------------------------------------------

	@(test)
	independent_upload_pitch_ceiling :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		sentinel: [4 * PAGE_DIM * PAGE_DIM]u8
		for i in 0 ..< len(sentinel) {
			sentinel[i] = 0xA5
		}
		if !testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, PAGE_DIM, PAGE_DIM}, sentinel[:], 0, 4 * PAGE_DIM), Error.None) {
			return
		}
		// A 2x2 region whose rows are exactly MAX_PITCH apart: the exact tail is one byte longer than
		// the rejected slice, and one pitch step above the ceiling is refused whatever the length.
		backing := make([]u8, MAX_PITCH + 8)
		defer delete(backing)
		for i in 0 ..< len(backing) {
			backing[i] = 0xEE
		}
		for i in 0 ..< 8 {
			backing[i] = u8(1 + i)
			backing[MAX_PITCH + i] = u8(11 + i)
		}
		testing.expect_value(t, upload(&g.p, &g.pages[0], {14, 14, 2, 2}, backing[:MAX_PITCH + 7], 0, MAX_PITCH), Error.Bad_Input)
		testing.expect_value(t, upload(&g.p, &g.pages[0], {14, 14, 2, 2}, backing, 0, MAX_PITCH + 4), Error.Unsupported)
		testing.expect_value(t, count_events(&g, .Replace), 1) // only the sentinel fill reached Metal
		testing.expect_value(t, upload(&g.p, &g.pages[0], {14, 14, 2, 2}, backing, 0, MAX_PITCH), Error.None)
		testing.expect_value(t, count_events(&g, .Replace), 2)
		got := read_tex(g.pages[0].tex)
		defer delete(got)
		for y in 0 ..< PAGE_DIM {
			for x in 0 ..< PAGE_DIM {
				want := [4]u8{0xA5, 0xA5, 0xA5, 0xA5}
				if x >= 14 && y >= 14 {
					base := 1 if y == 14 else 11
					for c in 0 ..< 4 {
						want[c] = u8(base + (x - 14) * 4 + c)
					}
				}
				if at(got, PAGE_DIM, x, y) != want {
					testing.expectf(t, false, "page texel (%d,%d) is %v, want %v", x, y, at(got, PAGE_DIM, x, y), want)
					return
				}
			}
		}
	}
}
