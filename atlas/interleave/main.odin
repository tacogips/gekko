#+build darwin
package main

// Interleave fixture: the one place that imports atlas together with paths and text. It never
// imports window, ui or bridge and uses only public APIs of the four packages plus native Metal
// as the host would. One borrowed encoder on one pass renders, in strict order,
//
//   quad, atlas, path, text, atlas, quad
//
// after preflighting every span without touching the encoder (text.validate_pass_descriptor,
// paths.validate_draws, text.validate_draws, atlas.preflight). The pass is then read back with a
// test-owned blit into a CPU-visible buffer from a Private target, and every pixel is compared
// with a model built from the same ordered operations. A second part makes a host callback change
// BOTH the viewport and the scissor, restores them with gpu.restore_full, emits an atlas span and
// verifies the exact image; a control pass that omits the restoration must differ, proving the
// callback really changed the native state. Exit code 0 only if every check passed. Prints one
// INTERLEAVE line.

import "core:fmt"
import "core:mem"
import "core:os"
import atlas ".."
import gpu "../../gpu"
import m "../../metal"
import paths "../../paths"
import text "../../text"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

W :: 64
H :: 64
PAGE :: 16
FULL_CLIP :: m.Rect{-1000, -1000, 4000, 4000}

// Opaque premultiplied page texel (B, G, R, A) of page `pg`.
pat :: proc(pg, x, y: int) -> [4]u8 {
	return {u8((x * 13 + pg * 50 + 1) % 251), u8((y * 11 + 7) % 251), u8(((x + y) * 5 + pg * 20 + 3) % 251), 255}
}

// Opaque text bitmap texel (B, G, R, A).
glyph :: proc(x, y: int) -> [4]u8 {
	return {u8(100 + x * 10), u8(20 + y * 20), 60, 255}
}

Host :: struct {
	r:       m.Renderer,
	pipe:    atlas.Pipeline,
	pages:   [2]atlas.Texture,
	tp:      text.Painter,
	pp:      paths.Painter,
	sprite:  text.Sprite,
	prep:    paths.Prepared,
	target:  ^MTL.Texture,
	buf:     ^MTL.Buffer,
	stride:  int,
	r_live:  bool,
	p_live:  bool,
	t_live:  bool,
	pp_live: bool,
	s_live:  bool,
	g_live:  bool,
}

host_down :: proc(h: ^Host) {
	if h.g_live {
		paths.prepared_destroy(&h.prep)
	}
	if h.s_live {
		text.sprite_destroy(&h.sprite)
	}
	if h.pp_live {
		paths.painter_destroy(&h.pp)
	}
	if h.t_live {
		text.painter_destroy(&h.tp)
	}
	for i in 0 ..< len(h.pages) {
		atlas.release(&h.pages[i])
	}
	if h.p_live {
		atlas.destroy(&h.pipe)
	}
	if h.buf != nil {
		h.buf->release()
	}
	if h.target != nil {
		h.target->release()
	}
	if h.r_live {
		m.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
		// Exiting here keeps the only handles until the process ends; returning would drop them.
		if !m.renderer_destroy_checked(&h.r) {
			fmt.eprintln("renderer teardown failed: native references retained")
			os.exit(4)
		}
	}
	h^ = {}
}

host_up :: proc(h: ^Host) -> bool {
	if status, reason := m.renderer_init_checked(&h.r); status != .Ready {
		fmt.eprintfln("renderer: %s", reason)
		delete(reason)
		return false
	}
	h.r_live = true
	if err := atlas.init(&h.pipe, &h.r); err != .None {
		fmt.eprintln("atlas.init:", err)
		return false
	}
	h.p_live = true
	for pg in 0 ..< len(h.pages) {
		if err := atlas.create(&h.pipe, &h.pages[pg], {PAGE, PAGE}); err != .None {
			fmt.eprintln("atlas.create:", err)
			return false
		}
		buf: [4 * PAGE * PAGE]u8
		for y in 0 ..< PAGE {
			for x in 0 ..< PAGE {
				px := pat(pg, x, y)
				copy(buf[4 * (y * PAGE + x):], px[:])
			}
		}
		if err := atlas.upload(&h.pipe, &h.pages[pg], {0, 0, PAGE, PAGE}, buf[:], 0, 4 * PAGE); err != .None {
			fmt.eprintln("atlas.upload:", err)
			return false
		}
	}
	if err := text.painter_init(&h.tp, &h.r); err != .None {
		fmt.eprintln("text.painter_init:", err, text.painter_detail(&h.tp))
		return false
	}
	h.t_live = true
	if err := paths.painter_init(&h.pp, &h.r); err != .None {
		fmt.eprintln("paths.painter_init:", err, paths.painter_detail(&h.pp))
		return false
	}
	h.pp_live = true

	// A 6x6 opaque bitmap sprite whose top-left lies at baseline + (0, -6).
	pixels := make([]byte, 6 * 4 * 6)
	defer delete(pixels)
	for y in 0 ..< 6 {
		for x in 0 ..< 6 {
			px := glyph(x, y)
			copy(pixels[y * 24 + 4 * x:], px[:])
		}
	}
	bm := text.Bitmap {
		allocator = context.allocator,
		pixels    = pixels,
		stride    = 24,
		width     = 6,
		height    = 6,
		scale     = {1, 1},
		left      = 0,
		top       = -6,
	}
	if err := text.upload(&h.sprite, &h.tp, &bm); err != .None {
		fmt.eprintln("text.upload:", err)
		return false
	}
	h.s_live = true

	ptarget := paths.Target {
		logical = {W, H},
		pixels  = {W, H},
	}
	cmds := [?]paths.Command {
		{verb = .Move, p = {{24, 20}, {}, {}}},
		{verb = .Line, p = {{36, 20}, {}, {}}},
		{verb = .Line, p = {{36, 30}, {}, {}}},
		{verb = .Line, p = {{24, 30}, {}, {}}},
		{verb = .Close},
	}
	if err := paths.prepare(&h.pp, ptarget, cmds[:], paths.fill_style(.Nonzero), &h.prep); err != .None {
		fmt.eprintln("paths.prepare:", err)
		return false
	}
	h.g_live = true

	// A Private target: it can only be read back through the test-owned blit below.
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, W, H, false)
	if td == nil {
		return false
	}
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	h.target = h.r.device->newTextureWithDescriptor(td)
	if h.target == nil {
		fmt.eprintln("target allocation failed")
		return false
	}
	h.stride = 4 * W
	h.buf = h.r.device->newBufferWithLength(NS.UInteger(h.stride * H), MTL.ResourceOptions{})
	if h.buf == nil {
		fmt.eprintln("readback buffer allocation failed")
		return false
	}
	return true
}

// begin opens a Clear/Store pass over the target. With `validate` the pass descriptor and command
// buffer are first checked by text.validate_pass_descriptor (read-only, no encoder yet).
begin :: proc(h: ^Host, clear: MTL.ClearColor, validate: bool) -> (cmd: ^MTL.CommandBuffer, enc: ^MTL.RenderCommandEncoder, ok: bool) {
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := pass->colorAttachments()->object(0)
	att->setTexture(h.target)
	att->setLoadAction(.Clear)
	att->setClearColor(clear)
	att->setStoreAction(.Store)
	cmd = h.r.queue->commandBuffer()
	if validate {
		if err := text.validate_pass_descriptor(&h.tp, cmd, pass, h.target, {W, H}, true, clear); err != .None {
			fmt.eprintln("text.validate_pass_descriptor:", err)
			return
		}
	}
	enc = cmd->renderCommandEncoderWithDescriptor(pass)
	if enc == nil {
		fmt.eprintln("encoder allocation failed")
		return
	}
	gpu.restore_full(enc, {W, H})
	return cmd, enc, true
}

// finish ends the pass, blits the target into the CPU-visible buffer, commits, waits (as only the
// host does) and returns a copy of the bytes.
finish :: proc(h: ^Host, cmd: ^MTL.CommandBuffer, enc: ^MTL.RenderCommandEncoder) -> (out: []byte, ok: bool) {
	enc->endEncoding()
	blit := cmd->blitCommandEncoder()
	blit->copyFromTexture(
		h.target, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{W, H, 1},
		h.buf, 0, NS.UInteger(h.stride), NS.UInteger(h.stride * H),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if cmd->status() != .Completed {
		fmt.eprintln("command did not complete:", cmd->status())
		return nil, false
	}
	out = make([]byte, h.stride * H)
	copy(out, ([^]byte)(h.buf->contents())[:h.stride * H])
	return out, true
}

quad :: proc(r: ^m.Renderer, enc: ^gpu.Encoder, x, y, w, h: f64, rgba: [4]f32) {
	q := [1]gpu.Quad{{bounds = {x, y, w, h}, clip = {0, 0, W, H}, rgba = rgba}}
	gpu.emit_quads(r, enc, {W, H}, {W, H}, q[:], nil)
}

// ---- model image -------------------------------------------------------------------------------

fill :: proc(img: []u8, x, y, w, h: int, bgra: [4]u8) {
	for j in y ..< y + h {
		for i in x ..< x + w {
			for value, channel in bgra {
				img[4 * (j * W + i) + channel] = value
			}
		}
	}
}

// put_page writes the visible part of an atlas draw of an opaque page (scissor given as ltrb).
put_page :: proc(img: []u8, pg, ax, ay, w, h, ox, oy: int, sc: [4]int) {
	for y in oy ..< oy + h {
		for x in ox ..< ox + w {
			if x < sc[0] || x >= sc[2] || y < sc[1] || y >= sc[3] || x < 0 || y < 0 || x >= W || y >= H {
				continue
			}
			px := pat(pg, ax + x - ox, ay + y - oy)
			copy(img[4 * (y * W + x):], px[:])
		}
	}
}

put_glyph :: proc(img: []u8, ox, oy: int) {
	for y in 0 ..< 6 {
		for x in 0 ..< 6 {
			px := glyph(x, y)
			copy(img[4 * ((oy + y) * W + ox + x):], px[:])
		}
	}
}

diff :: proc(label: string, got, want: []u8, report := true) -> (mismatches: int) {
	for i := 0; i < len(got); i += 4 {
		if got[i] != want[i] || got[i + 1] != want[i + 1] || got[i + 2] != want[i + 2] || got[i + 3] != want[i + 3] {
			if mismatches == 0 && report {
				px := i / 4
				fmt.eprintfln("%s: pixel (%d,%d) is %v, want %v", label, px % W, px / W, got[i:i + 4], want[i:i + 4])
			}
			mismatches += 1
		}
	}
	return
}

// ---- parts -------------------------------------------------------------------------------------

// order renders quad, atlas, path, text, atlas, quad on one pass.
order :: proc(h: ^Host) -> (ok: bool) {
	NS.scoped_autoreleasepool()
	cb, e, began := begin(h, MTL.ClearColor{0, 0, 0, 0}, true)
	if !began {
		return false
	}

	ptarget := paths.Target {
		logical = {W, H},
		pixels  = {W, H},
	}
	pdraws := [1]paths.Draw{{prepared = &h.prep, clip = FULL_CLIP, color = {0.2, 1, 0.2, 1}}}
	tdraws := [1]text.Draw{{sprite = &h.sprite, baseline = {34, 30}, clip = FULL_CLIP}}
	adraws := [2]atlas.Draw {
		{page = 0, atlas = {0, 0}, size = {8, 8}, origin = {8, 8}, scissor = {0, 0, W, H}},
		{page = 1, atlas = {4, 4}, size = {8, 8}, origin = {30, 20}, scissor = {32, 18, 40, 26}},
	}
	// Every span is validated before the first encoder mutation of the whole sequence.
	if err := paths.validate_draws(&h.pp, ptarget, pdraws[:]); err != .None {
		fmt.eprintln("paths.validate_draws:", err)
		e->endEncoding()
		return false
	}
	if err := text.validate_draws(&h.tp, h.target, {W, H}, tdraws[:]); err != .None {
		fmt.eprintln("text.validate_draws:", err)
		e->endEncoding()
		return false
	}
	view, perr := atlas.preflight(&h.pipe, e, h.target, {W, H}, h.pages[:], adraws[:])
	if perr != .None {
		fmt.eprintln("atlas.preflight:", perr)
		e->endEncoding()
		return false
	}

	astats: atlas.Stats
	pstats: paths.Path_Stats
	tstats: text.Sprite_Stats
	good := true
	quad(&h.r, e, 0, 0, 28, 28, {0.2, 0.6, 1, 1})
	gpu.restore_full(e, {W, H}) // the host restores after foreign drawing
	good &&= atlas.emit_prepared(&view, 0, 1, &astats) == .None
	good &&= paths.emit_paths(&h.pp, e, ptarget, pdraws[:], &pstats) == .None
	good &&= text.emit_draws(&h.tp, e, h.target, {W, H}, tdraws[:], &tstats) == .None
	gpu.restore_full(e, {W, H})
	good &&= atlas.emit_prepared(&view, 1, 1, &astats) == .None
	quad(&h.r, e, 2, 48, 20, 10, {1, 0.2, 0.2, 1})
	got, read := finish(h, cb, e)
	if !good || !read {
		fmt.eprintln("emission failed")
		return false
	}
	defer delete(got)

	want := make([]u8, h.stride * H)
	defer delete(want)
	fill(want, 0, 0, 28, 28, {255, 153, 51, 255})
	put_page(want, 0, 0, 0, 8, 8, 8, 8, {0, 0, W, H})
	fill(want, 24, 20, 12, 10, {51, 255, 51, 255})
	put_glyph(want, 34, 24)
	put_page(want, 1, 4, 4, 8, 8, 30, 20, {32, 18, 40, 26})
	fill(want, 2, 48, 20, 10, {51, 51, 255, 255})
	ok = diff("quad-atlas-path-text-atlas-quad", got, want) == 0

	want_a := atlas.Stats {
		draws          = 2,
		flushes        = 2,
		scissor_sets   = 1,
		pipeline_binds = 2,
		texture_binds  = 2,
		constant_bytes = 96,
		draw_calls     = 2,
		instances      = 2,
		restores       = 1,
	}
	if astats != want_a {
		fmt.eprintfln("atlas stats %v want %v", astats, want_a)
		ok = false
	}
	if pstats.draws != 1 {
		fmt.eprintfln("path stats %v: want one draw", pstats)
		ok = false
	}
	if tstats.draws != 1 || tstats.uploads != 1 || tstats.bytes != 32 {
		fmt.eprintfln("sprite stats %v: want one draw, one upload, 32 bytes", tstats)
		ok = false
	}
	return ok
}

// callback: a host callback changes both the viewport and the scissor; gpu.restore_full makes the
// next atlas span render exactly. The control (restore == false) must NOT match, which proves
// the callback really changed the native state.
callback :: proc(h: ^Host, restore: bool) -> (matches: bool, ran: bool) {
	NS.scoped_autoreleasepool()
	cb, e, began := begin(h, MTL.ClearColor{0, 0, 0, 0}, false)
	if !began {
		return false, false
	}
	adraws := [1]atlas.Draw{{page = 1, atlas = {0, 0}, size = {8, 8}, origin = {20, 20}, scissor = {0, 0, W, H}}}
	view, perr := atlas.preflight(&h.pipe, e, h.target, {W, H}, h.pages[:], adraws[:])
	if perr != .None {
		fmt.eprintln("atlas.preflight:", perr)
		e->endEncoding()
		return false, false
	}
	// The foreign callback narrows both pieces of state.
	e->setViewport(MTL.Viewport{16, 16, 32, 32, 0, 1})
	e->setScissorRect(MTL.ScissorRect{16, 16, 32, 32})
	if restore {
		gpu.restore_full(e, {W, H})
	}
	if err := atlas.emit_prepared(&view, 0, 1); err != .None {
		fmt.eprintln("atlas.emit_prepared:", err)
		e->endEncoding()
		return false, false
	}
	got, read := finish(h, cb, e)
	if !read {
		return false, false
	}
	defer delete(got)
	want := make([]u8, h.stride * H)
	defer delete(want)
	put_page(want, 1, 0, 0, 8, 8, 20, 20, {0, 0, W, H})
	label := "callback restored" if restore else "callback control"
	return diff(label, got, want, restore) == 0, true
}

run :: proc() -> (ok: bool) {
	NS.scoped_autoreleasepool()
	h: Host
	defer host_down(&h)
	if !host_up(&h) {
		return false
	}
	ok = true
	if !order(&h) {
		ok = false
	}
	if matches, ran := callback(&h, true); !ran || !matches {
		fmt.eprintln("restored callback span is not exact")
		ok = false
	}
	// The control's mismatch is expected and is not reported; only that it differs matters.
	if matches, ran := callback(&h, false); !ran || matches {
		fmt.eprintln("control without restoration unexpectedly matched: the callback changed nothing")
		ok = false
	}
	return ok
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ok := run()
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	code := 0 if ok && outstanding == 0 else 1
	fmt.printfln("INTERLEAVE ok=%d outstanding=%d code=%d", 1 if ok else 0, outstanding, code)
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
