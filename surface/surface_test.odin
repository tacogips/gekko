#+build darwin
#+test
#+vet !unused-imports
package gekko_surface

// Real-Metal tests. A real gpu.Renderer, a real Compositor and real command buffers run without
// a window: this file plays the window owner (a distinct shared destination cleared to magenta,
// its own command buffer, its own commit and wait) and reads every byte back. Missing Metal
// FAILS; it is never a skip. Run with -define:SURFACE_TEST_HOOKS=true (failure injection and
// effect counters) and -define:ODIN_TEST_THREADS=1 (the hook counters are process-global).
//
// Callback evidence: the completion block publishes with release semantics from the Metal
// thread; the harness consumes with acquire semantics, polls at most 500 ms after
// waitUntilCompleted and reports `missing producer callback` / `missing presentation callback`.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import "core:time"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Odin also loads test files when testing an importing package. Imports must
// stay at file scope even when the native hook suite is disabled.
when SURFACE_TEST_HOOKS {
	// ---- rig ----------------------------------------------------------------------------------------

	Rig :: struct {
		r:      gpu.Renderer,
		c:      Compositor,
		r_live: bool,
	}

	rig_up :: proc(t: ^testing.T, g: ^Rig, with_compositor := true) -> bool {
		hooks_reset()
		if reason := m.renderer_init(&g.r); reason != "" {
			defer delete(reason)
			testing.expectf(t, false, "renderer (no Metal device?): %s", reason)
			return false
		}
		g.r_live = true
		if with_compositor {
			if !testing.expect_value(t, init(&g.c, &g.r), Error.None) {
				return false
			}
		}
		return true
	}

	rig_down :: proc(g: ^Rig) {
		destroy(&g.c)
		if g.r_live {
			m.renderer_destroy(&g.r)
			g.r_live = false
		}
	}

	// ---- completion mailbox -------------------------------------------------------------------------

	Mailbox :: struct {
		state: u32, // 0 pending, 1 completed, 2 any other terminal result
		calls: u32,
		block: ^NS.Block,
	}

	mailbox_done :: proc "c" (user: rawptr, cmd: ^gpu.Command) {
		context = runtime.default_context()
		mb := (^Mailbox)(user)
		ok := gpu.completed(cmd)
		intrinsics.atomic_add(&mb.calls, 1)
		intrinsics.atomic_store_explicit(&mb.state, 1 if ok else 2, .Release)
	}

	mailbox_make :: proc(t: ^testing.T, mb: ^Mailbox) -> bool {
		mb.block = NS.Block_createLocalWithParam(mb, mailbox_done)
		return testing.expect(t, mb.block != nil, "completion block allocation")
	}

	mailbox_free :: proc(mb: ^Mailbox) {
		if mb.block != nil {
			mb.block->release()
			mb.block = nil
		}
	}

	// The harness-only wait: after waitUntilCompleted, allow at most 500 ms for the callback.
	mailbox_wait :: proc(t: ^testing.T, mb: ^Mailbox, label: string) -> bool {
		start := time.tick_now()
		for time.tick_since(start) < 500 * time.Millisecond {
			if intrinsics.atomic_load_explicit(&mb.state, .Acquire) != 0 {
				return true
			}
			time.sleep(time.Millisecond)
		}
		testing.expectf(t, false, "missing %s callback", label)
		return false
	}

	// Submitted success and error both reach the caller; anything unsubmitted does not.
	@(test)
	guard_forwards_terminal_statuses_only :: proc(t: ^testing.T) {
		for status in MTL.CommandBufferStatus {
			testing.expect_value(t, submitted_status(status), status == .Completed || status == .Error)
		}
	}

	// Exactly one callback and it observed Completed.
	mailbox_once :: proc(t: ^testing.T, mb: ^Mailbox, label: string) {
		if mailbox_wait(t, mb, label) {
			testing.expect_value(t, intrinsics.atomic_load(&mb.calls), u32(1))
			testing.expect_value(t, intrinsics.atomic_load(&mb.state), u32(1))
		}
	}

	mailbox_never :: proc(t: ^testing.T, mb: ^Mailbox, label: string) {
		testing.expectf(t, intrinsics.atomic_load(&mb.calls) == 0, "%s callback fired for abandoned work", label)
	}

	// Waits for Metal to hand `n` never-submitted commands' handlers back, so a later
	// mailbox_never cannot pass merely because disposal has not happened yet.
	disposed :: proc(t: ^testing.T, n: int) {
		start := time.tick_now()
		for time.tick_since(start) < 500 * time.Millisecond {
			if hooks_disposed() >= n {
				return
			}
			time.sleep(time.Millisecond)
		}
		testing.expectf(t, false, "disposal of %d abandoned commands never observed: %d", n, hooks_disposed())
	}

	// A later same-queue command: when it completes everything committed before it has too.
	fence :: proc(g: ^Rig) {
		cmd := g.r.queue->commandBuffer()
		cmd->commit()
		cmd->waitUntilCompleted()
	}

	// ---- fixture pattern ----------------------------------------------------------------------------

	Paint :: struct {
		x, y: int,
		rgba: [4]u8,
	}

	CLEAR_RGBA :: [4]u8{51, 102, 153, 255}
	CLEAR_COLOR :: Clear{51.0 / 255, 102.0 / 255, 153.0 / 255, 1}
	MAGENTA :: Pixel{255, 0, 255, 255} // BGRA of the destination clear the composition must overwrite

	// Four distinct corners, two edge markers and an interior pixel. Later entries win on overlap.
	pattern :: proc(w, h: int) -> [7]Paint {
		return {
			{0, 0, {255, 0, 0, 255}},
			{w - 1, 0, {0, 255, 0, 255}},
			{0, h - 1, {255, 255, 0, 255}},
			{w - 1, h - 1, {255, 255, 255, 255}},
			{w / 2, 0, {255, 0, 255, 255}},
			{0, h / 2, {0, 255, 255, 255}},
			{w / 2, h / 2, {102, 0, 204, 255}},
		}
	}

	// Independent expectation, derived from the pattern table alone, in BGRA byte order.
	expected_bgra :: proc(w, h, x, y: int) -> Pixel {
		c := CLEAR_RGBA
		px := Pixel{c[2], c[1], c[0], c[3]}
		for p in pattern(w, h) {
			if p.x == x && p.y == y {
				px = {p.rgba[2], p.rgba[1], p.rgba[0], p.rgba[3]}
			}
		}
		return px
	}

	paint_pattern :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, w, h: int) {
		quads: [7]gpu.Quad
		for p, i in pattern(w, h) {
			quads[i] = gpu.Quad {
				bounds = {f64(p.x), f64(p.y), 1, 1},
				clip   = {0, 0, f64(w), f64(h)},
				rgba   = {f32(p.rgba[0]) / 255, f32(p.rgba[1]) / 255, f32(p.rgba[2]) / 255, f32(p.rgba[3]) / 255},
			}
		}
		gpu.emit_quads(r, enc, {f64(w), f64(h)}, {w, h}, quads[:], nil)
	}

	// ---- destination and readback -------------------------------------------------------------------

	new_texture :: proc(
		g: ^Rig,
		w, h: int,
		format := m.PIXEL_FORMAT,
		usage := MTL.TextureUsage{.RenderTarget},
		storage := MTL.StorageMode.Shared,
	) -> ^MTL.Texture {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(w), NS.UInteger(h), false)
		if td == nil {
			return nil
		}
		td->setUsage(usage)
		td->setStorageMode(storage)
		return g.r.device->newTextureWithDescriptor(td)
	}

	// One acquisition inside dest_pass, refused on request.
	Pass_Site :: enum {
		None,
		Descriptor,
		Attachments,
		Attachment,
	}

	Pass_Probe :: struct {
		refuse:     Pass_Site,
		reached:    bit_set[Pass_Site], // acquisitions that were requested
		configured: int, // times the setters were entered
	}

	// dest_pass is the borrowed window pass: clear to magenta, store, level zero. Each
	// acquisition is checked before it is used; nil on refusal.
	// lifetime: the pass is autoreleased and borrowed by the caller; probe is used for this call only.
	dest_pass :: proc(dest: ^MTL.Texture, probe: ^Pass_Probe = nil) -> ^gpu.Pass {
		unobserved: Pass_Probe
		seen := probe if probe != nil else &unobserved

		pass := MTL.RenderPassDescriptor.renderPassDescriptor()
		seen.reached += {.Descriptor}
		if seen.refuse == .Descriptor {
			pass = nil
		}
		if pass == nil {
			return nil
		}
		attachments := pass->colorAttachments()
		seen.reached += {.Attachments}
		if seen.refuse == .Attachments {
			attachments = nil
		}
		if attachments == nil {
			return nil
		}
		att := attachments->object(0)
		seen.reached += {.Attachment}
		if seen.refuse == .Attachment {
			att = nil
		}
		if att == nil {
			return nil
		}
		seen.configured += 1
		att->setTexture(dest)
		att->setLoadAction(.Clear)
		att->setClearColor(MTL.ClearColor{1, 0, 1, 1})
		att->setStoreAction(.Store)
		return pass
	}

	Read_Error :: enum u8 {
		None,
		Size,
		Allocation,
	}

	// The native call, replaceable so a test can observe whether it was reached.
	Readback :: #type proc(tex: ^MTL.Texture, dst: rawptr, w, h: int)

	native_readback :: proc(tex: ^MTL.Texture, dst: rawptr, w, h: int) {
		tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(
			dst,
			NS.UInteger(w * 4),
			MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}},
			0,
		)
	}

	// lifetime: the returned pixels are owned by the caller and come from allocator.
	read_pixels :: proc(tex: ^MTL.Texture, readback: Readback = native_readback, allocator := context.allocator) -> (px: []u8, err: Read_Error) {
		w, h := int(tex->width()), int(tex->height())
		if w <= 0 || h <= 0 || w > max(int) / 4 / h {
			return nil, .Size
		}
		buf, aerr := make([]u8, w * h * 4, allocator)
		if aerr != nil || len(buf) != w * h * 4 {
			delete(buf, allocator)
			return nil, .Allocation
		}
		readback(tex, raw_data(buf), w, h)
		return buf, .None
	}

	readback_spy_calls: int // ODIN_TEST_THREADS=1: tests run one at a time

	readback_spy :: proc(tex: ^MTL.Texture, dst: rawptr, w, h: int) {
		readback_spy_calls += 1
	}

	@(test)
	native_readback_refusals :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g, false) {
			return
		}
		dest := new_texture(&g, 3, 5)
		if !testing.expect(t, dest != nil, "destination") {
			return
		}
		defer dest->release()
		readback_spy_calls = 0
		px, err := read_pixels(dest, readback_spy, mem.nil_allocator())
		testing.expect_value(t, err, Read_Error.Allocation)
		testing.expect_value(t, readback_spy_calls, 0)
		testing.expect_value(t, len(px), 0)
		real, rerr := read_pixels(dest)
		testing.expect_value(t, rerr, Read_Error.None)
		testing.expect_value(t, len(real), 3 * 5 * 4)
		delete(real)
	}

	// All bytes of `px` against the pattern, reporting the first mismatch.
	verify_pattern :: proc(t: ^testing.T, label: string, px: []u8, w, h: int) {
		bad := 0
		for y in 0 ..< h {
			for x in 0 ..< w {
				i := (y * w + x) * 4
				got := Pixel{px[i], px[i + 1], px[i + 2], px[i + 3]}
				want := expected_bgra(w, h, x, y)
				if got != want {
					if bad == 0 {
						testing.expectf(t, false, "%s %dx%d pixel (%d,%d): got %v want %v", label, w, h, x, y, got, want)
					}
					bad += 1
				}
			}
		}
		testing.expectf(t, bad == 0, "%s %dx%d: %d wrong pixels", label, w, h, bad)
	}

	verify_uniform :: proc(t: ^testing.T, label: string, px: []u8, want: Pixel) {
		bad := 0
		for i := 0; i + 3 < len(px); i += 4 {
			if (Pixel{px[i], px[i + 1], px[i + 2], px[i + 3]}) != want {
				bad += 1
			}
		}
		testing.expectf(t, bad == 0 && len(px) > 0, "%s: %d pixels differ from %v", label, bad, want)
	}

	// ---- one produced + composited frame ------------------------------------------------------------

	Frame :: struct {
		prod, pres: Mailbox,
		pcmd, wcmd: ^gpu.Command,
		// Producer wait hook. lifetime: gate is owned by the test and outlives the frame.
		gate:                             ^MTL.SharedEvent,
		producer_waits, closed_entries:   int,
		presentation_waits:               int,
	}

	// Every exit of a test reaches here, so a committed producer is settled even when a later
	// step failed. Must run inside the pool that lent the frame's commands.
	frame_free :: proc(t: ^testing.T, f: ^Frame) {
		drain(t, f)
		mailbox_free(&f.prod)
		mailbox_free(&f.pres)
	}

	// produce: begin, paint, end and attach, "submit" (accepted), then the infallible commit.
	produce :: proc(t: ^testing.T, g: ^Rig, tgt: ^Target, clear: Clear, paint: bool, f: ^Frame) -> bool {
		p: Producer
		enc, tex, err := begin(&g.c, tgt, clear, &p)
		if !testing.expect_value(t, err, Error.None) {
			return false
		}
		testing.expect(t, enc != nil && tex == tgt.tex)
		if paint {
			paint_pattern(&g.r, enc, tgt.size.x, tgt.size.y)
		}
		if !mailbox_make(t, &f.prod) {
			discard(&p)
			return false
		}
		before := hooks_counts()
		cmd, ferr := end_attach(&p, f.prod.block)
		if !testing.expect_value(t, ferr, Error.None) {
			discard(&p)
			return false
		}
		mid := hooks_counts()
		testing.expect_value(t, mid[.Attach], before[.Attach] + 1)
		testing.expect_value(t, mid[.Commit], before[.Commit]) // attached BEFORE any commit
		testing.expect_value(t, cmd->status(), MTL.CommandBufferStatus.NotEnqueued)
		f.pcmd = cmd
		commit(&p)
		after := hooks_counts()
		testing.expect_value(t, after[.Commit], before[.Commit] + 1)
		testing.expect(t, p == Producer{})
		return true
	}

	// present: the harness is the window owner. Encode into its pass without any wait since the
	// producer commit, then commit its own command.
	present :: proc(t: ^testing.T, g: ^Rig, tgt: ^Target, dest: ^MTL.Texture, f: ^Frame, commit_it := true) -> bool {
		if !mailbox_make(t, &f.pres) {
			return false
		}
		cmd := g.r.queue->commandBuffer()
		err := composite(&g.c, tgt, cmd, dest_pass(dest), tgt.size, f.pres.block)
		if !testing.expect_value(t, err, Error.None) {
			return false
		}
		testing.expect_value(t, cmd->status(), MTL.CommandBufferStatus.NotEnqueued)
		f.wcmd = cmd
		if commit_it {
			cmd->commit()
		}
		return true
	}

	// Entry of the producer wait. A held producer must still be closed here; only this opens it.
	producer_wait_hook :: proc(f: ^Frame) {
		f.producer_waits += 1
		if f.gate == nil {
			return
		}
		if f.gate->signaledValue() == 0 {
			f.closed_entries += 1
		}
		f.gate->setSignaledValue(1)
	}

	drain :: proc(t: ^testing.T, f: ^Frame) {
		if f.pcmd != nil {
			producer_wait_hook(f)
			f.pcmd->waitUntilCompleted()
			testing.expect_value(t, f.pcmd->status(), MTL.CommandBufferStatus.Completed)
			mailbox_once(t, &f.prod, "producer")
		}
		if f.wcmd != nil && f.wcmd->status() != .NotEnqueued {
			f.presentation_waits += 1
			f.wcmd->waitUntilCompleted()
			testing.expect_value(t, f.wcmd->status(), MTL.CommandBufferStatus.Completed)
			mailbox_once(t, &f.pres, "presentation")
		}
		f.pcmd, f.wcmd = nil, nil // settled; a second drain is a no-op
	}

	// ---- tests --------------------------------------------------------------------------------------

	@(test)
	native_pattern_sizes :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		// Odd, degenerate, boundary, repeated, width-only, height-only, growth and shrink.
		sizes := [?]Size {
			{3, 5}, {3, 5}, {5, 3}, {4, 3}, {4, 6}, {257, 129}, {257, 129}, {1, 1}, {1, 7}, {7, 1},
			{MAX_DIM, 1}, {1, MAX_DIM}, {2, 2},
		}
		prev: ^MTL.Texture
		prev_size: Size
		for s in sizes {
			testing.expect_value(t, ensure(&g.c, &tgt, s), Error.None)
			testing.expect_value(t, size_of_target(&tgt), s)
			testing.expect(t, int(tgt.tex->width()) == s.x && int(tgt.tex->height()) == s.y)
			if s == prev_size {
				testing.expect(t, tgt.tex == prev, "exact match reuses the identical texture")
			} else {
				testing.expect(t, tgt.tex != prev, "a different extent allocates a new texture")
			}
			prev, prev_size = tgt.tex, s

			dest := new_texture(&g, s.x, s.y)
			if !testing.expect(t, dest != nil, "destination") {
				return
			}
			f: Frame
			if produce(t, &g, &tgt, CLEAR_COLOR, true, &f) && present(t, &g, &tgt, dest, &f) {
				drain(t, &f)
				px, rerr := read_pixels(dest)
				if testing.expect_value(t, rerr, Read_Error.None) {
					verify_pattern(t, "destination", px, s.x, s.y)
					delete(px)
				}
				probe_all(t, &tgt, s)
			}
			frame_free(t, &f)
			dest->release()
		}
	}

	// One step of the abandonment fixture's preliminary clear, refused on request.
	Clear_Step :: enum {
		None,
		Ensure,
		Destination,
		Command,
		Pass,
		Encoder,
		Completed, // the clear really runs; only its reported status is overridden
	}

	// fill_dest clears a destination through a harness-owned command so its contents are known.
	// Each acquisition is checked before use; anything but .None means the contents are unknown.
	// lifetime: the command, pass and encoder are autoreleased; probe is used for this call only.
	fill_dest :: proc(g: ^Rig, dest: ^MTL.Texture, refuse := Clear_Step.None, probe: ^Pass_Probe = nil) -> Clear_Step {
		cmd: ^gpu.Command
		if refuse != .Command {
			cmd = g.r.queue->commandBuffer()
		}
		if cmd == nil {
			return .Command
		}
		pass := dest_pass(dest, probe)
		if pass == nil {
			return .Pass
		}
		enc: ^gpu.Encoder
		if refuse != .Encoder {
			enc = cmd->renderCommandEncoderWithDescriptor(pass)
		}
		if enc == nil {
			return .Encoder
		}
		enc->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		status := cmd->status()
		if refuse == .Completed {
			status = .Error
		}
		if status != .Completed {
			return .Completed
		}
		return .None
	}

	probe_all :: proc(t: ^testing.T, tgt: ^Target, s: Size) {
		bad := 0
		for y in 0 ..< s.y {
			for x in 0 ..< s.x {
				got, err := probe(tgt, x, y)
				if err != .None || got != expected_bgra(s.x, s.y, x, y) {
					if bad == 0 {
						testing.expectf(t, false, "probe %dx%d (%d,%d): %v %v", s.x, s.y, x, y, got, err)
					}
					bad += 1
				}
			}
		}
		testing.expectf(t, bad == 0, "probe %dx%d: %d wrong pixels", s.x, s.y, bad)
		// Every excluded edge is rejected with a zero pixel and no native read.
		for x in ([?]int{-1, s.x, s.x + 1, min(int), max(int)}) {
			px, err := probe(tgt, x, 0)
			testing.expect(t, err == .Invalid_Argument && px == Pixel{})
		}
		for y in ([?]int{-1, s.y, s.y + 1, min(int), max(int)}) {
			px, err := probe(tgt, 0, y)
			testing.expect(t, err == .Invalid_Argument && px == Pixel{})
		}
	}

	// Transparent nonzero RGB and partial alpha pass through the no-blend composition unchanged.
	@(test)
	native_alpha_passthrough :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		cases := [?]struct {
			clear: Clear,
			bgra:  Pixel,
		} {
			{{200.0 / 255, 100.0 / 255, 50.0 / 255, 0}, {50, 100, 200, 0}},
			{{200.0 / 255, 100.0 / 255, 50.0 / 255, 128.0 / 255}, {50, 100, 200, 128}},
			{{1, 0, 0, 0}, {0, 0, 255, 0}},
			{{0, 0, 0, 1}, {0, 0, 0, 255}},
		}
		for c in cases {
			testing.expect_value(t, ensure(&g.c, &tgt, {2, 2}), Error.None)
			dest := new_texture(&g, 2, 2)
			if !testing.expect(t, dest != nil, "destination") {
				return
			}
			f: Frame
			if produce(t, &g, &tgt, c.clear, false, &f) && present(t, &g, &tgt, dest, &f) {
				drain(t, &f)
				px, rerr := read_pixels(dest)
				if testing.expect_value(t, rerr, Read_Error.None) {
					verify_uniform(t, "destination", px, c.bgra)
					delete(px)
				}
				for y in 0 ..< 2 {
					for x in 0 ..< 2 {
						got, err := probe(&tgt, x, y)
						testing.expect(t, err == .None && got == c.bgra, "source probe")
					}
				}
			}
			frame_free(t, &f)
			dest->release()
		}
	}

	@(test)
	native_failed_resize_preserves :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		dest := new_texture(&g, 3, 5)
		defer dest->release()
		f: Frame
		defer frame_free(t, &f)
		if !(produce(t, &g, &tgt, CLEAR_COLOR, true, &f) && present(t, &g, &tgt, dest, &f)) {
			return
		}
		drain(t, &f)
		old := tgt.tex
		bad_sizes := [?]Size{{0, 5}, {3, 0}, {-1, -1}, {MAX_DIM + 1, 1}, {1, MAX_DIM + 1}, {min(int), max(int)}}
		for s in bad_sizes {
			testing.expect_value(t, ensure(&g.c, &tgt, s), Error.Invalid_Argument)
			testing.expect(t, tgt.tex == old && size_of_target(&tgt) == Size{3, 5})
		}
		for site in ([?]Hook{.Descriptor, .Texture}) {
			counts := hooks_counts()
			hooks_arm(site)
			testing.expect_value(t, ensure(&g.c, &tgt, {4, 6}), Error.Allocation)
			after := hooks_counts()
			testing.expect_value(t, hooks_armed(), Hook.None)
			testing.expect(t, tgt.tex == old && size_of_target(&tgt) == Size{3, 5})
			testing.expect_value(t, after[.Texture_New], counts[.Texture_New])
			testing.expect_value(t, after[.Texture_Free], counts[.Texture_Free])
		}
		// Old pixels survive every failure and a retry succeeds.
		for y in 0 ..< 5 {
			for x in 0 ..< 3 {
				got, err := probe(&tgt, x, y)
				testing.expect(t, err == .None && got == expected_bgra(3, 5, x, y))
			}
		}
		testing.expect_value(t, ensure(&g.c, &tgt, {4, 6}), Error.None)
		testing.expect(t, tgt.tex != old)
	}

	@(test)
	native_probe_inputs :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		px, err := probe(nil, 0, 0)
		testing.expect(t, err == .Invalid_Argument && px == Pixel{})
		px, err = probe(&tgt, 0, 0)
		testing.expect(t, err == .Invalid_Use && px == Pixel{}) // empty storage: no native read
		testing.expect_value(t, size_of_target(nil), Size{})
		testing.expect_value(t, size_of_target(&tgt), Size{})
	}

	@(test)
	native_producer_lifecycle :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)

		// Open producer dropped: one end, no attachment, no commit.
		p: Producer
		_, _, err := begin(&g.c, &tgt, CLEAR_COLOR, &p)
		testing.expect_value(t, err, Error.None)
		// Busy producer fails unchanged.
		saved := p
		enc2, tex2, busy := begin(&g.c, &tgt, CLEAR_COLOR, &p)
		testing.expect(t, busy == .Invalid_Use && enc2 == nil && tex2 == nil && p == saved)
		// Missing block fails unchanged and keeps painting.
		cmd, ferr := end_attach(&p, nil)
		testing.expect(t, ferr == .Invalid_Argument && cmd == nil && p == saved)
		// commit on a painting producer is a no-op.
		commit(&p)
		testing.expect(t, p == saved)
		discard(&p)
		testing.expect(t, p == Producer{})
		counts := hooks_counts()
		testing.expect_value(t, counts[.Begin], 1)
		testing.expect_value(t, counts[.End], 1)
		testing.expect_value(t, counts[.Attach], 0)
		testing.expect_value(t, counts[.Commit], 0)
		// Empty discard and empty commit are harmless; end_attach on empty is misuse.
		discard(&p)
		commit(&p)
		discard(nil)
		commit(nil)
		blk: Mailbox
		defer mailbox_free(&blk)
		if !mailbox_make(t, &blk) {
			return
		}
		cmd, ferr = end_attach(&p, blk.block)
		testing.expect(t, ferr == .Invalid_Use && cmd == nil)
		cmd, ferr = end_attach(nil, blk.block)
		testing.expect(t, ferr == .Invalid_Argument && cmd == nil)

		// Prepared producer abandoned (the caller's submit was rejected): handler never fires,
		// not even when the pool disposes of the unsubmitted command.
		{
			NS.scoped_autoreleasepool()
			_, _, err = begin(&g.c, &tgt, CLEAR_COLOR, &p)
			testing.expect_value(t, err, Error.None)
			cmd, ferr = end_attach(&p, blk.block)
			testing.expect_value(t, ferr, Error.None)
			testing.expect(t, cmd != nil && cmd == p.cmd && p.enc == nil)
			discard(&p)
			testing.expect(t, p == Producer{})
			counts = hooks_counts()
			testing.expect_value(t, counts[.Attach], 1)
			testing.expect_value(t, counts[.Drop], 1)
			testing.expect_value(t, counts[.Commit], 0)
			fence(&g)
		}
		disposed(t, 1)
		mailbox_never(t, &blk, "producer")

		// Another painter's handler coexists and fires exactly once with ours.
		other: Mailbox
		defer mailbox_free(&other)
		if !mailbox_make(t, &other) {
			return
		}
		mine: Mailbox
		defer mailbox_free(&mine)
		if !mailbox_make(t, &mine) {
			return
		}
		_, _, err = begin(&g.c, &tgt, CLEAR_COLOR, &p)
		testing.expect_value(t, err, Error.None)
		cmd, ferr = end_attach(&p, mine.block)
		testing.expect_value(t, ferr, Error.None)
		testing.expect(t, gpu.on_complete(cmd, other.block))
		commit(&p)
		cmd->waitUntilCompleted()
		mailbox_once(t, &mine, "producer")
		mailbox_once(t, &other, "producer")
	}

	// A successfully encoded window command may still be abandoned: no presentation callback,
	// the committed producer still completes, the destination is unchanged and the target is reusable.
	// Every step of the preliminary clear is checked, and the producer is queued only after all
	// of them. Returns the step that stopped the fixture.
	// lifetime: all handles are owned and released by this procedure.
	abandonment :: proc(t: ^testing.T, refuse := Clear_Step.None, site := Pass_Site.None) -> (refused: Clear_Step) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		err := Error.Allocation
		if refuse != .Ensure {
			err = ensure(&g.c, &tgt, {3, 5})
		}
		if err != .None {
			return .Ensure
		}
		dest: ^MTL.Texture
		if refuse != .Destination {
			dest = new_texture(&g, 3, 5)
		}
		if dest == nil {
			return .Destination
		}
		defer dest->release()
		pass := Pass_Probe{refuse = site}
		if failed := fill_dest(&g, dest, refuse, &pass); failed != .None { // known magenta contents
			return failed
		}
		f: Frame
		defer frame_free(t, &f)
		{
			// The dropped window command dies with this pool; its handler must stay silent.
			NS.scoped_autoreleasepool()
			defer drain(t, &f) // every exit settles the producer while this pool is alive
			if !(produce(t, &g, &tgt, CLEAR_COLOR, true, &f) && present(t, &g, &tgt, dest, &f, false)) {
				return
			}
			testing.expect_value(t, f.wcmd->status(), MTL.CommandBufferStatus.NotEnqueued)
			f.pcmd->waitUntilCompleted()
			mailbox_once(t, &f.prod, "producer")
			fence(&g)
			f.pcmd, f.wcmd = nil, nil // borrowed from this pool
		}
		disposed(t, 1)
		mailbox_never(t, &f.pres, "presentation")
		// The abandoned window command never ran: the destination is unchanged.
		px, rerr := read_pixels(dest)
		if testing.expect_value(t, rerr, Read_Error.None) {
			verify_uniform(t, "abandoned destination", px, MAGENTA)
			delete(px)
		}
		testing.expect_value(t, hooks_counts()[.Composite_End], 1)

		// Successful reuse of the same target and destination afterwards.
		f2: Frame
		defer frame_free(t, &f2)
		if produce(t, &g, &tgt, CLEAR_COLOR, true, &f2) && present(t, &g, &tgt, dest, &f2) {
			drain(t, &f2)
			px2, rerr2 := read_pixels(dest)
			if testing.expect_value(t, rerr2, Read_Error.None) {
				verify_pattern(t, "reused destination", px2, 3, 5)
				delete(px2)
			}
		}
		return
	}

	@(test)
	native_abandonment :: proc(t: ^testing.T) {
		testing.expect_value(t, abandonment(t), Clear_Step.None)
	}

	// A refused preliminary clear is a setup failure: no producer is submitted and everything
	// taken so far is given back.
	@(test)
	native_abandonment_setup_refusals :: proc(t: ^testing.T) {
		expect :: proc(t: ^testing.T, refuse: Clear_Step, site := Pass_Site.None) {
			got := abandonment(t, refuse, site)
			testing.expectf(t, got == refuse, "refused %v/%v: fixture reported %v", refuse, site, got)
			counts := hooks_counts()
			testing.expectf(t, counts[.Commit] == 0 && counts[.Attach] == 0, "%v/%v: %d producer submissions, %d attaches", refuse, site, counts[.Commit], counts[.Attach])
			testing.expectf(t, counts[.Retain] == counts[.Release], "%v/%v: retain %d release %d", refuse, site, counts[.Retain], counts[.Release])
			testing.expectf(t, counts[.Texture_New] == counts[.Texture_Free], "%v/%v: textures unbalanced", refuse, site)
			testing.expectf(t, counts[.Pipeline_New] == counts[.Pipeline_Free], "%v/%v: pipelines unbalanced", refuse, site)
		}
		for refuse in Clear_Step {
			if refuse == .None || refuse == .Pass {
				continue
			}
			expect(t, refuse)
		}
		for site in ([?]Pass_Site{.Descriptor, .Attachments, .Attachment}) {
			expect(t, .Pass, site)
		}
	}

	// One acquisition of the failed-presentation fixture, refused on request.
	Setup :: enum {
		None,
		Destination,
		Event,
		Blocker,
		Presentation_Command,
		Presentation_Pass,
	}

	Settlement :: struct {
		refused:            Setup, // the acquisition that failed, .None when setup completed
		producer_calls:     u32,
		presentation_calls: u32,
		presentation_waits: int,
		composites:         int, // composite attempts
		pass:               Pass_Probe,
	}

	// A presentation that fails after the producer was committed must still settle that producer
	// before the frame's mailboxes are freed or reused. Every acquisition is checked before use;
	// lifetime: all handles are owned and released by this procedure.
	failed_presentation :: proc(t: ^testing.T, refuse: Setup, site := Pass_Site.None) -> (result: Settlement) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		if !testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None) {
			return
		}
		dest: ^MTL.Texture
		if refuse != .Destination {
			dest = new_texture(&g, 3, 5)
		}
		if dest == nil {
			return {refused = .Destination}
		}
		defer dest->release()
		event: ^MTL.SharedEvent
		if refuse != .Event {
			event = g.r.device->newSharedEvent()
		}
		if event == nil {
			return {refused = .Event}
		}
		defer event->release()

		// The blocker holds the queue, and so the producer committed after it.
		blocker: ^gpu.Command
		if refuse != .Blocker {
			blocker = g.r.queue->commandBuffer()
		}
		if blocker == nil {
			return {refused = .Blocker}
		}
		blocker->encodeWaitForEvent(event, 1)
		blocker->commit()

		f := Frame{gate = event}
		pcmd: ^gpu.Command
		// Unblocks and settles before any release above, also when a broken release skipped the
		// drain and left the producer held.
		defer {
			event->setSignaledValue(1)
			if pcmd != nil {
				pcmd->waitUntilCompleted()
				mailbox_wait(t, &f.prod, "producer")
			}
		}
		if !produce(t, &g, &tgt, CLEAR_COLOR, true, &f) {
			frame_free(t, &f)
			return
		}
		pcmd = f.pcmd
		// Really held: nothing has opened the event.
		testing.expect_value(t, event->signaledValue(), u64(0))
		testing.expect_value(t, intrinsics.atomic_load(&f.prod.calls), u32(0))

		cmd: ^gpu.Command
		if refuse != .Presentation_Command {
			cmd = g.r.queue->commandBuffer()
		}
		if cmd == nil {
			frame_free(t, &f)
			result.refused = .Presentation_Command
			result.producer_calls = intrinsics.atomic_load(&f.prod.calls)
			result.presentation_waits = f.presentation_waits
			return
		}
		result.pass.refuse = site
		pass := dest_pass(dest, &result.pass)
		if pass == nil || !mailbox_make(t, &f.pres) {
			frame_free(t, &f)
			result.refused = .Presentation_Pass
			result.producer_calls = intrinsics.atomic_load(&f.prod.calls)
			result.presentation_waits = f.presentation_waits
			result.presentation_calls = intrinsics.atomic_load(&f.pres.calls)
			return
		}

		// Presentation fails: no encoder, no attached handler, nothing to wait for.
		hooks_arm(.Encoder)
		result.composites += 1
		testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, {3, 5}, f.pres.block), Error.Encoding)

		frame_free(t, &f)
		testing.expect_value(t, f.producer_waits, 1)
		testing.expect_value(t, f.closed_entries, 1)
		testing.expect_value(t, f.presentation_waits, 0)
		testing.expect_value(t, intrinsics.atomic_load(&f.prod.calls), u32(1))
		testing.expect_value(t, intrinsics.atomic_load(&f.prod.state), u32(1))
		testing.expect_value(t, intrinsics.atomic_load(&f.pres.calls), u32(0))
		result.producer_calls = intrinsics.atomic_load(&f.prod.calls)

		// The published target is reused afterwards. A broken release must not leave this work
		// queued behind a closed gate.
		event->setSignaledValue(1)
		f2: Frame
		defer frame_free(t, &f2)
		if produce(t, &g, &tgt, CLEAR_COLOR, true, &f2) && present(t, &g, &tgt, dest, &f2) {
			drain(t, &f2)
			px, rerr := read_pixels(dest)
			if testing.expect_value(t, rerr, Read_Error.None) {
				verify_pattern(t, "after failed presentation", px, 3, 5)
				delete(px)
			}
		}
		// Whatever the release did, no handler may outlive the stack-owned mailboxes.
		fence(&g)
		return
	}

	@(test)
	native_presentation_failure_settles_the_producer :: proc(t: ^testing.T) {
		got := failed_presentation(t, .None)
		testing.expect_value(t, got.refused, Setup.None)
		testing.expect_value(t, got.producer_calls, u32(1))
		testing.expect_value(t, got.composites, 1)
		testing.expect_value(t, got.pass.configured, 1)
		testing.expect_value(t, got.pass.reached, bit_set[Pass_Site]{.Descriptor, .Attachments, .Attachment})
	}

	@(test)
	native_presentation_setup_refusals :: proc(t: ^testing.T) {
		for refuse in Setup {
			if refuse == .None || refuse == .Presentation_Pass {
				continue
			}
			expect_setup_refusal(t, refuse, .None, {})
		}
		// The pass is refused at each acquisition inside dest_pass in turn.
		expect_setup_refusal(t, .Presentation_Pass, .Descriptor, {.Descriptor})
		expect_setup_refusal(t, .Presentation_Pass, .Attachments, {.Descriptor, .Attachments})
		expect_setup_refusal(t, .Presentation_Pass, .Attachment, {.Descriptor, .Attachments, .Attachment})
	}

	expect_setup_refusal :: proc(t: ^testing.T, refuse: Setup, site: Pass_Site, reached: bit_set[Pass_Site]) {
		got := failed_presentation(t, refuse, site)
		testing.expectf(t, got.refused == refuse, "refused %v/%v: fixture reported %v", refuse, site, got.refused)
		// Only a fixture that got as far as the producer has one to settle.
		committed := refuse == .Presentation_Command || refuse == .Presentation_Pass
		testing.expectf(t, got.producer_calls == (1 if committed else 0), "%v/%v: %d producer callbacks", refuse, site, got.producer_calls)
		testing.expectf(t, got.pass.reached == reached, "%v/%v: reached %v", refuse, site, got.pass.reached)
		testing.expectf(t, got.pass.configured == 0, "%v/%v: %d pass configurations", refuse, site, got.pass.configured)
		testing.expectf(t, got.composites == 0, "%v/%v: %d composite attempts", refuse, site, got.composites)
		testing.expectf(t, got.presentation_waits == 0 && got.presentation_calls == 0, "%v/%v: presentation settled", refuse, site)
		counts := hooks_counts()
		testing.expectf(t, counts[.Commit] == (1 if committed else 0), "%v/%v: %d commits", refuse, site, counts[.Commit])
		testing.expectf(t, counts[.Composite_End] == 0 && counts[.Composite_Attach] == 0, "%v/%v: composite effects", refuse, site)
		testing.expectf(t, counts[.Retain] == counts[.Release], "%v/%v: retain %d release %d", refuse, site, counts[.Retain], counts[.Release])
		testing.expectf(t, counts[.Texture_New] == counts[.Texture_Free], "%v/%v: textures unbalanced", refuse, site)
		testing.expectf(t, counts[.Pipeline_New] == counts[.Pipeline_Free], "%v/%v: pipelines unbalanced", refuse, site)
	}

	@(test)
	native_invalid_inputs :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		p: Producer
		empty: Target
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		blk: Mailbox
		defer mailbox_free(&blk)
		if !mailbox_make(t, &blk) {
			return
		}

		// Nil, empty, destroyed and foreign handles.
		testing.expect_value(t, ensure(&g.c, nil, {3, 5}), Error.Invalid_Argument)
		testing.expect_value(t, ensure(nil, &tgt, {3, 5}), Error.Invalid_Argument)
		dead: Compositor
		spare: Target
		testing.expect_value(t, ensure(&dead, &spare, {3, 5}), Error.Invalid_Use)
		testing.expect(t, spare == Target{})
		e1, x1, err := begin(&g.c, nil, CLEAR_COLOR, &p)
		testing.expect(t, e1 == nil && x1 == nil && err == .Invalid_Argument)
		e1, x1, err = begin(&g.c, &tgt, CLEAR_COLOR, nil)
		testing.expect(t, e1 == nil && x1 == nil && err == .Invalid_Argument)
		e1, x1, err = begin(&g.c, &empty, CLEAR_COLOR, &p)
		testing.expect(t, e1 == nil && x1 == nil && err == .Invalid_Use && p == Producer{})
		e1, x1, err = begin(&dead, &tgt, CLEAR_COLOR, &p)
		testing.expect(t, e1 == nil && x1 == nil && err == .Invalid_Use && p == Producer{})
		other: Compositor
		if testing.expect_value(t, init(&other, &g.r), Error.None) {
			e1, x1, err = begin(&other, &tgt, CLEAR_COLOR, &p)
			testing.expect(t, e1 == nil && x1 == nil && err == .Incompatible && p == Producer{})
			testing.expect_value(t, ensure(&other, &tgt, {3, 5}), Error.Incompatible)
			destroy(&other)
		}
		testing.expect_value(t, init(&g.c, &g.r), Error.Invalid_Use) // double initialization
		testing.expect_value(t, init(nil, &g.r), Error.Invalid_Argument)
		idle: Compositor
		testing.expect_value(t, init(&idle, nil), Error.Invalid_Argument)
		notready: gpu.Renderer
		testing.expect_value(t, init(&idle, &notready), Error.Unavailable)
		testing.expect(t, idle == Compositor{})

		// Nonfinite and out-of-range clear channels.
		bad_clears := [?]Clear {
			{math.nan_f64(), 0, 0, 1},
			{0, math.inf_f64(1), 0, 1},
			{0, 0, math.inf_f64(-1), 1},
			{0, 0, 0, -0.1},
			{1.1, 0, 0, 1},
			{0, 0, 0, math.nan_f64()},
		}
		for c in bad_clears {
			e1, x1, err = begin(&g.c, &tgt, c, &p)
			testing.expect(t, e1 == nil && x1 == nil && err == .Invalid_Argument && p == Producer{})
		}
		testing.expect_value(t, hooks_counts()[.Begin], 0)

		// composite: missing arguments.
		dest := new_texture(&g, 3, 5)
		defer dest->release()
		cmd := g.r.queue->commandBuffer()
		pass := dest_pass(dest)
		testing.expect_value(t, composite(&g.c, &tgt, nil, pass, {3, 5}, blk.block), Error.Invalid_Argument)
		testing.expect_value(t, composite(&g.c, &tgt, cmd, nil, {3, 5}, blk.block), Error.Invalid_Argument)
		testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, {3, 5}, nil), Error.Invalid_Argument)
		testing.expect_value(t, composite(&g.c, nil, cmd, pass, {3, 5}, blk.block), Error.Invalid_Argument)
		testing.expect_value(t, composite(&g.c, &empty, cmd, pass, {3, 5}, blk.block), Error.Invalid_Use)
		testing.expect_value(t, composite(&dead, &tgt, cmd, pass, {3, 5}, blk.block), Error.Invalid_Use)
		testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, {0, 0}, blk.block), Error.Invalid_Argument)
		testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, {4, 5}, blk.block), Error.Incompatible)
		testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, {3, 6}, blk.block), Error.Incompatible)
		testing.expect_value(t, hooks_counts()[.Composite_End], 0)
		testing.expect_value(t, cmd->status(), MTL.CommandBufferStatus.NotEnqueued)
	}

	// Every pass predicate is rejected before an encoder opens; the allowed zero defaults pass.
	@(test)
	native_pass_predicates :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		blk: Mailbox
		defer mailbox_free(&blk)
		if !mailbox_make(t, &blk) {
			return
		}
		dest := new_texture(&g, 3, 5)
		defer dest->release()
		extra := new_texture(&g, 3, 5)
		defer extra->release()

		reject :: proc(t: ^testing.T, g: ^Rig, tgt: ^Target, pass: ^gpu.Pass, blk: ^Mailbox, label: string) {
			cmd := g.r.queue->commandBuffer()
			before := hooks_counts()
			testing.expect_value(t, composite(&g.c, tgt, cmd, pass, tgt.size, blk.block), Error.Incompatible)
			testing.expectf(t, hooks_counts() == before, "%s: an encoder opened or a handler attached", label)
			testing.expect_value(t, cmd->status(), MTL.CommandBufferStatus.NotEnqueued)
		}

		pass := dest_pass(dest)
		pass->colorAttachments()->object(7)->setTexture(extra)
		reject(t, &g, &tgt, pass, &blk, "slot 7")

		depth := new_texture(&g, 3, 5, .Depth32Float, {.RenderTarget}, .Private)
		defer depth->release()
		pass = dest_pass(dest)
		pass->depthAttachment()->setTexture(depth)
		reject(t, &g, &tgt, pass, &blk, "depth")

		stencil := new_texture(&g, 3, 5, .Stencil8, {.RenderTarget}, .Private)
		defer stencil->release()
		pass = dest_pass(dest)
		pass->stencilAttachment()->setTexture(stencil)
		reject(t, &g, &tgt, pass, &blk, "stencil")

		pass = dest_pass(dest)
		pass->setRenderTargetWidth(4)
		reject(t, &g, &tgt, pass, &blk, "render area width")
		pass = dest_pass(dest)
		pass->setRenderTargetHeight(6)
		reject(t, &g, &tgt, pass, &blk, "render area height")

		pass = dest_pass(dest)
		pass->colorAttachments()->object(0)->setResolveTexture(extra)
		reject(t, &g, &tgt, pass, &blk, "resolve texture")

		pass = dest_pass(dest)
		pass->colorAttachments()->object(0)->setStoreAction(.DontCare)
		reject(t, &g, &tgt, pass, &blk, "store action")

		pass = dest_pass(dest)
		pass->colorAttachments()->object(0)->setLevel(1)
		reject(t, &g, &tgt, pass, &blk, "level")

		// Aliasing: the source itself and a same-format view of it.
		reject(t, &g, &tgt, dest_pass(tgt.tex), &blk, "dest is the source")
		view := tgt.tex->newTextureViewWithPixelFormat(m.PIXEL_FORMAT)
		if testing.expect(t, view != nil, "same-format view") {
			defer view->release()
			reject(t, &g, &tgt, dest_pass(view), &blk, "view of the source")
		}

		// Geometry, format and sample count of the destination.
		for s in ([?]Size{{4, 5}, {3, 6}, {5, 3}, {1, 1}}) {
			wrong := new_texture(&g, s.x, s.y)
			reject(t, &g, &tgt, dest_pass(wrong), &blk, "destination extent")
			wrong->release()
		}
		rgba := new_texture(&g, 3, 5, .RGBA8Unorm)
		reject(t, &g, &tgt, dest_pass(rgba), &blk, "pixel format")
		rgba->release()
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, 3, 5, false)
		td->setTextureType(._2DMultisample)
		td->setSampleCount(4)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		msaa := g.r.device->newTextureWithDescriptor(td)
		if testing.expect(t, msaa != nil, "multisample destination") {
			reject(t, &g, &tgt, dest_pass(msaa), &blk, "sample count")
			msaa->release()
		}

		// Wrong queue and already submitted commands.
		other_queue := g.r.device->newCommandQueue()
		defer other_queue->release()
		alien_cb := other_queue->commandBuffer()
		before := hooks_counts()
		testing.expect_value(t, composite(&g.c, &tgt, alien_cb, dest_pass(dest), tgt.size, blk.block), Error.Incompatible)
		testing.expect(t, hooks_counts() == before)
		done := g.r.queue->commandBuffer()
		done->commit()
		done->waitUntilCompleted()
		testing.expect_value(t, composite(&g.c, &tgt, done, dest_pass(dest), tgt.size, blk.block), Error.Incompatible)
		testing.expect(t, hooks_counts() == before)

		// Allowed: zero render-target defaults, and explicit values equal to the destination.
		for variant in 0 ..< 2 {
			pass = dest_pass(dest)
			if variant == 1 {
				pass->setRenderTargetWidth(3)
				pass->setRenderTargetHeight(5)
			}
			cmd := g.r.queue->commandBuffer()
			mb: Mailbox
			if !mailbox_make(t, &mb) {
				return
			}
			testing.expect_value(t, composite(&g.c, &tgt, cmd, pass, tgt.size, mb.block), Error.None)
			cmd->commit()
			cmd->waitUntilCompleted()
			mailbox_once(t, &mb, "presentation")
			mailbox_free(&mb)
		}
	}

	// Destroy, reinitialize and renderer teardown make existing targets stale and unusable.
	@(test)
	native_stale_targets :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		blk: Mailbox
		defer mailbox_free(&blk)
		if !mailbox_make(t, &blk) {
			return
		}
		dest := new_texture(&g, 3, 5)
		defer dest->release()

		expect_stale :: proc(t: ^testing.T, g: ^Rig, tgt: ^Target, blk: ^Mailbox, dest: ^MTL.Texture, want: Error) {
			before := hooks_counts()
			testing.expect_value(t, ensure(&g.c, tgt, {3, 5}), want)
			testing.expect_value(t, ensure(&g.c, tgt, {4, 4}), want)
			p: Producer
			e, x, err := begin(&g.c, tgt, CLEAR_COLOR, &p)
			testing.expect(t, e == nil && x == nil && err != .None && p == Producer{})
			cmd := g.r.queue->commandBuffer()
			testing.expect(t, composite(&g.c, tgt, cmd, dest_pass(dest), {3, 5}, blk.block) != .None)
			_, perr := probe(tgt, 0, 0)
			testing.expect(t, perr != .None)
			testing.expect(t, size_of_target(tgt) == Size{3, 5})
			after := hooks_counts()
			testing.expect(t, before == after, "a stale use had an effect")
		}

		// Destroy with the target alive, then reinitialize the same address with the same renderer.
		destroy(&g.c)
		testing.expect(t, g.c == Compositor{})
		expect_stale(t, &g, &tgt, &blk, dest, .Invalid_Use)
		testing.expect_value(t, init(&g.c, &g.r), Error.None)
		expect_stale(t, &g, &tgt, &blk, dest, .Incompatible)

		// Reinitialize with a different renderer instance.
		destroy(&g.c)
		g2: Rig
		defer rig_down(&g2)
		if !rig_up(t, &g2, false) {
			return
		}
		testing.expect_value(t, init(&g.c, &g2.r), Error.None)
		expect_stale(t, &g, &tgt, &blk, dest, .Incompatible)
		destroy(&g.c)

		// Renderer storage torn down and reinitialized under a live compositor.
		testing.expect_value(t, init(&g.c, &g.r), Error.None)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.Incompatible) // still the old owner id
		release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		m.renderer_destroy(&g.r)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.Unavailable)
		if reason := m.renderer_init(&g.r); reason != "" {
			delete(reason)
			testing.expect(t, false, "renderer reinit")
			return
		}
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.Unavailable) // new queue != snapshot
		release(&tgt)
		release(&tgt)
		release(nil)
		destroy(&g.c)
		destroy(&g.c)
		destroy(nil)
	}

	// Failure at each acquisition leaves balanced references, empty storage and a working retry.
	@(test)
	native_failure_injection :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g, false) {
			return
		}
		for site in ([?]Hook{.Library, .Function, .Pipeline}) {
			hooks_reset()
			hooks_arm(site)
			testing.expect_value(t, init(&g.c, &g.r), Error.Compilation)
			testing.expect(t, g.c == Compositor{})
			counts := hooks_counts()
			testing.expect_value(t, hooks_armed(), Hook.None)
			testing.expect_value(t, counts[.Pipeline_New], counts[.Pipeline_Free])
			testing.expect_value(t, counts[.Retain], counts[.Release])
		}
		// Id exhaustion unwinds fully and never wraps.
		hooks_reset()
		saved := hooks_id_mark()
		hooks_set_id_mark(max(u64))
		testing.expect_value(t, init(&g.c, &g.r), Error.Allocation)
		testing.expect(t, g.c == Compositor{})
		counts := hooks_counts()
		testing.expect_value(t, counts[.Pipeline_New], counts[.Pipeline_Free])
		testing.expect_value(t, counts[.Retain], counts[.Release])
		testing.expect_value(t, hooks_id_mark(), max(u64))
		hooks_set_id_mark(saved)
		hooks_reset()
		if !testing.expect_value(t, init(&g.c, &g.r), Error.None) {
			return
		}
		first := g.c.id
		destroy(&g.c)
		testing.expect_value(t, init(&g.c, &g.r), Error.None)
		testing.expect(t, g.c.id > first && first != 0, "ids are monotonic and never reused")

		tgt: Target
		defer release(&tgt)
		testing.expect_value(t, ensure(&g.c, &tgt, {3, 5}), Error.None)
		p: Producer
		for site, i in ([?]Hook{.Descriptor, .Command, .Encoder}) {
			hooks_arm(site)
			e, x, err := begin(&g.c, &tgt, CLEAR_COLOR, &p)
			testing.expect(t, e == nil && x == nil && p == Producer{})
			testing.expect_value(t, err, Error.Encoding if i == 2 else Error.Allocation)
			testing.expect_value(t, hooks_armed(), Hook.None)
			testing.expect_value(t, hooks_counts()[.Begin], 0)
		}
		// Post-end attachment failure: one end, zero attachments, zero commits, producer empty.
		blk: Mailbox
		defer mailbox_free(&blk)
		if !mailbox_make(t, &blk) {
			return
		}
		_, _, err := begin(&g.c, &tgt, CLEAR_COLOR, &p)
		testing.expect_value(t, err, Error.None)
		hooks_arm(.Attach)
		cmd, ferr := end_attach(&p, blk.block)
		testing.expect(t, cmd == nil && ferr == .Encoding && p == Producer{})
		counts = hooks_counts()
		testing.expect_value(t, counts[.Begin], 1)
		testing.expect_value(t, counts[.End], 1)
		testing.expect_value(t, counts[.Attach], 0)
		testing.expect_value(t, counts[.Commit], 0)
		// Retry succeeds after every injected failure.
		dest := new_texture(&g, 3, 5)
		defer dest->release()
		f: Frame
		defer frame_free(t, &f)
		if produce(t, &g, &tgt, CLEAR_COLOR, true, &f) && present(t, &g, &tgt, dest, &f) {
			drain(t, &f)
		}
		// Composite failures: no encoder (Encoder) or no attachment (Attach).
		dest2 := new_texture(&g, 3, 5)
		defer dest2->release()
		before := hooks_counts()
		hooks_arm(.Encoder)
		cmd2 := g.r.queue->commandBuffer()
		testing.expect_value(t, composite(&g.c, &tgt, cmd2, dest_pass(dest2), {3, 5}, blk.block), Error.Encoding)
		testing.expect_value(t, hooks_counts()[.Composite_End], before[.Composite_End])
		hooks_arm(.Attach)
		cmd3 := g.r.queue->commandBuffer()
		testing.expect_value(t, composite(&g.c, &tgt, cmd3, dest_pass(dest2), {3, 5}, blk.block), Error.Encoding)
		testing.expect_value(t, hooks_counts()[.Composite_End], before[.Composite_End] + 1)
		testing.expect_value(t, hooks_counts()[.Composite_Attach], before[.Composite_Attach])

		// Balanced ownership after cleanup.
		release(&tgt)
		destroy(&g.c)
		final := hooks_counts()
		testing.expect_value(t, final[.Texture_New], final[.Texture_Free])
		testing.expect_value(t, final[.Pipeline_New], final[.Pipeline_Free])
		testing.expect_value(t, final[.Retain], final[.Release])
		testing.expect_value(t, final[.Begin], final[.End]) // every begin ended exactly once
	}

	// ---- independent per-pixel oracle ---------------------------------------------------------------

	// A closed-form color for every pixel, unrelated to the production code and to the corner
	// pattern. Opaque, so analytic coverage of an aligned 1x1 quad is exact. Any transposition,
	// flip, shift or clamp error anywhere in the frame changes at least one byte.
	hash_rgba :: proc(x, y: int) -> [4]u8 {
		return {u8((x * 53 + y * 29 + 7) % 256), u8((x * 17 + y * 91 + 3) % 256), u8((x * 131 + y * 7 + 11) % 256), 255}
	}

	hash_bgra :: proc(x, y: int) -> Pixel {
		c := hash_rgba(x, y)
		return {c[2], c[1], c[0], c[3]}
	}

	// Every pixel of the target is its own quad on the borrowed producer encoder.
	paint_hash :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, w, h: int) {
		quads := make([]gpu.Quad, w * h)
		defer delete(quads)
		for y in 0 ..< h {
			for x in 0 ..< w {
				c := hash_rgba(x, y)
				quads[y * w + x] = gpu.Quad {
					bounds = {f64(x), f64(y), 1, 1},
					clip   = {0, 0, f64(w), f64(h)},
					rgba   = {f32(c[0]) / 255, f32(c[1]) / 255, f32(c[2]) / 255, 1},
				}
			}
		}
		gpu.emit_quads(r, enc, {f64(w), f64(h)}, {w, h}, quads, nil)
	}

	verify_hash :: proc(t: ^testing.T, label: string, px: []u8, w, h: int) {
		bad := 0
		for y in 0 ..< h {
			for x in 0 ..< w {
				i := (y * w + x) * 4
				got := Pixel{px[i], px[i + 1], px[i + 2], px[i + 3]}
				if got != hash_bgra(x, y) {
					if bad == 0 {
						testing.expectf(t, false, "%s %dx%d pixel (%d,%d): got %v want %v", label, w, h, x, y, got, hash_bgra(x, y))
					}
					bad += 1
				}
			}
		}
		testing.expectf(t, bad == 0, "%s %dx%d: %d wrong pixels", label, w, h, bad)
	}

	// Whole-frame equality for odd, wide, tall and batch-overflowing targets, through the producer's
	// borrowed encoder, the 1:1 composition and the probe, each compared with the closed form.
	@(test)
	native_hash_oracle :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		for s in ([?]Size{{17, 9}, {9, 17}, {33, 3}, {3, 33}, {1, 1}, {64, 40}}) {
			testing.expect_value(t, ensure(&g.c, &tgt, s), Error.None)
			dest := new_texture(&g, s.x, s.y)
			if !testing.expect(t, dest != nil, "destination") {
				return
			}
			f: Frame
			p: Producer
			enc, _, err := begin(&g.c, &tgt, CLEAR_COLOR, &p)
			if testing.expect_value(t, err, Error.None) && mailbox_make(t, &f.prod) {
				paint_hash(&g.r, enc, s.x, s.y)
				cmd, ferr := end_attach(&p, f.prod.block)
				if testing.expect_value(t, ferr, Error.None) {
					f.pcmd = cmd
					commit(&p)
					if present(t, &g, &tgt, dest, &f) {
						drain(t, &f)
						px, rerr := read_pixels(dest)
						if testing.expect_value(t, rerr, Read_Error.None) {
							verify_hash(t, "destination", px, s.x, s.y)
							delete(px)
						}
						probes_ok := true
						for y in 0 ..< s.y {
							for x in 0 ..< s.x {
								got, perr := probe(&tgt, x, y)
								if probes_ok && (perr != .None || got != hash_bgra(x, y)) {
									testing.expectf(t, false, "probe %dx%d (%d,%d): %v %v", s.x, s.y, x, y, got, perr)
									probes_ok = false
								}
							}
						}
					}
				} else {
					discard(&p)
				}
			} else {
				discard(&p)
			}
			frame_free(t, &f)
			dest->release()
		}
	}

	// A reused target is fully overwritten by the next clear: nothing of the previous frame (pattern
	// pixels or a different clear) survives in the target or in the composed destination.
	@(test)
	native_reuse_overwrites :: proc(t: ^testing.T) {
		NS.scoped_autoreleasepool()
		g: Rig
		defer rig_down(&g)
		if !rig_up(t, &g) {
			return
		}
		tgt: Target
		defer release(&tgt)
		s := Size{7, 5}
		testing.expect_value(t, ensure(&g.c, &tgt, s), Error.None)
		dest := new_texture(&g, s.x, s.y)
		defer dest->release()
		first: Frame
		defer frame_free(t, &first)
		if !(produce(t, &g, &tgt, CLEAR_COLOR, true, &first) && present(t, &g, &tgt, dest, &first)) {
			return
		}
		drain(t, &first)
		old := tgt.tex
		testing.expect_value(t, ensure(&g.c, &tgt, s), Error.None)
		testing.expect(t, tgt.tex == old, "same extent reuses the texture")

		second: Frame
		defer frame_free(t, &second)
		next := Clear{200.0 / 255, 0, 10.0 / 255, 1}
		want := Pixel{10, 0, 200, 255}
		if produce(t, &g, &tgt, next, false, &second) && present(t, &g, &tgt, dest, &second) {
			drain(t, &second)
			px, rerr := read_pixels(dest)
			if testing.expect_value(t, rerr, Read_Error.None) {
				verify_uniform(t, "reused destination", px, want)
				delete(px)
			}
			stale := 0
			for y in 0 ..< s.y {
				for x in 0 ..< s.x {
					got, err := probe(&tgt, x, y)
					if err != .None || got != want {
						stale += 1
					}
				}
			}
			testing.expectf(t, stale == 0, "%d stale pixels survived the clear", stale)
		}
	}
}
