#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Shared real-Metal fixture. A real renderer, a Store and a Shared BGRA8 render target that is read
// back with getBytes after the harness submits and waits. Only the harness submits, waits and
// reads back; the store never does. Missing Metal FAILS; it is never a skip. Direct getBytes
// readback needs unified memory and fails clearly without it. Run with
// -define:QUAD_STORE_TEST_HOOKS=true (capture, failure injection, the limit override and the
// balance counters) and -define:ODIN_TEST_THREADS=1 (the hook context is process-global).

import "core:testing"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	Rig :: struct {
		r:      gpu.Renderer,
		live:   bool,
		h:      Test_Hooks,
		events: []Trace_Event,
		s:      Store,
		target: ^MTL.Texture,
		tw, th: int, // exact pixel extent
		lw, lh: f64, // logical extent in points
	}

	// Pixel extent tw x th at `scale` pixels per logical point.
	rig_up :: proc(t: ^testing.T, g: ^Rig, tw := 64, th := 48, scale := 1) -> bool {
		g.tw, g.th = tw, th
		g.lw, g.lh = f64(tw) / f64(scale), f64(th) / f64(scale)
		if reason := m.renderer_init(&g.r); reason != "" {
			defer delete(reason)
			testing.expectf(t, false, "renderer (no Metal device?): %s", reason)
			return false
		}
		g.live = true
		g.events = make([]Trace_Event, 16384)
		g.h.events = g.events
		test_attach(&g.h)
		if !testing.expect(t, gpu.unified_memory(&g.r), "unified memory is required for direct readback") {
			return false
		}
		if !testing.expect_value(t, init(&g.s, &g.r), Error.None) {
			return false
		}
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, NS.UInteger(tw), NS.UInteger(th), false)
		if td == nil {
			return false
		}
		td->setUsage({.RenderTarget, .ShaderRead})
		td->setStorageMode(.Shared)
		g.target = g.r.device->newTextureWithDescriptor(td)
		return testing.expect(t, g.target != nil, "target allocation")
	}

	// rig_down releases everything and reports whether acquisitions balanced and nothing overflowed.
	rig_down :: proc(t: ^testing.T, g: ^Rig) {
		destroy(&g.s)
		if g.target != nil {
			g.target->release()
			g.target = nil
		}
		testing.expectf(t, g.h.acquired == g.h.released, "unbalanced acquisitions: acquired %d released %d", g.h.acquired, g.h.released)
		testing.expect(t, !g.h.overflow, "capture overflow")
		test_detach()
		delete(g.events)
		if g.live {
			m.renderer_destroy(&g.r)
			g.live = false
		}
	}

	// begin opens a clear/store pass on the target with the full viewport and scissor.
	begin :: proc(g: ^Rig, clear: [4]f64) -> (cmd: ^MTL.CommandBuffer, enc: ^gpu.Encoder) {
		pass := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := pass->colorAttachments()->object(0)
		att->setTexture(g.target)
		att->setLoadAction(.Clear)
		att->setClearColor(MTL.ClearColor{clear[0], clear[1], clear[2], clear[3]})
		att->setStoreAction(.Store)
		cmd = g.r.queue->commandBuffer()
		enc = cmd->renderCommandEncoderWithDescriptor(pass)
		if enc != nil {
			gpu.restore_full(enc, {g.tw, g.th})
		}
		return
	}

	// submit is the harness's own commit and wait.
	submit :: proc(cmd: ^MTL.CommandBuffer) -> bool {
		cmd->commit()
		cmd->waitUntilCompleted()
		return cmd->status() == .Completed
	}

	read_tex :: proc(tex: ^MTL.Texture) -> []u8 {
		w, h := int(tex->width()), int(tex->height())
		buf := make([]u8, w * h * 4)
		tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(
			raw_data(buf),
			NS.UInteger(w * 4),
			MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}},
			0,
		)
		return buf
	}

	at :: proc(img: []u8, w, x, y: int) -> [4]u8 {
		i := 4 * (y * w + x)
		return {img[i], img[i + 1], img[i + 2], img[i + 3]}
	}

	capture_reset :: proc(g: ^Rig) {
		g.h.n = 0
	}

	count_events :: proc(g: ^Rig, kind: Ev) -> int {
		n := 0
		for i in 0 ..< g.h.n {
			if g.events[i].kind == int(kind) {
				n += 1
			}
		}
		return n
	}

	// A conspicuous record: drawing it anywhere is visible against every fixture color.
	sentinel :: proc(g: ^Rig) -> Record {
		rec, _ := prepare({0, 0, g.tw, g.th}, {g.tw, g.th}, {1, 0, 1, 1})
		return rec
	}

	// A visible logical quad with the host clip as the default full clip.
	quad :: proc(g: ^Rig, x, y, w, h: f64, rgba: [4]f32) -> gpu.Quad {
		return gpu.Quad{bounds = {x, y, w, h}, clip = {0, 0, g.lw, g.lh}, rgba = rgba}
	}

	// Prepare one record for a quad on this rig.
	record_of :: proc(g: ^Rig, q: gpu.Quad) -> (Record, bool) {
		box, ok := gpu.quad_pixel_box(q, g.lw, g.lh, g.tw, g.th)
		if !ok {
			return {}, false
		}
		return prepare(box, {g.tw, g.th}, q.rgba)
	}

	// One scene: ordered spans of logical quads with an optional independent draw between spans.
	Scene :: struct {
		clear: [4]f64,
		spans: [][]gpu.Quad,
		mid:   []gpu.Quad,
	}

	Layout :: struct {
		records: [dynamic]Record,
		spans:   [dynamic][2]int, // (first, count) of every accepted span
		origin:  [dynamic]int, // scene span index of each accepted span, in order
	}

	layout_free :: proc(l: ^Layout) {
		delete(l.records)
		delete(l.spans)
		delete(l.origin)
	}

	// Build the record array the way an application does: each run starts at a multiple of
	// RUN_ALIGNMENT behind sentinel padding, misses consume nothing and a tail sentinel follows.
	build_layout :: proc(t: ^testing.T, g: ^Rig, sc: ^Scene, l: ^Layout) -> bool {
		sent := sentinel(g)
		for sp, si in sc.spans {
			pad := (RUN_ALIGNMENT - len(l.records) % RUN_ALIGNMENT) % RUN_ALIGNMENT
			first := len(l.records) + pad
			n := 0
			for q in sp {
				if _, ok := record_of(g, q); ok {
					n += 1
				}
			}
			if n == 0 {
				continue // no padding is reserved for an empty span
			}
			for _ in 0 ..< pad {
				append(&l.records, sent)
			}
			for q in sp {
				if rec, ok := record_of(g, q); ok {
					append(&l.records, rec)
				}
			}
			append(&l.spans, [2]int{first, n})
			append(&l.origin, si)
		}
		for _ in 0 ..< 5 {
			append(&l.records, sent)
		}
		return testing.expect(t, true, "layout")
	}

	// Reference render: the immediate renderer path for identical logical inputs.
	render_reference :: proc(t: ^testing.T, g: ^Rig, sc: ^Scene) -> []u8 {
		NS.scoped_autoreleasepool()
		cmd, enc := begin(g, sc.clear)
		if !testing.expect(t, enc != nil, "reference encoder") {
			return nil
		}
		for sp, i in sc.spans {
			gpu.emit_quads(&g.r, enc, {g.lw, g.lh}, {g.tw, g.th}, sp, nil)
			if i + 1 < len(sc.spans) && len(sc.mid) > 0 {
				gpu.emit_quads(&g.r, enc, {g.lw, g.lh}, {g.tw, g.th}, sc.mid, nil)
			}
		}
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "reference command did not complete") {
			return nil
		}
		return read_tex(g.target)
	}

	// Store render: validate every span, upload once, encode the accepted spans in order with the
	// independent draw between scene spans, and read back after completion.
	render_store :: proc(t: ^testing.T, g: ^Rig, sc: ^Scene, l: ^Layout) -> []u8 {
		NS.scoped_autoreleasepool()
		if len(l.records) > 0 {
			_, err := upload(&g.s, l.records[:])
			if !testing.expect_value(t, err, Error.None) {
				return nil
			}
		}
		for sp in l.spans {
			if !testing.expect_value(t, validate_range(&g.s, sp[0], sp[1]), Error.None) {
				return nil
			}
		}
		cmd, enc := begin(g, sc.clear)
		if !testing.expect(t, enc != nil, "store encoder") {
			return nil
		}
		capture_reset(g)
		next := 0
		for si in 0 ..< len(sc.spans) {
			if next < len(l.spans) && l.origin[next] == si {
				if !testing.expect_value(t, encode(&g.s, enc, l.spans[next][0], l.spans[next][1]), Error.None) {
					enc->endEncoding()
					return nil
				}
				next += 1
			}
			if si + 1 < len(sc.spans) && len(sc.mid) > 0 {
				gpu.emit_quads(&g.r, enc, {g.lw, g.lh}, {g.tw, g.th}, sc.mid, nil)
			}
		}
		enc->endEncoding()
		if !testing.expect(t, submit(cmd), "store command did not complete") {
			return nil
		}
		return read_tex(g.target)
	}

	// expect_events checks the exact native calls of the accepted spans: one pipeline bind, one
	// slot-zero buffer bind at 32 * first and one four-vertex draw of `count` instances each.
	expect_events :: proc(t: ^testing.T, g: ^Rig, spans: [][2]int) -> bool {
		ok := true
		n := len(spans)
		ok &&= testing.expect_value(t, count_events(g, .Bind_Pipeline), n)
		ok &&= testing.expect_value(t, count_events(g, .Bind_Buffer), n)
		ok &&= testing.expect_value(t, count_events(g, .Draw), n)
		ok &&= testing.expect_value(t, g.h.n, 3 * n)
		if !ok {
			return false
		}
		for sp, i in spans {
			a, b, c := g.events[3 * i], g.events[3 * i + 1], g.events[3 * i + 2]
			ok &&= testing.expect_value(t, a.kind, int(Ev.Bind_Pipeline))
			ok &&= testing.expect(t, a.ptr == rawptr(g.s.pipeline), "pipeline identity")
			ok &&= testing.expect_value(t, b.kind, int(Ev.Bind_Buffer))
			ok &&= testing.expect(t, b.ptr == rawptr(g.s.buffer), "buffer identity")
			ok &&= testing.expect_value(t, int(b.v[0]), 32 * sp[0])
			ok &&= testing.expect_value(t, int(b.v[1]), 0)
			ok &&= testing.expect_value(t, c.kind, int(Ev.Draw))
			ok &&= testing.expect_value(t, int(c.v[0]), int(MTL.PrimitiveType.TriangleStrip))
			ok &&= testing.expect_value(t, int(c.v[1]), 0)
			ok &&= testing.expect_value(t, int(c.v[2]), 4)
			ok &&= testing.expect_value(t, int(c.v[3]), sp[1])
			ok &&= testing.expect_value(t, int(c.v[4]), 0)
		}
		return ok
	}

	// Exact comparison of two readbacks; reports the first differing pixel.
	same_image :: proc(t: ^testing.T, g: ^Rig, name: string, a, b: []u8) -> bool {
		if !testing.expectf(t, len(a) == len(b) && len(a) == 4 * g.tw * g.th, "%s: image sizes %d %d", name, len(a), len(b)) {
			return false
		}
		for i in 0 ..< len(a) {
			if a[i] != b[i] {
				p := i / 4
				x, y := p % g.tw, p / g.tw
				testing.expectf(t, false, "%s: pixel (%d,%d) channel %d: reference %v store %v", name, x, y, i % 4, at(a, g.tw, x, y), at(b, g.tw, x, y))
				return false
			}
		}
		return true
	}

	// run_scene is the full parity check: reference, store, exact BGRA equality and exact calls.
	run_scene :: proc(t: ^testing.T, g: ^Rig, name: string, sc: ^Scene) -> bool {
		l: Layout
		defer layout_free(&l)
		if !build_layout(t, g, sc, &l) {
			return false
		}
		ref := render_reference(t, g, sc)
		defer delete(ref)
		if ref == nil {
			return false
		}
		got := render_store(t, g, sc, &l)
		defer delete(got)
		if got == nil {
			return false
		}
		if !same_image(t, g, name, ref, got) {
			return false
		}
		return expect_events(t, g, l.spans[:])
	}
}
