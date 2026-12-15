#+build darwin
#+test
package gekko_text

// Metal readback, contract, rejection, live-encoder bracketing, state-handoff,
// overflow and zero-allocation tests for interleaved host-encoder sprite emission
// (`validate_pass_descriptor`, `validate_draws`, `emit_draws`).
// Compares a single host-owned MTLRenderCommandEncoder against the split multi-pass
// reference (ending host passes at each sprite span for `text.encode`, then resuming
// with `.Load`/`.Store`) on independent private BGRA8Unorm targets.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:testing"
import metal "../metal"
import paths "../paths"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private = "file")
IL_LW :: 160.0
@(private = "file")
IL_LH :: 64.0
@(private = "file")
IL_FULL_CLIP :: metal.Rect{-1000, -1000, 4000, 4000}

@(private = "file")
IL_Target :: struct {
	tex:    ^MTL.Texture,
	buffer: ^MTL.Buffer,
	w, h:   int,
	stride: int,
}

@(private = "file")
il_target_init :: proc(
	t: ^testing.T,
	device: ^MTL.Device,
	tg: ^IL_Target,
	w, h: int,
	usage := MTL.TextureUsage{.RenderTarget},
	format := metal.PIXEL_FORMAT,
) -> bool {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage(usage)
	td->setStorageMode(.Private)
	tex := device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return false
	}
	stride := align_up_test(4 * w, 256)
	buffer := device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		tex->release()
		return false
	}
	tg^ = {tex, buffer, w, h, stride}
	return true
}

@(private = "file")
il_target_destroy :: proc(tg: ^IL_Target) {
	if tg.tex != nil {tg.tex->release()}
	if tg.buffer != nil {tg.buffer->release()}
	tg^ = {}
}

@(private = "file")
IL_Host_Gpu :: struct {
	gpu:          Gpu,
	path_painter: paths.Painter,
}

@(private = "file")
il_host_init :: proc(t: ^testing.T, h: ^IL_Host_Gpu) -> bool {
	if !gpu_init(t, &h.gpu) {
		return false
	}
	if err := paths.painter_init(&h.path_painter, &h.gpu.renderer); !testing.expectf(
		t,
		err == .None,
		"paths.painter_init: %v %s",
		err,
		paths.painter_detail(&h.path_painter),
	) {
		gpu_destroy(&h.gpu)
		return false
	}
	return true
}

@(private = "file")
il_host_destroy :: proc(h: ^IL_Host_Gpu) {
	paths.painter_destroy(&h.path_painter)
	gpu_destroy(&h.gpu)
}

@(private = "file")
IL_Span_Kind :: enum {
	Paths,
	Quads,
	Sprites,
}

@(private = "file")
IL_Span :: struct {
	kind:  IL_Span_Kind,
	start: int,
	count: int,
}

@(private = "file")
IL_Frame :: struct {
	spans:        []IL_Span,
	path_draws:   []paths.Draw,
	quads:        []metal.Quad,
	sprite_draws: []Draw,
}

@(private = "file")
IL_Counts :: struct {
	passes:       u64,
	path_stats:   paths.Path_Stats,
	quad_stats:   metal.Encode_Stats,
	sprite_stats: Sprite_Stats,
}

@(private = "file")
il_range_valid :: proc(start, count, total: int) -> bool {
	return start >= 0 && count >= 0 && start <= total && count <= total - start
}

@(private = "file")
il_map_path_err :: proc(e: paths.Error) -> Error {
	switch e {
	case .None:
		return .None
	case .Not_Ready:
		return .Not_Ready
	case .Metal:
		return .Metal
	case .Allocation:
		return .Allocation
	case .Limit:
		return .Too_Large
	case .Bad_Input, .Unsupported_Target, .Already_Initialized:
		return .Bad_Input
	}
	return .Bad_Input
}

// Host-side shared single-pass encoder: preflights descriptor + every span before opening
// any pass; on rejection leaves descriptor, command buffer and target untouched (0 passes).
@(private = "file")
il_encode_shared :: proc(
	h: ^IL_Host_Gpu,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: ^MTL.Texture,
	lsize: [2]f64,
	frame: IL_Frame,
	clear_pass: bool,
	clear: MTL.ClearColor,
) -> (
	counts: IL_Counts,
	err: Error,
) {
	if err = validate_pass_descriptor(&h.gpu.painter, cmd, rpd, target, lsize, clear_pass, clear); err != .None {
		return {}, err
	}
	w, h_px := int(target->width()), int(target->height())
	ptarget := paths.Target{logical = lsize, pixels = {w, h_px}}

	has_nonempty_span := false
	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			if !il_range_valid(sp.start, sp.count, len(frame.path_draws)) {
				return {}, .Bad_Input
			}
			slice := frame.path_draws[sp.start:sp.start + sp.count]
			if perr := paths.validate_draws(&h.path_painter, ptarget, slice); perr != .None {
				return {}, il_map_path_err(perr)
			}
			if sp.count > 0 {has_nonempty_span = true}
		case .Quads:
			if !il_range_valid(sp.start, sp.count, len(frame.quads)) {
				return {}, .Bad_Input
			}
			if sp.count > 0 {has_nonempty_span = true}
		case .Sprites:
			if !il_range_valid(sp.start, sp.count, len(frame.sprite_draws)) {
				return {}, .Bad_Input
			}
			slice := frame.sprite_draws[sp.start:sp.start + sp.count]
			if serr := validate_draws(&h.gpu.painter, target, lsize, slice); serr != .None {
				return {}, serr
			}
			if sp.count > 0 {has_nonempty_span = true}
		case:
			return {}, .Bad_Input
		}
	}

	// An empty overlay needs no pass; an empty clear frame still opens one pass to clear.
	if !clear_pass && !has_nonempty_span {
		return {}, .None
	}

	att := rpd->colorAttachments()->object(0)
	prev_load := att->loadAction()
	prev_store := att->storeAction()
	prev_clear := att->clearColor()
	att->setLoadAction(.Clear if clear_pass else .Load)
	att->setStoreAction(.Store)
	if clear_pass {
		att->setClearColor(clear)
	}
	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {
		att->setLoadAction(prev_load)
		att->setStoreAction(prev_store)
		att->setClearColor(prev_clear)
		return {}, .Metal
	}
	counts.passes += 1
	defer enc->endEncoding()

	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h_px), 0, 1})
	enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h_px)})

	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			slice := frame.path_draws[sp.start:sp.start + sp.count]
			if perr := paths.emit_paths(&h.path_painter, enc, ptarget, slice, &counts.path_stats); perr != .None {
				return counts, il_map_path_err(perr)
			}
		case .Quads:
			slice := frame.quads[sp.start:sp.start + sp.count]
			metal.emit_quads(&h.gpu.renderer, enc, lsize, {w, h_px}, slice, &counts.quad_stats)
		case .Sprites:
			slice := frame.sprite_draws[sp.start:sp.start + sp.count]
			if serr := emit_draws(&h.gpu.painter, enc, target, lsize, slice, &counts.sprite_stats); serr != .None {
				return counts, serr
			}
		}
	}
	return counts, .None
}

// Reference split multi-pass encoder: uses one initial Clear (if requested), Store at
// each host break, `text.encode` for each sprite span, and Load/Store on resumed host
// passes (avoiding an extra resume pass after a terminal sprite span).
@(private = "file")
il_encode_split :: proc(
	h: ^IL_Host_Gpu,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: ^MTL.Texture,
	lsize: [2]f64,
	frame: IL_Frame,
	clear_pass: bool,
	clear: MTL.ClearColor,
) -> (
	counts: IL_Counts,
	err: Error,
) {
	if err = validate_pass_descriptor(&h.gpu.painter, cmd, rpd, target, lsize, clear_pass, clear); err != .None {
		return {}, err
	}
	w, h_px := int(target->width()), int(target->height())
	ptarget := paths.Target{logical = lsize, pixels = {w, h_px}}

	att := rpd->colorAttachments()->object(0)
	enc: ^MTL.RenderCommandEncoder = nil
	cleared := !clear_pass

	open_host_pass :: proc(
		cmd: ^MTL.CommandBuffer,
		rpd: ^MTL.RenderPassDescriptor,
		att: ^MTL.RenderPassColorAttachmentDescriptor,
		w, h_px: int,
		do_clear: bool,
		clear: MTL.ClearColor,
		counts: ^IL_Counts,
	) -> ^MTL.RenderCommandEncoder {
		att->setLoadAction(.Clear if do_clear else .Load)
		att->setStoreAction(.Store)
		if do_clear {
			att->setClearColor(clear)
		}
		e := cmd->renderCommandEncoderWithDescriptor(rpd)
		if e == nil {return nil}
		counts.passes += 1
		e->setViewport(MTL.Viewport{0, 0, f64(w), f64(h_px), 0, 1})
		e->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h_px)})
		return e
	}

	if clear_pass {
		enc = open_host_pass(cmd, rpd, att, w, h_px, true, clear, &counts)
		if enc == nil {return counts, .Metal}
		cleared = true
	}

	for sp in frame.spans {
		switch sp.kind {
		case .Paths:
			if !il_range_valid(sp.start, sp.count, len(frame.path_draws)) {
				if enc != nil {enc->endEncoding()}
				return counts, .Bad_Input
			}
			slice := frame.path_draws[sp.start:sp.start + sp.count]
			if sp.count == 0 {continue}
			if enc == nil {
				enc = open_host_pass(cmd, rpd, att, w, h_px, !cleared, clear, &counts)
				if enc == nil {return counts, .Metal}
				cleared = true
			}
			if perr := paths.emit_paths(&h.path_painter, enc, ptarget, slice, &counts.path_stats); perr != .None {
				enc->endEncoding()
				return counts, il_map_path_err(perr)
			}
		case .Quads:
			if !il_range_valid(sp.start, sp.count, len(frame.quads)) {
				if enc != nil {enc->endEncoding()}
				return counts, .Bad_Input
			}
			slice := frame.quads[sp.start:sp.start + sp.count]
			if sp.count == 0 {continue}
			if enc == nil {
				enc = open_host_pass(cmd, rpd, att, w, h_px, !cleared, clear, &counts)
				if enc == nil {return counts, .Metal}
				cleared = true
			}
			metal.emit_quads(&h.gpu.renderer, enc, lsize, {w, h_px}, slice, &counts.quad_stats)
		case .Sprites:
			if !il_range_valid(sp.start, sp.count, len(frame.sprite_draws)) {
				if enc != nil {enc->endEncoding()}
				return counts, .Bad_Input
			}
			slice := frame.sprite_draws[sp.start:sp.start + sp.count]
			if enc != nil {
				enc->endEncoding()
				enc = nil
			}
			before := h.gpu.painter.encode_passes
			if serr := encode(&h.gpu.painter, cmd, target, lsize, slice); serr != .None {
				return counts, serr
			}
			counts.passes += h.gpu.painter.encode_passes - before
		}
	}
	if enc != nil {
		enc->endEncoding()
	}
	return counts, .None
}

@(private = "file")
il_images_equal :: proc(t: ^testing.T, name: string, ref, got: Image) -> bool {
	if !testing.expectf(t, ref.w == got.w && ref.h == got.h && len(ref.pixels) == len(got.pixels), "%s: image sizes differ", name) {
		return false
	}
	first, count, max_delta := -1, 0, 0
	for i in 0 ..< len(ref.pixels) {
		d := abs(int(ref.pixels[i]) - int(got.pixels[i]))
		if d != 0 {
			if first < 0 {first = i}
			count += 1
			max_delta = max(max_delta, d)
		}
	}
	if first >= 0 {
		channels := [4]string{"B", "G", "R", "A"}
		pixel := first / 4
		testing.expectf(
			t,
			false,
			"%s: %d bytes differ; first at (%d,%d) channel %s (split %d, shared %d); max delta %d",
			name,
			count,
			pixel % ref.w,
			pixel / ref.w,
			channels[first % 4],
			ref.pixels[first],
			got.pixels[first],
			max_delta,
		)
		return false
	}
	return true
}

@(private = "file")
il_images_differ :: proc(a, b: Image) -> bool {
	if len(a.pixels) != len(b.pixels) {return true}
	for i in 0 ..< len(a.pixels) {
		if a.pixels[i] != b.pixels[i] {return true}
	}
	return false
}

@(private = "file")
il_seed_target :: proc(t: ^testing.T, h: ^IL_Host_Gpu, tg: ^IL_Target, lsize: [2]f64) -> (img: Image, ok: bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tg.tex)
	cmd := h.gpu.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "seed cmd") {return}
	seed := [?]metal.Quad {
		{bounds = {0, 0, lsize.x * 0.5, lsize.y * 0.5}, clip = IL_FULL_CLIP, rgba = {0.8, 0.2, 0.1, 1}},
		{bounds = {lsize.x * 0.5, 0, lsize.x * 0.5, lsize.y * 0.5}, clip = IL_FULL_CLIP, rgba = {0.1, 0.7, 0.2, 1}},
		{bounds = {0, lsize.y * 0.5, lsize.x * 0.5, lsize.y * 0.5}, clip = IL_FULL_CLIP, rgba = {0.1, 0.2, 0.8, 1}},
		{bounds = {lsize.x * 0.2, lsize.y * 0.2, lsize.x * 0.4, lsize.y * 0.4}, clip = IL_FULL_CLIP, rgba = {0.9, 0.8, 0.1, 0.5}},
	}
	enc_ok, msg := metal.encode_quads(&h.gpu.renderer, cmd, rpd, lsize.x, lsize.y, seed[:], {0.15, 0.25, 0.35, 1})
	if !testing.expectf(t, enc_ok, "seed encode_quads: %s", msg) {return}
	return blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
}

@(private = "file")
il_render_pair :: proc(
	t: ^testing.T,
	h: ^IL_Host_Gpu,
	ta, tb: ^IL_Target,
	name: string,
	lsize: [2]f64,
	frame: IL_Frame,
	clear_pass: bool,
	clear: MTL.ClearColor,
) -> (
	shared_img: Image,
	split_counts: IL_Counts,
	shared_counts: IL_Counts,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	rpd_a := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd_a->colorAttachments()->object(0)->setTexture(ta.tex)
	cmd_a := h.gpu.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd_a != nil, "cmd_a") {return}
	err_a: Error
	split_counts, err_a = il_encode_split(h, cmd_a, rpd_a, ta.tex, lsize, frame, clear_pass, clear)
	if !testing.expectf(t, err_a == .None, "%s split err=%v", name, err_a) {return}
	ref_img, ok_a := blit_and_read(t, cmd_a, ta.tex, ta.buffer, ta.w, ta.h, ta.stride)
	if !ok_a {return}
	defer image_destroy(&ref_img)

	rpd_b := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd_b->colorAttachments()->object(0)->setTexture(tb.tex)
	cmd_b := h.gpu.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd_b != nil, "cmd_b") {return}
	err_b: Error
	shared_counts, err_b = il_encode_shared(h, cmd_b, rpd_b, tb.tex, lsize, frame, clear_pass, clear)
	if !testing.expectf(t, err_b == .None, "%s shared err=%v", name, err_b) {return}
	got_img, ok_b := blit_and_read(t, cmd_b, tb.tex, tb.buffer, tb.w, tb.h, tb.stride)
	if !ok_b {return}

	if !il_images_equal(t, name, ref_img, got_img) {
		image_destroy(&got_img)
		return {}, split_counts, shared_counts, false
	}
	return got_img, split_counts, shared_counts, true
}

@(private = "file")
il_prepare_rect_path :: proc(
	t: ^testing.T,
	pp: ^paths.Painter,
	target: paths.Target,
	x, y, w, h: f64,
	stroke_w: f64,
	out: ^paths.Prepared,
) -> bool {
	cmds := [?]paths.Command {
		{verb = .Move, p = {{x, y}, {}, {}}},
		{verb = .Line, p = {{x + w, y}, {}, {}}},
		{verb = .Line, p = {{x + w, y + h}, {}, {}}},
		{verb = .Line, p = {{x, y + h}, {}, {}}},
		{verb = .Close},
	}
	style: paths.Style = paths.fill_style(.Nonzero)
	if stroke_w > 0 {
		style = paths.stroke_style(stroke_w)
	}
	err := paths.prepare(pp, target, cmds[:], style, out)
	return testing.expectf(t, err == .None, "paths.prepare: %v", err)
}

@(private = "file")
il_prepare_triangle_path :: proc(
	t: ^testing.T,
	pp: ^paths.Painter,
	target: paths.Target,
	p0, p1, p2: paths.Point,
	out: ^paths.Prepared,
) -> bool {
	cmds := [?]paths.Command {
		{verb = .Move, p = {p0, {}, {}}},
		{verb = .Line, p = {p1, {}, {}}},
		{verb = .Line, p = {p2, {}, {}}},
		{verb = .Close},
	}
	err := paths.prepare(pp, target, cmds[:], paths.fill_style(.Even_Odd), out)
	return testing.expectf(t, err == .None, "paths.prepare triangle: %v", err)
}

@(private = "file")
IL_FX_COUNT :: 4

@(private = "file")
il_fixtures_init :: proc(t: ^testing.T, g: ^Gpu, fx: ^[IL_FX_COUNT]Fixture, scale: [2]f64) -> (n: int, ok: bool) {
	Spec :: struct {
		text: string,
		size: f64,
		rgba: [4]f32,
	}
	specs := [IL_FX_COUNT]Spec {
		{"Fg", 26, {0.9, 0.2, 0.1, 0.8}},
		{"Ag", 32, {0.1, 0.25, 0.9, 0.7}},
		{"Wm", 22, {0.1, 0.8, 0.2, 0.6}},
		{"", 14, {0, 0, 0, 1}},
	}
	for s, i in specs {
		if !fixture_init(t, g, &fx[i], s.text, s.size, s.rgba, scale) {
			return n, false
		}
		n += 1
	}
	return n, true
}

@(private = "file")
IL_Counting :: struct {
	backing: runtime.Allocator,
	calls:   int,
}

@(private = "file")
il_counting_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	c := (^IL_Counting)(data)
	c.calls += 1
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// ---------------------------------------------------------------------------------
// 1. Validation, descriptor, error-order and frame-atomicity contract
// ---------------------------------------------------------------------------------

@(test)
interleave_validation_and_rejection_contract :: proc(t: ^testing.T) {
	h: IL_Host_Gpu
	if !il_host_init(t, &h) {return}
	defer il_host_destroy(&h)

	W, H := 320, 128
	lsize := [2]f64{IL_LW, IL_LH}
	scale, _ := scale_for_target(IL_LW, IL_LH, W, H)
	scale1, _ := scale_for_target(IL_LW, IL_LH, int(IL_LW), int(IL_LH))

	fx: [IL_FX_COUNT]Fixture
	made, fok := il_fixtures_init(t, &h.gpu, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	stale: Fixture
	if !fixture_init(t, &h.gpu, &stale, "Stale", 24, {1, 0, 0, 1}, scale1) {return}
	defer fixture_destroy(&stale)

	tg: IL_Target
	if !il_target_init(t, h.gpu.renderer.device, &tg, W, H) {return}
	defer il_target_destroy(&tg)
	sentinel, sok := il_seed_target(t, &h, &tg, lsize)
	if !sok {return}
	defer image_destroy(&sentinel)

	p := &h.gpu.painter
	dev := h.gpu.renderer.device
	q := h.gpu.renderer.queue
	nan := f64(0h7FF8000000000000)
	inf := math.inf_f64(1)

	// Nil and unready objects.
	unready_p := Painter{}
	no_pipe_p := p^
	no_pipe_p.pipeline = nil
	bad_r := h.gpu.renderer
	bad_r.state = .Empty
	bad_r_p := p^
	bad_r_p.renderer = &bad_r
	no_rpipe := h.gpu.renderer
	no_rpipe.pipeline = nil
	no_rpipe_p := p^
	no_rpipe_p.renderer = &no_rpipe

	testing.expect_value(t, validate_draws(nil, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, validate_draws(&unready_p, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, validate_draws(&no_pipe_p, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, validate_draws(&bad_r_p, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, validate_draws(&no_rpipe_p, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, emit_draws(nil, nil, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, emit_draws(&unready_p, nil, tg.tex, lsize, nil), Error.Not_Ready)
	testing.expect_value(t, emit_draws(p, nil, tg.tex, lsize, nil), Error.Bad_Input)
	testing.expect_value(t, validate_draws(p, nil, lsize, nil), Error.Bad_Input)

	// Invalid logical sizes must reject even on empty draw slices.
	testing.expect_value(t, validate_draws(p, tg.tex, {0, IL_LH}, nil), Error.Bad_Input)
	testing.expect_value(t, validate_draws(p, tg.tex, {IL_LW, -1}, nil), Error.Bad_Input)
	testing.expect_value(t, validate_draws(p, tg.tex, {nan, IL_LH}, nil), Error.Bad_Input)
	testing.expect_value(t, validate_draws(p, tg.tex, {IL_LW, inf}, nil), Error.Bad_Input)
	// Empty slice succeeds after valid target check.
	testing.expect_value(t, validate_draws(p, tg.tex, lsize, nil), Error.None)

	// Invalid target texture properties.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		td_fmt := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, NS.UInteger(W), NS.UInteger(H), false)
		td_fmt->setUsage({.RenderTarget})
		td_fmt->setStorageMode(.Private)
		tex_fmt := dev->newTextureWithDescriptor(td_fmt)
		defer if tex_fmt != nil {tex_fmt->release()}
		testing.expect_value(t, validate_draws(p, tex_fmt, lsize, nil), Error.Metal)

		td_ro := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td_ro->setUsage({.ShaderRead})
		td_ro->setStorageMode(.Private)
		tex_ro := dev->newTextureWithDescriptor(td_ro)
		defer if tex_ro != nil {tex_ro->release()}
		testing.expect_value(t, validate_draws(p, tex_ro, lsize, nil), Error.Metal)

		td_arr := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td_arr->setTextureType(._2DArray)
		td_arr->setArrayLength(2)
		td_arr->setUsage({.RenderTarget})
		td_arr->setStorageMode(.Private)
		tex_arr := dev->newTextureWithDescriptor(td_arr)
		defer if tex_arr != nil {tex_arr->release()}
		testing.expect_value(t, validate_draws(p, tex_arr, lsize, nil), Error.Metal)

		// Multisample (sampleCount != 1) target must be rejected.
		td_msaa := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td_msaa->setTextureType(._2DMultisample)
		td_msaa->setSampleCount(4)
		td_msaa->setUsage({.RenderTarget})
		td_msaa->setStorageMode(.Private)
		tex_msaa := dev->newTextureWithDescriptor(td_msaa)
		defer if tex_msaa != nil {tex_msaa->release()}
		if tex_msaa != nil {
			testing.expect_value(t, validate_draws(p, tex_msaa, lsize, nil), Error.Metal)
		}

		// Memoryless target cannot be used with Load/Store descriptor validation.
		td_ml := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td_ml->setUsage({.RenderTarget})
		td_ml->setStorageMode(.Memoryless)
		tex_ml := dev->newTextureWithDescriptor(td_ml)
		defer if tex_ml != nil {tex_ml->release()}
		if tex_ml != nil {
			rpd_ml := MTL.RenderPassDescriptor.renderPassDescriptor()
			rpd_ml->colorAttachments()->object(0)->setTexture(tex_ml)
			cmd_ml := q->commandBuffer()
			testing.expect_value(t, validate_pass_descriptor(p, cmd_ml, rpd_ml, tex_ml, lsize, true), Error.Metal)
		}
	}

	// Descriptor validation (never sending invalid descriptors to Metal).
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		cmd := q->commandBuffer()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		testing.expect_value(t, validate_pass_descriptor(nil, cmd, rpd, tg.tex, lsize, true), Error.Not_Ready)
		testing.expect_value(t, validate_pass_descriptor(p, nil, rpd, tg.tex, lsize, true), Error.Bad_Input)
		testing.expect_value(t, validate_pass_descriptor(p, cmd, nil, tg.tex, lsize, true), Error.Bad_Input)
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, nil, lsize, true), Error.Bad_Input)
		// Attachment 0 texture is nil -> Bad_Input.
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true), Error.Bad_Input)

		// Attachment 0 binds a different texture -> Bad_Input.
		other: IL_Target
		if il_target_init(t, dev, &other, W, H) {
			defer il_target_destroy(&other)
			rpd->colorAttachments()->object(0)->setTexture(other.tex)
			testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true), Error.Bad_Input)
		}

		// Valid descriptor with matching explicit width/height succeeds.
		rpd->colorAttachments()->object(0)->setTexture(tg.tex)
		rpd->setRenderTargetWidth(NS.UInteger(W))
		rpd->setRenderTargetHeight(NS.UInteger(H))
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true, {0.1, 0.2, 0.3, 1}), Error.None)
		// Non-finite clear rejected only when clear_pass is true.
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true, {nan, 0, 0, 1}), Error.Bad_Input)
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true, {0, inf, 0, 1}), Error.Bad_Input)
		testing.expect_value(t, validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, false, {nan, inf, 0, 1}), Error.None)

		overrides := [?]string{
			"width", "height", "array", "level", "slice", "plane",
			"resolve", "color1", "color1_resolve", "depth", "depth_resolve", "stencil", "stencil_resolve",
		}
		for ov in overrides {
			r2 := MTL.RenderPassDescriptor.renderPassDescriptor()
			att := r2->colorAttachments()->object(0)
			att->setTexture(tg.tex)
			switch ov {
			case "width": r2->setRenderTargetWidth(1)
			case "height": r2->setRenderTargetHeight(1)
			case "array": r2->setRenderTargetArrayLength(2)
			case "level": att->setLevel(1)
			case "slice": att->setSlice(1)
			case "plane": att->setDepthPlane(1)
			case "resolve": att->setResolveTexture(tg.tex)
			case "color1": r2->colorAttachments()->object(1)->setTexture(tg.tex)
			case "color1_resolve": r2->colorAttachments()->object(1)->setResolveTexture(tg.tex)
			case "depth": r2->depthAttachment()->setTexture(tg.tex)
			case "depth_resolve": r2->depthAttachment()->setResolveTexture(tg.tex)
			case "stencil": r2->stencilAttachment()->setTexture(tg.tex)
			case "stencil_resolve": r2->stencilAttachment()->setResolveTexture(tg.tex)
			}
			testing.expectf(
				t,
				validate_pass_descriptor(p, cmd, r2, tg.tex, lsize, true) == .Metal,
				"override %s expected .Metal",
				ov,
			)
		}

		// Committed command buffer is rejected.
		cmd_done := q->commandBuffer()
		cmd_done->commit()
		cmd_done->waitUntilCompleted()
		r3 := MTL.RenderPassDescriptor.renderPassDescriptor()
		r3->colorAttachments()->object(0)->setTexture(tg.tex)
		testing.expect_value(t, validate_pass_descriptor(p, cmd_done, r3, tg.tex, lsize, true), Error.Metal)
	}

	// Build corrupt sprite fixtures.
	unready_sp := Sprite{}
	wrong_dev_sp := fx[0].sprite
	wrong_dev_sp.device = (^MTL.Device)(uintptr(0x40))
	corrupt_empty_w := Sprite{device = dev, width = 4, height = 0, scale = scale, ready = true}
	corrupt_empty_h := Sprite{device = dev, width = 0, height = 4, scale = scale, ready = true}
	corrupt_zero_dim := fx[0].sprite
	corrupt_zero_dim.width = 0
	wrong_size_same_tex := fx[0].sprite
	wrong_size_same_tex.width += 1
	bad_offset_sp := fx[0].sprite
	bad_offset_sp.left = MAX_BITMAP_OFFSET + 1
	nan_scale_sp := fx[0].sprite
	nan_scale_sp.scale.x = nan
	self_sample_sp := Sprite{texture = tg.tex, device = dev, width = W, height = H, scale = scale, ready = true}

	// Non-ShaderRead, wrong-format, and non-2D textures on a sprite.
	no_read_tg: IL_Target
	if !il_target_init(t, dev, &no_read_tg, 16, 16, {.RenderTarget}) {return}
	defer il_target_destroy(&no_read_tg)
	no_read_sp := Sprite{texture = no_read_tg.tex, device = dev, width = 16, height = 16, scale = scale, ready = true}

	bad_fmt_tg: IL_Target
	if !il_target_init(t, dev, &bad_fmt_tg, 16, 16, {.ShaderRead}, .RGBA8Unorm) {return}
	defer il_target_destroy(&bad_fmt_tg)
	bad_fmt_sp := Sprite{texture = bad_fmt_tg.tex, device = dev, width = 16, height = 16, scale = scale, ready = true}

	arr_sp_tex: ^MTL.Texture
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		td_sp_arr := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, 16, 16, false)
		td_sp_arr->setTextureType(._2DArray)
		td_sp_arr->setArrayLength(2)
		td_sp_arr->setUsage({.ShaderRead})
		td_sp_arr->setStorageMode(.Private)
		arr_sp_tex = dev->newTextureWithDescriptor(td_sp_arr)
	}
	defer if arr_sp_tex != nil {arr_sp_tex->release()}
	arr_sp := Sprite{texture = arr_sp_tex, device = dev, width = 16, height = 16, scale = scale, ready = true}

	Bad_Draw :: struct {
		name: string,
		draw: Draw,
		want: Error,
	}
	bad_draws := [?]Bad_Draw {
		{"nil sprite", {sprite = nil, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Not_Ready},
		{"unready sprite", {sprite = &unready_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Not_Ready},
		{"wrong device", {sprite = &wrong_dev_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Metal},
		{"stale scale", {sprite = &stale.sprite, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Stale_Scale},
		{"nan scale", {sprite = &nan_scale_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Stale_Scale},
		{"nan baseline", {sprite = &fx[0].sprite, baseline = {nan, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"inf baseline", {sprite = &fx[0].sprite, baseline = {10, inf}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"overflow baseline", {sprite = &fx[0].sprite, baseline = {1e9, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"nan clip", {sprite = &fx[0].sprite, baseline = {10, 20}, clip = {nan, 0, 10, 10}}, .Bad_Input},
		{"overflow clip far edge", {sprite = &fx[0].sprite, baseline = {10, 20}, clip = {1e308, 0, 1e308, 10}}, .Bad_Input},
		{"corrupt empty width", {sprite = &corrupt_empty_w, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"corrupt empty height", {sprite = &corrupt_empty_h, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"corrupt zero dim", {sprite = &corrupt_zero_dim, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"same-tex wrong width", {sprite = &wrong_size_same_tex, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"offset overflow", {sprite = &bad_offset_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		{"no ShaderRead usage", {sprite = &no_read_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Metal},
		{"wrong sprite format", {sprite = &bad_fmt_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Metal},
		{"wrong sprite texture type", {sprite = &arr_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Metal},
		{"target self-sampling", {sprite = &self_sample_sp, baseline = {10, 20}, clip = IL_FULL_CLIP}, .Bad_Input},
		// Invalid entry hidden under an empty clip must still reject!
		{"stale scale under empty clip", {sprite = &stale.sprite, baseline = {10, 20}, clip = {0, 0, 0, 0}}, .Stale_Scale},
		{"self-sample under offscreen clip", {sprite = &self_sample_sp, baseline = {10, 20}, clip = {900, 900, 10, 10}}, .Bad_Input},
	}

	// Build 130 visible prefix draws (past SPRITE_BATCH_CAP = 127) ending with fx[0] so
	// `same-tex wrong width` also exercises the `tex == prev_tex` fast path.
	prefix := make([dynamic]Draw, 0, 132)
	defer delete(prefix)
	for i in 0 ..< 130 {
		append(&prefix, Draw{
			sprite   = &fx[i % 3].sprite,
			baseline = {12.25 + f64(i * 11 % 100), 26.5 + f64(i * 7 % 25)},
			clip     = IL_FULL_CLIP,
		})
	}
	prefix[129].sprite = &fx[0].sprite

	// Prepare a valid path + quads for earlier spans of a multi-span host frame.
	ptarget := paths.Target{logical = lsize, pixels = {W, H}}
	rect_path: paths.Prepared
	if !il_prepare_rect_path(t, &h.path_painter, ptarget, 10, 10, 40, 20, 0, &rect_path) {return}
	defer paths.prepared_destroy(&rect_path)
	pdraws := [1]paths.Draw{{prepared = &rect_path, clip = IL_FULL_CLIP, color = {1, 0, 0, 1}}}
	quads := [1]metal.Quad{{bounds = {20, 20, 50, 30}, clip = IL_FULL_CLIP, rgba = {0, 1, 0, 0.8}}}
	early_sprites := [1]Draw{{sprite = &fx[1].sprite, baseline = {14, 30}, clip = IL_FULL_CLIP}}

	for bc in bad_draws {
		// 1. Direct `validate_draws` past batch capacity.
		ds := make([dynamic]Draw, len(prefix) + 1)
		defer delete(ds)
		copy(ds[:len(prefix)], prefix[:])
		ds[len(prefix)] = bc.draw
		got_val := validate_draws(p, tg.tex, lsize, ds[:])
		testing.expectf(t, got_val == bc.want, "%s validate_draws: got %v want %v", bc.name, got_val, bc.want)

		// 2. Whole-frame host rejection when failure is in the LAST span (after path, sprite, quad).
		all_sprites := make([dynamic]Draw, 1 + len(ds))
		defer delete(all_sprites)
		all_sprites[0] = early_sprites[0]
		copy(all_sprites[1:], ds[:])
		spans := [?]IL_Span {
			{kind = .Paths, start = 0, count = 1},
			{kind = .Sprites, start = 0, count = 1},
			{kind = .Quads, start = 0, count = 1},
			{kind = .Sprites, start = 1, count = len(ds)},
		}
		frame := IL_Frame{spans = spans[:], path_draws = pdraws[:], quads = quads[:], sprite_draws = all_sprites[:]}

		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		marker := MTL.ClearColor{0.25, 0.5, 0.75, 1}
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tg.tex)
		att->setLoadAction(.Load)
		att->setStoreAction(.DontCare)
		att->setClearColor(marker)
		cmd := q->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}

		counts, err := il_encode_shared(&h, cmd, rpd, tg.tex, lsize, frame, true, {0.9, 0.9, 0.9, 1})
		testing.expectf(t, err == bc.want, "%s frame err: got %v want %v", bc.name, err, bc.want)
		testing.expectf(t, counts.passes == 0, "%s frame must open 0 passes, got %d", bc.name, counts.passes)
		testing.expectf(t, att->loadAction() == .Load && att->storeAction() == .DontCare && att->clearColor() == marker, "%s descriptor mutated", bc.name)

		// Verify sentinel pixels are completely untouched.
		read_img, rok := blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
		if rok {
			defer image_destroy(&read_img)
			il_images_equal(t, fmt.tprintf("sentinel %s", bc.name), sentinel, read_img)
		}
	}

	// Out-of-bounds span range rejected with 0 passes.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		bad_spans := [1]IL_Span{{kind = .Sprites, start = 0, count = 2}}
		frame := IL_Frame{spans = bad_spans[:], sprite_draws = early_sprites[:]}
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd->colorAttachments()->object(0)->setTexture(tg.tex)
		cmd := q->commandBuffer()
		counts, err := il_encode_shared(&h, cmd, rpd, tg.tex, lsize, frame, true, {0, 0, 0, 1})
		testing.expect_value(t, err, Error.Bad_Input)
		testing.expect_value(t, counts.passes, u64(0))
	}

	// If the host has a second Metal device, verify real wrong-device rejection too.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		devs := MTL.CopyAllDevices()
		if devs != nil {
			defer devs->release()
			if devs->count() > 1 {
				for i in 0 ..< devs->count() {
					other_dev := (^MTL.Device)(devs->object(i))
					if other_dev != nil && other_dev != dev {
						other_tg: IL_Target
						if il_target_init(t, other_dev, &other_tg, W, H) {
							defer il_target_destroy(&other_tg)
							testing.expect_value(t, validate_draws(p, other_tg.tex, lsize, nil), Error.Metal)
						}
						break
					}
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------------
// 2. Live encoder bracketing (rejected & invisible borrows touch nothing) +
//    poisoned incoming state + post-narrow-sprite quad & path handoffs
// ---------------------------------------------------------------------------------

@(test)
interleave_live_encoder_bracketing_and_state_poison :: proc(t: ^testing.T) {
	h: IL_Host_Gpu
	if !il_host_init(t, &h) {return}
	defer il_host_destroy(&h)

	W, H := 320, 128
	lsize := [2]f64{IL_LW, IL_LH}
	scale, _ := scale_for_target(IL_LW, IL_LH, W, H)
	scale1, _ := scale_for_target(IL_LW, IL_LH, int(IL_LW), int(IL_LH))

	fx: [IL_FX_COUNT]Fixture
	made, fok := il_fixtures_init(t, &h.gpu, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	stale: Fixture
	if !fixture_init(t, &h.gpu, &stale, "Stale", 24, {1, 0, 0, 1}, scale1) {return}
	defer fixture_destroy(&stale)

	ta, tb: IL_Target
	if !il_target_init(t, h.gpu.renderer.device, &ta, W, H) {return}
	defer il_target_destroy(&ta)
	if !il_target_init(t, h.gpu.renderer.device, &tb, W, H) {return}
	defer il_target_destroy(&tb)

	clear := MTL.ClearColor{0.1, 0.15, 0.2, 1}
	p := &h.gpu.painter
	q := h.gpu.renderer.queue
	nan := f64(0h7FF8000000000000)

	// (A) Live encoder bracketing: set a narrow scissor + quad pipeline + vertex bytes,
	// draw sentinel 1, invoke rejected and invisible `emit_draws` calls, then draw
	// sentinel 2 WITHOUT rebinding pipeline, vertex bytes, viewport, or scissor!
	// If `emit_draws` touched ANY encoder state, sentinel 2's pixels would differ!
	render_bracketed :: proc(
		t: ^testing.T,
		h: ^IL_Host_Gpu,
		tg: ^IL_Target,
		lsize: [2]f64,
		clear: MTL.ClearColor,
		run_borrows: bool,
		bad_stale: []Draw,
		bad_nan: []Draw,
		bad_self: []Draw,
		bad_overflow: []Draw,
		inv_empty_sp: []Draw,
		inv_clipped: []Draw,
	) -> (
		img: Image,
		ok: bool,
	) {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tg.tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor(clear)
		cmd := h.gpu.renderer.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		if !testing.expect(t, enc != nil) {return}

		// Set custom narrow viewport and narrow scissor + quad pipeline + 2 quad records.
		enc->setViewport(MTL.Viewport{16, 12, 240, 100, 0, 1})
		enc->setScissorRect(MTL.ScissorRect{x = 40, y = 20, width = 120, height = 60})
		enc->setRenderPipelineState(h.gpu.renderer.pipeline)
		records := [2]metal.Quad_Constants {
			{rect = {-0.9, 0.9, 0.9, -0.9}, color = {0.9, 0.2, 0.1, 0.8}},
			{rect = {-0.5, 0.7, 0.8, -0.7}, color = {0.1, 0.85, 0.25, 0.65}},
		}
		enc->setVertexBytes(([^]byte)(&records[0])[:size_of(records)], 0)
		// Sentinel draw 1 uses record 0 (instance 0).
		enc->drawPrimitives(.TriangleStrip, 0, 4, 1)

		if run_borrows {
			st: Sprite_Stats
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, nil, lsize, nil, &st), Error.Bad_Input)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, {0, IL_LH}, nil, &st), Error.Bad_Input)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, bad_stale, &st), Error.Stale_Scale)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, bad_nan, &st), Error.Bad_Input)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, bad_self, &st), Error.Bad_Input)
			// 130 valid visible draws followed by a late stale-scale entry must reject
			// without touching encoder state or emitting the first 127 draws.
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, bad_overflow, &st), Error.Stale_Scale)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, nil, &st), Error.None)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, inv_empty_sp, &st), Error.None)
			testing.expect_value(t, emit_draws(&h.gpu.painter, enc, tg.tex, lsize, inv_clipped, &st), Error.None)
			testing.expect_value(t, st.draws, u64(0))
			testing.expect_value(t, st.uploads, u64(0))
			testing.expect_value(t, st.bytes, u64(0))
		}

		// Sentinel draw 2 relies on ALL previous encoder state staying intact (viewport,
		// narrow scissor, quad pipeline, vertex buffer slot 0).
		enc->drawPrimitives(.TriangleStrip, 0, 4, 2)
		enc->endEncoding()
		return blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
	}

	self_sp := Sprite{texture = tb.tex, device = h.gpu.renderer.device, width = W, height = H, scale = scale, ready = true}
	bad_stale := [1]Draw{{sprite = &stale.sprite, baseline = {20, 30}, clip = IL_FULL_CLIP}}
	bad_nan := [1]Draw{{sprite = &fx[0].sprite, baseline = {nan, 30}, clip = IL_FULL_CLIP}}
	bad_self := [1]Draw{{sprite = &self_sp, baseline = {20, 30}, clip = IL_FULL_CLIP}}
	bad_overflow := make([dynamic]Draw, 0, 131)
	defer delete(bad_overflow)
	for i in 0 ..< 130 {
		append(&bad_overflow, Draw{
			sprite   = &fx[i % 3].sprite,
			baseline = {12.25 + f64(i * 11 % 100), 26.5 + f64(i * 7 % 25)},
			clip     = IL_FULL_CLIP,
		})
	}
	append(&bad_overflow, Draw{sprite = &stale.sprite, baseline = {20, 30}, clip = IL_FULL_CLIP})
	inv_empty := [1]Draw{{sprite = &fx[3].sprite, baseline = {20, 30}, clip = IL_FULL_CLIP}}
	inv_clip := [1]Draw{{sprite = &fx[0].sprite, baseline = {20, 30}, clip = {900, 900, 10, 10}}}

	ctrl_img, ok1 := render_bracketed(t, &h, &ta, lsize, clear, false, bad_stale[:], bad_nan[:], bad_self[:], bad_overflow[:], inv_empty[:], inv_clip[:])
	if !ok1 {return}
	defer image_destroy(&ctrl_img)
	test_img, ok2 := render_bracketed(t, &h, &tb, lsize, clear, true, bad_stale[:], bad_nan[:], bad_self[:], bad_overflow[:], inv_empty[:], inv_clip[:])
	if !ok2 {return}
	defer image_destroy(&test_img)
	il_images_equal(t, "live encoder bracketing", ctrl_img, test_img)
	// Verify sentinel actually painted inside narrow scissor and stayed clear outside.
	testing.expect(t, px(test_img, 100, 50) != px(test_img, 5, 5), "bracketed sentinel must be non-blank inside scissor")
	testing.expect_value(t, px(test_img, 5, 5), [4]int{26, 38, 51, 255})

	// (B) Poison incoming viewport, scissor and fragment texture slot 0, then call
	// `emit_draws` with a full-clip sprite positioned outside the poisoned sub-rect.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		full_sprite := [1]Draw{{sprite = &fx[0].sprite, baseline = {60, 42}, clip = IL_FULL_CLIP}}
		// Clean reference via `encode_composite` (no quads).
		rpd_a := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd_a->colorAttachments()->object(0)->setTexture(ta.tex)
		cmd_a := q->commandBuffer()
		testing.expect_value(t, encode_composite(p, cmd_a, rpd_a, lsize, nil, full_sprite[:], clear), Error.None)
		ref_img, rok := blit_and_read(t, cmd_a, ta.tex, ta.buffer, W, H, ta.stride)
		if !rok {return}
		defer image_destroy(&ref_img)

		// Poisoned live encoder -> `emit_draws`.
		rpd_b := MTL.RenderPassDescriptor.renderPassDescriptor()
		att_b := rpd_b->colorAttachments()->object(0)
		att_b->setTexture(tb.tex)
		att_b->setLoadAction(.Clear)
		att_b->setStoreAction(.Store)
		att_b->setClearColor(clear)
		cmd_b := q->commandBuffer()
		enc_b := cmd_b->renderCommandEncoderWithDescriptor(rpd_b)
		if !testing.expect(t, enc_b != nil) {return}
		enc_b->setViewport(MTL.Viewport{0, 0, 24, 24, 0, 1})
		enc_b->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = 24, height = 24})
		enc_b->setFragmentTexture(fx[2].sprite.texture, 0)
		st: Sprite_Stats
		testing.expect_value(t, emit_draws(p, enc_b, tb.tex, lsize, full_sprite[:], &st), Error.None)
		testing.expect_value(t, st.draws, u64(1))
		testing.expect_value(t, st.uploads, u64(1))
		enc_b->endEncoding()

		got_img, gok := blit_and_read(t, cmd_b, tb.tex, tb.buffer, W, H, tb.stride)
		if !gok {return}
		defer image_destroy(&got_img)
		il_images_equal(t, "poisoned viewport/scissor/texture", ref_img, got_img)
		// Confirm sprite drew ink outside the poisoned (0..24, 0..24) rect.
		ink_outside := 0
		bg := px(got_img, 0, 0)
		for y in 24 ..< H {
			for x in 24 ..< W {
				if px(got_img, x, y) != bg {ink_outside += 1}
			}
		}
		testing.expect(t, ink_outside > 20, "full-clip sprite must render outside poisoned rect")
	}

	// (C) Narrow last sprite followed by a quad outside that clip, and separately
	// followed by a path outside that clip: verifies full scissor restoration on exit!
	{
		narrow_sprite := [1]Draw{{sprite = &fx[0].sprite, baseline = {10, 32}, clip = {8, 8, 22, 28}}}
		outside_quad := [1]metal.Quad{{bounds = {100, 12, 40, 30}, clip = IL_FULL_CLIP, rgba = {1, 0, 0, 1}}}
		spans_q := [2]IL_Span{{kind = .Sprites, start = 0, count = 1}, {kind = .Quads, start = 0, count = 1}}
		frame_q := IL_Frame{spans = spans_q[:], quads = outside_quad[:], sprite_draws = narrow_sprite[:]}
		img_q, _, _, ok_q := il_render_pair(t, &h, &ta, &tb, "narrow sprite -> outside quad", lsize, frame_q, true, clear)
		if ok_q {
			defer image_destroy(&img_q)
			// Pixel inside outside_quad at (120*2, 25*2) = (240, 50) must be solid red.
			testing.expect_value(t, px(img_q, 240, 50), [4]int{255, 0, 0, 255})
		}

		ptarget := paths.Target{logical = lsize, pixels = {W, H}}
		outside_path_prep: paths.Prepared
		if !il_prepare_rect_path(t, &h.path_painter, ptarget, 100, 12, 40, 30, 0, &outside_path_prep) {return}
		defer paths.prepared_destroy(&outside_path_prep)
		outside_path := [1]paths.Draw{{prepared = &outside_path_prep, clip = IL_FULL_CLIP, color = {0, 1, 0, 1}}}
		spans_p := [2]IL_Span{{kind = .Sprites, start = 0, count = 1}, {kind = .Paths, start = 0, count = 1}}
		frame_p := IL_Frame{spans = spans_p[:], path_draws = outside_path[:], sprite_draws = narrow_sprite[:]}
		img_p, _, _, ok_p := il_render_pair(t, &h, &ta, &tb, "narrow sprite -> outside path", lsize, frame_p, true, clear)
		if ok_p {
			defer image_destroy(&img_p)
			// Pixel inside outside_path at (240, 50) must be solid green.
			testing.expect_value(t, px(img_p, 240, 50), [4]int{0, 255, 0, 255})
		}
	}
}

// ---------------------------------------------------------------------------------
// 3. Zero Odin allocations (both context allocators) around warmed validation & emission
// ---------------------------------------------------------------------------------

@(test)
interleave_zero_allocations :: proc(t: ^testing.T) {
	h: IL_Host_Gpu
	if !il_host_init(t, &h) {return}
	defer il_host_destroy(&h)

	W, H := 320, 128
	lsize := [2]f64{IL_LW, IL_LH}
	scale, _ := scale_for_target(IL_LW, IL_LH, W, H)
	scale1, _ := scale_for_target(IL_LW, IL_LH, int(IL_LW), int(IL_LH))

	fx: [IL_FX_COUNT]Fixture
	made, fok := il_fixtures_init(t, &h.gpu, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	stale: Fixture
	if !fixture_init(t, &h.gpu, &stale, "Stale", 24, {1, 0, 0, 1}, scale1) {return}
	defer fixture_destroy(&stale)

	tg: IL_Target
	if !il_target_init(t, h.gpu.renderer.device, &tg, W, H) {return}
	defer il_target_destroy(&tg)

	// Build 257 visible draws (overflow > 2*127) with invisible holes.
	overflow := make([dynamic]Draw, 0, 290)
	defer delete(overflow)
	for i in 0 ..< 257 {
		if i % 16 == 8 {
			append(&overflow, Draw{sprite = &fx[3].sprite, baseline = {10, 20}, clip = IL_FULL_CLIP})
		}
		append(&overflow, Draw{
			sprite   = &fx[i % 3].sprite,
			baseline = {12.25 + f64(i * 13 % 100), 24.5 + f64(i * 7 % 26)},
			clip     = i % 5 == 2 ? metal.Rect{8, 6, 110, 48} : IL_FULL_CLIP,
		})
	}
	bad := [1]Draw{{sprite = &stale.sprite, baseline = {10, 20}, clip = IL_FULL_CLIP}}
	invisible := [1]Draw{{sprite = &fx[0].sprite, baseline = {10, 20}, clip = {900, 900, 10, 10}}}

	p := &h.gpu.painter
	q := h.gpu.renderer.queue
	clear := MTL.ClearColor{0.1, 0.2, 0.3, 1}

	// Warmup outside counting.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tg.tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor(clear)
		cmd := q->commandBuffer()
		_ = validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true, clear)
		_ = validate_draws(p, tg.tex, lsize, overflow[:])
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		_ = emit_draws(p, enc, tg.tex, lsize, overflow[:])
		enc->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
	}

	// Measured zero-allocation check on both allocators (valid, empty, invisible, overflow, errors).
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tg.tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor(clear)
		cmd := q->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}

		c := IL_Counting{backing = context.allocator}
		st: Sprite_Stats
		e_rpd, e_val0, e_val1, e_val_err: Error
		e_em0, e_em_inv, e_em_norm, e_em_ov, e_em_err: Error
		{
			context.allocator = runtime.Allocator{procedure = il_counting_proc, data = &c}
			context.temp_allocator = context.allocator
			e_rpd = validate_pass_descriptor(p, cmd, rpd, tg.tex, lsize, true, clear)
			e_val0 = validate_draws(p, tg.tex, lsize, nil)
			e_val1 = validate_draws(p, tg.tex, lsize, overflow[:])
			e_val_err = validate_draws(p, tg.tex, lsize, bad[:])
		}
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		if !testing.expect(t, enc != nil) {return}
		{
			context.allocator = runtime.Allocator{procedure = il_counting_proc, data = &c}
			context.temp_allocator = context.allocator
			e_em0 = emit_draws(p, enc, tg.tex, lsize, nil, &st)
			e_em_inv = emit_draws(p, enc, tg.tex, lsize, invisible[:], &st)
			e_em_norm = emit_draws(p, enc, tg.tex, lsize, overflow[:12], &st)
			e_em_ov = emit_draws(p, enc, tg.tex, lsize, overflow[:], &st)
			e_em_err = emit_draws(p, enc, tg.tex, lsize, bad[:], &st)
		}
		enc->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()

		testing.expect_value(t, e_rpd, Error.None)
		testing.expect_value(t, e_val0, Error.None)
		testing.expect_value(t, e_val1, Error.None)
		testing.expect_value(t, e_val_err, Error.Stale_Scale)
		testing.expect_value(t, e_em0, Error.None)
		testing.expect_value(t, e_em_inv, Error.None)
		testing.expect_value(t, e_em_norm, Error.None)
		testing.expect_value(t, e_em_ov, Error.None)
		testing.expect_value(t, e_em_err, Error.Stale_Scale)
		testing.expectf(t, c.calls == 0, "expected 0 Odin allocations across validate/emit, got %d", c.calls)
	}
}

// ---------------------------------------------------------------------------------
// 4. Metal readback parity vs split multi-pass: 1x, 2x, nonuniform fractional scale,
//    alternating cycles, reversed overlap, overlays, sprite-only, empty & edge clips
// ---------------------------------------------------------------------------------

@(test)
interleave_readback_parity_and_order :: proc(t: ^testing.T) {
	h: IL_Host_Gpu
	if !il_host_init(t, &h) {return}
	defer il_host_destroy(&h)

	Scale_Case :: struct {
		name: string,
		w, h: int,
	}
	scales := [?]Scale_Case {
		{"1x", int(IL_LW), int(IL_LH)},
		{"2x", int(IL_LW) * 2, int(IL_LH) * 2},
		{"nonuniform 1.25x1.5", 200, 96},
	}

	lsize := [2]f64{IL_LW, IL_LH}
	clear_opaque := MTL.ClearColor{0.18, 0.24, 0.34, 1}
	clear_trans := MTL.ClearColor{0, 0, 0, 0}

	for sc in scales {
		scale, sok := scale_for_target(IL_LW, IL_LH, sc.w, sc.h)
		if !testing.expect(t, sok) {return}

		fx: [IL_FX_COUNT]Fixture
		made, fok := il_fixtures_init(t, &h.gpu, &fx, scale)
		defer for i in 0 ..< made {fixture_destroy(&fx[i])}
		if !fok {return}

		ta, tb: IL_Target
		if !il_target_init(t, h.gpu.renderer.device, &ta, sc.w, sc.h) {return}
		defer il_target_destroy(&ta)
		if !il_target_init(t, h.gpu.renderer.device, &tb, sc.w, sc.h) {return}
		defer il_target_destroy(&tb)

		ptarget := paths.Target{logical = lsize, pixels = {sc.w, sc.h}}
		p_fill, p_stroke, p_tri: paths.Prepared
		if !il_prepare_rect_path(t, &h.path_painter, ptarget, 16, 10, 62, 34, 0, &p_fill) {return}
		defer paths.prepared_destroy(&p_fill)
		if !il_prepare_rect_path(t, &h.path_painter, ptarget, 34, 16, 70, 32, 3.5, &p_stroke) {return}
		defer paths.prepared_destroy(&p_stroke)
		if !il_prepare_triangle_path(t, &h.path_painter, ptarget, {24, 8}, {110, 26}, {46, 56}, &p_tri) {return}
		defer paths.prepared_destroy(&p_tri)

		path_draws := [?]paths.Draw {
			{prepared = &p_fill, clip = IL_FULL_CLIP, color = {0.85, 0.25, 0.15, 0.55}},
			{prepared = &p_stroke, clip = {20, 8, 95, 48}, color = {0.15, 0.75, 0.85, 0.7}},
			{prepared = &p_tri, clip = IL_FULL_CLIP, color = {0.9, 0.75, 0.1, 0.5}},
		}
		nan := f64(0h7FF8000000000000)
		quads := [?]metal.Quad {
			{bounds = {22, 14, 58, 30}, clip = IL_FULL_CLIP, rgba = {0.2, 0.4, 0.9, 0.45}},
			// Malformed/skipped quad interleaved inside valid span.
			{bounds = {0, 0, nan, 10}, clip = IL_FULL_CLIP, rgba = {1, 0, 0, 1}},
			{bounds = {38, 18, 66, 28}, clip = {30, 10, 90, 44}, rgba = {0.9, 0.2, 0.6, 0.5}},
			{bounds = {120, 40, 28, 18}, clip = IL_FULL_CLIP, rgba = {0.2, 0.8, 0.4, 1}},
		}
		// Overlapping sprites: alternating & repeated textures, narrow then full clip,
		// negative origins, fractional edges and both sides of half-pixel ties.
		s0, s1, s2, se := &fx[0].sprite, &fx[1].sprite, &fx[2].sprite, &fx[3].sprite
		sprites := [?]Draw {
			// Span A: alternating textures + narrow then full clip
			{sprite = s0, baseline = {20.49, 32.51}, clip = {18.25, 12.75, 44.5, 28.25}},
			{sprite = s1, baseline = {24.5, 34.5}, clip = IL_FULL_CLIP},
			// Span B: repeated texture + negative origin + half-pixel tie both sides
			{sprite = s2, baseline = {-6.5, 14.25}, clip = IL_FULL_CLIP},
			{sprite = s2, baseline = {32.24, 36.26}, clip = {28.5, 14.5, 48.25, 30.5}},
			// Span C: overlapping translucent over paths/quads
			{sprite = s0, baseline = {30.5, 34.5}, clip = IL_FULL_CLIP},
			{sprite = s1, baseline = {36.75, 38.25}, clip = {32, 16, 54, 34}},
			// Span D: empty sprite + fully clipped sprite (inert span)
			{sprite = se, baseline = {20, 20}, clip = IL_FULL_CLIP},
			{sprite = s0, baseline = {20, 20}, clip = {900, 900, 10, 10}},
			// Span E: terminal visible sprite after inert span
			{sprite = s2, baseline = {42.25, 40.75}, clip = IL_FULL_CLIP},
		}

		// 1. Repeated alternating cycle: path -> sprite -> quad -> sprite -> path -> sprite -> quad -> sprite -> path -> quad
		//    4 visible sprite spans each between nonempty host runs => split passes = 2*4 + 1 = 9 vs shared = 1.
		cycle_spans := [?]IL_Span {
			{kind = .Paths, start = 0, count = 1},
			{kind = .Sprites, start = 0, count = 2},
			{kind = .Quads, start = 0, count = 2},
			{kind = .Sprites, start = 2, count = 2},
			{kind = .Paths, start = 1, count = 1},
			{kind = .Sprites, start = 4, count = 2},
			{kind = .Quads, start = 2, count = 1},
			{kind = .Sprites, start = 8, count = 1},
			{kind = .Paths, start = 2, count = 1},
			{kind = .Quads, start = 3, count = 1},
		}
		fwd_frame := IL_Frame{spans = cycle_spans[:], path_draws = path_draws[:], quads = quads[:], sprite_draws = sprites[:]}

		for clear, ci in ([2]MTL.ClearColor{clear_opaque, clear_trans}) {
			cname := fmt.tprintf("%s alternating cycle clear=%d", sc.name, ci)
			fwd_img, split_c, shared_c, ok := il_render_pair(t, &h, &ta, &tb, cname, lsize, fwd_frame, true, clear)
			if !ok {return}
			defer image_destroy(&fwd_img)

			testing.expectf(t, split_c.passes == 9, "%s expected 9 split passes (2*4+1), got %d", cname, split_c.passes)
			testing.expectf(t, shared_c.passes == 1, "%s expected 1 shared pass, got %d", cname, shared_c.passes)
			testing.expectf(t, shared_c.sprite_stats.draws == 7, "%s expected 7 visible sprite draws, got %d", cname, shared_c.sprite_stats.draws)
			testing.expectf(t, shared_c.sprite_stats.uploads == 4, "%s expected 4 sprite uploads, got %d", cname, shared_c.sprite_stats.uploads)

			// Verify known untouched clear pixel (0, 0) and covered solid quad pixel.
			want_bg := [4]int{
				int(math.round(clear.red * 255)),
				int(math.round(clear.green * 255)),
				int(math.round(clear.blue * 255)),
				int(math.round(clear.alpha * 255)),
			}
			// Corner (sc.w - 1, 0) is untouched by any geometry.
			testing.expect_value(t, px(fwd_img, sc.w - 1, 0), want_bg)
			// Inside solid green quad {120, 40, 28, 18}.
			qx := int(math.floor(134.0 * scale.x))
			qy := int(math.floor(49.0 * scale.y))
			testing.expect_value(t, px(fwd_img, qx, qy), [4]int{51, 204, 102, 255})

			if ci == 0 {
				// Reversed span order must change overlapping translucent pixels and still match split!
				rev_spans := make([]IL_Span, len(cycle_spans))
				defer delete(rev_spans)
				for v, i in cycle_spans {
					rev_spans[len(cycle_spans) - 1 - i] = v
				}
				rev_frame := IL_Frame{spans = rev_spans, path_draws = path_draws[:], quads = quads[:], sprite_draws = sprites[:]}
				rev_img, _, rev_shared_c, rok := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s reversed cycle", sc.name), lsize, rev_frame, true, clear)
				if !rok {return}
				defer image_destroy(&rev_img)
				testing.expect_value(t, rev_shared_c.passes, u64(1))
				testing.expectf(t, il_images_differ(fwd_img, rev_img), "%s: reversed overlapping spans must differ", sc.name)
			}
		}

		// 2. Empty spans, fully clipped span, and empty-sprite span interspersed.
		inert_spans := [?]IL_Span {
			{kind = .Paths, start = 0, count = 0},
			{kind = .Sprites, start = 0, count = 0},
			{kind = .Quads, start = 0, count = 0},
			{kind = .Sprites, start = 6, count = 2}, // empty sprite + offscreen clipped sprite
			{kind = .Paths, start = 0, count = 1},
			{kind = .Sprites, start = 6, count = 2},
			{kind = .Sprites, start = 0, count = 2},
			{kind = .Sprites, start = 0, count = 0},
		}
		inert_frame := IL_Frame{spans = inert_spans[:], path_draws = path_draws[:], quads = quads[:], sprite_draws = sprites[:]}
		inert_img, _, inert_sc, iok := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s inert spans", sc.name), lsize, inert_frame, true, clear_opaque)
		if iok {
			defer image_destroy(&inert_img)
			testing.expect_value(t, inert_sc.passes, u64(1))
			testing.expect_value(t, inert_sc.sprite_stats.draws, u64(2))
			testing.expect_value(t, inert_sc.sprite_stats.uploads, u64(1))
		}

		// 3. Sprite-only (multiple spans & single span).
		so_spans := [?]IL_Span {
			{kind = .Sprites, start = 0, count = 2},
			{kind = .Sprites, start = 4, count = 2},
		}
		so_frame := IL_Frame{spans = so_spans[:], sprite_draws = sprites[:]}
		so_img, so_split_c, so_shared_c, sook := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s sprite-only", sc.name), lsize, so_frame, true, clear_opaque)
		if sook {
			defer image_destroy(&so_img)
			testing.expect_value(t, so_split_c.passes, u64(3)) // initial clear + 2 text.encode
			testing.expect_value(t, so_shared_c.passes, u64(1))
			testing.expect_value(t, so_shared_c.sprite_stats.draws, u64(4))
		}

		// 4. Empty frame with clear_pass = true clears stale targets (1 pass on both).
		empty_frame := IL_Frame{}
		e_img, e_split_c, e_shared_c, eok := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s empty clear", sc.name), lsize, empty_frame, true, {0.4, 0.2, 0.8, 1})
		if eok {
			defer image_destroy(&e_img)
			testing.expect_value(t, e_split_c.passes, u64(1))
			testing.expect_value(t, e_shared_c.passes, u64(1))
			testing.expect_value(t, px(e_img, 0, 0), [4]int{102, 51, 204, 255})
			testing.expect_value(t, px(e_img, sc.w / 2, sc.h / 2), [4]int{102, 51, 204, 255})
		}

		// 5. Overlay mode (clear_pass = false): seed both targets identically, then overlay
		//    (a) empty overlay => 0 passes on both routes, sentinel untouched;
		//    (b) interleaved overlay => 1 shared pass vs split, matches byte-for-byte.
		seed_a, sa_ok := il_seed_target(t, &h, &ta, lsize)
		if !sa_ok {return}
		defer image_destroy(&seed_a)
		seed_b, sb_ok := il_seed_target(t, &h, &tb, lsize)
		if !sb_ok {return}
		defer image_destroy(&seed_b)

		ov0_img, ov0_split_c, ov0_shared_c, ov0_ok := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s empty overlay", sc.name), lsize, empty_frame, false, {})
		if ov0_ok {
			defer image_destroy(&ov0_img)
			testing.expect_value(t, ov0_split_c.passes, u64(0))
			testing.expect_value(t, ov0_shared_c.passes, u64(0))
			il_images_equal(t, fmt.tprintf("%s empty overlay preserves seed", sc.name), seed_a, ov0_img)
		}

		ov_img, _, ov_shared_c, ov_ok := il_render_pair(t, &h, &ta, &tb, fmt.tprintf("%s interleaved overlay", sc.name), lsize, fwd_frame, false, {})
		if ov_ok {
			defer image_destroy(&ov_img)
			testing.expect_value(t, ov_shared_c.passes, u64(1))
			testing.expectf(t, il_images_differ(seed_a, ov_img), "%s overlay must modify pixels", sc.name)
			// Corner (sc.w - 1, 0) untouched by overlay retains seeded green quadrant.
			testing.expect_value(t, px(ov_img, sc.w - 1, 0), px(seed_a, sc.w - 1, 0))
		}
	}
}

// ---------------------------------------------------------------------------------
// 5. Batch capacity boundaries (126, 127, 128, 254, 255) with invisible holes
// ---------------------------------------------------------------------------------

@(test)
interleave_batch_boundaries_and_overflow :: proc(t: ^testing.T) {
	h: IL_Host_Gpu
	if !il_host_init(t, &h) {return}
	defer il_host_destroy(&h)

	lsize := [2]f64{IL_LW, IL_LH}
	clear := MTL.ClearColor{0.15, 0.25, 0.35, 1}

	for factor in 1 ..= 2 {
		W, H := int(IL_LW) * factor, int(IL_LH) * factor
		scale, _ := scale_for_target(IL_LW, IL_LH, W, H)

		fx: [IL_FX_COUNT]Fixture
		made, fok := il_fixtures_init(t, &h.gpu, &fx, scale)
		defer for i in 0 ..< made {fixture_destroy(&fx[i])}
		if !fok {return}

		ta, tb: IL_Target
		if !il_target_init(t, h.gpu.renderer.device, &ta, W, H) {return}
		defer il_target_destroy(&ta)
		if !il_target_init(t, h.gpu.renderer.device, &tb, W, H) {return}
		defer il_target_destroy(&tb)

		ptarget := paths.Target{logical = lsize, pixels = {W, H}}
		p_bg: paths.Prepared
		if !il_prepare_rect_path(t, &h.path_painter, ptarget, 8, 8, 140, 48, 0, &p_bg) {return}
		defer paths.prepared_destroy(&p_bg)
		pdraws := [1]paths.Draw{{prepared = &p_bg, clip = IL_FULL_CLIP, color = {0.2, 0.3, 0.7, 0.35}}}
		quads := [1]metal.Quad{{bounds = {40, 14, 90, 36}, clip = IL_FULL_CLIP, rgba = {0.8, 0.5, 0.1, 0.35}}}

		counts := [?]int{126, 127, 128, 254, 255}
		clips := [3]metal.Rect{IL_FULL_CLIP, {10, 6, 120, 48}, {24, 12, 90, 36}}

		for n in counts {
			ds := make([dynamic]Draw, 0, n + 40)
			defer delete(ds)
			for v in 0 ..< n {
				// Inject invisible holes (empty sprite + clipped-out sprite) around batch boundaries.
				if v == 0 || v == 125 || v == 126 || v == 127 || v == 253 || v == 254 || v % 19 == 7 {
					append(&ds, Draw{sprite = &fx[3].sprite, baseline = {20, 30}, clip = IL_FULL_CLIP})
				}
				if v == 126 || v == 127 || v == 254 || v % 23 == 11 {
					append(&ds, Draw{sprite = &fx[0].sprite, baseline = {20, 30}, clip = {900, 900, 10, 10}})
				}
				// Include repeated texture & scissor transitions across the 127/128 boundary.
				fi := v % 3
				if v >= 125 && v <= 129 {fi = 1}
				ci := 0
				if v == 126 || v == 128 || v % 7 == 3 {
					ci = 1
				} else if v == 127 || v == 254 {
					ci = 2
				}
				append(&ds, Draw{
					sprite   = &fx[fi].sprite,
					baseline = {12.25 + f64(v * 17 % 100), 22.5 + f64(v * 13 % 28)},
					clip     = clips[ci],
				})
			}
			// Trailing invisible holes.
			append(&ds, Draw{sprite = &fx[3].sprite, baseline = {10, 20}, clip = IL_FULL_CLIP})
			append(&ds, Draw{sprite = &fx[2].sprite, baseline = {10, 20}, clip = {900, 900, 10, 10}})

			// Verify exact visible count.
			vis := 0
			for d in ds {
				_, ok, err := plan_draw(d, IL_LW, IL_LH, W, H, scale)
				testing.expect_value(t, err, Error.None)
				if ok {vis += 1}
			}
			testing.expectf(t, vis == n, "%dx n=%d: expected %d visible, got %d", factor, n, n, vis)

			// Interleave: path -> full boundary sprite span -> quad -> 1 narrow sprite -> quad.
			append(&ds, Draw{sprite = &fx[0].sprite, baseline = {18, 34}, clip = {14, 10, 50, 30}})
			spans := [?]IL_Span {
				{kind = .Paths, start = 0, count = 1},
				{kind = .Sprites, start = 0, count = len(ds) - 1},
				{kind = .Quads, start = 0, count = 1},
				{kind = .Sprites, start = len(ds) - 1, count = 1},
			}
			frame := IL_Frame{spans = spans[:], path_draws = pdraws[:], quads = quads[:], sprite_draws = ds[:]}
			name := fmt.tprintf("interleave boundary %dx vis=%d", factor, n)
			img, split_c, shared_c, ok := il_render_pair(t, &h, &ta, &tb, name, lsize, frame, true, clear)
			if ok {
				defer image_destroy(&img)
				want_uploads := u64((n + SPRITE_BATCH_CAP - 1) / SPRITE_BATCH_CAP) + 1
				want_draws := u64(n + 1)
				testing.expect_value(t, split_c.passes, u64(4)) // clear+path, text.encode, load+quad, text.encode (no trailing resume!)
				testing.expect_value(t, shared_c.passes, u64(1))
				testing.expectf(t, shared_c.sprite_stats.draws == want_draws, "%s draws: got %d want %d", name, shared_c.sprite_stats.draws, want_draws)
				testing.expectf(t, shared_c.sprite_stats.uploads == want_uploads, "%s uploads: got %d want %d", name, shared_c.sprite_stats.uploads, want_uploads)
				testing.expectf(t, shared_c.sprite_stats.bytes == want_draws * size_of(Sprite_Constants), "%s bytes mismatch", name)
			}
		}
	}
}
