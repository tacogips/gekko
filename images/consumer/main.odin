#+build darwin
package main

// External consumer of package images. Only the public API is used. It renders into real
// offscreen BGRA8Unorm Metal targets, reads every pixel back and compares the whole frame
// with an independent CPU oracle (pixel-center membership, normalized bilinear sampling
// with texel coordinate uv * size - 0.5 and clamped neighbors, UNorm blend rounding per
// store). Only this harness blits, commits, waits and reads back.
//
//   consumer [--only=case] [--list] [--seed=N]
//
// Every case prints `CASE name PASS|FAIL`; every failed expectation prints
// `FAIL name: message`. The exit status is nonzero on any failure, zero cases or a leak.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"
import images ".."
import metal "../../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// ---------------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------------

Suite :: struct {
	current:  string,
	failed:   bool,
	seed:     u64,
	expected: int, // expectation count for the current case
}

suite: Suite
rd: metal.Renderer
painter: images.Painter

Rgba :: [4]u8

check :: proc(ok: bool, format: string, args: ..any) -> bool {
	suite.expected += 1
	if !ok {
		suite.failed = true
		fmt.printfln("FAIL %s: %s", suite.current, fmt.tprintf(format, ..args))
	}
	return ok
}

Case :: struct {
	name: string,
	run:  proc(),
}

cases := [?]Case {
	{"padded_upload_readback", case_padded_upload},
	{"upload_exact_tail", case_upload_exact_tail},
	{"scaling_clipping_uv", case_scaling_clipping_uv},
	{"reference_page", case_reference_page},
	{"alpha_modes", case_alpha_modes},
	{"order_interleave", case_order_interleave},
	{"stats_declared", case_stats},
	{"invalid_inputs", case_invalid_inputs},
	{"noop_bracketing", case_noop_bracketing},
	{"repeated_frames", case_repeated_frames},
	{"outstanding_abandon_cleanup", case_outstanding_abandon},
	{"worker_pool_free", case_worker},
	{"create_destroy_cycles", case_cycles},
	{"zero_allocation", case_zero_alloc},
	{"device_mismatch", case_device_mismatch},
	{"pixel_center_ties", case_pixel_center_ties},
	{"transparent_edges", case_transparent_edges},
	{"order_alpha_overlap", case_order_alpha},
	{"random_draws", case_random_draws},
}

// ---------------------------------------------------------------------------------
// Frames, passes and readback
// ---------------------------------------------------------------------------------

Frame :: struct {
	w, h: int,
	px:   []Rgba, // RGBA order, row major, no padding
}

frame_destroy :: proc(f: ^Frame) {
	delete(f.px)
	f^ = {}
}

Pass :: struct {
	w, h:   int,
	stride: int,
	target: ^MTL.Texture,
	cmd:    ^MTL.CommandBuffer,
	enc:    ^MTL.RenderCommandEncoder,
	buffer: ^MTL.Buffer,
}

align_up :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

// Creates an offscreen BGRA8Unorm target cleared to `sentinel` and opens one pass. The
// caller owns an autorelease pool around the whole use.
pass_begin :: proc(w, h: int, sentinel: Rgba) -> (p: Pass, ok: bool) {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := rd.device->newTextureWithDescriptor(td)
	if !check(tex != nil, "target allocation %dx%d", w, h) {
		return {}, false
	}
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := rpd->colorAttachments()->object(0)
	att->setTexture(tex)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(
		MTL.ClearColor{f64(sentinel[0]) / 255, f64(sentinel[1]) / 255, f64(sentinel[2]) / 255, f64(sentinel[3]) / 255},
	)
	cmd := rd.queue->commandBuffer()
	enc: ^MTL.RenderCommandEncoder
	if cmd != nil {
		enc = cmd->renderCommandEncoderWithDescriptor(rpd)
	}
	if !check(cmd != nil && enc != nil, "command buffer and encoder") {
		tex->release()
		return {}, false
	}
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	return Pass{w = w, h = h, stride = align_up(4 * w, 256), target = tex, cmd = cmd, enc = enc}, true
}

// Ends the pass, blits to a shared buffer and commits without waiting.
pass_submit :: proc(p: ^Pass) -> bool {
	p.enc->endEncoding()
	p.enc = nil
	p.buffer = rd.device->newBufferWithLength(NS.UInteger(p.stride * p.h), MTL.ResourceOptions{})
	if !check(p.buffer != nil, "readback buffer") {
		return false
	}
	blit := p.cmd->blitCommandEncoder()
	if !check(blit != nil, "blit encoder") {
		return false
	}
	blit->copyFromTexture(
		p.target,
		0,
		0,
		MTL.Origin{0, 0, 0},
		MTL.Size{NS.UInteger(p.w), NS.UInteger(p.h), 1},
		p.buffer,
		0,
		NS.UInteger(p.stride),
		NS.UInteger(p.stride * p.h),
	)
	blit->endEncoding()
	p.cmd->commit()
	return true
}

// Waits, requires Completed, decodes BGRA to RGBA and releases the pass resources.
pass_collect :: proc(p: ^Pass) -> (f: Frame, ok: bool) {
	p.cmd->waitUntilCompleted()
	status := p.cmd->status()
	done := check(status == .Completed, "command status %v", status)
	if done {
		bytes := ([^]byte)(p.buffer->contents())[:p.stride * p.h]
		f = Frame {
			w  = p.w,
			h  = p.h,
			px = make([]Rgba, p.w * p.h),
		}
		for y in 0 ..< p.h {
			for x in 0 ..< p.w {
				o := y * p.stride + 4 * x
				f.px[y * p.w + x] = {bytes[o + 2], bytes[o + 1], bytes[o + 0], bytes[o + 3]}
			}
		}
	}
	p.buffer->release()
	p.target->release()
	p^ = {}
	return f, done
}

// Ends the pass and drops everything without committing (abandonment).
pass_abandon :: proc(p: ^Pass) {
	if p.enc != nil {
		p.enc->endEncoding()
	}
	p.target->release()
	p^ = {}
}

// ---------------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------------

Image :: struct {
	w, h: int,
	px:   []u8, // tight RGBA
	tex:  ^MTL.Texture, // +1, owned
}

image_make :: proc(w, h: int, pattern: proc(x, y, w, h: int) -> Rgba) -> Image {
	img := Image {
		w  = w,
		h  = h,
		px = make([]u8, 4 * w * h),
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			c := pattern(x, y, w, h)
			o := 4 * (y * w + x)
			img.px[o], img.px[o + 1], img.px[o + 2], img.px[o + 3] = c[0], c[1], c[2], c[3]
		}
	}
	return img
}

image_upload :: proc(img: ^Image) -> bool {
	tex, e := images.upload_rgba8(rd.device, img.w, img.h, 4 * img.w, img.px)
	if !check(e == .None && tex != nil, "upload %dx%d: %v", img.w, img.h, e) {
		return false
	}
	img.tex = tex
	return true
}

image_free :: proc(img: ^Image) {
	if img.tex != nil {
		img.tex->release()
	}
	delete(img.px)
	img^ = {}
}

pattern_asymmetric :: proc(x, y, w, h: int) -> Rgba {
	return {u8(30 + 40 * x), u8(20 + 55 * y), u8((x * 7 + y * 13) * 17 % 256), 255}
}

pattern_page :: proc(x, y, w, h: int) -> Rgba {
	if x >= w / 2 - 5 && x < w / 2 + 5 && y >= h / 2 - 5 && y < h / 2 + 5 {
		return {255, 255, 255, 255}
	}
	left := x < w / 2
	top := y < h / 2
	if top && left {return {220, 30, 30, 255}}
	if top {return {30, 200, 40, 255}}
	if left {return {40, 60, 230, 255}}
	return {240, 220, 40, 255}
}

pattern_alpha_straight :: proc(x, y, w, h: int) -> Rgba {
	rows := [2][4]Rgba {
		{{255, 0, 0, 0}, {0, 0, 255, 255}, {0, 255, 0, 128}, {255, 255, 255, 64}},
		{{10, 200, 30, 255}, {255, 0, 0, 0}, {0, 0, 255, 0}, {200, 100, 50, 200}},
	}
	return rows[y][x]
}

pattern_alpha_premultiplied :: proc(x, y, w, h: int) -> Rgba {
	c := pattern_alpha_straight(x, y, w, h)
	a := int(c[3])
	return {u8((int(c[0]) * a + 127) / 255), u8((int(c[1]) * a + 127) / 255), u8((int(c[2]) * a + 127) / 255), c[3]}
}

pattern_half :: proc(x, y, w, h: int) -> Rgba {
	return {u8(60 + 120 * (x % 2)), u8(200 - 100 * (y % 2)), u8(40 + 50 * ((x + y) % 3)), 128}
}

pattern_gradient :: proc(x, y, w, h: int) -> Rgba {
	return {u8(x * 255 / max(w - 1, 1)), u8(y * 255 / max(h - 1, 1)), u8((x * 3 + y * 5) % 256), 255}
}

// ---------------------------------------------------------------------------------
// Independent CPU oracle
// ---------------------------------------------------------------------------------

Op :: struct {
	is_images: bool,
	quad:      metal.Quad,
	draws:     []images.Draw,
	srcs:      []^Image, // parallel to draws
}

texel :: proc(img: ^Image, x, y: int) -> [4]f64 {
	cx := clamp(x, 0, img.w - 1)
	cy := clamp(y, 0, img.h - 1)
	o := 4 * (cy * img.w + cx)
	return {f64(img.px[o]) / 255, f64(img.px[o + 1]) / 255, f64(img.px[o + 2]) / 255, f64(img.px[o + 3]) / 255}
}

// Normalized coordinates, linear filter, clamp to edge, no mip.
sample :: proc(img: ^Image, u, v: f64) -> [4]f64 {
	fx := u * f64(img.w) - 0.5
	fy := v * f64(img.h) - 0.5
	x0 := int(math.floor(fx))
	y0 := int(math.floor(fy))
	ax := fx - f64(x0)
	ay := fy - f64(y0)
	t00 := texel(img, x0, y0)
	t10 := texel(img, x0 + 1, y0)
	t01 := texel(img, x0, y0 + 1)
	t11 := texel(img, x0 + 1, y0 + 1)
	out: [4]f64
	for i in 0 ..< 4 {
		top := t00[i] * (1 - ax) + t10[i] * ax
		bottom := t01[i] * (1 - ax) + t11[i] * ax
		out[i] = top * (1 - ay) + bottom * ay
	}
	return out
}

to_byte :: proc(v: f64) -> u8 {
	return u8(clamp(math.floor(v * 255 + 0.5), 0, 255))
}

// RGB = S.rgb * F + D.rgb * (1 - S.a), A = S.a + D.a * (1 - S.a), F = S.a (straight) or
// 1 (premultiplied). Never divides by the resulting alpha.
blend :: proc(d: Rgba, s: [4]f64, premultiplied: bool) -> Rgba {
	f := 1.0 if premultiplied else s[3]
	dn := [4]f64{f64(d[0]) / 255, f64(d[1]) / 255, f64(d[2]) / 255, f64(d[3]) / 255}
	return {
		to_byte(s[0] * f + dn[0] * (1 - s[3])),
		to_byte(s[1] * f + dn[1] * (1 - s[3])),
		to_byte(s[2] * f + dn[2] * (1 - s[3])),
		to_byte(s[3] + dn[3] * (1 - s[3])),
	}
}

// Pixel-center membership of the intersection of bounds, clip and the logical extent.
// Returns the half-open logical intervals per axis, ok=false when empty.
intersect :: proc(bounds, clip: metal.Rect, logical: [2]f64) -> (lo, hi: [2]f64, ok: bool) {
	lo = {max(bounds.x, clip.x, 0), max(bounds.y, clip.y, 0)}
	hi = {
		min(bounds.x + bounds.width, clip.x + clip.width, logical.x),
		min(bounds.y + bounds.height, clip.y + clip.height, logical.y),
	}
	return lo, hi, lo.x < hi.x && lo.y < hi.y
}

model_ops :: proc(ops: []Op, w, h: int, logical: [2]f64, sentinel: Rgba) -> (px: []Rgba, touched: []bool) {
	px = make([]Rgba, w * h)
	touched = make([]bool, w * h)
	for i in 0 ..< len(px) {
		px[i] = sentinel
	}
	for op in ops {
		if !op.is_images {
			lo, hi, ok := intersect(op.quad.bounds, op.quad.clip, logical)
			if !ok || op.quad.rgba[3] == 0 {
				continue
			}
			s := [4]f64{f64(op.quad.rgba[0]), f64(op.quad.rgba[1]), f64(op.quad.rgba[2]), f64(op.quad.rgba[3])}
			for y in 0 ..< h {
				cy := (f64(y) + 0.5) / f64(h) * logical.y
				for x in 0 ..< w {
					cx := (f64(x) + 0.5) / f64(w) * logical.x
					if cx >= lo.x && cx < hi.x && cy >= lo.y && cy < hi.y {
						px[y * w + x] = blend(px[y * w + x], s, false)
						touched[y * w + x] = true
					}
				}
			}
			continue
		}
		for d, di in op.draws {
			if d.clip.width == 0 || d.clip.height == 0 {
				continue
			}
			lo, hi, ok := intersect(d.bounds, d.clip, logical)
			if !ok {
				continue
			}
			sx := f64(w) / logical.x
			sy := f64(h) / logical.y
			ox := d.bounds.x * sx
			oy := d.bounds.y * sy
			ew := d.bounds.width * sx
			eh := d.bounds.height * sy
			for y in 0 ..< h {
				cy := (f64(y) + 0.5) / f64(h) * logical.y
				if !(cy >= lo.y && cy < hi.y) {continue}
				for x in 0 ..< w {
					cx := (f64(x) + 0.5) / f64(w) * logical.x
					if !(cx >= lo.x && cx < hi.x) {continue}
					u := (f64(x) + 0.5 - ox) / ew
					v := (f64(y) + 0.5 - oy) / eh
					s := sample(op.srcs[di], u, v)
					px[y * w + x] = blend(px[y * w + x], s, d.alpha == .Premultiplied)
					touched[y * w + x] = true
				}
			}
		}
	}
	return px, touched
}

near :: proc(a, b: Rgba, tol: int) -> bool {
	for i in 0 ..< 4 {
		d := int(a[i]) - int(b[i])
		if d < -tol || d > tol {
			return false
		}
	}
	return true
}

// Compares every pixel. Pixels the oracle never touched must equal the sentinel exactly.
compare :: proc(got: Frame, exp: []Rgba, touched: []bool, tol: int, what: string) -> bool {
	if !check(len(exp) == len(got.px), "%s: size mismatch", what) {
		return false
	}
	bad := 0
	for i in 0 ..< len(exp) {
		allowed := tol if touched[i] else 0
		for c in 0 ..< 4 {
			d := int(got.px[i][c]) - int(exp[i][c])
			if d < 0 {d = -d}
			if d > allowed {
				if bad < 4 {
					fmt.printfln(
						"FAIL %s: %s: pixel (%d,%d) got %v want %v tol %d",
						suite.current,
						what,
						i % got.w,
						i / got.w,
						got.px[i],
						exp[i],
						allowed,
					)
				}
				bad += 1
				break
			}
		}
	}
	return check(bad == 0, "%s: %d mismatching pixels of %d", what, bad, len(exp))
}

// ---------------------------------------------------------------------------------
// Rendering a script of ops
// ---------------------------------------------------------------------------------

emit_ops :: proc(p: ^Pass, ops: []Op, logical: [2]f64, stats: ^images.Stats = nil) -> images.Error {
	for op in ops {
		if !op.is_images {
			quads := [1]metal.Quad{op.quad}
			metal.emit_quads(&rd, p.enc, logical, {p.w, p.h}, quads[:], nil)
			continue
		}
		e := images.emit_draws(&painter, p.enc, p.target, logical, op.draws, stats)
		if e != .None {
			return e
		}
	}
	return .None
}

// Renders and compares with the oracle. Returns the decoded frame for further checks.
render_check :: proc(
	name: string,
	ops: []Op,
	w, h: int,
	logical: [2]f64,
	sentinel: Rgba,
	tol := 2,
) -> (
	f: Frame,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(w, h, sentinel)
	if !began {return {}, false}
	e := emit_ops(&p, ops, logical)
	if !check(e == .None, "%s: emit error %v", name, e) {
		pass_abandon(&p)
		return {}, false
	}
	if !pass_submit(&p) {
		pass_abandon(&p)
		return {}, false
	}
	frame, got := pass_collect(&p)
	if !got {return {}, false}
	exp, touched := model_ops(ops, w, h, logical, sentinel)
	defer delete(exp)
	defer delete(touched)
	matched := compare(frame, exp, touched, tol, name)
	return frame, matched
}

draw_of :: proc(img: ^Image, bounds, clip: metal.Rect, alpha := images.Alpha.Straight) -> images.Draw {
	return images.Draw{texture = img.tex, bounds = bounds, clip = clip, alpha = alpha}
}

SENTINEL :: Rgba{17, 99, 201, 255}

// ---------------------------------------------------------------------------------
// Cases
// ---------------------------------------------------------------------------------

case_padded_upload :: proc() {
	tight := image_make(5, 4, pattern_asymmetric)
	padded := image_make(5, 4, pattern_asymmetric)
	defer image_free(&tight)
	defer image_free(&padded)

	// Padded rows with poison between rows; the buffer ends exactly after the last
	// useful byte (no final padding).
	stride := 32
	length := 3 * stride + 20
	backing := make([]u8, length)
	defer delete(backing)
	for i in 0 ..< len(backing) {
		backing[i] = 0xEE
	}
	for y in 0 ..< 4 {
		copy(backing[y * stride:y * stride + 20], padded.px[y * 20:(y + 1) * 20])
	}
	scratch := make([]u8, len(tight.px))
	defer delete(scratch)
	copy(scratch, tight.px)
	tex_tight, e1 := images.upload_rgba8(rd.device, 5, 4, 20, scratch)
	tex_padded, e2 := images.upload_rgba8(rd.device, 5, 4, stride, backing)
	if !check(e1 == .None && e2 == .None && tex_tight != nil && tex_padded != nil, "uploads %v %v", e1, e2) {
		return
	}
	tight.tex = tex_tight
	padded.tex = tex_padded
	// The CPU storage is dead as soon as upload returns: overwrite it before drawing. The
	// oracle keeps its own copy in tight.px and padded.px.
	for i in 0 ..< len(backing) {
		backing[i] = 0xAA
	}
	for i in 0 ..< len(scratch) {
		scratch[i] = 0xAA
	}

	draws := [2]images.Draw {
		draw_of(&tight, {1, 1, 5, 4}, {0, 0, 14, 6}),
		draw_of(&padded, {8, 1, 5, 4}, {0, 0, 14, 6}),
	}
	srcs := [2]^Image{&tight, &padded}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	frame, ok := render_check("padded", ops[:], 14, 6, {14, 6}, SENTINEL, 1)
	if !ok {return}
	defer frame_destroy(&frame)
	// Orientation and rows: top-left, bottom-right and row markers equal the source texel.
	want_tl := pattern_asymmetric(0, 0, 5, 4)
	check(near(frame.px[1 * 14 + 1], want_tl, 1), "top-left texel %v want %v", frame.px[1 * 14 + 1], want_tl)
	want_br := pattern_asymmetric(4, 3, 5, 4)
	check(near(frame.px[4 * 14 + 12], want_br, 1), "bottom-right texel %v want %v", frame.px[4 * 14 + 12], want_br)
	for y in 0 ..< 4 {
		check(near(frame.px[(1 + y) * 14 + 8], pattern_asymmetric(0, y, 5, 4), 1), "padded row %d marker", y)
		check(near(frame.px[(1 + y) * 14 + 1], pattern_asymmetric(0, y, 5, 4), 1), "tight row %d marker", y)
	}
	// Untouched neighbors of the two images stay at the sentinel.
	check(frame.px[0] == SENTINEL && frame.px[13] == SENTINEL && frame.px[5 * 14 + 7] == SENTINEL, "neighbors untouched")
}

case_upload_exact_tail :: proc() {
	// Width 3, height 1, stride 64 with exactly 12 readable bytes (run under API validation).
	exact := make([]u8, 12)
	defer delete(exact)
	for i in 0 ..< 3 {
		exact[4 * i] = u8(50 + 70 * i)
		exact[4 * i + 1] = u8(200 - 60 * i)
		exact[4 * i + 2] = u8(10 + 90 * i)
		exact[4 * i + 3] = 255
	}
	tex, e := images.upload_rgba8(rd.device, 3, 1, 64, exact)
	if !check(e == .None && tex != nil, "exact tail upload %v", e) {
		return
	}
	defer tex->release()
	for i in 0 ..< len(exact) {
		exact[i] = 0xAA
	}
	// Rebuild the source for the oracle.
	src := Image {
		w  = 3,
		h  = 1,
		px = make([]u8, 12),
		tex = tex,
	}
	defer delete(src.px)
	for i in 0 ..< 3 {
		src.px[4 * i] = u8(50 + 70 * i)
		src.px[4 * i + 1] = u8(200 - 60 * i)
		src.px[4 * i + 2] = u8(10 + 90 * i)
		src.px[4 * i + 3] = 255
	}
	draws := [1]images.Draw{draw_of(&src, {1, 1, 3, 1}, {0, 0, 5, 3})}
	srcs := [1]^Image{&src}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	frame, ok := render_check("exact_tail", ops[:], 5, 3, {5, 3}, SENTINEL, 1)
	if !ok {return}
	defer frame_destroy(&frame)
	for i in 0 ..< 3 {
		want := Rgba{src.px[4 * i], src.px[4 * i + 1], src.px[4 * i + 2], 255}
		check(near(frame.px[1 * 5 + 1 + i], want, 1), "texel %d got %v want %v", i, frame.px[1 * 5 + 1 + i], want)
	}

	// A multirow variant ending exactly after the last useful byte of a padded layout.
	rows := make([]u8, 16 + 12)
	defer delete(rows)
	for i in 0 ..< len(rows) {
		rows[i] = u8(i * 9 + 3)
	}
	tex2, e2 := images.upload_rgba8(rd.device, 3, 2, 16, rows)
	if check(e2 == .None && tex2 != nil, "padded 3x2 upload %v", e2) {
		tex2->release()
	}
}

// Renders one image unclipped and clipped at a fractional backing scale. Each frame is
// compared with the oracle by render_check; the clipped frame must also equal the
// unclipped one wherever it drew, and must have drawn some but not all pixels.
fractional_overlap :: proc(img: ^Image, name: string, w, h: int, logical: [2]f64, bounds, clip: metal.Rect) {
	srcs := [1]^Image{img}
	full_draw := [1]images.Draw{draw_of(img, bounds, {0, 0, logical.x, logical.y})}
	ops_full := [1]Op{{is_images = true, draws = full_draw[:], srcs = srcs[:]}}
	full, ok_full := render_check(fmt.tprintf("%s_unclipped", name), ops_full[:], w, h, logical, SENTINEL)
	if !ok_full {return}
	defer frame_destroy(&full)

	cut_draw := [1]images.Draw{draw_of(img, bounds, clip)}
	ops_cut := [1]Op{{is_images = true, draws = cut_draw[:], srcs = srcs[:]}}
	cut, ok_cut := render_check(fmt.tprintf("%s_clipped", name), ops_cut[:], w, h, logical, SENTINEL)
	if !ok_cut {return}
	defer frame_destroy(&cut)

	covered, uncovered_full := 0, 0
	for i in 0 ..< len(cut.px) {
		if cut.px[i] != SENTINEL {
			covered += 1
			check(cut.px[i] == full.px[i], "%s: clipped pixel %d differs from unclipped overlap: %v vs %v", name, i, cut.px[i], full.px[i])
		} else if full.px[i] != SENTINEL {
			uncovered_full += 1
		}
	}
	check(covered > 0, "%s: clip covered no pixels", name)
	check(uncovered_full > 0, "%s: clip removed no pixels of the unclipped image", name)
}

// Overlay the visible texels of `clipped` against the unclipped frame: identical where
// covered, untouched sentinel elsewhere.
case_scaling_clipping_uv :: proc() {
	img := image_make(4, 4, pattern_gradient)
	defer image_free(&img)
	if !image_upload(&img) {return}

	// 2x scale, unclipped and nested effective clips.
	unclipped_draw := [1]images.Draw{draw_of(&img, {1, 1, 4, 3}, {0, 0, 8, 6})}
	srcs := [1]^Image{&img}
	ops_a := [1]Op{{is_images = true, draws = unclipped_draw[:], srcs = srcs[:]}}
	full, ok_a := render_check("scale2", ops_a[:], 16, 12, {8, 6}, SENTINEL)
	if !ok_a {return}
	defer frame_destroy(&full)

	clipped_draw := [1]images.Draw{draw_of(&img, {1, 1, 4, 3}, {2, 2, 2, 1.5})}
	ops_b := [1]Op{{is_images = true, draws = clipped_draw[:], srcs = srcs[:]}}
	cut, ok_b := render_check("scale2_clip", ops_b[:], 16, 12, {8, 6}, SENTINEL)
	if !ok_b {return}
	defer frame_destroy(&cut)
	covered := 0
	for i in 0 ..< len(cut.px) {
		if cut.px[i] != SENTINEL {
			covered += 1
			check(cut.px[i] == full.px[i], "clipped pixel %d differs from unclipped overlap: %v vs %v", i, cut.px[i], full.px[i])
		}
	}
	check(covered > 0 && covered < len(cut.px), "clip covered %d pixels", covered)

	// Integer anisotropic scale: logical 7.5 x 5.25 over 15 x 21 pixels (exactly 2x and 4x).
	frac := [1]images.Draw{draw_of(&img, {0.75, 0.5, 3.25, 2.5}, {0, 0, 7.5, 5.25})}
	ops_c := [1]Op{{is_images = true, draws = frac[:], srcs = srcs[:]}}
	f_c, ok_c := render_check("integer_anisotropic", ops_c[:], 15, 21, {7.5, 5.25}, SENTINEL)
	if ok_c {frame_destroy(&f_c)}

	// Genuinely fractional backing scales, each with an unclipped frame and a clipped frame
	// whose covered pixels must equal the unclipped overlap while the rest stays untouched.
	//   15 x 14 over {10, 8}: 1.5 x 1.75     13 x 11 over {8, 8}: 1.625 x 1.375
	fractional_overlap(&img, "fractional_1.5x1.75", 15, 14, {10, 8}, {1.2, 0.9, 6.1, 4.3}, {2, 1.5, 3.3, 2.7})
	fractional_overlap(&img, "fractional_1.625x1.375", 13, 11, {8, 8}, {0.7, 0.9, 5.3, 4.9}, {1.9, 2.1, 2.4, 2.0})

	// Minification (4x4 into 1.5 x 1.5 pixels) and magnification (4x4 into 14 x 11).
	mini := [1]images.Draw{draw_of(&img, {1, 1, 1.5, 1.5}, {0, 0, 8, 8})}
	ops_d := [1]Op{{is_images = true, draws = mini[:], srcs = srcs[:]}}
	f_d, ok_d := render_check("minification", ops_d[:], 8, 8, {8, 8}, SENTINEL)
	if ok_d {frame_destroy(&f_d)}
	big := [1]images.Draw{draw_of(&img, {1, 1, 14, 11}, {0, 0, 16, 16})}
	ops_e := [1]Op{{is_images = true, draws = big[:], srcs = srcs[:]}}
	f_e, ok_e := render_check("magnification", ops_e[:], 16, 16, {16, 16}, SENTINEL)
	if ok_e {frame_destroy(&f_e)}

	// Negative origin and subpixel bounds with partial off-screen coverage.
	neg := [1]images.Draw{draw_of(&img, {-1.5, -0.5, 6.25, 4.75}, {0, 0, 8, 8})}
	ops_f := [1]Op{{is_images = true, draws = neg[:], srcs = srcs[:]}}
	f_f, ok_f := render_check("negative_origin", ops_f[:], 8, 8, {8, 8}, SENTINEL)
	if ok_f {frame_destroy(&f_f)}
	sub := [1]images.Draw{draw_of(&img, {2.25, 2.75, 3.5, 3.5}, {0, 0, 8, 8})}
	ops_g := [1]Op{{is_images = true, draws = sub[:], srcs = srcs[:]}}
	f_g, ok_g := render_check("subpixel_bounds", ops_g[:], 8, 8, {8, 8}, SENTINEL)
	if ok_g {frame_destroy(&f_g)}
}

case_reference_page :: proc() {
	page := image_make(600, 800, pattern_page)
	defer image_free(&page)
	if !image_upload(&page) {return}
	srcs := [1]^Image{&page}
	// Integer scales 1 and 2 of a 700 x 900 logical target, page at x = 50.
	for scale in 1 ..= 2 {
		w := 700 * scale
		h := 900 * scale
		draws := [1]images.Draw{draw_of(&page, {50, 50, 600, 800}, {0, 0, 700, 900})}
		ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
		name := fmt.tprintf("reference_page_x%d", scale)
		frame, ok := render_check(name, ops[:], w, h, {700, 900}, SENTINEL)
		if !ok {continue}
		defer frame_destroy(&frame)
		at :: proc(f: Frame, scale, lx, ly: int) -> Rgba {
			return f.px[(ly * scale + scale / 2) * f.w + lx * scale + scale / 2]
		}
		// Quadrant centers and the center mark (page-relative 150,200 / 450,200 / ...).
		check(near(at(frame, scale, 50 + 150, 50 + 200), Rgba{220, 30, 30, 255}, 2), "top-left quadrant at scale %d", scale)
		check(near(at(frame, scale, 50 + 450, 50 + 200), Rgba{30, 200, 40, 255}, 2), "top-right quadrant at scale %d", scale)
		check(near(at(frame, scale, 50 + 150, 50 + 600), Rgba{40, 60, 230, 255}, 2), "bottom-left quadrant at scale %d", scale)
		check(near(at(frame, scale, 50 + 450, 50 + 600), Rgba{240, 220, 40, 255}, 2), "bottom-right quadrant at scale %d", scale)
		check(near(at(frame, scale, 50 + 300, 50 + 400), Rgba{255, 255, 255, 255}, 2), "center mark at scale %d", scale)
		check(at(frame, scale, 10, 10) == SENTINEL, "left margin untouched at scale %d", scale)
		check(at(frame, scale, 680, 880) == SENTINEL, "right margin untouched at scale %d", scale)
	}
}

case_alpha_modes :: proc() {
	straight := image_make(4, 2, pattern_alpha_straight)
	premult := image_make(4, 2, pattern_alpha_premultiplied)
	defer image_free(&straight)
	defer image_free(&premult)
	if !image_upload(&straight) || !image_upload(&premult) {return}

	draws := [2]images.Draw {
		draw_of(&straight, {1, 1, 16, 8}, {0, 0, 40, 10}, .Straight),
		draw_of(&premult, {21, 1, 16, 8}, {0, 0, 40, 10}, .Premultiplied),
	}
	srcs := [2]^Image{&straight, &premult}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	// Opaque and translucent destinations; compare RGB and the resulting alpha.
	opaque_dst := Rgba{90, 140, 60, 255}
	translucent_dst := Rgba{90, 140, 60, 100}
	f_opaque, ok_o := render_check("alpha_opaque_dst", ops[:], 40, 10, {40, 10}, opaque_dst)
	if ok_o {
		defer frame_destroy(&f_opaque)
		// The colored zero-alpha neighbor leaks into straight filtering at the fractional UV
		// between texel 0 (red, a=0) and texel 1 (blue, a=255); the independently
		// premultiplied counterpart does not.
		differs := false
		for y in 1 ..< 9 {
			for x in 3 ..< 7 {
				a := f_opaque.px[y * 40 + x]
				b := f_opaque.px[y * 40 + x + 20]
				for c in 0 ..< 3 {
					d := int(a[c]) - int(b[c])
					if d < -4 || d > 4 {differs = true}
				}
			}
		}
		check(differs, "straight and premultiplied results must differ at colored transparent neighbors")
	}
	f_translucent, ok_t := render_check("alpha_translucent_dst", ops[:], 40, 10, {40, 10}, translucent_dst)
	if ok_t {frame_destroy(&f_translucent)}

	// A fully transparent texel region leaves the destination untouched in straight mode.
	zero_img := image_make(2, 2, proc(x, y, w, h: int) -> Rgba {return {200, 10, 10, 0}})
	defer image_free(&zero_img)
	if !image_upload(&zero_img) {return}
	zd := [1]images.Draw{draw_of(&zero_img, {1, 1, 4, 4}, {0, 0, 8, 8})}
	zs := [1]^Image{&zero_img}
	zops := [1]Op{{is_images = true, draws = zd[:], srcs = zs[:]}}
	zf, zok := render_check("alpha_zero", zops[:], 8, 8, {8, 8}, translucent_dst)
	if zok {
		check(near(zf.px[3 * 8 + 3], translucent_dst, 1), "zero alpha straight leaves dst: %v", zf.px[3 * 8 + 3])
		frame_destroy(&zf)
	}
}

case_order_interleave :: proc() {
	a := image_make(4, 4, pattern_gradient)
	b := image_make(2, 2, pattern_half)
	defer image_free(&a)
	defer image_free(&b)
	if !image_upload(&a) || !image_upload(&b) {return}

	slice1 := [2]images.Draw {
		draw_of(&a, {2, 2, 10, 10}, {0, 0, 24, 16}),
		draw_of(&b, {8, 6, 10, 8}, {10, 4, 6, 6}),
	}
	srcs1 := [2]^Image{&a, &b}
	slice2 := [1]images.Draw{draw_of(&a, {14, 1, 8, 8}, {0, 0, 24, 16})}
	srcs2 := [1]^Image{&a}
	ops := [5]Op {
		{quad = metal.Quad{bounds = {0, 0, 24, 16}, clip = {0, 0, 24, 16}, rgba = {1, 1, 1, 1}}},
		{is_images = true, draws = slice1[:], srcs = srcs1[:]},
		{quad = metal.Quad{bounds = {4, 4, 12, 6}, clip = {0, 0, 24, 16}, rgba = {1, 1, 0, 0.4}}},
		{is_images = true, draws = slice2[:], srcs = srcs2[:]},
		{quad = metal.Quad{bounds = {0, 12, 24, 4}, clip = {0, 0, 24, 16}, rgba = {0, 0, 1, 1}}},
	}
	frame, ok := render_check("order_interleave", ops[:], 24, 16, {24, 16}, SENTINEL)
	if ok {frame_destroy(&frame)}

	// The exterior quad after narrowed image clips must reach the bottom rows: no leaked scissor.
	// (The model above already includes it; here the stats of each slice are exact.)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(24, 16, SENTINEL)
	if !began {return}
	s1: images.Stats
	e1 := images.emit_draws(&painter, p.enc, p.target, {24, 16}, slice1[:], &s1)
	check(e1 == .None, "slice1 %v", e1)
	check(s1 == images.Stats{2, 2, 1, 2, 3}, "slice1 stats %v want (2,2,1,2,3)", s1)
	s2: images.Stats
	e2 := images.emit_draws(&painter, p.enc, p.target, {24, 16}, slice2[:], &s2)
	check(e2 == .None, "slice2 %v", e2)
	check(s2 == images.Stats{1, 1, 1, 1, 2}, "slice2 stats %v want (1,1,1,1,2)", s2)
	pass_abandon(&p)
}

case_stats :: proc() {
	t1 := image_make(2, 2, pattern_gradient)
	t2 := image_make(2, 2, pattern_half)
	defer image_free(&t1)
	defer image_free(&t2)
	if !image_upload(&t1) || !image_upload(&t2) {return}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(16, 16, SENTINEL)
	if !began {return}
	defer pass_abandon(&p)
	logical := [2]f64{16, 16}
	enc := p.enc
	clip := metal.Rect{2, 2, 4, 4}

	// Narrow boxes A, miss, A, B under one clip (B differs by bounds): (3,3,1,1,3).
	seq := [4]images.Draw {
		draw_of(&t1, {0, 0, 8, 8}, clip),
		draw_of(&t1, {10, 10, 2, 2}, clip),
		draw_of(&t1, {0, 0, 8, 8}, clip),
		draw_of(&t1, {3, 3, 8, 8}, clip),
	}
	s: images.Stats
	e := images.emit_draws(&painter, enc, p.target, logical, seq[:], &s)
	check(e == .None, "A,miss,A,B %v", e)
	check(s == images.Stats{3, 3, 1, 1, 3}, "A,miss,A,B stats %v want (3,3,1,1,3)", s)

	// Two different clips with the same narrow box: (2,2,1,1,2).
	two := [2]images.Draw {
		draw_of(&t1, {0, 0, 8, 8}, clip),
		draw_of(&t1, {2, 2, 4, 4}, {0, 0, 16, 16}),
	}
	s = {}
	e = images.emit_draws(&painter, enc, p.target, logical, two[:], &s)
	check(e == .None, "same box %v", e)
	check(s == images.Stats{2, 2, 1, 1, 2}, "same narrow box stats %v want (2,2,1,1,2)", s)

	// Two full boxes: (2,2,1,1,0).
	full2 := [2]images.Draw {
		draw_of(&t1, {0, 0, 16, 16}, {0, 0, 16, 16}),
		draw_of(&t1, {-1, -1, 20, 20}, {0, 0, 16, 16}),
	}
	s = {}
	e = images.emit_draws(&painter, enc, p.target, logical, full2[:], &s)
	check(e == .None, "full boxes %v", e)
	check(s == images.Stats{2, 2, 1, 1, 0}, "two full stats %v want (2,2,1,1,0)", s)

	// Independent texture change and mode change.
	tex_change := [2]images.Draw {
		draw_of(&t1, {0, 0, 16, 16}, {0, 0, 16, 16}),
		draw_of(&t2, {0, 0, 16, 16}, {0, 0, 16, 16}),
	}
	s = {}
	e = images.emit_draws(&painter, enc, p.target, logical, tex_change[:], &s)
	check(e == .None && s == images.Stats{2, 2, 1, 2, 0}, "texture change stats %v (%v)", s, e)
	mode_change := [2]images.Draw {
		draw_of(&t1, {0, 0, 16, 16}, {0, 0, 16, 16}, .Straight),
		draw_of(&t1, {0, 0, 16, 16}, {0, 0, 16, 16}, .Premultiplied),
	}
	s = {}
	e = images.emit_draws(&painter, enc, p.target, logical, mode_change[:], &s)
	check(e == .None && s == images.Stats{2, 2, 2, 1, 0}, "mode change stats %v (%v)", s, e)

	// Fresh calls rebind everything and stats are additive.
	one := [1]images.Draw{draw_of(&t1, {0, 0, 16, 16}, {0, 0, 16, 16})}
	s = {}
	_ = images.emit_draws(&painter, enc, p.target, logical, one[:], &s)
	_ = images.emit_draws(&painter, enc, p.target, logical, one[:], &s)
	check(s == images.Stats{2, 2, 2, 2, 0}, "two fresh calls stats %v want (2,2,2,2,0)", s)

	// Empty and all-miss spans touch nothing, even with nonzero initial stats.
	initial := images.Stats{7, 6, 5, 4, 3}
	s = initial
	e = images.emit_draws(&painter, enc, p.target, logical, nil, &s)
	check(e == .None && s == initial, "empty span %v (%v)", s, e)
	miss := [2]images.Draw {
		draw_of(&t1, {100, 100, 2, 2}, {0, 0, 16, 16}),
		draw_of(&t1, {0, 0, 4, 4}, {0, 0, 0, 5}),
	}
	e = images.emit_draws(&painter, enc, p.target, logical, miss[:], &s)
	check(e == .None && s == initial, "all-miss span %v (%v)", s, e)
}

case_invalid_inputs :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	dev := rd.device

	// Uploads: exact error and nil result.
	px := make([]u8, 64)
	defer delete(px)
	U :: struct {
		w, h, stride: int,
		n:            int,
		bytes:        bool,
		dev:          bool,
		want:         images.Error,
	}
	table := [?]U {
		{3, 2, 16, 28, true, false, .Bad_Input}, // nil device
		{0, 2, 16, 28, true, true, .Bad_Input},
		{3, 0, 16, 28, true, true, .Bad_Input},
		{-1, 2, 16, 28, true, true, .Bad_Input},
		{3, 2, 15, 28, true, true, .Bad_Input}, // misaligned pitch
		{3, 2, 8, 28, true, true, .Bad_Input}, // pitch below a row
		{3, 2, 16, 27, true, true, .Bad_Input}, // short
		{3, 2, 16, 11, true, true, .Bad_Input}, // shorter than a row
		{3, 2, 16, 28, false, true, .Bad_Input}, // nil bytes
		{16385, 1, 65540, 64, true, true, .Unsupported},
		{1, 16385, 4, 64, true, true, .Unsupported},
		{3, 2, 65540, 64, true, true, .Unsupported},
	}
	for c, i in table {
		d := dev if c.dev else nil
		slice: []u8
		if c.bytes {
			slice = px[:min(c.n, len(px))]
		}
		tex, e := images.upload_rgba8(d, c.w, c.h, c.stride, slice)
		check(tex == nil && e == c.want, "upload case %d: tex %v err %v want %v", i, tex, e, c.want)
	}

	// Painter creation.
	zp, ze := images.painter_create(nil)
	check(ze == .Bad_Input && zp.straight == nil && zp.premultiplied == nil, "painter_create(nil)")

	good := image_make(2, 2, pattern_gradient)
	other := image_make(2, 2, pattern_half)
	defer image_free(&good)
	defer image_free(&other)
	if !image_upload(&good) || !image_upload(&other) {return}
	pass, began := pass_begin(8, 8, SENTINEL)
	if !began {return}
	defer pass_abandon(&pass)
	enc := pass.enc
	logical := [2]f64{8, 8}
	v := draw_of(&good, {1, 1, 4, 4}, {0, 0, 8, 8})
	one := [1]images.Draw{v}

	// Unready painters: zero, partial, duplicated pipeline (never destroyed here).
	zero: images.Painter
	check(images.validate_draws(&zero, pass.target, logical, one[:]) == .Not_Ready, "zero painter")
	check(images.validate_draws(nil, pass.target, logical, one[:]) == .Not_Ready, "nil painter")
	partial := images.Painter{straight = painter.straight}
	check(images.validate_draws(&partial, pass.target, logical, one[:]) == .Not_Ready, "partial painter")
	dup := images.Painter{straight = painter.straight, premultiplied = painter.straight}
	check(images.validate_draws(&dup, pass.target, logical, one[:]) == .Not_Ready, "duplicated pipelines")
	check(images.emit_draws(&dup, enc, pass.target, logical, one[:]) == .Not_Ready, "emit duplicated pipelines")

	// Encoder and target.
	check(images.emit_draws(&painter, nil, pass.target, logical, one[:]) == .Bad_Input, "nil encoder")
	check(images.emit_draws(&painter, enc, nil, logical, one[:]) == .Bad_Input, "nil target")
	check(images.validate_draws(&painter, nil, logical, one[:]) == .Bad_Input, "validate nil target")
	check(images.validate_draws(&painter, pass.target, logical, one[:]) == .None, "validate good")

	// Target compatibility.
	rgba_td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 4, 4, false)
	rgba_td->setUsage({.RenderTarget})
	wrong_format := dev->newTextureWithDescriptor(rgba_td)
	bgra_td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 4, 4, false)
	bgra_td->setUsage({.ShaderRead})
	wrong_usage := dev->newTextureWithDescriptor(bgra_td)
	if check(wrong_format != nil && wrong_usage != nil, "incompatible fixtures") {
		check(images.validate_draws(&painter, wrong_format, logical, one[:]) == .Unsupported, "target format")
		check(images.validate_draws(&painter, wrong_usage, logical, one[:]) == .Unsupported, "target usage")
		// Source compatibility: wrong format and missing ShaderRead.
		bad_src := [1]images.Draw{images.Draw{texture = wrong_usage, bounds = {1, 1, 4, 4}, clip = {0, 0, 8, 8}}}
		check(images.validate_draws(&painter, pass.target, logical, bad_src[:]) == .Unsupported, "source format")
		bad_src[0].texture = wrong_format
		check(images.validate_draws(&painter, pass.target, logical, bad_src[:]) == .Unsupported, "source usage")
	}
	if wrong_format != nil {wrong_format->release()}
	if wrong_usage != nil {wrong_usage->release()}

	// texture_common (2D, single sample, not memoryless) on constructible fixtures. Each
	// fixture is rejected as a target; non-2D and multisample ones also as a source. A
	// memoryless texture cannot be shader read, so it is only a target fixture. A device that
	// refuses to build a fixture is reported, never silently skipped.
	Fixture :: enum {
		Array,
		Multisample,
		Memoryless,
	}
	make_fixture :: proc(dev: ^MTL.Device, kind: Fixture, format: MTL.PixelFormat, usage: MTL.TextureUsage) -> ^MTL.Texture {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, 4, 4, false)
		td->setUsage(usage)
		td->setStorageMode(.Private)
		switch kind {
		case .Array:
			td->setTextureType(._2DArray)
			td->setArrayLength(2)
		case .Multisample:
			td->setTextureType(._2DMultisample)
			td->setSampleCount(4)
		case .Memoryless:
			td->setStorageMode(.Memoryless)
		}
		return dev->newTextureWithDescriptor(td)
	}
	for kind in Fixture {
		bad_target := make_fixture(dev, kind, metal.PIXEL_FORMAT, {.RenderTarget})
		if bad_target == nil {
			fmt.printfln("NOTE %v target fixture is not constructible on this device; its texture_common guard is not exercised", kind)
		} else {
			check(images.validate_draws(&painter, bad_target, logical, one[:]) == .Unsupported, "%v target validate", kind)
			check(images.emit_draws(&painter, enc, bad_target, logical, one[:]) == .Unsupported, "%v target emit", kind)
			bad_target->release()
		}
		if kind == .Memoryless {continue}
		bad_source := make_fixture(dev, kind, .RGBA8Unorm, {.ShaderRead})
		if bad_source == nil {
			fmt.printfln("NOTE %v source fixture is not constructible on this device; its texture_common guard is not exercised", kind)
		} else {
			src_draw := [1]images.Draw{images.Draw{texture = bad_source, bounds = {1, 1, 4, 4}, clip = {0, 0, 8, 8}}}
			check(images.validate_draws(&painter, pass.target, logical, src_draw[:]) == .Unsupported, "%v source validate", kind)
			check(images.emit_draws(&painter, enc, pass.target, logical, src_draw[:]) == .Unsupported, "%v source emit", kind)
			bad_source->release()
		}
	}

	// Logical size, including a finite positive size whose scale overflows to infinity.
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	for bad in ([?][2]f64{{0, 8}, {8, 0}, {-1, 8}, {8, nan}, {inf, 8}, {nan, nan}, {1e-320, 8}, {8, 1e-320}}) {
		check(images.validate_draws(&painter, pass.target, bad, one[:]) == .Bad_Input, "logical %v", bad)
		stats := images.Stats{4, 3, 2, 1, 0}
		before := stats
		check(images.emit_draws(&painter, enc, pass.target, bad, one[:], &stats) == .Bad_Input, "emit logical %v", bad)
		check(stats == before, "logical %v changed stats %v", bad, stats)
	}

	// Cross-stage precedence with paired faults on real objects: painter, encoder and target
	// presence, devices, target compatibility, logical size, then each draw in order
	// (texture presence, device, source compatibility, tag, bounds, clip, sampling).
	{
		pair_td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 4, 4, false)
		pair_td->setUsage({.RenderTarget})
		unsupported := dev->newTextureWithDescriptor(pair_td) // bad target and bad source
		if check(unsupported != nil, "paired-fault fixture") {
			defer unsupported->release()
			bad_clip := metal.Rect{0, 0, 8, 8}
			nil_draw := [1]images.Draw{images.Draw{texture = nil, bounds = {1, 1, 4, 4}, clip = bad_clip}}
			// Unsupported source whose bounds, clip and tag are also invalid.
			src_multi := [1]images.Draw {
				images.Draw{texture = unsupported, bounds = {nan, 1, 4, 4}, clip = {0, 0, -1, 8}, alpha = transmute(images.Alpha)u8(9)},
			}
			src_only := [1]images.Draw{images.Draw{texture = unsupported, bounds = {1, 1, 4, 4}, clip = bad_clip}}
			src_then_nil := [2]images.Draw{src_only[0], nil_draw[0]}
			nil_then_src := [2]images.Draw{nil_draw[0], src_only[0]}
			bad_size := [2]f64{nan, 8}

			check(images.validate_draws(&zero, nil, logical, one[:]) == .Not_Ready, "Not_Ready before nil target")
			check(images.emit_draws(&zero, nil, nil, logical, one[:]) == .Not_Ready, "Not_Ready before nil encoder and target")
			check(images.emit_draws(&painter, nil, unsupported, logical, one[:]) == .Bad_Input, "nil encoder before Unsupported target")
			check(images.validate_draws(&painter, unsupported, logical, one[:]) == .Unsupported, "Unsupported target (control)")
			check(images.validate_draws(&painter, unsupported, bad_size, one[:]) == .Unsupported, "Unsupported target before bad logical")
			check(images.validate_draws(&painter, unsupported, logical, nil_draw[:]) == .Unsupported, "Unsupported target before bad draw")
			check(images.validate_draws(&painter, pass.target, bad_size, src_only[:]) == .Bad_Input, "bad logical before Unsupported source")
			check(images.validate_draws(&painter, pass.target, logical, src_only[:]) == .Unsupported, "Unsupported source (control)")
			check(images.validate_draws(&painter, pass.target, logical, src_multi[:]) == .Unsupported, "Unsupported source before bad tag, bounds and clip")
			check(images.validate_draws(&painter, pass.target, logical, src_then_nil[:]) == .Unsupported, "first error wins: Unsupported then nil texture")
			check(images.validate_draws(&painter, pass.target, logical, nil_then_src[:]) == .Bad_Input, "first error wins: nil texture then Unsupported")
			stats := images.Stats{7, 6, 5, 4, 3}
			before := stats
			check(images.emit_draws(&painter, enc, pass.target, logical, src_then_nil[:], &stats) == .Unsupported, "emit paired faults")
			check(stats == before, "paired faults changed stats %v", stats)
		}
	}

	// Draw faults, each tried alone and as the invalid last entry after a valid draw.
	DrawFault :: struct {
		name: string,
		draw: images.Draw,
		want: images.Error,
	}
	good_clip := metal.Rect{0, 0, 8, 8}
	faults := [?]DrawFault {
		{"nil texture", {texture = nil, bounds = {1, 1, 4, 4}, clip = good_clip}, .Bad_Input},
		{"feedback", {texture = pass.target, bounds = {1, 1, 4, 4}, clip = good_clip}, .Bad_Input},
		{"bad alpha", {texture = good.tex, bounds = {1, 1, 4, 4}, clip = good_clip, alpha = transmute(images.Alpha)u8(9)}, .Bad_Input},
		{"zero width bounds", {texture = good.tex, bounds = {1, 1, 0, 4}, clip = good_clip}, .Bad_Input},
		{"nan bounds", {texture = good.tex, bounds = {nan, 1, 4, 4}, clip = good_clip}, .Bad_Input},
		{"negative clip width", {texture = good.tex, bounds = {1, 1, 4, 4}, clip = {0, 0, -1, 8}}, .Bad_Input},
		{"negative clip height", {texture = good.tex, bounds = {1, 1, 4, 4}, clip = {0, 0, 8, -1}}, .Bad_Input},
		{"nan clip", {texture = good.tex, bounds = {1, 1, 4, 4}, clip = {0, nan, 8, 8}}, .Bad_Input},
		{"unrepresentable bounds behind zero clip", {texture = good.tex, bounds = {1, 1, 1e300, 4}, clip = {0, 0, 0, 8}}, .Bad_Input},
		{"invalid bounds behind zero clip", {texture = good.tex, bounds = {nan, 1, 4, 4}, clip = {0, 0, 8, 0}}, .Bad_Input},
		{"invisible invalid", {texture = good.tex, bounds = {100, 100, 4, 4}, clip = {0, 0, -3, 8}}, .Bad_Input},
	}
	for f in faults {
		alone := [1]images.Draw{f.draw}
		check(images.validate_draws(&painter, pass.target, logical, alone[:]) == f.want, "%s alone", f.name)
		last := [2]images.Draw{v, f.draw}
		check(images.validate_draws(&painter, pass.target, logical, last[:]) == f.want, "%s as invalid last entry", f.name)
		stats := images.Stats{9, 8, 7, 6, 5}
		before := stats
		check(images.emit_draws(&painter, enc, pass.target, logical, last[:], &stats) == f.want, "%s emit", f.name)
		check(stats == before, "%s changed stats %v", f.name, stats)
	}
	// A valid hit after a zero clip is still drawn: the zero clip is a miss, not an abort.
	zero_then_hit := [2]images.Draw {
		draw_of(&good, {1, 1, 4, 4}, {0, 0, 0, 8}),
		v,
	}
	hit_stats: images.Stats
	e := images.emit_draws(&painter, enc, pass.target, logical, zero_then_hit[:], &hit_stats)
	check(e == .None && hit_stats.draws == 1, "valid hit after zero clip: %v %v", e, hit_stats)
}

// Compares passes with and without a no-op in the middle. The raw redraw after the no-op
// depends on the pipeline, constants, texture and full scissor of the earlier valid call.
case_noop_bracketing :: proc() {
	// Partial alpha, so a second draw with the retained state visibly blends again and any
	// disturbed pipeline, constants, texture or scissor changes the result.
	img := image_make(4, 4, pattern_half)
	other := image_make(2, 2, pattern_gradient)
	defer image_free(&img)
	defer image_free(&other)
	if !image_upload(&img) || !image_upload(&other) {return}
	valid := [1]images.Draw{draw_of(&img, {1, 1, 5, 5}, {2, 2, 3, 3})}
	logical := [2]f64{8, 8}
	nan := math.nan_f64()
	miss := [1]images.Draw{draw_of(&other, {100, 100, 2, 2}, {0, 0, 8, 8})}
	zero_clip := [1]images.Draw{draw_of(&other, {1, 1, 2, 2}, {0, 0, 0, 0})}
	invalid_last := [2]images.Draw {
		draw_of(&other, {1, 1, 2, 2}, {0, 0, 8, 8}, .Premultiplied),
		{texture = other.tex, bounds = {nan, 1, 1, 1}, clip = {0, 0, 8, 8}},
	}
	noops := [4][]images.Draw{nil, miss[:], zero_clip[:], invalid_last[:]}
	control := run_bracket(valid[:], nil, false, logical)
	defer delete(control.px)
	if !check(len(control.px) != 0, "control frame") {return}
	for noop, i in noops {
		// Every entry is really passed to emit_draws, including the empty slice at index 0.
		got := run_bracket(valid[:], noop, true, logical)
		if len(got.px) == 0 {continue}
		same := len(got.px) == len(control.px)
		if same {
			for k in 0 ..< len(got.px) {
				if got.px[k] != control.px[k] {same = false}
			}
		}
		check(same, "no-op %d changed the frame", i)
		delete(got.px)
	}
}

run_bracket :: proc(valid, noop: []images.Draw, call_noop: bool, logical: [2]f64) -> Frame {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(8, 8, SENTINEL)
	if !began {return {}}
	_ = images.emit_draws(&painter, p.enc, p.target, logical, valid)
	if call_noop {
		_ = images.emit_draws(&painter, p.enc, p.target, logical, noop)
	}
	// Redraw with no rebinding: uses the pipeline, constants and texture left by the valid call.
	p.enc->drawPrimitives(.TriangleStrip, 0, 4, 1)
	if !pass_submit(&p) {
		pass_abandon(&p)
		return {}
	}
	f, ok := pass_collect(&p)
	if !ok {return {}}
	return f
}

case_repeated_frames :: proc() {
	img := image_make(8, 8, pattern_gradient)
	defer image_free(&img)
	if !image_upload(&img) {return}
	draws := [2]images.Draw {
		draw_of(&img, {1, 1, 12, 12}, {0, 0, 16, 16}),
		draw_of(&img, {4, 4, 10, 10}, {5, 5, 6, 6}, .Premultiplied),
	}
	srcs := [2]^Image{&img, &img}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	first, ok := render_check("repeated_first", ops[:], 16, 16, {16, 16}, SENTINEL)
	if !ok {return}
	defer frame_destroy(&first)
	// Reuse the one texture for many frames: byte-identical output every time.
	identical := 0
	for _ in 0 ..< 60 {
		pool := NS.AutoreleasePool.alloc()->init()
		p, began := pass_begin(16, 16, SENTINEL)
		if began {
			_ = emit_ops(&p, ops[:], {16, 16})
			if pass_submit(&p) {
				f, got := pass_collect(&p)
				if got {
					same := true
					for k in 0 ..< len(f.px) {
						if f.px[k] != first.px[k] {same = false}
					}
					if same {identical += 1}
					frame_destroy(&f)
				}
			} else {
				pass_abandon(&p)
			}
		}
		pool->drain()
	}
	check(identical == 60, "%d of 60 repeated frames identical", identical)

	// Repeated-frame CPU encode time, reported separately from upload and readback.
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(16, 16, SENTINEL)
	if !began {return}
	defer pass_abandon(&p)
	start := time.tick_now()
	iterations := 2000
	for _ in 0 ..< iterations {
		_ = images.emit_draws(&painter, p.enc, p.target, {16, 16}, draws[:])
	}
	elapsed := time.tick_diff(start, time.tick_now())
	fmt.printfln("TIMING emit_draws repeated: %d ns/call (2 draws, encode only)", i64(elapsed) / i64(iterations))
}

// Owner of a texture and painter shared by outstanding submissions. Retirement happens once
// on the owner thread after every buffer has terminated.
Owner :: struct {
	texture:       ^MTL.Texture,
	painter:       images.Painter,
	outstanding:   int,
	texture_drops: int,
	painter_drops: int,
}

owner_retire :: proc(o: ^Owner) {
	if o.outstanding != 0 {return}
	if o.texture != nil {
		o.texture->release()
		o.texture = nil
		o.texture_drops += 1
	}
	if o.painter.straight != nil {
		images.painter_destroy(&o.painter)
		o.painter_drops += 1
	}
}

case_outstanding_abandon :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	img := image_make(4, 4, pattern_gradient)
	defer image_free(&img)
	owner := Owner{}
	pp, pe := images.painter_create(rd.device)
	if !check(pe == .None, "owner painter %v", pe) {return}
	owner.painter = pp
	tex, ue := images.upload_rgba8(rd.device, 4, 4, 16, img.px)
	if !check(ue == .None, "owner upload %v", ue) {
		images.painter_destroy(&owner.painter)
		return
	}
	owner.texture = tex
	// The oracle reads only the pixels; the texture stays owned by `owner`.
	img_borrow := Image {
		w  = img.w,
		h  = img.h,
		px = img.px,
	}
	draws := [1]images.Draw{{texture = owner.texture, bounds = {1, 1, 6, 6}, clip = {0, 0, 8, 8}}}
	srcs := [1]^Image{&img_borrow}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	exp, touched := model_ops(ops[:], 8, 8, {8, 8}, SENTINEL)
	defer delete(exp)
	defer delete(touched)

	// Two committed submissions outstanding at once, on separate targets.
	a, a_ok := pass_begin(8, 8, SENTINEL)
	b, b_ok := pass_begin(8, 8, SENTINEL)
	if !a_ok || !b_ok {
		if a_ok {pass_abandon(&a)}
		if b_ok {pass_abandon(&b)}
		images.painter_destroy(&owner.painter)
		owner.texture->release()
		return
	}
	e1 := images.emit_draws(&owner.painter, a.enc, a.target, {8, 8}, draws[:])
	e2 := images.emit_draws(&owner.painter, b.enc, b.target, {8, 8}, draws[:])
	check(e1 == .None && e2 == .None, "outstanding emits %v %v", e1, e2)
	owner.outstanding += 2
	_ = pass_submit(&a)
	_ = pass_submit(&b)
	fa, oka := pass_collect(&a)
	owner.outstanding -= 1
	fb, okb := pass_collect(&b)
	owner.outstanding -= 1
	if oka {
		compare(fa, exp, touched, 2, "outstanding A")
		frame_destroy(&fa)
	}
	if okb {
		compare(fb, exp, touched, 2, "outstanding B")
		frame_destroy(&fb)
	}

	// Abandon an encoded buffer without committing; the shared owner keeps working.
	c, c_ok := pass_begin(8, 8, SENTINEL)
	if c_ok {
		_ = images.emit_draws(&owner.painter, c.enc, c.target, {8, 8}, draws[:])
		pass_abandon(&c)
	}
	d, d_ok := pass_begin(8, 8, SENTINEL)
	if d_ok {
		_ = images.emit_draws(&owner.painter, d.enc, d.target, {8, 8}, draws[:])
		if pass_submit(&d) {
			fd, okd := pass_collect(&d)
			if okd {
				compare(fd, exp, touched, 2, "after abandonment")
				frame_destroy(&fd)
			}
		} else {
			pass_abandon(&d)
		}
	}

	// Simulated terminal error: the host signals after safe retirement. No GPU error is
	// injected here; this exercises owner cleanup and double release protection only.
	fmt.println("NOTE simulated terminal error (host signal after retirement); no GPU failure injected")
	owner.outstanding = 1
	owner_retire(&owner) // still outstanding: must not release
	check(owner.texture != nil && owner.texture_drops == 0, "retired while outstanding")
	owner.outstanding = 0
	owner_retire(&owner)
	owner_retire(&owner) // second retirement is a no-op
	check(owner.texture_drops == 1 && owner.painter_drops == 1, "balanced release: texture %d painter %d", owner.texture_drops, owner.painter_drops)
}

Worker :: struct {
	device:  ^MTL.Device,
	pixels:  []u8,
	texture: ^MTL.Texture,
	painter: images.Painter,
	upload:  images.Error,
	create:  images.Error,
	destroy: bool,
}

worker_proc :: proc(data: rawptr) {
	w := (^Worker)(data)
	// No outer autorelease pool exists on this thread.
	if w.destroy {
		images.painter_destroy(&w.painter)
		if w.texture != nil {
			w.texture->release()
			w.texture = nil
		}
		return
	}
	w.painter, w.create = images.painter_create(w.device)
	w.texture, w.upload = images.upload_rgba8(w.device, 4, 4, 16, w.pixels)
}

case_worker :: proc() {
	img := image_make(4, 4, pattern_gradient)
	defer image_free(&img)
	w := Worker {
		device = rd.device,
		pixels = img.px,
	}
	t1 := thread.create_and_start_with_data(&w, worker_proc)
	thread.join(t1)
	thread.destroy(t1)
	if !check(w.create == .None && w.upload == .None && w.texture != nil, "worker create %v upload %v", w.create, w.upload) {
		return
	}
	// Published to this thread: draw with it.
	img.tex = w.texture
	draws := [1]images.Draw{draw_of(&img, {1, 1, 6, 6}, {0, 0, 8, 8})}
	srcs := [1]^Image{&img}
	ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
	saved := painter
	painter = w.painter
	frame, ok := render_check("worker", ops[:], 8, 8, {8, 8}, SENTINEL)
	painter = saved
	if ok {frame_destroy(&frame)}
	img.tex = nil
	// Teardown on another thread without an outer pool.
	w.destroy = true
	t2 := thread.create_and_start_with_data(&w, worker_proc)
	thread.join(t2)
	thread.destroy(t2)
	check(w.texture == nil && w.painter.straight == nil, "worker teardown cleared owners")
}

case_cycles :: proc() {
	img := image_make(4, 4, pattern_gradient)
	defer image_free(&img)
	draws := [1]images.Draw{}
	srcs := [1]^Image{&img}
	for cycle in 0 ..< 40 {
		pool := NS.AutoreleasePool.alloc()->init()
		p, pe := images.painter_create(rd.device)
		tex, ue := images.upload_rgba8(rd.device, 4, 4, 16, img.px)
		if check(pe == .None && ue == .None, "cycle %d: %v %v", cycle, pe, ue) {
			img.tex = tex
			draws[0] = draw_of(&img, {1, 1, 6, 6}, {0, 0, 8, 8})
			saved := painter
			painter = p
			ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
			if cycle % 10 == 0 {
				frame, ok := render_check("cycle", ops[:], 8, 8, {8, 8}, SENTINEL)
				if ok {frame_destroy(&frame)}
			}
			painter = saved
		}
		images.painter_destroy(&p)
		if tex != nil {tex->release()}
		img.tex = nil
		pool->drain()
	}
	zero: images.Painter
	images.painter_destroy(&zero)
	images.painter_destroy(nil)
}

Counter :: struct {
	calls: int,
}

counting_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Counter)(data)
	c.calls += 1
	return nil, .Out_Of_Memory
}

case_zero_alloc :: proc() {
	img := image_make(8, 8, pattern_gradient)
	defer image_free(&img)
	if !image_upload(&img) {return}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, began := pass_begin(16, 16, SENTINEL)
	if !began {return}
	defer pass_abandon(&p)
	draws := [3]images.Draw {
		draw_of(&img, {1, 1, 12, 12}, {0, 0, 16, 16}),
		draw_of(&img, {4, 4, 10, 10}, {5, 5, 6, 6}, .Premultiplied),
		draw_of(&img, {50, 50, 2, 2}, {0, 0, 16, 16}),
	}
	// Warm up, then run with allocators that count and refuse.
	for _ in 0 ..< 3 {
		_ = images.validate_draws(&painter, p.target, {16, 16}, draws[:])
		_ = images.emit_draws(&painter, p.enc, p.target, {16, 16}, draws[:])
	}
	counter: Counter
	failing := mem.Allocator{procedure = counting_allocator, data = &counter}
	saved_alloc := context.allocator
	saved_temp := context.temp_allocator
	context.allocator = failing
	context.temp_allocator = failing
	errors := 0
	for _ in 0 ..< 500 {
		if images.validate_draws(&painter, p.target, {16, 16}, draws[:]) != .None {errors += 1}
		if images.emit_draws(&painter, p.enc, p.target, {16, 16}, draws[:]) != .None {errors += 1}
	}
	context.allocator = saved_alloc
	context.temp_allocator = saved_temp
	check(counter.calls == 0, "allocator traffic in warmed validate/emit loops: %d calls", counter.calls)
	check(errors == 0, "unexpected errors in the allocation loop: %d", errors)
}

case_device_mismatch :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	// Positive control for both one- and multi-device systems. Exercise the
	// public API with a real source and target on the renderer's device.
	pixel := [4]u8{33, 66, 99, 255}
	src, err := images.upload_rgba8(rd.device, 1, 1, 4, pixel[:])
	if !check(err == .None && src != nil, "local device upload") {
		return
	}
	defer src->release()
	local, ready := pass_begin(4, 4, SENTINEL)
	if !check(ready, "local device pass") {
		return
	}
	draw := [1]images.Draw{{texture = src, bounds = {0, 0, 4, 4}, clip = {0, 0, 4, 4}}}
	check(images.validate_draws(&painter, local.target, {4, 4}, draw[:]) == .None, "local device accepted")
	pass_abandon(&local)
	devs := MTL.CopyAllDevices()
	count := 0
	if devs != nil {
		defer devs->release()
		count = int(devs->count())
		fmt.printfln("HARDWARE Metal devices: %d", count)
		found_other := false
		if count > 1 {
			for i in 0 ..< devs->count() {
				other := (^MTL.Device)(devs->object(i))
				if other == nil || other == rd.device {continue}
				found_other = true
				td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, 4, 4, false)
				td->setUsage({.RenderTarget})
				foreign_target := other->newTextureWithDescriptor(td)
				std := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 2, 2, false)
				std->setUsage({.ShaderRead})
				foreign_source := other->newTextureWithDescriptor(std)
				if check(foreign_target != nil && foreign_source != nil, "foreign fixtures") {
					one := [1]images.Draw{{texture = foreign_source, bounds = {0, 0, 2, 2}, clip = {0, 0, 4, 4}}}
					check(images.validate_draws(&painter, foreign_target, {4, 4}, nil) == .Device_Mismatch, "foreign target")
					p, began := pass_begin(4, 4, SENTINEL)
					if began {
						check(images.validate_draws(&painter, p.target, {4, 4}, one[:]) == .Device_Mismatch, "foreign source")
						pass_abandon(&p)
					}
				}
				if foreign_target != nil {foreign_target->release()}
				if foreign_source != nil {foreign_source->release()}
				break
			}
		}
	}
	// Same-device positive control: runs on every machine, so the case always asserts.
	{
		p, began := pass_begin(4, 4, SENTINEL)
		if began {
			std := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 2, 2, false)
			std->setUsage({.ShaderRead})
			own_source := rd.device->newTextureWithDescriptor(std)
			if check(own_source != nil, "same-device source fixture") {
				one := [1]images.Draw{{texture = own_source, bounds = {0, 0, 2, 2}, clip = {0, 0, 4, 4}}}
				check(images.validate_draws(&painter, p.target, {4, 4}, one[:]) == .None, "same-device draw must validate")
				check(images.validate_draws(&painter, p.target, {4, 4}, nil) == .None, "same-device target must validate")
				own_source->release()
			}
			pass_abandon(&p)
		}
	}
	if count <= 1 {
		fmt.println("NOTE single Metal device: real cross-device mismatch not exercised here; forced identities are covered by package tests")
	}
}

// ---------------------------------------------------------------------------------
// Entry
// ---------------------------------------------------------------------------------

main :: proc() {
	only := ""
	list := false
	suite.seed = 1
	for arg in os.args[1:] {
		switch {
		case strings.has_prefix(arg, "--only="):
			only = arg[len("--only="):]
		case arg == "--list":
			list = true
		case strings.has_prefix(arg, "--seed="):
			v, ok := strconv.parse_u64_of_base(arg[len("--seed="):], 10)
			if !ok {
				fmt.eprintln("bad --seed")
				os.exit(2)
			}
			suite.seed = v
		case:
			fmt.eprintln("unknown argument:", arg)
			os.exit(2)
		}
	}
	if list {
		for c in cases {
			fmt.println(c.name)
		}
		return
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	if status, err := metal.renderer_init_checked(&rd); status != .Ready {
		fmt.eprintln("renderer_init failed (a Metal device is required):", err)
		delete(err)
		os.exit(1)
	}
	pe: images.Error
	painter, pe = images.painter_create(rd.device)
	if pe != .None {
		fmt.eprintln("painter_create failed:", pe)
		os.exit(1)
	}
	fmt.printfln("INFO seed=%d only=%q", suite.seed, only)

	ran := 0
	failed := 0
	expectations := 0
	for c in cases {
		if only != "" && c.name != only {
			continue
		}
		suite.current = c.name
		suite.failed = false
		suite.expected = 0
		c.run()
		ran += 1
		expectations += suite.expected
		if suite.expected == 0 {
			fmt.printfln("FAIL %s: case made no expectations", c.name)
			suite.failed = true
		}
		if suite.failed {
			failed += 1
		}
		fmt.printfln("CASE %s %s expectations=%d", c.name, "FAIL" if suite.failed else "PASS", suite.expected)
	}

	images.painter_destroy(&painter)
	metal.renderer_destroy(&rd)

	leaks := len(track.allocation_map)
	if leaks != 0 {
		fmt.printfln("FAIL leak: %d Odin allocations were never freed", leaks)
		failed += 1
	}
	fmt.printfln("SUMMARY cases=%d failed=%d expectations=%d leaks=%d", ran, failed, expectations, leaks)
	if ran == 0 || failed != 0 {
		os.exit(1)
	}
}
