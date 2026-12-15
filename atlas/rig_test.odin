#+build darwin
#+test
#+vet !unused-imports
package gekko_atlas

// Shared real-Metal fixture. A real renderer, a real pipeline, three 16x16 page textures and a
// Private BGRA8 render target (read back by a test-owned blit into a CPU-visible buffer).
// Only the harness submits, waits and reads back; atlas itself never does. Missing Metal FAILS;
// it is never a skip. Run with -define:ATLAS_TEST_HOOKS=true (capture, failure injection and balance counters)
// and -define:ODIN_TEST_THREADS=1 (the hook context is process-global).

import "core:testing"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Imported tests must also compile in applications without instrumentation.
when HOOKS {
	PAGE_DIM :: 16

	Rig :: struct {
		r:      gpu.Renderer,
		live:   bool,
		h:      Test_Hooks,
		events: []Trace_Event,
		p:      Pipeline,
		pages:  [3]Texture,
		target: ^MTL.Texture,
		tw, th: int,
	}

	// Scissor ids of the batch fixtures. Id 0 is the full target of the 64x64 rig.
	SCISSORS :: [5][4]u32{{0, 0, 64, 64}, {0, 0, 32, 32}, {8, 8, 40, 40}, {4, 4, 60, 20}, {1, 1, 2, 2}}

	rig_up :: proc(t: ^testing.T, g: ^Rig, tw := 64, th := 64) -> bool {
		g.tw, g.th = tw, th
		if reason := m.renderer_init(&g.r); reason != "" {
			defer delete(reason)
			testing.expectf(t, false, "renderer (no Metal device?): %s", reason)
			return false
		}
		g.live = true
		g.events = make([]Trace_Event, 16384)
		g.h.events = g.events
		test_attach(&g.h)
		g.h.renderer_tag, g.h.encoder_tag = 1, 1
		if !testing.expect(t, gpu.unified_memory(&g.r), "unified memory is required for direct readback") {
			return false
		}
		if !testing.expect_value(t, init(&g.p, &g.r), Error.None) {
			return false
		}
		for i in 0 ..< len(g.pages) {
			if !testing.expect_value(t, create(&g.p, &g.pages[i], {PAGE_DIM, PAGE_DIM}), Error.None) {
				return false
			}
		}
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, NS.UInteger(tw), NS.UInteger(th), false)
		if td == nil {
			return false
		}
		td->setUsage({.RenderTarget, .ShaderRead})
		td->setStorageMode(.Private) // CPU access only through read_tex's blit
		g.target = g.r.device->newTextureWithDescriptor(td)
		return testing.expect(t, g.target != nil, "target allocation")
	}

	// rig_down releases everything and reports whether acquisitions balanced and nothing overflowed.
	rig_down :: proc(t: ^testing.T, g: ^Rig) {
		for i in 0 ..< len(g.pages) {
			release(&g.pages[i])
		}
		destroy(&g.p)
		if g.target != nil {
			g.target->release()
			g.target = nil
		}
		testing.expectf(t, g.h.acquired == g.h.released, "unbalanced acquisitions: acquired %d released %d", g.h.acquired, g.h.released)
		testing.expect(t, !g.h.overflow, "capture or tag table overflow")
		test_detach()
		delete(g.events)
		if g.live {
			m.renderer_destroy(&g.r)
			g.live = false
		}
	}

	pat :: proc(pg, x, y: int) -> [4]u8 {
		return {u8((x * 13 + pg * 50 + 1) % 251), u8((y * 11 + 7) % 251), u8(((x + y) * 5 + pg * 20 + 3) % 251), 255}
	}

	// fill_pages writes the opaque pattern into every page.
	fill_pages :: proc(t: ^testing.T, g: ^Rig) -> bool {
		buf: [4 * PAGE_DIM * PAGE_DIM]u8
		for pg in 0 ..< len(g.pages) {
			for y in 0 ..< PAGE_DIM {
				for x in 0 ..< PAGE_DIM {
					px := pat(pg, x, y)
					copy(buf[4 * (y * PAGE_DIM + x):], px[:])
				}
			}
			if !testing.expect_value(t, upload(&g.p, &g.pages[pg], {0, 0, PAGE_DIM, PAGE_DIM}, buf[:], 0, 4 * PAGE_DIM), Error.None) {
				return false
			}
		}
		return true
	}

	// begin opens a clear/store pass on the target and the full viewport and scissor.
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

	// read_tex is the test-owned blit readback: the texture is copied by a blit encoder into a
	// CPU-visible Shared buffer, then the harness commits and waits. Textures (render targets
	// included) therefore need no CPU-visible storage of their own. Returns nil on any failure.
	read_tex :: proc(tex: ^MTL.Texture) -> []u8 {
		NS.scoped_autoreleasepool()
		w, h := int(tex->width()), int(tex->height())
		dev := tex->device()
		queue := dev->newCommandQueue()
		if queue == nil {
			return nil
		}
		defer queue->release()
		bytes := 4 * w * h
		buffer := dev->newBufferWithLength(NS.UInteger(bytes), MTL.ResourceOptions{})
		if buffer == nil {
			return nil
		}
		defer buffer->release()
		cmd := queue->commandBuffer()
		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(
			tex, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
			buffer, 0, NS.UInteger(4 * w), NS.UInteger(bytes),
		)
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		if cmd->status() != .Completed {
			return nil
		}
		out := make([]u8, bytes)
		copy(out, ([^]byte)(buffer->contents())[:bytes])
		return out
	}

	at :: proc(img: []u8, w, x, y: int) -> [4]u8 {
		i := 4 * (y * w + x)
		return {img[i], img[i + 1], img[i + 2], img[i + 3]}
	}

	// capture_reset clears the capture and the hook counters used by one measurement.
	capture_reset :: proc(g: ^Rig) {
		g.h.n = 0
	}

	// count_events counts captured events of one kind.
	count_events :: proc(g: ^Rig, kind: Ev) -> int {
		n := 0
		for i in 0 ..< g.h.n {
			if g.events[i].kind == int(kind) {
				n += 1
			}
		}
		return n
	}

	// span_draws builds `n` records of page `page` and scissor id `sc` (see SCISSORS).
	append_draws :: proc(out: ^[dynamic]Draw, n, page, sc: int) {
		scissors := SCISSORS
		for k in 0 ..< n {
			append(out, Draw {
				page    = u32(page),
				atlas   = {0, 0},
				size    = {4, 4},
				origin  = {i32(k % 8), i32((k / 8) % 8)},
				scissor = scissors[sc],
			})
		}
	}

	// run_span preflights the draws on a fresh unsubmitted encoder, emits spans (first, count) in
	// order and ends the encoder. Nothing is committed. Returns the stats the production code saw.
	run_span :: proc(t: ^testing.T, g: ^Rig, draws: []Draw, spans: [][2]int) -> (stats: Stats, ok: bool) {
		NS.scoped_autoreleasepool()
		_, enc := begin(g, {0, 0, 0, 0})
		if !testing.expect(t, enc != nil, "encoder") {
			return
		}
		defer enc->endEncoding()
		view, err := preflight(&g.p, enc, g.target, {g.tw, g.th}, g.pages[:], draws)
		if !testing.expect_value(t, err, Error.None) {
			return
		}
		for s in spans {
			if !testing.expect_value(t, emit_prepared(&view, s[0], s[1], &stats), Error.None) {
				return
			}
		}
		return stats, true
	}
}
