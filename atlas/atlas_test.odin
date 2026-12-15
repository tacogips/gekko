#+build darwin
#+test
#+vet !unused-imports
package gekko_atlas

// Real-Metal behavior tests. Upload and preflight arithmetic are also compared with Lean by
// oracle_test.odin; here the same decisions are exercised through the public operations with
// real backing storage, real readback of BGRA8 texels (the harness commits and waits, atlas
// never does), measured encoder-call counters and exact pixel expectations. Names referenced by
// check.py's mutation controls: upload_interior_pixels, events_aba, events_uniform_85,
// events_mixed_20_30_1_34, events_cache_across_capacity, pixels_quad_after_narrow,
// pixels_negative_clip, pixels_translucent_aba.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	// ---- helpers ---------------------------------------------------------------------------------------

	xorshift :: proc(s: ^u32) -> u32 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 17
		s^ ~= s^ << 5
		return s^
	}

	// kinds lists the captured native call kinds in order, without the per-record dumps.
	kinds :: proc(g: ^Rig) -> []Ev {
		out: [dynamic]Ev
		for i in 0 ..< g.h.n {
			if Ev(g.events[i].kind) != .Record {
				append(&out, Ev(g.events[i].kind))
			}
		}
		return out[:]
	}

	expect_stats :: proc(t: ^testing.T, label: string, got, want: Stats) {
		testing.expectf(t, got == want, "%s: stats %v, want %v", label, got, want)
	}

	// Expected image of opaque draws over a uniform clear: later draws overwrite earlier ones inside
	// scissor intersect sprite intersect target. Opaque pages make blending an overwrite.
	expected_opaque :: proc(g: ^Rig, draws: []Draw, clear: [4]u8) -> []u8 {
		img := make([]u8, 4 * g.tw * g.th)
		for i in 0 ..< g.tw * g.th {
			for value, channel in clear {
				img[4 * i + channel] = value
			}
		}
		for d in draws {
			for y in int(d.scissor[1]) ..< int(d.scissor[3]) {
				for x in int(d.scissor[0]) ..< int(d.scissor[2]) {
					lx, ly := x - int(d.origin.x), y - int(d.origin.y)
					if lx < 0 || ly < 0 || lx >= int(d.size.x) || ly >= int(d.size.y) {
						continue
					}
					px := pat(int(d.page), int(d.atlas.x) + lx, int(d.atlas.y) + ly)
					copy(img[4 * (y * g.tw + x):], px[:])
				}
			}
		}
		return img
	}

	// diff_images reports the first mismatching pixel of two equally sized images.
	diff_images :: proc(t: ^testing.T, label: string, got, want: []u8, w: int) -> bool {
		if !testing.expectf(t, len(got) == len(want), "%s: image size %d, want %d", label, len(got), len(want)) {
			return false
		}
		for i := 0; i < len(got); i += 4 {
			if got[i] != want[i] || got[i + 1] != want[i + 1] || got[i + 2] != want[i + 2] || got[i + 3] != want[i + 3] {
				px := i / 4
				testing.expectf(t, false, "%s: pixel (%d,%d) is %v, want %v", label, px % w, px / w, got[i:i + 4], want[i:i + 4])
				return false
			}
		}
		return true
	}

	// render draws `spans` of `draws` on a fresh pass over `clear`, submits, waits and reads back.
	render :: proc(t: ^testing.T, g: ^Rig, draws: []Draw, spans: [][2]int, clear: [4]f64) -> (img: []u8, stats: Stats, ok: bool) {
		NS.scoped_autoreleasepool()
		cmd, enc := begin(g, clear)
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		view, err := preflight(&g.p, enc, g.target, {g.tw, g.th}, g.pages[:], draws)
		if !testing.expect_value(t, err, Error.None) {
			enc->endEncoding()
			return
		}
		for s in spans {
			if !testing.expect_value(t, emit_prepared(&view, s[0], s[1], &stats), Error.None) {
				enc->endEncoding()
				return
			}
		}
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		return read_tex(g.target), stats, true
	}

	scene :: proc(g: ^Rig, seed: u32, n, scale: int) -> []Draw {
		s := seed
		scissors := SCISSORS
		out := make([]Draw, n)
		for i in 0 ..< n {
			page := int(xorshift(&s) % 3)
			ax, ay := int(xorshift(&s) % 9), int(xorshift(&s) % 9)
			w, h := 1 + int(xorshift(&s) % 8), 1 + int(xorshift(&s) % 8)
			ox, oy := int(xorshift(&s) % 78) - 8, int(xorshift(&s) % 78) - 8
			sc := scissors[int(xorshift(&s) % 5)]
			out[i] = Draw {
				page    = u32(page),
				atlas   = {i32(ax), i32(ay)},
				size    = {i32(w), i32(h)},
				origin  = {i32(ox * scale), i32(oy * scale)},
				scissor = {sc[0] * u32(scale), sc[1] * u32(scale), sc[2] * u32(scale), sc[3] * u32(scale)},
			}
		}
		return out
	}

	// ---- upload ----------------------------------------------------------------------------------------

	@(test)
	upload_interior_pixels :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		// Sentinel fill, then an interior region from padded backing with a nonzero offset.
		want: [PAGE_DIM * PAGE_DIM][4]u8
		sentinel := [PAGE_DIM * PAGE_DIM * 4]u8{}
		for i in 0 ..< len(sentinel) {
			sentinel[i] = 0xA5
		}
		for i in 0 ..< len(want) {
			want[i] = {0xA5, 0xA5, 0xA5, 0xA5}
		}
		if !testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, PAGE_DIM, PAGE_DIM}, sentinel[:], 0, 4 * PAGE_DIM), Error.None) {
			return
		}
		// place writes a w x h region from `backing` with stride and offset and updates `want`.
		place :: proc(t: ^testing.T, g: ^Rig, want: ^[PAGE_DIM * PAGE_DIM][4]u8, x, y, w, h, offset, stride, extra: int) -> bool {
			length := offset + (h - 1) * stride + 4 * w + extra
			backing := make([]u8, length)
			defer delete(backing)
			for i in 0 ..< len(backing) {
				backing[i] = 0xEE // padding that must never reach the texture
			}
			for j in 0 ..< h {
				for i in 0 ..< w {
					for c in 0 ..< 4 {
						v := u8(1 + (j * 37 + i * 11 + c * 3 + x * 5 + y) % 200)
						backing[offset + j * stride + 4 * i + c] = v
						want[(y + j) * PAGE_DIM + x + i][c] = v
					}
				}
			}
			return testing.expect_value(t, upload(&g.p, &g.pages[0], {x, y, w, h}, backing, offset, stride), Error.None)
		}
		if !place(t, &g, &want, 3, 2, 4, 3, 5, 24, 7) { 	// interior, padded stride, trailing bytes
			return
		}
		if !place(t, &g, &want, 12, 12, 4, 4, 2, 24, 0) { 	// bottom-right edge, exact final payload
			return
		}
		if !place(t, &g, &want, 0, 15, 16, 1, 3, 64, 0) { 	// one-row tail with no trailing padding
			return
		}
		got := read_tex(g.pages[0].tex)
		defer delete(got)
		for y in 0 ..< PAGE_DIM {
			for x in 0 ..< PAGE_DIM {
				if at(got, PAGE_DIM, x, y) != want[y * PAGE_DIM + x] {
					testing.expectf(t, false, "page texel (%d,%d) is %v, want %v", x, y, at(got, PAGE_DIM, x, y), want[y * PAGE_DIM + x])
					return
				}
			}
		}
		testing.expect_value(t, count_events(&g, .Replace), 3 + 1 + 0) // sentinel fill + three regions, rig fills excluded
	}

	@(test)
	upload_rejections :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		before := read_tex(g.pages[0].tex)
		defer delete(before)
		backing := make([]u8, 1 << 17)
		defer delete(backing)
		exact := 3 * 20 + 16 // 4x4 region, stride 20
		Case :: struct {
			name:           string,
			r:              Region,
			src:            []u8,
			offset, stride: int,
			want:           Error,
		}
		cases := [?]Case {
			{"one byte short", {0, 0, 4, 4}, backing[:exact - 1], 0, 20, .Bad_Input},
			{"empty slice", {0, 0, 4, 4}, nil, 0, 20, .Bad_Input},
			{"offset beyond length", {0, 0, 1, 1}, backing[:8], 9, 4, .Bad_Input},
			{"negative offset", {0, 0, 1, 1}, backing[:8], -1, 4, .Bad_Input},
			{"offset leaves one byte short", {0, 0, 4, 4}, backing[:exact + 3], 4, 20, .Bad_Input},
			{"misaligned pitch", {0, 0, 4, 4}, backing[:200], 0, 18, .Bad_Input},
			{"pitch below row", {0, 0, 4, 4}, backing[:200], 0, 12, .Bad_Input},
			{"enormous pitch", {0, 0, 1, 1}, backing[:200], 0, 65540, .Unsupported},
			{"pitch just above ceiling", {0, 0, 1, 1}, backing[:200], 0, 65540 - 4 + 8, .Unsupported},
			{"region past right edge", {14, 0, 4, 1}, backing[:200], 0, 16, .Bad_Input},
			{"region past bottom edge", {0, 14, 1, 4}, backing[:200], 0, 4, .Bad_Input},
			{"zero width", {0, 0, 0, 1}, backing[:200], 0, 4, .Bad_Input},
			{"negative x", {-1, 0, 1, 1}, backing[:200], 0, 4, .Bad_Input},
			{"negative height", {0, 0, 1, -1}, backing[:200], 0, 4, .Bad_Input},
		}
		capture_reset(&g)
		for c in cases {
			err := upload(&g.p, &g.pages[0], c.r, c.src, c.offset, c.stride)
			testing.expectf(t, err == c.want, "%s: got %v want %v", c.name, err, c.want)
		}
		testing.expect_value(t, upload(&g.p, nil, {0, 0, 1, 1}, backing[:4], 0, 4), Error.Bad_Input)
		empty: Texture
		testing.expect_value(t, upload(&g.p, &empty, {0, 0, 1, 1}, backing[:4], 0, 4), Error.Not_Ready)
		testing.expect_value(t, upload(nil, &g.pages[0], {0, 0, 1, 1}, backing[:4], 0, 4), Error.Bad_Input)
		var_p: Pipeline
		testing.expect_value(t, upload(&var_p, &g.pages[0], {0, 0, 1, 1}, backing[:4], 0, 4), Error.Not_Ready)
		// A slot created on another (tagged) device is refused before any native access.
		hook_tag_set(&g.pages[0], 2)
		testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, 1, 1}, backing[:4], 0, 4), Error.Foreign)
		hook_tag_set(&g.pages[0], 1)
		// Renderer drift is a Foreign pipeline.
		g.h.renderer_tag = 2
		testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, 1, 1}, backing[:4], 0, 4), Error.Foreign)
		g.h.renderer_tag = 1
		testing.expect_value(t, count_events(&g, .Replace), 0)
		after := read_tex(g.pages[0].tex)
		defer delete(after)
		testing.expect(t, slice.equal(before, after), "a rejected upload changed the texture")
		// The exact tail (one byte more than the rejected one) is accepted.
		testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, 4, 4}, backing[:exact], 0, 20), Error.None)
		testing.expect_value(t, count_events(&g, .Replace), 1)
	}

	// ---- preflight and emission contract -----------------------------------------------------------------

	@(test)
	preflight_rejections :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		cmd, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		good := Draw{page = 0, atlas = {0, 0}, size = {4, 4}, origin = {1, 1}, scissor = {0, 0, 64, 64}}
		one := [1]Draw{good}
		px := [2]int{64, 64}
		check :: proc(t: ^testing.T, g: ^Rig, label: string, enc: ^gpu.Encoder, target: ^MTL.Texture, pixels: [2]int, pages: []Texture, draws: []Draw, want: Error) {
			view, err := preflight(&g.p, enc, target, pixels, pages, draws)
			testing.expectf(t, err == want, "%s: got %v want %v", label, err, want)
			if err != .None {
				// Prepared holds slices, which Odin cannot compare with ==; test every field.
				testing.expectf(t, ind_view_is_zero(view), "%s: a failed preflight returned a nonzero view", label)
			}
		}
		capture_reset(&g)
		check(t, &g, "nil encoder", nil, g.target, px, g.pages[:], one[:], .Bad_Input)
		check(t, &g, "nil target", enc, nil, px, g.pages[:], one[:], .Bad_Input)
		check(t, &g, "zero pixels", enc, g.target, {0, 64}, g.pages[:], one[:], .Bad_Input)
		check(t, &g, "negative pixels", enc, g.target, {64, -1}, g.pages[:], one[:], .Bad_Input)
		check(t, &g, "pixels above the ceiling", enc, g.target, {MAX_DIM + 1, 64}, g.pages[:], one[:], .Unsupported)
		check(t, &g, "pixels differ from the attachment", enc, g.target, {32, 64}, g.pages[:], one[:], .Bad_Input)
		// Wrong target properties, supplied to a truthful encoder.
		other := make_texture(&g, .RGBA8Unorm, {.RenderTarget}, 64, 64)
		defer other->release()
		check(t, &g, "wrong format", enc, other, px, g.pages[:], one[:], .Unsupported)
		noru := make_texture(&g, m.PIXEL_FORMAT, {.ShaderRead}, 64, 64)
		defer noru->release()
		check(t, &g, "missing render target usage", enc, noru, px, g.pages[:], one[:], .Unsupported)
		// Draw checks.
		bad_page := good
		bad_page.page = max(u32)
		check(t, &g, "sentinel page index", enc, g.target, px, g.pages[:], {bad_page}, .Bad_Input)
		bad_page.page = 3
		check(t, &g, "page past the array", enc, g.target, px, g.pages[:], {bad_page}, .Bad_Input)
		holes := g.pages
		holes[1] = {}
		hole_draw := good
		hole_draw.page = 1
		check(t, &g, "missing page", enc, g.target, px, holes[:], {hole_draw}, .Not_Ready)
		fake := g.pages
		fake[2] = Texture{tex = g.target, device = g.p.device, size = {64, 64}}
		hook_tag_set(&fake[2], 1) // an untagged copy would be refused as Foreign before the alias test
		alias_draw := good
		alias_draw.page = 2
		check(t, &g, "source aliases the target", enc, g.target, px, fake[:], {alias_draw}, .Bad_Input)
		bad := good
		bad.size = {0, 4}
		check(t, &g, "zero-size region", enc, g.target, px, g.pages[:], {bad}, .Bad_Input)
		bad = good
		bad.atlas = {14, 0}
		check(t, &g, "region past the page", enc, g.target, px, g.pages[:], {bad}, .Bad_Input)
		bad = good
		bad.scissor = {10, 10, 10, 20}
		check(t, &g, "empty scissor", enc, g.target, px, g.pages[:], {bad}, .Bad_Input)
		bad.scissor = {0, 0, 65, 64}
		check(t, &g, "scissor past the target", enc, g.target, px, g.pages[:], {bad}, .Bad_Input)
		bad = good
		bad.origin = {min(i32), 0}
		check(t, &g, "wrapped negative origin", enc, g.target, px, g.pages[:], {bad}, .Overflow)
		bad.origin = {max(i32) - 3, 0}
		check(t, &g, "origin plus size overflows", enc, g.target, px, g.pages[:], {bad}, .Overflow)
		// Thresholds: min(i32) + pixels - 1 fails, min(i32) + pixels passes the subtraction test.
		bad.origin = {min(i32) + 63, 0}
		check(t, &g, "min origin threshold minus one", enc, g.target, px, g.pages[:], {bad}, .Overflow)
		bad.origin = {min(i32) + 64, 0}
		check(t, &g, "min origin threshold", enc, g.target, px, g.pages[:], {bad}, .None)
		// Empty input is validated and marked; a bad record after a full batch is still found.
		check(t, &g, "empty draws", enc, g.target, px, g.pages[:], nil, .None)
		many := make([dynamic]Draw)
		defer delete(many)
		append_draws(&many, 90, 0, 0)
		append(&many, bad)
		bad_last := many[:]
		bad_last[len(bad_last) - 1].size = {0, 0}
		check(t, &g, "bad record after a full batch", enc, g.target, px, g.pages[:], bad_last, .Bad_Input)
		// Device identity.
		g.h.encoder_tag = 2
		check(t, &g, "foreign encoder", enc, g.target, px, g.pages[:], one[:], .Foreign)
		g.h.encoder_tag = 1
		g.h.renderer_tag = 2
		check(t, &g, "renderer drift", enc, g.target, px, g.pages[:], one[:], .Foreign)
		g.h.renderer_tag = 1
		hook_tag_set(&g.pages[0], 2)
		check(t, &g, "foreign page", enc, g.target, px, g.pages[:], one[:], .Foreign)
		hook_tag_set(&g.pages[0], 1)
		testing.expect_value(t, g.h.n, 0) // no encoder mutation of any kind
		// A failed preflight leaves the pass usable: a valid span afterwards renders exactly.
		valid := [2]Draw{good, {page = 1, atlas = {2, 2}, size = {5, 3}, origin = {10, 7}, scissor = {0, 0, 64, 64}}}
		view, err := preflight(&g.p, enc, g.target, px, g.pages[:], valid[:])
		if testing.expect_value(t, err, Error.None) {
			testing.expect_value(t, emit_prepared(&view, 0, 2), Error.None)
		}
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		got := read_tex(g.target)
		defer delete(got)
		want := expected_opaque(&g, valid[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "valid span after rejections", got, want, g.tw)
	}

	make_texture :: proc(g: ^Rig, format: MTL.PixelFormat, usage: MTL.TextureUsage, w, h: int) -> ^MTL.Texture {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(w), NS.UInteger(h), false)
		td->setUsage(usage)
		td->setStorageMode(.Shared)
		return g.r.device->newTextureWithDescriptor(td)
	}

	@(test)
	emit_range_rejections :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		_, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		draws := make([dynamic]Draw)
		defer delete(draws)
		append_draws(&draws, 5, 0, 0)
		view, err := preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], draws[:])
		if !testing.expect_value(t, err, Error.None) {
			return
		}
		capture_reset(&g)
		zero: Prepared
		testing.expect_value(t, emit_prepared(nil, 0, 1), Error.Bad_Input)
		testing.expect_value(t, emit_prepared(&zero, 0, 1), Error.Not_Ready)
		testing.expect_value(t, emit_prepared(&view, -1, 1), Error.Bad_Input)
		testing.expect_value(t, emit_prepared(&view, 6, 0), Error.Bad_Input)
		testing.expect_value(t, emit_prepared(&view, 3, 3), Error.Bad_Input)
		testing.expect_value(t, emit_prepared(&view, 0, -1), Error.Bad_Input)
		testing.expect_value(t, emit_prepared(&view, 5, 0), Error.None) // count zero at the end
		testing.expect_value(t, emit_prepared(&view, 2, 0), Error.None)
		testing.expect_value(t, g.h.n, 0) // invalid and zero-work calls leave the encoder untouched
		var_stats: Stats
		testing.expect_value(t, emit_prepared(&view, 0, 99, &var_stats), Error.Bad_Input)
		expect_stats(t, "rejected emit", var_stats, {})
		// A view over a destroyed pipeline is not ready.
		destroy(&g.p)
		testing.expect_value(t, emit_prepared(&view, 0, 1), Error.Not_Ready)
		testing.expect_value(t, g.h.n, 0)
	}

	// ---- measured encoder work -------------------------------------------------------------------------

	@(test)
	events_uniform_85 :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		counts := [?]int{0, 1, 84, 85, 86, 170, 171, 200}
		flushes := [?]u64{0, 1, 1, 1, 2, 2, 3, 3}
		for n, i in counts {
			draws := make([dynamic]Draw)
			defer delete(draws)
			append_draws(&draws, n, 0, 0)
			capture_reset(&g)
			spans := [1][2]int{{0, n}}
			stats, ok := run_span(t, &g, draws[:], spans[:])
			if !ok {
				return
			}
			want := Stats {
				draws          = u64(n),
				flushes        = flushes[i],
				pipeline_binds = 1 if n > 0 else 0,
				texture_binds  = 1 if n > 0 else 0,
				constant_bytes = u64(48 * n),
				draw_calls     = flushes[i],
				instances      = u64(n),
			}
			expect_stats(t, fmt.tprintf("n=%d", n), stats, want)
			if n == 200 {
				testing.expect_value(t, stats.constant_bytes, u64(9600))
				testing.expect_value(t, count_events(&g, .Scissor), 0)
				testing.expect_value(t, count_events(&g, .Restore), 0)
			}
			// No live record is ever uploaded beyond the cap: every upload is at most 4080 bytes.
			for k in 0 ..< g.h.n {
				if Ev(g.events[k].kind) == .Constants {
					testing.expect(t, g.events[k].v[1] <= 4080 && g.events[k].v[0] <= 85, "upload above 85 records")
				}
			}
		}
	}

	@(test)
	events_aba :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		draws := make([dynamic]Draw)
		defer delete(draws)
		append_draws(&draws, 4, 0, 0)
		append_draws(&draws, 4, 1, 0)
		append_draws(&draws, 4, 0, 0)
		capture_reset(&g)
		spans := [1][2]int{{0, 12}}
		stats, ok := run_span(t, &g, draws[:], spans[:])
		if !ok {
			return
		}
		expect_stats(t, "4A/4B/4A", stats, Stats{draws = 12, flushes = 3, page_switches = 2, pipeline_binds = 1, texture_binds = 3, constant_bytes = 576, draw_calls = 3, instances = 12})
		got := kinds(&g)
		defer delete(got)
		want := []Ev{.Pipeline, .Constants, .Texture, .Draw, .Constants, .Texture, .Draw, .Constants, .Texture, .Draw}
		testing.expectf(t, slice.equal(got, want), "event order %v, want %v", got, want)
		pages := [3]i64{}
		k := 0
		for i in 0 ..< g.h.n {
			if Ev(g.events[i].kind) == .Texture {
				pages[k] = g.events[i].v[0]
				k += 1
			}
		}
		testing.expect_value(t, pages, [3]i64{0, 1, 0})
	}

	@(test)
	events_mixed_20_30_1_34 :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		draws := make([dynamic]Draw)
		defer delete(draws)
		append_draws(&draws, 20, 0, 1) // X
		append_draws(&draws, 30, 0, 2) // Y
		append_draws(&draws, 1, 0, 1) // X again: a singleton at record 50
		append_draws(&draws, 34, 0, 3) // Z
		capture_reset(&g)
		spans := [1][2]int{{0, 85}}
		stats, ok := run_span(t, &g, draws[:], spans[:])
		if !ok {
			return
		}
		expect_stats(
			t,
			"20/30/1/34",
			stats,
			Stats{draws = 85, flushes = 1, scissor_sets = 4, pipeline_binds = 1, texture_binds = 1, constant_bytes = 4080, draw_calls = 4, instances = 85, restores = 1},
		)
		type_draws: [dynamic][5]i64
		defer delete(type_draws)
		for i in 0 ..< g.h.n {
			if Ev(g.events[i].kind) == .Draw {
				append(&type_draws, [5]i64{g.events[i].v[0], g.events[i].v[1], g.events[i].v[2], g.events[i].v[3], g.events[i].v[4]})
			}
		}
		want := [4][5]i64{{0, 4, 20, 0, 2}, {0, 4, 30, 20, 2}, {200, 4, 1, 0, 0}, {0, 4, 34, 51, 2}}
		if testing.expect_value(t, len(type_draws), 4) {
			for d, i in want {
				testing.expectf(t, type_draws[i] == d, "draw %d is %v, want %v", i, type_draws[i], d)
			}
		}
	}

	@(test)
	events_cache_across_capacity :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		// A narrow scissor X stays bound across a capacity flush and a page change, and the page
		// texture stays bound across the capacity flush within page A.
		draws := make([dynamic]Draw)
		defer delete(draws)
		append_draws(&draws, 100, 0, 1)
		append_draws(&draws, 20, 1, 1)
		capture_reset(&g)
		spans := [1][2]int{{0, 120}}
		stats, ok := run_span(t, &g, draws[:], spans[:])
		if !ok {
			return
		}
		expect_stats(
			t,
			"cache across capacity",
			stats,
			Stats{draws = 120, flushes = 3, page_switches = 1, scissor_sets = 1, pipeline_binds = 1, texture_binds = 2, constant_bytes = 5760, draw_calls = 3, instances = 120, restores = 1},
		)
		testing.expect_value(t, count_events(&g, .Texture), 2)
		testing.expect_value(t, count_events(&g, .Scissor), 1)
		// Successive spans rebind independently.
		capture_reset(&g)
		spans2 := [2][2]int{{0, 5}, {5, 5}}
		stats2, ok2 := run_span(t, &g, draws[:], spans2[:])
		if !ok2 {
			return
		}
		expect_stats(t, "two spans", stats2, Stats{draws = 10, flushes = 2, scissor_sets = 2, pipeline_binds = 2, texture_binds = 2, constant_bytes = 480, draw_calls = 2, instances = 10, restores = 2})
	}

	@(test)
	events_alternating_and_mixed :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		alt := make([dynamic]Draw)
		defer delete(alt)
		for i in 0 ..< 6 {
			append_draws(&alt, 1, i % 2, 0)
		}
		spans := [1][2]int{{0, 6}}
		stats, ok := run_span(t, &g, alt[:], spans[:])
		if !ok {
			return
		}
		expect_stats(t, "ABABAB", stats, Stats{draws = 6, flushes = 6, page_switches = 5, pipeline_binds = 1, texture_binds = 6, constant_bytes = 288, draw_calls = 6, instances = 6})
		// uniform / mixed / uniform on one page: the uniform shortcut resets every flush.
		umu := make([dynamic]Draw)
		defer delete(umu)
		append_draws(&umu, 85, 0, 1)
		append_draws(&umu, 2, 0, 1)
		append_draws(&umu, 3, 0, 2)
		append_draws(&umu, 80, 0, 2)
		capture_reset(&g)
		spans2 := [1][2]int{{0, 170}}
		stats2, ok2 := run_span(t, &g, umu[:], spans2[:])
		if !ok2 {
			return
		}
		// chunk 1: 85 X (one instanced draw); chunk 2: 2 X, 3 Y, 80 Y -> mixed runs (2, 83).
		expect_stats(t, "uniform/mixed/uniform", stats2, Stats{draws = 170, flushes = 2, scissor_sets = 2, pipeline_binds = 1, texture_binds = 1, constant_bytes = 8160, draw_calls = 3, instances = 170, restores = 1})
	}

	// ---- pixels ----------------------------------------------------------------------------------------

	@(test)
	pixels_negative_clip :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		full := [4]u32{0, 0, 64, 64}
		draws := [?]Draw {
			{page = 0, atlas = {2, 3}, size = {6, 5}, origin = {-3, -2}, scissor = full}, // top-left clip
			{page = 1, atlas = {1, 1}, size = {6, 5}, origin = {61, -2}, scissor = full}, // top-right clip
			{page = 2, atlas = {4, 4}, size = {6, 5}, origin = {-3, 62}, scissor = full}, // bottom-left clip
			{page = 0, atlas = {8, 8}, size = {6, 5}, origin = {61, 62}, scissor = full}, // bottom-right clip
			{page = 1, atlas = {7, 7}, size = {1, 1}, origin = {30, 30}, scissor = full}, // single pixel
			{page = 2, atlas = {0, 0}, size = {8, 8}, origin = {40, 5}, scissor = {44, 7, 45, 8}}, // one-pixel scissor
			{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {10, 40}, scissor = {50, 50, 60, 60}}, // disjoint: zero pixels
		}
		spans := [1][2]int{{0, len(draws)}}
		got, _, ok := render(t, &g, draws[:], spans[:], {0, 0, 0, 0})
		if !ok {
			return
		}
		defer delete(got)
		want := expected_opaque(&g, draws[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "negative origins and edge clips", got, want, g.tw)
	}

	@(test)
	pixels_seams_and_repeats :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		full := [4]u32{0, 0, 64, 64}
		// Adjacent contrasting regions of page 0 must not bleed: draw the left half of A and the
		// right half of B side by side, then repeat identical regions and overlap A/B/A.
		draws := [?]Draw {
			{page = 0, atlas = {0, 0}, size = {4, 4}, origin = {10, 10}, scissor = full},
			{page = 0, atlas = {4, 0}, size = {4, 4}, origin = {14, 10}, scissor = full}, // adjacent seam
			{page = 0, atlas = {4, 0}, size = {4, 4}, origin = {14, 10}, scissor = full}, // identical repeat
			{page = 1, atlas = {0, 0}, size = {6, 6}, origin = {30, 30}, scissor = full},
			{page = 2, atlas = {0, 0}, size = {6, 6}, origin = {33, 33}, scissor = full}, // overlap
			{page = 1, atlas = {2, 2}, size = {6, 6}, origin = {36, 36}, scissor = full}, // A/B/A
		}
		spans := [1][2]int{{0, len(draws)}}
		got, _, ok := render(t, &g, draws[:], spans[:], {0, 0, 0, 0})
		if !ok {
			return
		}
		defer delete(got)
		want := expected_opaque(&g, draws[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "seams, repeats and overlap", got, want, g.tw)
	}

	// Whole-image equality of batched spans against one-record spans, at 1x and 2x, over a
	// transparent and a partially opaque clear. Independently checks the expected image and the
	// untouched exterior.
	@(test)
	pixels_batched_equals_single :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			ok_up := rig_up(t, &g, 64 * scale, 64 * scale)
			defer rig_down(t, &g)
			if !ok_up || !fill_pages(t, &g) {
				return
			}
			draws := scene(&g, 42, 150, scale)
			defer delete(draws)
			clears := [2][4]f64{{0, 0, 0, 0}, {0.4, 0.2, 0.6, 0.4}}
			bgra := [2][4]u8{{0, 0, 0, 0}, {153, 51, 102, 102}}
			for clear, ci in clears {
				batched := [1][2]int{{0, len(draws)}}
				img1, _, ok1 := render(t, &g, draws, batched[:], clear)
				if !ok1 {
					return
				}
				defer delete(img1)
				singles := make([dynamic][2]int)
				defer delete(singles)
				for i in 0 ..< len(draws) {
					append(&singles, [2]int{i, 1})
				}
				img2, _, ok2 := render(t, &g, draws, singles[:], clear)
				if !ok2 {
					return
				}
				defer delete(img2)
				want := expected_opaque(&g, draws, bgra[ci])
				defer delete(want)
				label := fmt.tprintf("scale %dx clear %d", scale, ci)
				testing.expectf(t, slice.equal(img1, img2), "%s: batched and one-record spans differ", label)
				diff_images(t, label, img1, want, g.tw)
			}
		}
	}

	@(test)
	pixels_quad_after_narrow :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		cmd, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		scissors := SCISSORS
		// Sprite narrowed to the one-pixel box (id 4); then a full-target quad, with the scissor
		// deliberately NOT reset by this harness.
		d := [1]Draw{{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {0, 0}, scissor = scissors[4]}}
		view, err := preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], d[:])
		if !testing.expect_value(t, err, Error.None) {
			enc->endEncoding()
			return
		}
		testing.expect_value(t, emit_prepared(&view, 0, 1), Error.None)
		red := gpu.Quad {
			bounds = {0, 0, 64, 64},
			clip   = {0, 0, 64, 64},
			rgba   = {1, 0.2, 0.4, 1},
		}
		quads := [1]gpu.Quad{red}
		gpu.emit_quads(&g.r, enc, {64, 64}, {64, 64}, quads[:], nil)
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		got := read_tex(g.target)
		defer delete(got)
		want := make([]u8, 4 * 64 * 64)
		defer delete(want)
		for i in 0 ..< 64 * 64 {
			copy(want[4 * i:], []u8{102, 51, 255, 255}) // BGRA of rgba {1, 0.2, 0.4, 1}
		}
		diff_images(t, "full quad after a narrow final scissor", got, want, 64)
	}

	@(test)
	pixels_mixed_order :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		cmd, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		full := [4]u32{0, 0, 64, 64}
		d := [3]Draw {
			{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {8, 8}, scissor = full},
			{page = 1, atlas = {0, 0}, size = {8, 8}, origin = {12, 12}, scissor = full},
			{page = 0, atlas = {4, 4}, size = {8, 8}, origin = {16, 16}, scissor = full},
		}
		view, err := preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], d[:])
		if !testing.expect_value(t, err, Error.None) {
			enc->endEncoding()
			return
		}
		quad :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, x, y, w, h: f64, rgba: [4]f32) {
			q := [1]gpu.Quad{{bounds = {x, y, w, h}, clip = {0, 0, 64, 64}, rgba = rgba}}
			gpu.emit_quads(r, enc, {64, 64}, {64, 64}, q[:], nil)
		}
		// quad, atlas, quad, atlas, quad on one pass, in strict order. The host restores the full
		// viewport and scissor after foreign drawing.
		quad(&g.r, enc, 0, 0, 40, 40, {0.2, 0.6, 1, 1})
		gpu.restore_full(enc, {64, 64})
		testing.expect_value(t, emit_prepared(&view, 0, 2), Error.None)
		quad(&g.r, enc, 14, 14, 6, 6, {1, 0.2, 0.2, 1})
		gpu.restore_full(enc, {64, 64})
		testing.expect_value(t, emit_prepared(&view, 2, 1), Error.None)
		quad(&g.r, enc, 18, 18, 3, 3, {0.2, 1, 0.2, 1})
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		got := read_tex(g.target)
		defer delete(got)
		// Expected: apply the same ordered operations to a model image.
		want := make([]u8, 4 * 64 * 64)
		defer delete(want)
		fill :: proc(img: []u8, x, y, w, h: int, bgra: [4]u8) {
			for j in y ..< y + h {
				for i in x ..< x + w {
					for value, channel in bgra {
						img[4 * (j * 64 + i) + channel] = value
					}
				}
			}
		}
		put :: proc(img: []u8, d: Draw, g: ^Rig) {
			for j in 0 ..< int(d.size.y) {
				for i in 0 ..< int(d.size.x) {
					px := pat(int(d.page), int(d.atlas.x) + i, int(d.atlas.y) + j)
					copy(img[4 * ((int(d.origin.y) + j) * 64 + int(d.origin.x) + i):], px[:])
				}
			}
		}
		fill(want, 0, 0, 40, 40, {255, 153, 51, 255})
		put(want, d[0], &g)
		put(want, d[1], &g)
		fill(want, 14, 14, 6, 6, {51, 51, 255, 255})
		put(want, d[2], &g)
		fill(want, 18, 18, 3, 3, {51, 255, 51, 255})
		diff_images(t, "quad-atlas-quad-atlas-quad order", got, want, 64)
	}

	@(test)
	pixels_translucent_aba :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		// Premultiplied translucent pages: A = (b 100, g 60, r 20, a 128), B = (10, 90, 120, 200).
		colors := [2][4]u8{{100, 60, 20, 128}, {10, 90, 120, 200}}
		for pg in 0 ..< len(colors) {
			buf: [4 * PAGE_DIM * PAGE_DIM]u8
			for i in 0 ..< PAGE_DIM * PAGE_DIM {
				copy(buf[4 * i:], colors[pg][:])
			}
			if !testing.expect_value(t, upload(&g.p, &g.pages[pg], {0, 0, PAGE_DIM, PAGE_DIM}, buf[:], 0, 4 * PAGE_DIM), Error.None) {
				return
			}
		}
		full := [4]u32{0, 0, 64, 64}
		// A, B, A over the same 8x8 and over a partially opaque clear; the clear is exact in UNorm8.
		draws := [3]Draw {
			{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {20, 20}, scissor = full},
			{page = 1, atlas = {0, 0}, size = {8, 8}, origin = {20, 20}, scissor = full},
			{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {20, 20}, scissor = full},
		}
		spans := [1][2]int{{0, 3}}
		clear_bgra := [4]u8{153, 102, 51, 102} // clear (r 0.2, g 0.4, b 0.6, a 0.4)
		got, _, ok := render(t, &g, draws[:], spans[:], {0.2, 0.4, 0.6, 0.4})
		if !ok {
			return
		}
		defer delete(got)
		// Premultiplied source-over with One / OneMinusSourceAlpha, rounded to UNorm8 after every
		// draw. The documented tolerance is one level per channel for floating-point rounding.
		dst := [4]f64{f64(clear_bgra[0]), f64(clear_bgra[1]), f64(clear_bgra[2]), f64(clear_bgra[3])}
		for d in draws {
			src := colors[d.page]
			for c in 0 ..< 4 {
				v := f64(src[c]) + dst[c] * (1 - f64(src[3]) / 255)
				dst[c] = math.round(clamp(v, 0, 255))
			}
		}
		for y in 0 ..< 64 {
			for x in 0 ..< 64 {
				px := at(got, 64, x, y)
				inside := x >= 20 && x < 28 && y >= 20 && y < 28
				for c in 0 ..< 4 {
					want := dst[c] if inside else f64(clear_bgra[c])
					if abs(f64(px[c]) - want) > 1 {
						testing.expectf(t, false, "pixel (%d,%d) channel %d is %d, want %.0f (+-1)", x, y, c, px[c], want)
						return
					}
				}
			}
		}
	}

	// ---- lifecycle -------------------------------------------------------------------------------------

	@(test)
	lifecycle_balance :: proc(t: ^testing.T) {
		r: gpu.Renderer
		if reason := m.renderer_init(&r); reason != "" {
			defer delete(reason)
			testing.expectf(t, false, "renderer (no Metal device?): %s", reason)
			return
		}
		defer m.renderer_destroy(&r)
		h: Test_Hooks
		test_attach(&h)
		defer test_detach()
		h.renderer_tag, h.encoder_tag = 1, 1
		delta :: proc(h: ^Test_Hooks, a0, r0: int) -> (int, int) {
			return h.acquired - a0, h.released - r0
		}
		p: Pipeline
		testing.expect_value(t, init(nil, &r), Error.Bad_Input)
		testing.expect_value(t, init(&p, nil), Error.Bad_Input)
		// Every acquisition cutoff, nil and fail-after: failure publishes nothing and balances.
		for k in 1 ..= 7 {
			a0, r0 := h.acquired, h.released
			test_arm_nil_at(k)
			testing.expect_value(t, init(&p, &r), Error.Metal)
			a, rl := delta(&h, a0, r0)
			testing.expectf(t, a == k - 1 && rl == k - 1 && p == (Pipeline{}) && !test_armed(), "nil at %d: %d/%d", k, a, rl)
			a0, r0 = h.acquired, h.released
			test_arm_fail_after(k)
			testing.expect_value(t, init(&p, &r), Error.Metal)
			a, rl = delta(&h, a0, r0)
			testing.expectf(t, a == k && rl == k && p == (Pipeline{}) && !test_armed(), "fail after %d: %d/%d", k, a, rl)
		}
		a0, r0 := h.acquired, h.released
		testing.expect_value(t, init(&p, &r), Error.None)
		a, rl := delta(&h, a0, r0)
		testing.expectf(t, a == 7 && rl == 5, "success init: %d/%d", a, rl)
		a0, r0 = h.acquired, h.released
		testing.expect_value(t, init(&p, &r), Error.Already_Live)
		a, rl = delta(&h, a0, r0)
		testing.expectf(t, a == 0 && rl == 0, "double init changed the balance: %d/%d", a, rl)
		// Texture creation outcomes: 1/0, nil descriptor 0/0, nil texture 0/0, rejection 1/1.
		tex: Texture
		outcomes := [?]struct {
			arm:  int,
			want: Error,
			a, r: int,
		}{{1, .Metal, 0, 0}, {2, .Metal, 0, 0}, {3, .Unsupported, 1, 1}, {0, .None, 1, 0}}
		for o in outcomes {
			a0, r0 = h.acquired, h.released
			switch o.arm {
			case 1:
				test_arm_nil_descriptor()
			case 2:
				test_arm_nil_texture()
			case 3:
				test_arm_reject_texture()
			}
			testing.expect_value(t, create(&p, &tex, {8, 8}), o.want)
			a, rl = delta(&h, a0, r0)
			testing.expectf(t, a == o.a && rl == o.r, "create arm %d: %d/%d", o.arm, a, rl)
			if o.want != .None {
				testing.expect(t, tex == (Texture{}), "a failed create must leave the destination empty")
			}
		}
		testing.expect_value(t, create(&p, &tex, {8, 8}), Error.Already_Live)
		testing.expect_value(t, create(&p, nil, {8, 8}), Error.Bad_Input)
		empty: Texture
		testing.expect_value(t, create(&p, &empty, {0, 8}), Error.Bad_Input)
		testing.expect_value(t, create(&p, &empty, {8, -1}), Error.Bad_Input)
		testing.expect_value(t, create(&p, &empty, {MAX_DIM + 1, 8}), Error.Unsupported)
		testing.expect(t, borrow_texture(&empty) == nil && borrow_texture(nil) == nil && borrow_texture(&tex) == tex.tex, "borrow")
		// Releasing is independent of the pipeline; cleanup is idempotent and tolerates nil.
		a0, r0 = h.acquired, h.released
		destroy(&p)
		a, rl = delta(&h, a0, r0)
		testing.expectf(t, a == 0 && rl == 2 && p == (Pipeline{}), "live destroy: %d/%d", a, rl)
		destroy(&p)
		destroy(nil)
		release(nil)
		a0, r0 = h.acquired, h.released
		release(&tex)
		release(&tex)
		a, rl = delta(&h, a0, r0)
		testing.expectf(t, a == 0 && rl == 1 && tex == (Texture{}), "live release: %d/%d", a, rl)
		testing.expect_value(t, h.acquired, h.released)
		// A dead renderer is not ready; destroy still works afterwards.
		r.state = .Draining
		testing.expect_value(t, init(&p, &r), Error.Not_Ready)
		r.state = .Ready
	}

	// ---- allocation and timing ---------------------------------------------------------------------------

	@(test)
	no_heap_in_hot_path :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		NS.scoped_autoreleasepool()
		_, enc := begin(&g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		draws := scene(&g, 7, 200, 1)
		defer delete(draws)
		// Warm once, then measure the second preflight and emission under a tracking allocator.
		warm, werr := preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], draws)
		if !testing.expect_value(t, werr, Error.None) {
			return
		}
		testing.expect_value(t, emit_prepared(&warm, 0, len(draws)), Error.None)
		capture_reset(&g)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		pre_err, emit_err: Error
		stats: Stats
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = mem.tracking_allocator(&track)
			view: Prepared
			view, pre_err = preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], draws)
			emit_err = emit_prepared(&view, 0, len(draws), &stats)
		}
		testing.expect_value(t, pre_err, Error.None)
		testing.expect_value(t, emit_err, Error.None)
		testing.expect_value(t, stats.draws, u64(len(draws)))
		testing.expect_value(t, track.total_allocation_count, i64(0))
		testing.expect_value(t, count_events(&g, .Replace), 0) // zero extra uploads
	}

	// Reports CPU timing of preflight plus emission for short, long, alternating and multipage
	// fixtures (median and p95 over repeated runs, excluding setup, waits and readback). The
	// numbers are evidence for the coordinator's matched comparison; the test only fails on
	// invalid measurements. Meaningful with -o:speed.
	@(test)
	perf_report :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) {
			return
		}
		Fixture :: struct {
			name:  string,
			draws: []Draw,
		}
		short := make([dynamic]Draw)
		defer delete(short)
		append_draws(&short, 10, 0, 0)
		long := make([dynamic]Draw)
		defer delete(long)
		append_draws(&long, 1000, 0, 0)
		alt := make([dynamic]Draw)
		defer delete(alt)
		for i in 0 ..< 200 {
			append_draws(&alt, 1, i % 2, i % 4)
		}
		multi := scene(&g, 99, 600, 1)
		defer delete(multi)
		fixtures := [?]Fixture{{"short", short[:]}, {"long", long[:]}, {"alternating", alt[:]}, {"multipage", multi}}
		SAMPLES :: 64
		for f in fixtures {
			samples: [SAMPLES]i64
			NS.scoped_autoreleasepool()
			_, enc := begin(&g, {0, 0, 0, 0})
			if !testing.expect(t, enc != nil, "encoder") {
				return
			}
			for i in 0 ..< SAMPLES {
				start := time.tick_now()
				view, err := preflight(&g.p, enc, g.target, {64, 64}, g.pages[:], f.draws)
				if err == .None {
					_ = emit_prepared(&view, 0, len(f.draws))
				}
				samples[i] = i64(time.tick_since(start))
				capture_reset(&g)
				testing.expect_value(t, err, Error.None)
			}
			enc->endEncoding()
			slice.sort(samples[:])
			testing.expect(t, samples[SAMPLES / 2] > 0, "timer resolution")
			fmt.printfln("PERF %s records=%d samples=%d median_ns=%d p95_ns=%d", f.name, len(f.draws), SAMPLES, samples[SAMPLES / 2], samples[SAMPLES * 95 / 100])
		}
	}
}
