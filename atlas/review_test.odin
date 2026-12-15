#+build darwin
#+test
#+vet !unused-imports
package gekko_atlas

// Review-driven real-Metal tests: malformed slice headers, the full set of attachment and aliasing
// rejections, test-owned blit readback from Private targets, rectangular subrectangle uploads,
// a partial replacement after GPU completion, and 1x/2x translucent batched-versus-one-record
// parity. Names referenced by check.py's mutation controls: malformed_slice_headers,
// preflight_target_variants, rv_partial_replace_after_completion.

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:testing"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	// rv_blit_read encodes the test's own blit of a whole texture into CPU-visible storage, commits
	// and waits, and returns tightly packed BGRA rows. atlas never does any of this.
	rv_blit_read :: proc(t: ^testing.T, g: ^Rig, tex: ^MTL.Texture) -> (img: []u8, ok: bool) {
		w, h := int(tex->width()), int(tex->height())
		stride := 4 * w
		buf := g.r.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
		if !testing.expect(t, buf != nil, "readback buffer allocation") {
			return
		}
		defer buf->release()
		cmd := g.r.queue->commandBuffer()
		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(
			tex, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
			buf, 0, NS.UInteger(stride), NS.UInteger(stride * h),
		)
		blit->endEncoding()
		if !testing.expect(t, submit(cmd), "blit did not complete") {
			return
		}
		img = make([]u8, stride * h)
		copy(img, ([^]u8)(buf->contents())[:stride * h])
		return img, true
	}

	// rv_private_target replaces the rig's Shared target with a Private one that the CPU cannot see.
	rv_private_target :: proc(t: ^testing.T, g: ^Rig) -> bool {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, NS.UInteger(g.tw), NS.UInteger(g.th), false)
		if !testing.expect(t, td != nil, "descriptor") {
			return false
		}
		td->setUsage({.RenderTarget, .ShaderRead})
		td->setStorageMode(.Private)
		tex := g.r.device->newTextureWithDescriptor(td)
		if !testing.expect(t, tex != nil, "private target allocation") {
			return false
		}
		g.target->release()
		g.target = tex
		return true
	}

	// rv_render draws spans on a fresh pass, submits and waits, then reads the target by blit.
	rv_render :: proc(t: ^testing.T, g: ^Rig, draws: []Draw, spans: [][2]int, clear: [4]f64) -> (img: []u8, stats: Stats, ok: bool) {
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
		img, ok = rv_blit_read(t, g, g.target)
		return img, stats, ok
	}

	// ---- malformed slice headers -------------------------------------------------------------------------

	@(test)
	malformed_slice_headers :: proc(t: ^testing.T) {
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
		backing: [64]u8
		Case :: struct {
			name:     string,
			textures: []Texture,
			draws:    []Draw,
		}
		neg_draws := transmute([]Draw)runtime.Raw_Slice{data = &one[0], len = -1}
		nil_draws := transmute([]Draw)runtime.Raw_Slice{data = nil, len = 1}
		neg_nil_draws := transmute([]Draw)runtime.Raw_Slice{data = nil, len = -1}
		neg_pages := transmute([]Texture)runtime.Raw_Slice{data = &g.pages[0], len = -1}
		nil_pages := transmute([]Texture)runtime.Raw_Slice{data = nil, len = 3}
		cases := [?]Case {
			{"negative draw length", g.pages[:], neg_draws},
			{"positive draw length with nil data", g.pages[:], nil_draws},
			{"negative draw length with nil data", g.pages[:], neg_nil_draws},
			{"negative texture length", neg_pages, one[:]},
			{"positive texture length with nil data", nil_pages, one[:]},
			{"negative texture length with empty draws", neg_pages, nil},
			{"positive texture length with nil data and empty draws", nil_pages, nil},
		}
		capture_reset(&g)
		for c in cases {
			view, err := preflight(&g.p, enc, g.target, px, c.textures, c.draws)
			testing.expectf(t, err == .Bad_Input, "%s: got %v want Bad_Input", c.name, err)
			testing.expectf(t, ind_view_is_zero(view), "%s: a failed preflight returned a nonzero view", c.name)
		}
		// The source slice of upload has the same malformed shapes.
		neg_src := transmute([]u8)runtime.Raw_Slice{data = &backing[0], len = -1}
		nil_src := transmute([]u8)runtime.Raw_Slice{data = nil, len = 4}
		testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, 1, 1}, neg_src, 0, 4), Error.Bad_Input)
		testing.expect_value(t, upload(&g.p, &g.pages[0], {0, 0, 1, 1}, nil_src, 0, 4), Error.Bad_Input)
		testing.expect_value(t, g.h.n, 0) // no replacement, no encoder call of any kind
		// The pass stays usable: a valid span afterwards renders exactly.
		view, err := preflight(&g.p, enc, g.target, px, g.pages[:], one[:])
		if testing.expect_value(t, err, Error.None) {
			testing.expect_value(t, emit_prepared(&view, 0, 1), Error.None)
		}
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "command did not complete") {
			return
		}
		got := read_tex(g.target)
		defer delete(got)
		want := expected_opaque(&g, one[:], {0, 0, 0, 0})
		defer delete(want)
		diff_images(t, "valid span after malformed headers", got, want, g.tw)
	}

	// ---- attachment and aliasing rejections ----------------------------------------------------------------

	rv_texture :: proc(g: ^Rig, typ: int, samples, array_len: int, usage: MTL.TextureUsage, storage: MTL.StorageMode) -> ^MTL.Texture {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, NS.UInteger(64), NS.UInteger(64), false)
		if td == nil {
			return nil
		}
		td->setTextureType(MTL.TextureType(typ)) // 2 is 2D, 3 is 2DArray, 4 is 2DMultisample
		td->setSampleCount(NS.UInteger(samples))
		if array_len > 1 {
			td->setArrayLength(NS.UInteger(array_len))
		}
		td->setUsage(usage)
		td->setStorageMode(storage)
		return g.r.device->newTextureWithDescriptor(td)
	}

	@(test)
	preflight_target_variants :: proc(t: ^testing.T) {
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
		good := Draw{page = 0, atlas = {0, 0}, size = {4, 4}, origin = {1, 1}, scissor = {0, 0, 64, 64}}
		one := [1]Draw{good}
		px := [2]int{64, 64}
		expect_reject :: proc(t: ^testing.T, g: ^Rig, label: string, enc: ^gpu.Encoder, target: ^MTL.Texture, pages: []Texture, draws: []Draw, want: Error) {
			view, err := preflight(&g.p, enc, target, {64, 64}, pages, draws)
			testing.expectf(t, err == want, "%s: got %v want %v", label, err, want)
			testing.expectf(t, ind_view_is_zero(view), "%s: a failed preflight returned a nonzero view", label)
		}
		capture_reset(&g)

		// Wrong attachment kind: multisample, array and memoryless are all unsupported.
		msaa := rv_texture(&g, 4, 4, 1, {.RenderTarget}, .Private)
		if testing.expect(t, msaa != nil, "multisample target allocation") {
			defer msaa->release()
			expect_reject(t, &g, "multisample target", enc, msaa, g.pages[:], one[:], .Unsupported)
		}
		arr := rv_texture(&g, 3, 1, 2, {.RenderTarget}, .Private)
		if testing.expect(t, arr != nil, "array target allocation") {
			defer arr->release()
			expect_reject(t, &g, "2D array target", enc, arr, g.pages[:], one[:], .Unsupported)
		}
		memoryless := rv_texture(&g, 2, 1, 1, {.RenderTarget}, .Memoryless)
		if testing.expect(t, memoryless != nil, "memoryless target allocation") {
			defer memoryless->release()
			expect_reject(t, &g, "memoryless target", enc, memoryless, g.pages[:], one[:], .Unsupported)
		}

		// Texture views: a view of the target as a source page, and the target given as a view of a page.
		view_of_target := g.target->newTextureViewWithPixelFormat(m.PIXEL_FORMAT)
		if testing.expect(t, view_of_target != nil, "view of the target") {
			defer view_of_target->release()
			pages := g.pages
			pages[2] = Texture{tex = view_of_target, device = g.p.device, size = {64, 64}}
			hook_tag_set(&pages[2], 1)
			alias_draw := good
			alias_draw.page = 2
			expect_reject(t, &g, "source is a view of the target", enc, g.target, pages[:], {alias_draw}, .Bad_Input)
			pages[2] = Texture{tex = g.target, device = g.p.device, size = {64, 64}}
			hook_tag_set(&pages[2], 1)
			expect_reject(t, &g, "target is a view of the source", enc, view_of_target, pages[:], {alias_draw}, .Bad_Input)
		}

		// Device identity: a simulated foreign target is refused independently of the encoder.
		g.h.target_tag = 2
		expect_reject(t, &g, "foreign target", enc, g.target, g.pages[:], one[:], .Foreign)
		g.h.target_tag = 0
		g.h.encoder_tag = 2
		expect_reject(t, &g, "foreign encoder", enc, g.target, g.pages[:], one[:], .Foreign)
		g.h.encoder_tag = 1
		testing.expect_value(t, g.h.n, 0) // no encoder mutation of any kind

		// All variants left the pass usable.
		view, err := preflight(&g.p, enc, g.target, px, g.pages[:], one[:])
		if testing.expect_value(t, err, Error.None) {
			testing.expect_value(t, emit_prepared(&view, 0, 1), Error.None)
		}
	}

	// ---- rectangular subrectangle uploads, read back by blit ------------------------------------------------

	@(test)
	rv_rect_subrect_upload_blit :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) {
			return
		}
		RW :: 40
		RH :: 24
		tex: Texture
		defer release(&tex)
		if !testing.expect_value(t, create(&g.p, &tex, {RW, RH}), Error.None) {
			return
		}
		want := make([][4]u8, RW * RH)
		defer delete(want)
		sentinel := make([]u8, 4 * RW * RH)
		defer delete(sentinel)
		for i in 0 ..< len(sentinel) {
			sentinel[i] = 0xA5
		}
		for i in 0 ..< len(want) {
			want[i] = {0xA5, 0xA5, 0xA5, 0xA5}
		}
		if !testing.expect_value(t, upload(&g.p, &tex, {0, 0, RW, RH}, sentinel, 0, 4 * RW), Error.None) {
			return
		}
		place :: proc(t: ^testing.T, g: ^Rig, tex: ^Texture, want: [][4]u8, x, y, w, h, offset, stride, extra, seed: int) -> bool {
			backing := make([]u8, offset + (h - 1) * stride + 4 * w + extra)
			defer delete(backing)
			for i in 0 ..< len(backing) {
				backing[i] = 0xEE // padding that must never reach the texture
			}
			for j in 0 ..< h {
				for i in 0 ..< w {
					for c in 0 ..< 4 {
						v := u8(1 + (j * 37 + i * 11 + c * 3 + seed) % 200)
						backing[offset + j * stride + 4 * i + c] = v
						want[(y + j) * RW + x + i][c] = v
					}
				}
			}
			return testing.expect_value(t, upload(&g.p, tex, {x, y, w, h}, backing, offset, stride), Error.None)
		}
		// interior with padding and trailing bytes; bottom-right corner exact; one tall column; one-row tail.
		if !place(t, &g, &tex, want, 5, 3, 10, 7, 7, 52, 5, 1) ||
		   !place(t, &g, &tex, want, 30, 16, 10, 8, 2, 44, 0, 2) ||
		   !place(t, &g, &tex, want, 0, 0, 3, 24, 0, 16, 0, 3) ||
		   !place(t, &g, &tex, want, 0, 23, RW, 1, 3, 4 * RW, 0, 4) {
			return
		}
		got, ok := rv_blit_read(t, &g, borrow_texture(&tex))
		if !ok {
			return
		}
		defer delete(got)
		for y in 0 ..< RH {
			for x in 0 ..< RW {
				if at(got, RW, x, y) != want[y * RW + x] {
					testing.expectf(t, false, "texel (%d,%d) is %v, want %v", x, y, at(got, RW, x, y), want[y * RW + x])
					return
				}
			}
		}
	}

	// ---- partial replacement after GPU completion ---------------------------------------------------------

	@(test)
	rv_partial_replace_after_completion :: proc(t: ^testing.T) {
		g: Rig
		defer rig_down(t, &g)
		if !rig_up(t, &g) || !fill_pages(t, &g) || !rv_private_target(t, &g) {
			return
		}
		draws := [1]Draw{{page = 0, atlas = {0, 0}, size = {PAGE_DIM, PAGE_DIM}, origin = {8, 8}, scissor = {0, 0, 64, 64}}}
		spans := [1][2]int{{0, 1}}
		before, _, ok := rv_render(t, &g, draws[:], spans[:], {0, 0, 0, 0})
		if !ok {
			return
		}
		defer delete(before)
		want_before := expected_opaque(&g, draws[:], {0, 0, 0, 0})
		defer delete(want_before)
		if !diff_images(t, "page before the replacement", before, want_before, g.tw) {
			return
		}
		// The first submission completed (rv_render waited), so the page may be modified now.
		rx, ry, rw, rh, offset, stride := 4, 5, 6, 3, 5, 28
		backing := make([]u8, offset + (rh - 1) * stride + 4 * rw + 3)
		defer delete(backing)
		for i in 0 ..< len(backing) {
			backing[i] = 0xEE
		}
		patch: [6 * 3][4]u8
		for j in 0 ..< rh {
			for i in 0 ..< rw {
				px := [4]u8{u8(210 - i * 9), u8(30 + j * 40), u8(90 + i * 7 + j), 255}
				patch[j * rw + i] = px
				copy(backing[offset + j * stride + 4 * i:], px[:])
			}
		}
		if !testing.expect_value(t, upload(&g.p, &g.pages[0], {rx, ry, rw, rh}, backing, offset, stride), Error.None) {
			return
		}
		after, _, ok2 := rv_render(t, &g, draws[:], spans[:], {0, 0, 0, 0})
		if !ok2 {
			return
		}
		defer delete(after)
		want_after := slice.clone(want_before)
		defer delete(want_after)
		for j in 0 ..< rh {
			for i in 0 ..< rw {
				copy(want_after[4 * ((8 + ry + j) * g.tw + 8 + rx + i):], patch[j * rw + i][:])
			}
		}
		diff_images(t, "page after the partial replacement", after, want_after, g.tw)
		testing.expect(t, !slice.equal(before, after), "the replacement changed nothing")
		// The page itself, read by blit, shows the patch and untouched neighbors.
		page_img, read := rv_blit_read(t, &g, borrow_texture(&g.pages[0]))
		if !read {
			return
		}
		defer delete(page_img)
		for y in 0 ..< PAGE_DIM {
			for x in 0 ..< PAGE_DIM {
				want_px := pat(0, x, y)
				if x >= rx && x < rx + rw && y >= ry && y < ry + rh {
					want_px = patch[(y - ry) * rw + (x - rx)]
				}
				if at(page_img, PAGE_DIM, x, y) != want_px {
					testing.expectf(t, false, "page texel (%d,%d) is %v, want %v", x, y, at(page_img, PAGE_DIM, x, y), want_px)
					return
				}
			}
		}
	}

	// ---- translucent batched-versus-one-record parity at 1x and 2x ----------------------------------------------

	@(test)
	rv_translucent_batched_equals_single :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			ok_up := rig_up(t, &g, 64 * scale, 64 * scale)
			defer rig_down(t, &g)
			if !ok_up || !rv_private_target(t, &g) {
				return
			}
			// Premultiplied translucent pages (independent_test.odin ind_tex): every color channel <= alpha.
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
			draws := scene(&g, 77, 120, scale)
			defer delete(draws)
			// Union of every draw's visible footprint, to check the exterior is untouched and ink exists.
			covered := make([]bool, g.tw * g.th)
			defer delete(covered)
			for d in draws {
				for y in int(d.scissor[1]) ..< int(d.scissor[3]) {
					for x in int(d.scissor[0]) ..< int(d.scissor[2]) {
						lx, ly := x - int(d.origin.x), y - int(d.origin.y)
						if lx >= 0 && ly >= 0 && lx < int(d.size.x) && ly < int(d.size.y) {
							covered[y * g.tw + x] = true
						}
					}
				}
			}
			clears := [2][4]f64{{0, 0, 0, 0}, {0.4, 0.2, 0.6, 0.4}}
			bgra := [2][4]u8{{0, 0, 0, 0}, {153, 51, 102, 102}}
			for clear, ci in clears {
				batched := [1][2]int{{0, len(draws)}}
				img1, _, ok1 := rv_render(t, &g, draws, batched[:], clear)
				if !ok1 {
					return
				}
				defer delete(img1)
				singles := make([dynamic][2]int)
				defer delete(singles)
				for i in 0 ..< len(draws) {
					append(&singles, [2]int{i, 1})
				}
				img2, _, ok2 := rv_render(t, &g, draws, singles[:], clear)
				if !ok2 {
					return
				}
				defer delete(img2)
				label := fmt.tprintf("translucent scale %dx clear %d", scale, ci)
				testing.expectf(t, slice.equal(img1, img2), "%s: batched and one-record spans differ", label)
				ink := 0
				for y in 0 ..< g.th {
					for x in 0 ..< g.tw {
						px := at(img1, g.tw, x, y)
						if !covered[y * g.tw + x] {
							if px != bgra[ci] {
								testing.expectf(t, false, "%s: untouched exterior pixel (%d,%d) is %v, want %v", label, x, y, px, bgra[ci])
								return
							}
						} else if px != bgra[ci] {
							ink += 1
						}
					}
				}
				testing.expectf(t, ink > 0, "%s: no pixel changed from the clear", label)
			}
		}
	}
}
