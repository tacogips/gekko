#+test
#+build darwin
package gekko_paths

// Offscreen GPU readback of the production shader and encoder against the independent f64
// oracle in oracle_test.odin. Every fixture runs at 1x, 2x, a fractional 1.25x and an
// unequal rounded scale. The target is a private BGRA8Unorm texture blitted to shared
// storage with 256-byte aligned rows. Only this harness waits for completion. A missing
// GPU, a shader failure or a failed command buffer fails the test.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Gpu :: struct {
	renderer: metal.Renderer,
	painter:  Painter,
}

gpu_init :: proc(t: ^testing.T, g: ^Gpu) -> bool {
	if err := metal.renderer_init(&g.renderer); !testing.expectf(t, err == "", "renderer_init: %s", err) {
		if len(err) > 0 {
			delete(err)
		}
		return false
	}
	if err := painter_init(&g.painter, &g.renderer); !testing.expectf(t, err == .None, "painter_init: %v %s", err, painter_detail(&g.painter)) {
		painter_destroy(&g.painter)
		metal.renderer_destroy(&g.renderer)
		return false
	}
	return true
}

gpu_destroy :: proc(g: ^Gpu) {
	painter_destroy(&g.painter)
	metal.renderer_destroy(&g.renderer)
}

// RGBA bytes, tightly packed, temp-allocated.
Image :: struct {
	w, h: int,
	px:   []u8,
}

CLEAR_COLOR :: [4]f32{0.2, 0.4, 0.6, 1}

@(private = "file")
clear_mtl :: proc(c: [4]f32) -> MTL.ClearColor {
	return MTL.ClearColor{f64(c[0]), f64(c[1]), f64(c[2]), f64(c[3])}
}

@(private = "file")
clear_bytes :: proc(w, h: int, c: [4]f32) -> []u8 {
	out := make([]u8, w * h * 4, context.temp_allocator)
	for i in 0 ..< w * h {
		for k in 0 ..< 4 {
			out[4 * i + k] = u8(math.round(255 * f64(c[k])))
		}
	}
	return out
}

@(private = "file")
make_texture :: proc(g: ^Gpu, w, h: int) -> ^MTL.Texture {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	return g.renderer.device->newTextureWithDescriptor(td)
}

@(private = "file")
align256 :: proc(v: int) -> int {
	return (v + 255) / 256 * 256
}

// Blits `tex` into shared storage after the pass already encoded on `cmd`, commits and
// waits. Returns an RGBA copy. Only tests may wait.
@(private = "file")
finish_and_read :: proc(t: ^testing.T, g: ^Gpu, cmd: ^MTL.CommandBuffer, tex: ^MTL.Texture, w, h: int) -> (img: Image, ok: bool) {
	stride := align256(4 * w)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer") {return}
	defer buffer->release()
	blit := cmd->blitCommandEncoder()
	if !testing.expect(t, blit != nil, "blit encoder") {return}
	blit->copyFromTexture(tex, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(w), NS.UInteger(h), 1}, buffer, 0, NS.UInteger(stride), NS.UInteger(stride * h))
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expectf(t, cmd->status() == .Completed, "command status %v", cmd->status()) {return}
	bytes := ([^]byte)(buffer->contents())[:stride * h]
	img = Image {
		w  = w,
		h  = h,
		px = make([]u8, w * h * 4, context.temp_allocator),
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			o := y * stride + 4 * x
			d := 4 * (y * w + x)
			img.px[d + 0] = bytes[o + 2] // BGRA -> RGBA
			img.px[d + 1] = bytes[o + 1]
			img.px[d + 2] = bytes[o + 0]
			img.px[d + 3] = bytes[o + 3]
		}
	}
	return img, true
}

// One standalone Clear/Store pass through `encode_paths`, then readback.
@(private = "file")
render_draws :: proc(t: ^testing.T, g: ^Gpu, target: Target, draws: []Draw, stats: ^Path_Stats = nil) -> (img: Image, ok: bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	tex := make_texture(g, target.pixels.x, target.pixels.y)
	if !testing.expect(t, tex != nil, "texture") {return}
	defer tex->release()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {return}
	err := encode_paths(&g.painter, cmd, rpd, target, draws, clear_mtl(CLEAR_COLOR), stats)
	if !testing.expectf(t, err == .None, "encode_paths: %v", err) {return}
	return finish_and_read(t, g, cmd, tex, target.pixels.x, target.pixels.y)
}

// ---------------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------------

EXACT_TOL :: 2
SOFT_TOL :: 80 // about 5/16 of a byte range: up to a few boundary samples differ

@(private = "file")
compare_images :: proc(t: ^testing.T, label: string, got, want: Image, mask: []bool) {
	if !testing.expectf(t, got.w == want.w && got.h == want.h, "%s: size mismatch", label) {return}
	worst, wx, wy, wc, wg, ww := 0, 0, 0, 0, 0, 0
	for y in 0 ..< got.h {
		for x in 0 ..< got.w {
			lim := EXACT_TOL
			if mask != nil && mask[y * got.w + x] {lim = SOFT_TOL}
			for c in 0 ..< 4 {
				i := 4 * (y * got.w + x) + c
				d := abs(int(got.px[i]) - int(want.px[i]))
				if d - lim > worst {
					worst, wx, wy, wc, wg, ww = d - lim, x, y, c, int(got.px[i]), int(want.px[i])
				}
			}
		}
	}
	testing.expectf(t, worst == 0, "%s: worst pixel (%d,%d) channel %d got %d want %d (excess %d)", label, wx, wy, wc, wg, ww, worst)
}

// ---------------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------------

Layer :: struct {
	cmds:  []Command,
	style: Style,
	color: [4]f32,
	clip:  metal.Rect,
	share: int, // 1-based index of an earlier layer whose prepared object is drawn again
}

Fixture :: struct {
	name:   string,
	layers: []Layer,
	soft:   bool, // curved or round: boundary pixels get a wider tolerance
	empty:  bool, // nothing may be painted
}

FULL_CLIP :: metal.Rect{-10, -10, 200, 200}

Config :: struct {
	name:   string,
	pixels: [2]int,
	off:    Point,
}

@(private = "file")
CONFIGS := [?]Config {
	{"1x", {24, 20}, {0, 0}},
	{"2x", {48, 40}, {0, 0}},
	{"1.25x", {30, 25}, {0.013, 0.017}},
	{"unequal", {31, 26}, {0.011, 0.019}},
}

RED :: [4]f32{0.9, 0.1, 0.1, 1}
BLUE :: [4]f32{0.1, 0.2, 0.9, 1}
GREEN :: [4]f32{0.1, 0.8, 0.2, 1}
YELLOW :: [4]f32{0.9, 0.8, 0.1, 1}
RED_T :: [4]f32{0.9, 0.1, 0.1, 0.5}
BLUE_T :: [4]f32{0.1, 0.2, 0.9, 0.5}
YELLOW_T :: [4]f32{0.9, 0.8, 0.1, 0.5}

@(private = "file")
cmd_at :: proc(o: Point, verb: Verb, xy: ..f64) -> Command {
	c := Command {
		verb = verb,
	}
	for i := 0; i + 1 < len(xy) && i / 2 < 3; i += 2 {
		c.p[i / 2] = {xy[i] + o.x, xy[i + 1] + o.y}
	}
	return c
}

@(private = "file")
poly_cmds :: proc(o: Point, closed: bool, xy: ..f64) -> []Command {
	out := make([dynamic]Command, context.temp_allocator)
	for i := 0; i + 1 < len(xy); i += 2 {
		verb := Verb.Line
		if i == 0 {verb = .Move}
		append(&out, cmd_at(o, verb, xy[i], xy[i + 1]))
	}
	if closed {append(&out, Command{verb = .Close})}
	return out[:]
}

@(private = "file")
join_cmds :: proc(parts: ..[]Command) -> []Command {
	out := make([dynamic]Command, context.temp_allocator)
	for p in parts {
		for c in p {append(&out, c)}
	}
	return out[:]
}

@(private = "file")
rect_cw :: proc(o: Point, x0, y0, x1, y1: f64) -> []Command {
	return poly_cmds(o, true, x0, y0, x1, y0, x1, y1, x0, y1)
}

@(private = "file")
rect_ccw :: proc(o: Point, x0, y0, x1, y1: f64) -> []Command {
	return poly_cmds(o, true, x0, y0, x0, y1, x1, y1, x1, y0)
}

@(private = "file")
ellipse_cubics :: proc(o: Point, cx, cy, rx, ry: f64) -> []Command {
	k := 0.5522847498307936
	return slice.clone(
		[]Command {
			cmd_at(o, .Move, cx + rx, cy),
			cmd_at(o, .Cubic, cx + rx, cy + k * ry, cx + k * rx, cy + ry, cx, cy + ry),
			cmd_at(o, .Cubic, cx - k * rx, cy + ry, cx - rx, cy + k * ry, cx - rx, cy),
			cmd_at(o, .Cubic, cx - rx, cy - k * ry, cx - k * rx, cy - ry, cx, cy - ry),
			cmd_at(o, .Cubic, cx + k * rx, cy - ry, cx + rx, cy - k * ry, cx + rx, cy),
			Command{verb = .Close},
		},
		context.temp_allocator,
	)
}

// 28-step polyline that returns exactly to its first point (open, not closed).
@(private = "file")
ellipse_lines :: proc(o: Point, cx, cy, rx, ry: f64) -> []Command {
	out := make([dynamic]Command, context.temp_allocator)
	n := 28
	for i in 0 ..= n {
		a := 2 * math.PI * f64(i) / f64(n)
		x, y := cx + rx * math.cos(a), cy + ry * math.sin(a)
		if i == n {
			x, y = cx + rx, cy
		}
		verb := Verb.Line
		if i == 0 {verb = .Move}
		append(&out, cmd_at(o, verb, x, y))
	}
	return out[:]
}

@(private = "file")
stroke :: proc(width: f64, cap := Cap_Style.Butt, join := Join_Style.Miter, limit := 4.0, dash: []f64 = nil, phase := 0.0) -> Style {
	return Stroke_Style{width = width, cap = cap, join = join, miter_limit = limit, dash = slice.clone(dash, context.temp_allocator), phase = phase}
}

@(private = "file")
layer :: proc(cmds: []Command, style: Style, color: [4]f32, clip := FULL_CLIP) -> Layer {
	return Layer{cmds = cmds, style = style, color = color, clip = clip}
}

@(private = "file")
add_fixture :: proc(fx: ^[dynamic]Fixture, name: string, soft: bool, layers: ..Layer) {
	append(fx, Fixture{name = name, soft = soft, layers = slice.clone(layers, context.temp_allocator)})
}

@(private = "file")
fill_fixtures :: proc(fx: ^[dynamic]Fixture, o: Point) {
	eo, nz := fill_style(.Even_Odd), fill_style(.Nonzero)
	add_fixture(fx, "fill_rect_eo", false, layer(rect_cw(o, 3, 3, 15, 13), eo, RED))
	add_fixture(fx, "fill_rect_fractional_edges", false, layer(rect_cw(o, 2.5, 3.5, 15.25, 13.75), nz, RED))
	outer := rect_cw(o, 2, 2, 22, 18)
	same := join_cmds(outer, rect_cw(o, 6, 6, 18, 14))
	opp := join_cmds(outer, rect_ccw(o, 6, 6, 18, 14))
	add_fixture(fx, "nested_same_eo", false, layer(same, eo, RED))
	add_fixture(fx, "nested_same_nz", false, layer(same, nz, RED))
	add_fixture(fx, "nested_opposite_eo", false, layer(opp, eo, RED))
	add_fixture(fx, "nested_opposite_nz", false, layer(opp, nz, RED))
	bow := poly_cmds(o, true, 3, 3, 21, 17, 21, 3, 3, 17)
	add_fixture(fx, "bowtie_eo", false, layer(bow, eo, BLUE))
	add_fixture(fx, "bowtie_nz", false, layer(bow, nz, BLUE))
	islands := join_cmds(rect_cw(o, 2, 2, 9, 9), rect_cw(o, 12, 11, 21, 18))
	add_fixture(fx, "islands_eo", false, layer(islands, eo, GREEN))
	twice := join_cmds(rect_cw(o, 4, 4, 18, 14), rect_cw(o, 4, 4, 18, 14))
	add_fixture(fx, "double_trace_nz", false, layer(twice, nz, RED_T))
	add_fixture(fx, "double_trace_eo", false, layer(twice, eo, RED_T))
	fx^[len(fx^) - 1].empty = true
	add_fixture(fx, "offscreen_enclosing_nz", false, layer(rect_cw(o, -50, -50, 80, 80), nz, YELLOW_T))
	add_fixture(fx, "offscreen_edge_left_of_target", false, layer(rect_cw(o, -30, 2, -5, 9), nz, YELLOW_T))
	fx^[len(fx^) - 1].empty = true
	add_fixture(fx, "horizontal_extrema", false, layer(poly_cmds(o, true, 3, 4, 20, 4, 20, 4, 14, 16, 3, 16), eo, GREEN))
	add_fixture(fx, "circle_fill", true, layer(ellipse_cubics(o, 12, 10, 7, 6), nz, RED))
	quad := join_cmds(poly_cmds(o, false, 3, 16), []Command{cmd_at(o, .Quadratic, 12, -4, 21, 16), Command{verb = .Close}})
	add_fixture(fx, "quadratic_fill", true, layer(quad, eo, BLUE))
}

@(private = "file")
stroke_fixtures :: proc(fx: ^[dynamic]Fixture, o: Point) {
	caps := [3]Cap_Style{.Butt, .Square, .Round}
	add_fixture(
		fx,
		"caps",
		true,
		layer(poly_cmds(o, false, 4, 4, 20, 4), stroke(3, caps[0]), RED),
		layer(poly_cmds(o, false, 4, 10, 20, 10), stroke(3, caps[1]), GREEN),
		layer(poly_cmds(o, false, 4, 16, 20, 16), stroke(3, caps[2]), BLUE),
	)
	vee :: proc(o: Point, x0: f64) -> []Command {
		return poly_cmds(o, false, x0 + 0.5, 12, x0 + 3, 3, x0 + 5.5, 12)
	}
	// Interior angle 31 degrees: miter ratio about 3.7. Limit 3 bevels, limit 4 mitres.
	add_fixture(
		fx,
		"joins_exact",
		false,
		layer(vee(o, 0), stroke(1.5, .Butt, .Miter, 3), RED),
		layer(vee(o, 6), stroke(1.5, .Butt, .Miter, 4), GREEN),
		layer(vee(o, 12), stroke(1.5, .Butt, .Bevel), BLUE),
		layer(vee(o, 18), stroke(1.5, .Square, .Miter, 4), YELLOW),
	)
	add_fixture(fx, "join_round", true, layer(vee(o, 3), stroke(1.5, .Butt, .Round), RED), layer(poly_cmds(o, false, 12, 14, 20, 14, 20, 18), stroke(2, .Round, .Round), BLUE))
	add_fixture(
		fx,
		"reversal",
		true,
		layer(poly_cmds(o, false, 4, 4, 12, 4, 4, 4), stroke(3, .Butt, .Miter), RED),
		layer(poly_cmds(o, false, 4, 10, 12, 10, 4, 10), stroke(3, .Butt, .Bevel), GREEN),
		layer(poly_cmds(o, false, 4, 16, 12, 16, 4, 16), stroke(3, .Butt, .Round), BLUE),
	)
	add_fixture(fx, "zero_width_and_collapsed", false, layer(poly_cmds(o, false, 3, 3, 20, 3), stroke(0), RED), layer(poly_cmds(o, false, 5, 5, 5, 5), stroke(4, .Round, .Round), BLUE))
	fx^[len(fx^) - 1].empty = true
	add_fixture(
		fx,
		"open_versus_closed",
		false,
		layer(poly_cmds(o, true, 2, 3, 9, 3, 9, 10, 2, 10), stroke(2, .Butt, .Miter), RED),
		layer(poly_cmds(o, false, 13, 3, 20, 3, 20, 10, 13, 10, 13, 3), stroke(2, .Butt, .Miter), BLUE),
	)
	arrow := join_cmds(poly_cmds(o, false, 3, 10, 20, 10), poly_cmds(o, false, 14, 5, 20, 10), poly_cmds(o, false, 14, 15, 20, 10))
	add_fixture(fx, "arrow_single_alpha", true, layer(arrow, stroke(2, .Round, .Round), BLUE_T))
	// Wide enough that interior pixels lie outside the 3x3 boundary mask and are checked
	// at EXACT_TOL, so double blending at the arrowhead junction cannot hide.
	add_fixture(fx, "arrow_wide_single_alpha", true, layer(arrow, stroke(6, .Round, .Round), BLUE_T))
	add_fixture(fx, "freehand_crossing_single_alpha", false, layer(poly_cmds(o, false, 3, 3, 20, 17, 20, 3, 3, 17), stroke(3, .Butt, .Bevel), RED_T))
	add_fixture(fx, "ellipse_stroke", true, layer(ellipse_cubics(o, 12, 10, 9, 6), stroke(2), GREEN), layer(ellipse_lines(o, 12, 10, 5, 3), stroke(1.5), BLUE))
	lasso_quad := rect_cw(o, 4, 4, 18, 14)
	add_fixture(fx, "lasso", false, layer(lasso_quad, fill_style(), BLUE_T), layer(poly_cmds(o, false, 4, 4, 18, 14), stroke(1, .Butt, .Miter), [4]f32{0.9, 0.1, 0.1, 0.9}))
	add_fixture(fx, "fill_then_outline", false, layer(rect_cw(o, 3, 3, 15, 13), fill_style(), YELLOW_T), layer(rect_cw(o, 3, 3, 15, 13), stroke(2, .Butt, .Miter), BLUE_T))
}

@(private = "file")
dash_fixtures :: proc(fx: ^[dynamic]Fixture, o: Point) {
	add_fixture(
		fx,
		"dash_lines",
		false,
		layer(poly_cmds(o, false, 2, 3, 22, 3), stroke(2, .Butt, .Miter, 4, []f64{3, 2}), RED),
		layer(poly_cmds(o, false, 2, 6.5, 22, 6.5), stroke(1.5, .Butt, .Miter, 4, []f64{3}), GREEN),
		layer(poly_cmds(o, false, 2, 10, 22, 10), stroke(2, .Butt, .Miter, 4, []f64{3, 2}, 1.5), BLUE),
		layer(poly_cmds(o, false, 2, 13.5, 22, 13.5), stroke(1.5, .Butt, .Miter, 4, []f64{3, 2}, -1), YELLOW),
		layer(poly_cmds(o, false, 2, 17, 22, 17), stroke(2, .Square, .Miter, 4, []f64{3, 2}, 11), RED),
	)
	add_fixture(
		fx,
		"dash_vertex_cut",
		false,
		layer(poly_cmds(o, false, 2, 4, 12, 4, 12, 16), stroke(2, .Butt, .Miter, 4, []f64{10, 2}), RED),
		layer(poly_cmds(o, false, 14, 4, 20, 4, 20, 16), stroke(2, .Butt, .Miter, 4, []f64{9, 2}), BLUE),
	)
	add_fixture(fx, "dash_closed_seam", false, layer(rect_cw(o, 3, 3, 13, 11), stroke(2, .Butt, .Miter, 4, []f64{20, 4}), RED), layer(rect_cw(o, 15, 3, 21, 11), stroke(1.5, .Butt, .Miter, 4, []f64{200, 1}), BLUE))
	add_fixture(fx, "dash_multiple_contours", false, layer(join_cmds(poly_cmds(o, false, 2, 4, 12, 4), poly_cmds(o, false, 2, 10, 12, 10), poly_cmds(o, false, 14, 4, 14, 17)), stroke(2, .Butt, .Miter, 4, []f64{3, 2}), GREEN))
	add_fixture(
		fx,
		"dash_clipped_start",
		false,
		layer(poly_cmds(o, false, -10, 6, 22, 6), stroke(2, .Butt, .Miter, 4, []f64{3, 2}), RED, metal.Rect{4.3 + o.x, -1, 15, 30}),
		layer(poly_cmds(o, false, 2, 14, 22, 14), stroke(2, .Square, .Miter, 4, []f64{3, 2}, 1), BLUE, metal.Rect{-3 + o.x, 10.4 + o.y, 14.2, 8}),
	)
	add_fixture(fx, "dash_curve_and_dots", true, layer(ellipse_cubics(o, 12, 10, 8, 6), stroke(2, .Butt, .Miter, 4, []f64{4, 3}), RED), layer(poly_cmds(o, false, 4, 18, 20, 18), stroke(1, .Round, .Round, 4, []f64{0.01, 3}), BLUE))
}

@(private = "file")
clip_and_order_fixtures :: proc(fx: ^[dynamic]Fixture, o: Point) {
	big := rect_cw(o, 1, 1, 23, 19)
	eo := fill_style()
	add_fixture(fx, "clip_fractional_all_sides", false, layer(big, eo, RED, metal.Rect{4.3 + o.x, 3.7 + o.y, 5.1, 6.4}))
	add_fixture(fx, "clip_negative_origin", false, layer(big, eo, GREEN, metal.Rect{-5 + o.x, -5 + o.y, 12.3, 10.6}))
	add_fixture(fx, "clip_past_far_edges", false, layer(big, eo, BLUE, metal.Rect{18.6 + o.x, 14.3 + o.y, 20, 20}))
	add_fixture(fx, "clip_empty_extent", false, layer(big, eo, RED, metal.Rect{5, 5, 0, 4}), layer(big, eo, RED, metal.Rect{5, 5, 4, 0}))
	fx^[len(fx^) - 1].empty = true
	add_fixture(fx, "clip_stroke", false, layer(poly_cmds(o, true, 2, 2, 22, 2, 22, 18, 2, 18), stroke(3, .Butt, .Miter), YELLOW, metal.Rect{3.3 + o.x, 1.2 + o.y, 15.6, 12.1}))
	a, b := rect_cw(o, 2, 2, 14, 14), rect_cw(o, 8, 6, 20, 18)
	add_fixture(fx, "order_red_then_blue", false, layer(a, eo, RED_T), layer(b, eo, BLUE_T))
	add_fixture(fx, "order_blue_then_red", false, layer(b, eo, BLUE_T), layer(a, eo, RED_T))
	rep := layer(a, eo, RED_T)
	again := layer(a, eo, RED_T)
	again.share = 1
	add_fixture(fx, "repeat_same_prepared", false, rep, again)
}

build_fixtures :: proc(o: Point) -> [dynamic]Fixture {
	fx := make([dynamic]Fixture, context.temp_allocator)
	fill_fixtures(&fx, o)
	stroke_fixtures(&fx, o)
	dash_fixtures(&fx, o)
	clip_and_order_fixtures(&fx, o)
	return fx
}

// Expected image from the oracle for the given layers.
@(private = "file")
expected_image :: proc(target: Target, layers: []Layer, soft: bool) -> (img: Image, mask: []bool, painted: bool) {
	w, h := target.pixels.x, target.pixels.y
	img = Image {
		w  = w,
		h  = h,
		px = clear_bytes(w, h, CLEAR_COLOR),
	}
	covs := make([][]u8, len(layers), context.temp_allocator)
	for l, i in layers {
		covs[i] = oracle_coverage(l.cmds, l.style, target, l.clip)
		oracle_compose(img.px, covs[i], l.color)
		for c in covs[i] {
			if c != 0 {painted = true}
		}
	}
	if soft {
		mask = oracle_boundary_mask(covs, w, h)
	}
	return
}

@(private = "file")
run_fixture :: proc(t: ^testing.T, g: ^Gpu, fx: Fixture, cfg: Config) {
	target := Target {
		logical = {24, 20},
		pixels  = cfg.pixels,
	}
	label := fmt.tprintf("%s@%s", fx.name, cfg.name)
	n := len(fx.layers)
	prepared := make([]Prepared, n, context.temp_allocator)
	draws := make([]Draw, n, context.temp_allocator)
	defer for &p in prepared {prepared_destroy(&p)}
	for l, i in fx.layers {
		if l.share > 0 {
			draws[i] = Draw {
				prepared = &prepared[l.share - 1],
				clip     = l.clip,
				color    = l.color,
			}
			continue
		}
		err := prepare(&g.painter, target, l.cmds, l.style, &prepared[i])
		if !testing.expectf(t, err == .None, "%s: prepare layer %d: %v", label, i, err) {return}
		draws[i] = Draw {
			prepared = &prepared[i],
			clip     = l.clip,
			color    = l.color,
		}
	}
	got, ok := render_draws(t, g, target, draws)
	if !ok {return}
	want, mask, painted := expected_image(target, fx.layers, fx.soft)
	if fx.empty {
		testing.expectf(t, !painted, "%s: oracle painted something", label)
		clear := clear_bytes(target.pixels.x, target.pixels.y, CLEAR_COLOR)
		testing.expectf(t, slice.equal(got.px, clear), "%s: expected untouched clear bytes", label)
		return
	}
	testing.expectf(t, painted, "%s: oracle painted nothing (vacuous fixture)", label)
	compare_images(t, label, got, want, mask)
}

@(private = "file")
run_fixture_subset :: proc(t: ^testing.T, first, last: string) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	started := false
	for cfg in CONFIGS {
		fixtures := build_fixtures(cfg.off)
		started = false
		for fx in fixtures {
			if fx.name == first {started = true}
			if started {run_fixture(t, &g, fx, cfg)}
			if fx.name == last {started = false}
		}
	}
}

@(test)
readback_fills :: proc(t: ^testing.T) {
	run_fixture_subset(t, "fill_rect_eo", "quadratic_fill")
}

@(test)
readback_strokes :: proc(t: ^testing.T) {
	run_fixture_subset(t, "caps", "fill_then_outline")
}

@(test)
readback_dashes :: proc(t: ^testing.T) {
	run_fixture_subset(t, "dash_lines", "dash_curve_and_dots")
}

@(test)
readback_clip_and_order :: proc(t: ^testing.T) {
	run_fixture_subset(t, "clip_fractional_all_sides", "repeat_same_prepared")
}

// ---------------------------------------------------------------------------------
// Shared encoder: quad, path, quad with a prior narrow scissor
// ---------------------------------------------------------------------------------

@(private = "file")
quad_cov :: proc(q: metal.Quad, target: Target) -> []u8 {
	w, h := target.pixels.x, target.pixels.y
	cov := make([]u8, w * h, context.temp_allocator)
	box, ok := metal.quad_pixel_box(q, target.logical.x, target.logical.y, w, h)
	if !ok {return cov}
	for y in box.top ..< box.bottom {
		for x in box.left ..< box.right {cov[y * w + x] = 16}
	}
	return cov
}

@(test)
quad_path_quad_on_one_encoder :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	for cfg in CONFIGS {
		target := Target {
			logical = {24, 20},
			pixels  = cfg.pixels,
		}
		o := cfg.off
		label := fmt.tprintf("mixed@%s", cfg.name)
		pa, pb: Prepared
		defer prepared_destroy(&pa)
		defer prepared_destroy(&pb)
		cmds_a := rect_cw(o, 3, 3, 16, 14)
		cmds_b := poly_cmds(o, false, 2, 16, 22, 4)
		style_b := stroke(3, .Square, .Miter)
		if !testing.expect_value(t, prepare(&g.painter, target, cmds_a, fill_style(), &pa), Error.None) {return}
		if !testing.expect_value(t, prepare(&g.painter, target, cmds_b, style_b, &pb), Error.None) {return}
		draws := []Draw {
			{prepared = &pa, clip = FULL_CLIP, color = RED_T},
			{prepared = &pb, clip = metal.Rect{1 + o.x, 1 + o.y, 20, 17}, color = BLUE_T},
		}
		first := []metal.Quad{{bounds = {0, 0, 24, 20}, clip = {0, 0, 24, 20}, rgba = {0.1, 0.5, 0.1, 1}}}
		last := []metal.Quad{{bounds = {6, 2, 14, 18}, clip = {0, 0, 24, 20}, rgba = {0.9, 0.9, 0.9, 0.4}}}

		pool := NS.AutoreleasePool.alloc()->init()
		tex := make_texture(&g, target.pixels.x, target.pixels.y)
		if !testing.expect(t, tex != nil, "texture") {
			pool->drain()
			return
		}
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor(clear_mtl(CLEAR_COLOR))
		cmd := g.renderer.queue->commandBuffer()
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		w, h := target.pixels.x, target.pixels.y
		enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
		metal.emit_quads(&g.renderer, enc, target.logical, target.pixels, first, nil)
		// A previous sprite can leave a narrow scissor behind.
		enc->setScissorRect(MTL.ScissorRect{x = 2, y = 2, width = 3, height = 3})

		// An invalid final draw rejects the whole slice before any setter or binding.
		bad := []Draw{draws[0], draws[1], {prepared = &pa, clip = FULL_CLIP, color = {math.nan_f32(), 0, 0, 1}}}
		stats: Path_Stats
		testing.expect_value(t, emit_paths(&g.painter, enc, target, bad, &stats), Error.Bad_Input)
		testing.expect_value(t, stats.draws, 0)

		testing.expect_value(t, emit_paths(&g.painter, enc, target, draws, &stats), Error.None)
		testing.expect_value(t, stats.draws, 2)
		// An empty borrow touches nothing and succeeds.
		testing.expect_value(t, emit_paths(&g.painter, enc, target, nil, &stats), Error.None)
		testing.expect_value(t, stats.draws, 2)
		metal.emit_quads(&g.renderer, enc, target.logical, target.pixels, last, nil)
		enc->endEncoding()
		got, ok := finish_and_read(t, &g, cmd, tex, w, h)
		tex->release()
		pool->drain()
		if !ok {return}

		img := Image {
			w  = w,
			h  = h,
			px = clear_bytes(w, h, CLEAR_COLOR),
		}
		oracle_compose(img.px, quad_cov(first[0], target), first[0].rgba)
		oracle_compose(img.px, oracle_coverage(cmds_a, fill_style(), target, FULL_CLIP), RED_T)
		oracle_compose(img.px, oracle_coverage(cmds_b, style_b, target, draws[1].clip), BLUE_T)
		oracle_compose(img.px, quad_cov(last[0], target), last[0].rgba)
		compare_images(t, label, got, img, nil)
	}
}

// ---------------------------------------------------------------------------------
// Rejection atomicity
// ---------------------------------------------------------------------------------

@(private = "file")
SENTINEL_CLEAR :: MTL.ClearColor{0.7, 0.1, 0.2, 0.3}

@(private = "file")
seed_descriptor :: proc(rpd: ^MTL.RenderPassDescriptor, tex: ^MTL.Texture) -> ^MTL.RenderPassColorAttachmentDescriptor {
	att := rpd->colorAttachments()->object(0)
	att->setTexture(tex)
	att->setLoadAction(.DontCare)
	att->setStoreAction(.DontCare)
	att->setClearColor(SENTINEL_CLEAR)
	return att
}

@(private = "file")
expect_untouched :: proc(t: ^testing.T, att: ^MTL.RenderPassColorAttachmentDescriptor, what: string) {
	testing.expectf(t, att->loadAction() == .DontCare, "%s: load action changed", what)
	testing.expectf(t, att->storeAction() == .DontCare, "%s: store action changed", what)
	testing.expectf(t, att->clearColor() == SENTINEL_CLEAR, "%s: clear color changed", what)
}

@(test)
rejection_leaves_descriptor_and_stream_untouched :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	cmds := rect_cw({}, 3, 3, 15, 13)
	good: Prepared
	defer prepared_destroy(&good)
	if !testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &good), Error.None) {return}
	stale: Prepared
	if !testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &stale), Error.None) {return}
	prepared_destroy(&stale)

	tex := make_texture(&g, 24, 20)
	small := make_texture(&g, 10, 10)
	defer tex->release()
	defer small->release()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := seed_descriptor(rpd, tex)
	cmd := g.renderer.queue->commandBuffer()
	nan := math.nan_f32()
	inf := math.inf_f64(1)
	clear := clear_mtl(CLEAR_COLOR)
	ok_draw := Draw {
		prepared = &good,
		clip     = FULL_CLIP,
		color    = RED,
	}

	Case :: struct {
		name:  string,
		draws: []Draw,
		want:  Error,
	}
	other_target := Target {
		logical = {25, 20},
		pixels  = {24, 20},
	}
	cases := []Case {
		{"nan color", {{prepared = &good, clip = FULL_CLIP, color = {nan, 0, 0, 1}}}, .Bad_Input},
		{"color above one", {{prepared = &good, clip = FULL_CLIP, color = {1.5, 0, 0, 1}}}, .Bad_Input},
		{"negative clip width", {{prepared = &good, clip = {0, 0, -1, 5}, color = RED}}, .Bad_Input},
		{"nan clip", {{prepared = &good, clip = {math.nan_f64(), 0, 5, 5}, color = RED}}, .Bad_Input},
		{"infinite far edge", {{prepared = &good, clip = {1e308, 0, 1e308, 5}, color = RED}}, .Bad_Input},
		{"nil prepared", {{prepared = nil, clip = FULL_CLIP, color = RED}}, .Bad_Input},
		{"stale owner", {{prepared = &stale, clip = FULL_CLIP, color = RED}}, .Not_Ready},
		{"invalid final draw", {ok_draw, ok_draw, {prepared = &good, clip = FULL_CLIP, color = {0, 0, 0, nan}}}, .Bad_Input},
		{"late transparent invalid clip", {ok_draw, {prepared = &good, clip = {0, 0, 5, inf}, color = {0, 0, 0, 0}}}, .Bad_Input},
	}
	for c in cases {
		stats: Path_Stats
		err := encode_paths(&g.painter, cmd, rpd, target, c.draws, clear, &stats)
		testing.expectf(t, err == c.want, "%s: got %v want %v", c.name, err, c.want)
		testing.expectf(t, stats.draws == 0, "%s: work was issued", c.name)
		expect_untouched(t, att, c.name)
		testing.expectf(t, cmd->status() == .NotEnqueued, "%s: command buffer changed", c.name)
	}

	// Target mismatch and device mismatch.
	err := encode_paths(&g.painter, cmd, rpd, other_target, {ok_draw}, clear)
	testing.expect_value(t, err, Error.Bad_Input)
	expect_untouched(t, att, "target mismatch")
	saved := good.device
	good.device = (^MTL.Device)(uintptr(0x10))
	err = encode_paths(&g.painter, cmd, rpd, target, {ok_draw}, clear)
	good.device = saved
	testing.expect_value(t, err, Error.Metal)
	expect_untouched(t, att, "device mismatch")

	// Incompatible attachments.
	wrong := Target {
		logical = {24, 20},
		pixels  = {10, 10},
	}
	att->setTexture(small)
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {ok_draw}, clear), Error.Unsupported_Target)
	expect_untouched(t, att, "texture size")
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, wrong, {ok_draw}, clear), Error.Bad_Input)
	expect_untouched(t, att, "prepared for another target")
	att->setTexture(tex)
	extra := rpd->colorAttachments()->object(1)
	extra->setTexture(tex)
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {ok_draw}, clear), Error.Unsupported_Target)
	expect_untouched(t, att, "extra attachment")
	extra->setTexture(nil)

	// Nonfinite clear, nil arguments and unready painter.
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {ok_draw}, MTL.ClearColor{math.nan_f64(), 0, 0, 1}), Error.Bad_Input)
	testing.expect_value(t, encode_paths(&g.painter, nil, rpd, target, {ok_draw}, clear), Error.Bad_Input)
	testing.expect_value(t, encode_paths(&g.painter, cmd, nil, target, {ok_draw}, clear), Error.Bad_Input)
	empty_painter: Painter
	testing.expect_value(t, encode_paths(&empty_painter, cmd, rpd, target, {ok_draw}, clear), Error.Not_Ready)
	expect_untouched(t, att, "nil and unready")

	// Per-call budgets at the limit and one over.
	saved_limits := g.painter.limits
	g.painter.limits.draws = 1
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {ok_draw, ok_draw}, clear), Error.Limit)
	g.painter.limits = saved_limits
	probe: Path_Stats
	// Success path with the same encoder: the command buffer is still usable.
	// Seed the load actions as the caller would; encode_paths sets Clear/Store itself.
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {ok_draw}, clear, &probe), Error.None)
	testing.expect_value(t, probe.draws, 1)
	cmd->commit()
	cmd->waitUntilCompleted()
	testing.expect(t, cmd->status() == .Completed, "same command buffer completes after rejections")

	// Work budget: exactly the measured work passes, one less is rejected.
	work := probe.sample_work
	testing.expect(t, work > 0, "work is measured")
	g.painter.limits.sample_tests = work - 1
	cmd2 := g.renderer.queue->commandBuffer()
	rpd2 := MTL.RenderPassDescriptor.renderPassDescriptor()
	seed_descriptor(rpd2, tex)
	testing.expect_value(t, encode_paths(&g.painter, cmd2, rpd2, target, {ok_draw}, clear), Error.Limit)
	g.painter.limits.sample_tests = work
	testing.expect_value(t, encode_paths(&g.painter, cmd2, rpd2, target, {ok_draw}, clear), Error.None)
	cmd2->commit()
	cmd2->waitUntilCompleted()
}

@(test)
nil_encoder_rolls_back_descriptor :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	tex := make_texture(&g, 24, 20)
	defer tex->release()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := seed_descriptor(rpd, tex)
	cmd := g.renderer.queue->commandBuffer()
	g.painter.inject.fail_encoder = true
	err := encode_paths(&g.painter, cmd, rpd, target, nil, clear_mtl(CLEAR_COLOR))
	testing.expect_value(t, err, Error.Metal)
	expect_untouched(t, att, "nil encoder")
	testing.expect(t, cmd->status() == .NotEnqueued, "no encoder was created")
	g.painter.inject.fail_encoder = false
	testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, nil, clear_mtl(CLEAR_COLOR)), Error.None)
	cmd->commit()
	cmd->waitUntilCompleted()
	testing.expect(t, cmd->status() == .Completed, "same command buffer still works")
}

@(test)
empty_draw_slice_still_clears :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	img, ok := render_draws(t, &g, target, nil)
	if !ok {return}
	testing.expect(t, slice.equal(img.px, clear_bytes(24, 20, CLEAR_COLOR)), "clear bytes only")
	// A prepared path with nothing visible owns no buffers and draws nothing.
	empty: Prepared
	defer prepared_destroy(&empty)
	testing.expect_value(t, prepare(&g.painter, target, {{verb = .Move, p = {{3, 3}, {}, {}}}}, fill_style(), &empty), Error.None)
	testing.expect(t, empty.state == .Ready && empty.edges == nil && empty.edge_count == 0, "valid empty result")
	img, ok = render_draws(t, &g, target, {{prepared = &empty, clip = FULL_CLIP, color = RED}})
	if !ok {return}
	testing.expect(t, slice.equal(img.px, clear_bytes(24, 20, CLEAR_COLOR)), "empty prepared paints nothing")
}

// ---------------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------------

@(test)
lifecycle_and_double_destroy :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer free_all(context.temp_allocator)
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	cmds := rect_cw({}, 3, 3, 15, 13)
	pr: Prepared
	testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &pr), Error.None)
	testing.expect(t, pr.edges != nil && pr.offsets != nil && pr.indices != nil, "buffers")
	testing.expect_value(t, pr.edge_count, 2)
	// A live owner cannot be initialized twice, and the first stays intact.
	edges := pr.edges
	testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &pr), Error.Already_Initialized)
	testing.expect(t, pr.edges == edges, "live owner unchanged")
	testing.expect_value(t, painter_init(&g.painter, &g.renderer), Error.Already_Initialized)

	prepared_destroy(&pr)
	testing.expect(t, pr == Prepared{}, "destroy zeroes the owner")
	prepared_destroy(&pr)
	prepared_destroy(nil)

	// Invalid input leaves the output untouched.
	testing.expect_value(t, prepare(&g.painter, target, {{verb = .Close}}, fill_style(), &pr), Error.Bad_Input)
	testing.expect(t, pr == Prepared{}, "failed prepare leaves out empty")
	testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), nil), Error.Bad_Input)
	testing.expect_value(t, prepare(nil, target, cmds, fill_style(), &pr), Error.Bad_Input)

	painter_destroy(&g.painter)
	testing.expect(t, g.painter == Painter{}, "painter zeroed")
	painter_destroy(&g.painter)
	painter_destroy(nil)
	testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &pr), Error.Not_Ready)
	testing.expect_value(t, validate_draws(&g.painter, target, nil), Error.Not_Ready)
	metal.renderer_destroy(&g.renderer)
}

@(test)
metal_creation_failures_unwind :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	cmds := rect_cw({}, 3, 3, 15, 13)
	for n in 1 ..= 3 {
		pr: Prepared
		g.painter.inject.fail_buffer_at = n
		testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &pr), Error.Metal)
		testing.expectf(t, pr == Prepared{}, "buffer failure %d leaves out empty", n)
	}
	g.painter.inject = {}
	pr: Prepared
	testing.expect_value(t, prepare(&g.painter, target, cmds, fill_style(), &pr), Error.None)
	prepared_destroy(&pr)

	// A failed painter_init owns nothing and may be retried.
	p2: Painter
	p2.inject.fail_pipeline = true
	testing.expect_value(t, painter_init(&p2, &g.renderer), Error.Metal)
	testing.expect(t, p2.pipeline == nil && !p2.ready, "failed init owns nothing")
	p2.inject = {}
	testing.expect_value(t, painter_init(&p2, &g.renderer), Error.None)
	painter_destroy(&p2)
	p3: Painter
	p3.inject.fail_library = true
	testing.expect_value(t, painter_init(&p3, &g.renderer), Error.Metal)
	var_unready: metal.Renderer
	testing.expect_value(t, painter_init(&p3, &var_unready), Error.Not_Ready)
}

@(test)
prepare_allocator_failure_has_no_leaks :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	cmds := join_cmds(rect_cw({}, 3, 3, 15, 13), poly_cmds({}, false, 2, 16, 20, 4))
	succeeded := false
	for n in 0 ..< 200 {
		fa := Fail_Alloc {
			backing   = mem.tracking_allocator(&track),
			remaining = n,
		}
		alloc := runtime_allocator(&fa)
		pr: Prepared
		err := prepare(&g.painter, target, cmds, stroke(2, .Round, .Round), &pr, alloc)
		if err == .None {
			prepared_destroy(&pr)
			succeeded = true
		} else {
			testing.expectf(t, err == .Allocation, "n=%d: %v", n, err)
			testing.expectf(t, pr == Prepared{}, "n=%d: out was modified", n)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: leaked %d allocations", n, len(track.allocation_map))
		if succeeded {break}
	}
	testing.expect(t, succeeded, "prepare succeeds once allocation is allowed")
}

@(test)
inputs_may_change_and_owners_may_be_released_before_completion :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	cmds := join_cmds(rect_cw({}, 3, 3, 15, 13), poly_cmds({}, false, 2, 16, 20, 4))
	dash := []f64{3, 2}
	style := stroke(2, .Butt, .Miter, 4, dash)
	pr: Prepared
	testing.expect_value(t, prepare(&g.painter, target, cmds, style, &pr), Error.None)
	draw := Draw {
		prepared = &pr,
		clip     = FULL_CLIP,
		color    = RED_T,
	}
	first, ok := render_draws(t, &g, target, {draw})
	if !ok {return}
	// Mutate and free every input after prepare: the prepared geometry must not notice.
	for &c in cmds {c = Command{verb = .Close}}
	dash[0], dash[1] = 100, 100
	second, ok2 := render_draws(t, &g, target, {draw})
	if !ok2 {return}
	testing.expect(t, slice.equal(first.px, second.px), "prepared result is independent of inputs")

	// Several frames in flight, with the host releasing everything right after encoding.
	frames := 3
	cmds_buf := make([]^MTL.CommandBuffer, frames, context.temp_allocator)
	texes := make([]^MTL.Texture, frames, context.temp_allocator)
	bufs := make([]^MTL.Buffer, frames, context.temp_allocator)
	pool := NS.AutoreleasePool.alloc()->init()
	stride := align256(4 * 24)
	for i in 0 ..< frames {
		texes[i] = make_texture(&g, 24, 20)
		bufs[i] = g.renderer.device->newBufferWithLength(NS.UInteger(stride * 20), MTL.ResourceOptions{})
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd->colorAttachments()->object(0)->setTexture(texes[i])
		cmd := g.renderer.queue->commandBuffer()
		cmds_buf[i] = cmd
		testing.expect_value(t, encode_paths(&g.painter, cmd, rpd, target, {draw}, clear_mtl(CLEAR_COLOR)), Error.None)
		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(texes[i], 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{24, 20, 1}, bufs[i], 0, NS.UInteger(stride), NS.UInteger(stride * 20))
		blit->endEncoding()
		cmd->commit() // no wait: all frames are in flight together
	}
	// The host drops its owners immediately; the retained command buffers keep resources.
	prepared_destroy(&pr)
	painter_destroy(&g.painter)
	for i in 0 ..< frames {
		cmds_buf[i]->waitUntilCompleted()
		testing.expect(t, cmds_buf[i]->status() == .Completed, "in-flight frame completes")
		bytes := ([^]byte)(bufs[i]->contents())[:stride * 20]
		got := Image {
			w  = 24,
			h  = 20,
			px = make([]u8, 24 * 20 * 4, context.temp_allocator),
		}
		for y in 0 ..< 20 {
			for x in 0 ..< 24 {
				o := y * stride + 4 * x
				d := 4 * (y * 24 + x)
				got.px[d], got.px[d + 1], got.px[d + 2], got.px[d + 3] = bytes[o + 2], bytes[o + 1], bytes[o], bytes[o + 3]
			}
		}
		testing.expect(t, slice.equal(got.px, first.px), "in-flight frame matches the first render")
		bufs[i]->release()
		texes[i]->release()
	}
	pool->drain()
}

// ---------------------------------------------------------------------------------
// Reuse: no allocation, stable resources, one draw per visible paint
// ---------------------------------------------------------------------------------

@(private = "file")
runtime_allocator :: proc(f: ^Fail_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = fail_alloc_proc, data = f}
}

@(test)
repeated_encoding_allocates_nothing :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	defer free_all(context.temp_allocator)
	target := Target {
		logical = {24, 20},
		pixels  = {48, 40},
	}
	cmds := join_cmds(ellipse_cubics({}, 12, 10, 9, 6), poly_cmds({}, false, 2, 16, 20, 4))
	pr: Prepared
	defer prepared_destroy(&pr)
	testing.expect_value(t, prepare(&g.painter, target, cmds, stroke(1.5, .Round, .Round), &pr), Error.None)
	fmt.printfln(
		"canvas fixture: edges=%d refs=%d bands=%d bytes=%d generated=%d nodes=%d",
		pr.stats.edges,
		pr.stats.refs,
		pr.band_count,
		pr.stats.bytes,
		pr.stats.generated,
		pr.stats.nodes,
	)

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	tex := make_texture(&g, 48, 40)
	defer tex->release()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)

	draws := make([]Draw, 50, context.temp_allocator)
	for &d in draws {
		d = Draw {
			prepared = &pr,
			clip     = FULL_CLIP,
			color    = {0.9, 0.1, 0.1, 0.1},
		}
	}
	// Warmup pass.
	warm := g.renderer.queue->commandBuffer()
	testing.expect_value(t, encode_paths(&g.painter, warm, rpd, target, draws, clear_mtl(CLEAR_COLOR)), Error.None)
	warm->commit()
	warm->waitUntilCompleted()

	edges_id, offsets_id, indices_id := pr.edges, pr.offsets, pr.indices
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocs_before := track.total_allocation_count
	total: Path_Stats
	last: ^MTL.CommandBuffer
	{
		context.allocator = mem.tracking_allocator(&track)
		for _ in 0 ..< 20 { 	// bounded submissions of 50 draws each: 1,000 encodes
			cmd := g.renderer.queue->commandBuffer()
			err := encode_paths(&g.painter, cmd, rpd, target, draws, clear_mtl(CLEAR_COLOR), &total)
			testing.expect_value(t, err, Error.None)
			cmd->commit()
			last = cmd
		}
	}
	last->waitUntilCompleted()
	testing.expect_value(t, track.total_allocation_count - allocs_before, i64(0))
	testing.expect_value(t, total.draws, u64(1000))
	testing.expect(t, pr.edges == edges_id && pr.offsets == offsets_id && pr.indices == indices_id, "buffer identities are stable")
	fmt.printfln("1000 encodes: draws=%d constant bytes=%d sample work=%d", total.draws, total.bytes, total.sample_work)
}

@(test)
shader_source_matches_host_layout :: proc(t: ^testing.T) {
	src := SHADER_SOURCE
	wants := []string {
		"struct PathConstants",
		"float4 rect;",
		"float4 clip;",
		"float4 color;",
		"uint   rule;",
		"uint   band_count;",
		"constant PathConstants &c [[buffer(0)]]",
		"const device float4 *edges [[buffer(1)]]",
		"const device uint *offsets [[buffer(2)]]",
		"const device uint *indices [[buffer(3)]]",
		"vertex VertexOut path_vertex",
		"fragment float4 path_fragment",
	}
	for want in wants {
		testing.expectf(t, strings.contains(src, want), "MSL is missing %q", want)
	}
	testing.expect_value(t, SLOT_CONSTANTS, 0)
	testing.expect_value(t, SLOT_EDGES, 1)
	testing.expect_value(t, SLOT_OFFSETS, 2)
	testing.expect_value(t, SLOT_INDICES, 3)
	testing.expect_value(t, size_of(Path_Constants), 64)
}

// Mutation sensitivity of the translucent single-alpha oracle: with the wide arrow, a
// double-blended or missing junction must differ from the single-blended expectation at
// pixels that are NOT in the boundary tolerance mask, i.e. at EXACT_TOL.
@(test)
arrow_oracle_detects_double_blend_and_omission :: proc(t: ^testing.T) {
	for cfg in CONFIGS[:2] {
		target := Target {
			logical = {24, 20},
			pixels  = cfg.pixels,
		}
		fixtures := build_fixtures({0, 0})
		found := false
		for fx in fixtures {
			if fx.name != "arrow_wide_single_alpha" {continue}
			found = true
			want, mask, _ := expected_image(target, fx.layers, true)
			l := fx.layers[0]
			cov := oracle_coverage(l.cmds, l.style, target, l.clip)
			double := clear_bytes(want.w, want.h, CLEAR_COLOR)
			oracle_compose(double, cov, l.color)
			oracle_compose(double, cov, l.color)
			empty := clear_bytes(want.w, want.h, CLEAR_COLOR)
			dbl, miss := 0, 0
			for i in 0 ..< want.w * want.h {
				if mask[i] {continue}
				for c in 0 ..< 4 {
					if abs(int(double[4 * i + c]) - int(want.px[4 * i + c])) > EXACT_TOL {dbl += 1}
					if abs(int(empty[4 * i + c]) - int(want.px[4 * i + c])) > EXACT_TOL {miss += 1}
				}
			}
			testing.expectf(t, dbl > 0, "%s: double blending invisible outside the mask", cfg.name)
			testing.expectf(t, miss > 0, "%s: omission invisible outside the mask", cfg.name)
		}
		testing.expect(t, found, "fixture present")
	}
}

// Empty draw slices still validate the target scale range exactly like prepare.
@(test)
validate_draws_rejects_out_of_range_scale_when_empty :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	ok := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	testing.expect_value(t, validate_draws(&g.painter, ok, nil), Error.None)
	tiny := Target {
		logical = {1e-320, 1e-320},
		pixels  = {24, 20},
	}
	testing.expect_value(t, validate_draws(&g.painter, tiny, nil), Error.Unsupported_Target)
	huge := Target {
		logical = {1e7, 20},
		pixels  = {1, 20},
	}
	testing.expect_value(t, validate_draws(&g.painter, huge, nil), Error.Unsupported_Target)
}
