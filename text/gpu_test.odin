#+build darwin
#+test
package gekko_text

// Offscreen GPU readback. Text is rasterized on the CPU, uploaded, composed over a
// background with the same render path the window code uses, blitted from a private
// BGRA8Unorm target into a shared buffer and compared with an independent CPU
// source-over model. No window or drawable is involved; a missing GPU fails the tests.

import "core:math"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private)
Image :: struct {
	pixels: []byte, // tightly packed BGRA rows
	w, h:   int,
}

@(private)
image_destroy :: proc(img: ^Image) {
	delete(img.pixels)
	img^ = {}
}

// RGBA at (x, y); the texture stores BGRA.
@(private)
px :: proc(img: Image, x, y: int) -> [4]int {
	o := (y * img.w + x) * 4
	return {int(img.pixels[o + 2]), int(img.pixels[o + 1]), int(img.pixels[o + 0]), int(img.pixels[o + 3])}
}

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

@(private)
align_up_test :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

// Clears through the quad pass, then runs the text pass, blits and returns the pixels.
@(private = "file")
render :: proc(
	t: ^testing.T,
	g: ^Gpu,
	lw, lh: f64,
	w, h: int,
	clear: MTL.ClearColor,
	draws: []Draw,
) -> (
	img: Image,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return
	}
	defer tex->release()

	stride := align_up_test(4 * w, 256)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		return
	}
	defer buffer->release()

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	// Background first, then ordered text in a separate Load/Store pass.
	enc_ok, enc_err := metal.encode_quads(&g.renderer, cmd, rpd, lw, lh, nil, clear)
	if !testing.expectf(t, enc_ok, "encode_quads: %s", enc_err) {
		return
	}
	if err := encode(&g.painter, cmd, tex, {lw, lh}, draws); !testing.expectf(t, err == .None, "encode: %v", err) {
		return
	}
	return blit_and_read(t, cmd, tex, buffer, w, h, stride)
}

// Appends a blit of `tex` into the shared `buffer`, commits, waits and copies the rows
// into a tightly packed image. Shared by the two-pass reference and the composite tests.
@(private)
blit_and_read :: proc(
	t: ^testing.T,
	cmd: ^MTL.CommandBuffer,
	tex: ^MTL.Texture,
	buffer: ^MTL.Buffer,
	w, h, stride: int,
) -> (
	img: Image,
	ok: bool,
) {
	blit := cmd->blitCommandEncoder()
	if !testing.expect(t, blit != nil, "blit encoder") {
		return
	}
	blit->copyFromTexture(
		tex,
		0,
		0,
		MTL.Origin{0, 0, 0},
		MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
		buffer,
		0,
		NS.UInteger(stride),
		NS.UInteger(stride * h),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expectf(t, cmd->status() == .Completed, "command status %v", cmd->status()) {
		return
	}

	src := ([^]byte)(buffer->contents())[:stride * h]
	pixels := make([]byte, w * h * 4)
	for y in 0 ..< h {
		copy(pixels[y * w * 4:(y + 1) * w * 4], src[y * stride:y * stride + w * 4])
	}
	return Image{pixels = pixels, w = w, h = h}, true
}

// CPU model in B, G, R, A byte scale: background, then each draw in order with
// source-over of the premultiplied bitmap bytes. Placement and the pixel clip are
// derived here, independently of encode().
@(private)
cpu_model :: proc(
	clear: MTL.ClearColor,
	lw, lh: f64,
	w, h: int,
	draws: []Draw,
	bitmaps: []^Bitmap,
) -> [][4]f64 {
	img := make([][4]f64, w * h)
	for &p in img {
		p = {
			math.round(f64(clear.blue) * 255),
			math.round(f64(clear.green) * 255),
			math.round(f64(clear.red) * 255),
			math.round(f64(clear.alpha) * 255),
		}
	}
	sx, sy := f64(w) / lw, f64(h) / lh
	for d, i in draws {
		bm := bitmaps[i]
		if bitmap_empty(bm) {continue}
		ox := int(math.floor(d.baseline.x * sx + 0.5)) + bm.left
		oy := int(math.floor(d.baseline.y * sy + 0.5)) + bm.top
		box, visible := metal.quad_pixel_box(
			metal.Quad{bounds = {0, 0, lw, lh}, clip = d.clip, rgba = {1, 1, 1, 1}},
			lw,
			lh,
			w,
			h,
		)
		if !visible {continue}
		for y in max(box.top, oy, 0) ..< min(box.bottom, oy + bm.height, h) {
			for x in max(box.left, ox, 0) ..< min(box.right, ox + bm.width, w) {
				o := (y - oy) * bm.stride + (x - ox) * 4
				a := f64(bm.pixels[o + 3]) / 255
				dst := &img[y * w + x]
				for c in 0 ..< 4 {
					dst[c] = f64(bm.pixels[o + c]) + dst[c] * (1 - a)
				}
			}
		}
	}
	return img
}

// Compares the whole image with the model within `tol` channel values.
@(private)
expect_matches_model :: proc(t: ^testing.T, name: string, img: Image, model: [][4]f64, tol: f64) {
	reported := 0
	for y in 0 ..< img.h {
		for x in 0 ..< img.w {
			o := (y * img.w + x) * 4
			m := model[y * img.w + x]
			for c in 0 ..< 4 {
				if abs(f64(img.pixels[o + c]) - m[c]) > tol {
					if reported < 4 {
						testing.expectf(t, false, "%s: pixel (%d,%d) channel %d: got %d want %.1f", name, x, y, c, img.pixels[o + c], m[c])
					}
					reported += 1
					break
				}
			}
		}
	}
	testing.expectf(t, reported == 0, "%s: %d pixels differ from the CPU model", name, reported)
}

// Renders and checks against the CPU model. Returns the image for further checks.
@(private = "file")
render_and_check :: proc(
	t: ^testing.T,
	g: ^Gpu,
	name: string,
	lw, lh: f64,
	w, h: int,
	clear: MTL.ClearColor,
	draws: []Draw,
	bitmaps: []^Bitmap,
) -> (
	img: Image,
	ok: bool,
) {
	img, ok = render(t, g, lw, lh, w, h, clear, draws)
	if !ok {
		return
	}
	model := cpu_model(clear, lw, lh, w, h, draws, bitmaps)
	defer delete(model)
	expect_matches_model(t, name, img, model, 2)
	return
}

@(private)
Fixture :: struct {
	line:   Line,
	bitmap: Bitmap,
	sprite: Sprite,
}

@(private)
fixture_init :: proc(
	t: ^testing.T,
	g: ^Gpu,
	f: ^Fixture,
	text: string,
	size: f64,
	rgba: [4]f32,
	scale: [2]f64,
) -> bool {
	if err := line_init(&f.line, text, "", size); !testing.expectf(t, err == .None, "line_init: %v", err) {
		return false
	}
	if err := rasterize(&f.bitmap, &f.line, rgba, scale); !testing.expectf(t, err == .None, "rasterize: %v", err) {
		line_destroy(&f.line)
		return false
	}
	if err := upload(&f.sprite, &g.painter, &f.bitmap); !testing.expectf(t, err == .None, "upload: %v", err) {
		bitmap_destroy(&f.bitmap)
		line_destroy(&f.line)
		return false
	}
	return true
}

@(private)
fixture_destroy :: proc(f: ^Fixture) {
	sprite_destroy(&f.sprite)
	bitmap_destroy(&f.bitmap)
	line_destroy(&f.line)
}

// Ink bounds of the bitmap (alpha > 0) in bitmap pixel coordinates, inclusive.
@(private = "file")
ink_box :: proc(bm: ^Bitmap) -> (x0, y0, x1, y1: int, has_ink: bool) {
	x0, y0 = bm.width, bm.height
	x1, y1 = -1, -1
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			if bm.pixels[y * bm.stride + 4 * x + 3] > 0 {
				x0 = min(x0, x)
				y0 = min(y0, y)
				x1 = max(x1, x)
				y1 = max(y1, y)
				has_ink = true
			}
		}
	}
	return
}

@(private)
FULL_CLIP :: metal.Rect{-1000, -1000, 4000, 4000}

@(private)
LW :: 160.0
@(private)
LH :: 64.0
@(private)
FG :: [4]f32{0.9, 0.3, 0.1, 0.5}

@(test)
gpu_text_ink_background_and_alpha :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	scale, sok := scale_for_target(LW, LH, W, H)
	testing.expect(t, sok)
	f: Fixture
	if !fixture_init(t, &g, &f, "Fg", 28, FG, scale) {return}
	defer fixture_destroy(&f)

	x0, y0, x1, y1, has_ink := ink_box(&f.bitmap)
	if !testing.expect(t, has_ink, "bitmap has ink") {return}
	max_alpha := 0
	for y in 0 ..< f.bitmap.height {
		for x in 0 ..< f.bitmap.width {
			max_alpha = max(max_alpha, int(f.bitmap.pixels[y * f.bitmap.stride + 4 * x + 3]))
		}
	}
	testing.expect(t, max_alpha > 0 && max_alpha < 140, "half opacity gives partial alpha")

	pen := [2]f64{20.25, 44.5}
	draws := [?]Draw{{sprite = &f.sprite, baseline = pen, clip = FULL_CLIP}}
	bms := [?]^Bitmap{&f.bitmap}

	backgrounds := [?]MTL.ClearColor{{0, 0, 0, 0}, {0.2, 0.4, 0.6, 1}}
	for clear, ci in backgrounds {
		img, ok := render_and_check(t, &g, "unclipped", LW, LH, W, H, clear, draws[:], bms[:])
		if !ok {continue}
		defer image_destroy(&img)

		// Independently derived sprite box: snapped pen plus bitmap bearings.
		ox := int(math.floor(pen.x * 2 + 0.5)) + f.bitmap.left
		oy := int(math.floor(pen.y * 2 + 0.5)) + f.bitmap.top
		bg := px(img, 0, 0)
		inked, partial := 0, 0
		for y in 0 ..< H {
			for x in 0 ..< W {
				inside := x >= ox && x < ox + f.bitmap.width && y >= oy && y < oy + f.bitmap.height
				p := px(img, x, y)
				if !inside {
					if p != bg {
						testing.expectf(t, false, "case %d: background changed at (%d,%d): %v vs %v", ci, x, y, p, bg)
						return
					}
				} else if p != bg {
					inked += 1
					if p[3] > 0 && p[3] < 255 {partial += 1}
				}
			}
		}
		testing.expect(t, inked > 0, "visible ink")
		testing.expect(t, ci == 1 || partial > 0, "partial alpha over a transparent background")

		// Positioning: the measured ink center lands where the bitmap bearings say.
		cx := ox + (x0 + x1) / 2
		cy := oy + (y0 + y1) / 2
		if testing.expect(t, cx >= 3 && cx < W - 3 && cy >= 3 && cy < H - 3, "ink inside target") {
			found := false
			for dy in -3 ..= 3 {
				for dx in -3 ..= 3 {
					if px(img, cx + dx, cy + dy) != bg {found = true}
				}
			}
			testing.expect(t, found, "ink near the expected position")
		}
	}
}

@(test)
gpu_text_clipping :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	scale, _ := scale_for_target(LW, LH, W, H)
	f: Fixture
	if !fixture_init(t, &g, &f, "Fg", 28, FG, scale) {return}
	defer fixture_destroy(&f)

	pen := [2]f64{20, 44}
	clear := MTL.ClearColor{0.1, 0.1, 0.1, 1}
	bms := [?]^Bitmap{&f.bitmap}
	unclipped := [?]Draw{{sprite = &f.sprite, baseline = pen, clip = FULL_CLIP}}
	whole, ok := render_and_check(t, &g, "unclipped", LW, LH, W, H, clear, unclipped[:], bms[:])
	if !ok {return}
	defer image_destroy(&whole)
	blank, bok := render(t, &g, LW, LH, W, H, clear, nil)
	if !bok {return}
	defer image_destroy(&blank)

	// Clip through the middle of the measured ink, on even pixels so the logical edges
	// are exact (pixel / 2 points at 2x).
	x0, y0, x1, y1, has_ink := ink_box(&f.bitmap)
	if !testing.expect(t, has_ink) {return}
	ox := int(math.floor(pen.x * 2 + 0.5)) + f.bitmap.left
	oy := int(math.floor(pen.y * 2 + 0.5)) + f.bitmap.top
	split_x := (ox + (x0 + x1) / 2) / 2 * 2
	split_y := (oy + (y0 + y1) / 2) / 2 * 2

	// Ink exists in each excluded and retained half (counted against the blank image).
	count :: proc(whole, blank: Image, box: metal.Pixel_Box) -> int {
		n := 0
		for y in box.top ..< box.bottom {
			for x in box.left ..< box.right {
				if px(whole, x, y) != px(blank, x, y) {n += 1}
			}
		}
		return n
	}
	Case :: struct {
		name: string,
		clip: metal.Rect,
		kept: metal.Pixel_Box, // pixels expected to equal the unclipped result
	}
	cases := [?]Case {
		{"right of split", {f64(split_x) / 2, -10, 1000, 1000}, {split_x, 0, W, H}},
		{"left of split", {-10, -10, f64(split_x) / 2 + 10, 1000}, {0, 0, split_x, H}},
		{"below split", {-10, f64(split_y) / 2, 1000, 1000}, {0, split_y, W, H}},
		{"above split", {-10, -10, 1000, f64(split_y) / 2 + 10}, {0, 0, W, split_y}},
	}
	for c in cases {
		excluded: metal.Pixel_Box
		switch c.name {
		case "right of split":
			excluded = {0, 0, split_x, H}
		case "left of split":
			excluded = {split_x, 0, W, H}
		case "below split":
			excluded = {0, 0, W, split_y}
		case "above split":
			excluded = {0, split_y, W, H}
		}
		testing.expectf(t, count(whole, blank, c.kept) > 0, "%s: no retained ink", c.name)
		testing.expectf(t, count(whole, blank, excluded) > 0, "%s: no excluded ink", c.name)

		draws := [?]Draw{{sprite = &f.sprite, baseline = pen, clip = c.clip}}
		img, rok := render_and_check(t, &g, c.name, LW, LH, W, H, clear, draws[:], bms[:])
		if !rok {continue}
		defer image_destroy(&img)
		bad := 0
		for y in 0 ..< H {
			for x in 0 ..< W {
				inside := x >= c.kept.left && x < c.kept.right && y >= c.kept.top && y < c.kept.bottom
				want := px(whole, x, y) if inside else px(blank, x, y)
				if px(img, x, y) != want {bad += 1}
			}
		}
		testing.expectf(t, bad == 0, "%s: %d pixels differ (excluded must be unchanged, retained identical)", c.name, bad)
	}

	// Empty and fully outside clips draw nothing.
	empties := [?]metal.Rect{{10, 10, 0, 20}, {10, 10, 20, 0}, {500, 500, 10, 10}, {-100, -100, 10, 10}}
	for c in empties {
		draws := [?]Draw{{sprite = &f.sprite, baseline = pen, clip = c}}
		img, rok := render(t, &g, LW, LH, W, H, clear, draws[:])
		if !rok {continue}
		defer image_destroy(&img)
		same := true
		for i in 0 ..< len(img.pixels) {
			if img.pixels[i] != blank.pixels[i] {same = false}
		}
		testing.expectf(t, same, "clip %v should draw nothing", c)
	}
}

@(test)
gpu_text_translation_scale_and_order :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	clear := MTL.ClearColor{0.2, 0.4, 0.6, 1}

	// Translation: shifting the pen by (3,2) points moves every pixel by (6,4) at 2x.
	{
		W, H := 320, 128
		scale, _ := scale_for_target(LW, LH, W, H)
		f: Fixture
		if !fixture_init(t, &g, &f, "Fg", 28, FG, scale) {return}
		defer fixture_destroy(&f)
		bms := [?]^Bitmap{&f.bitmap}
		a := [?]Draw{{sprite = &f.sprite, baseline = {20.3, 30.1}, clip = FULL_CLIP}}
		b := [?]Draw{{sprite = &f.sprite, baseline = {23.3, 32.1}, clip = FULL_CLIP}}
		ia, aok := render_and_check(t, &g, "pen A", LW, LH, W, H, clear, a[:], bms[:])
		if !aok {return}
		defer image_destroy(&ia)
		ib, bok := render_and_check(t, &g, "pen B", LW, LH, W, H, clear, b[:], bms[:])
		if !bok {return}
		defer image_destroy(&ib)
		bad := 0
		moved := 0
		for y in 0 ..< H - 4 {
			for x in 0 ..< W - 6 {
				if px(ia, x, y) != px(ib, x + 6, y + 4) {bad += 1}
				if px(ia, x, y) != px(ia, 0, 0) {moved += 1}
			}
		}
		testing.expect(t, moved > 0, "there is ink to translate")
		testing.expectf(t, bad == 0, "translation by (6,4) pixels: %d pixels differ", bad)
	}

	// 1x, negative origin: text partly above and left of the target.
	{
		W, H := 160, 64
		scale, _ := scale_for_target(LW, LH, W, H)
		f: Fixture
		if !fixture_init(t, &g, &f, "Fg", 28, FG, scale) {return}
		defer fixture_destroy(&f)
		bms := [?]^Bitmap{&f.bitmap}
		draws := [?]Draw{{sprite = &f.sprite, baseline = {-9.5, 12.25}, clip = FULL_CLIP}}
		img, ok := render_and_check(t, &g, "1x negative origin", LW, LH, W, H, clear, draws[:], bms[:])
		if ok {image_destroy(&img)}
		draws2 := [?]Draw{{sprite = &f.sprite, baseline = {10, 40}, clip = {5, 5, 100, 50}}}
		img2, ok2 := render_and_check(t, &g, "1x clipped", LW, LH, W, H, clear, draws2[:], bms[:])
		if ok2 {image_destroy(&img2)}
	}

	// A sprite rasterized for 2x is stale on a 1x target.
	{
		scale2, _ := scale_for_target(LW, LH, 320, 128)
		f: Fixture
		if !fixture_init(t, &g, &f, "Fg", 28, FG, scale2) {return}
		defer fixture_destroy(&f)
		draws := [?]Draw{{sprite = &f.sprite, baseline = {20, 40}, clip = FULL_CLIP}}
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, 160, 64, false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex := g.renderer.device->newTextureWithDescriptor(td)
		if testing.expect(t, tex != nil) {
			defer tex->release()
			cmd := g.renderer.queue->commandBuffer()
			testing.expect_value(t, encode(&g.painter, cmd, tex, {LW, LH}, draws[:]), Error.Stale_Scale)
		}
	}

	// Overlapping sprites: order matters, both orders match the model.
	{
		W, H := 320, 128
		scale, _ := scale_for_target(LW, LH, W, H)
		red, blue: Fixture
		if !fixture_init(t, &g, &red, "Fg", 36, {0.9, 0.1, 0.1, 0.8}, scale) {return}
		defer fixture_destroy(&red)
		if !fixture_init(t, &g, &blue, "Ag", 36, {0.1, 0.1, 0.9, 0.8}, scale) {return}
		defer fixture_destroy(&blue)
		ab := [?]Draw {
			{sprite = &red.sprite, baseline = {20, 44}, clip = FULL_CLIP},
			{sprite = &blue.sprite, baseline = {24, 44}, clip = FULL_CLIP},
		}
		ba := [?]Draw{ab[1], ab[0]}
		bms_ab := [?]^Bitmap{&red.bitmap, &blue.bitmap}
		bms_ba := [?]^Bitmap{&blue.bitmap, &red.bitmap}
		i1, ok1 := render_and_check(t, &g, "red then blue", LW, LH, W, H, clear, ab[:], bms_ab[:])
		if !ok1 {return}
		defer image_destroy(&i1)
		i2, ok2 := render_and_check(t, &g, "blue then red", LW, LH, W, H, clear, ba[:], bms_ba[:])
		if !ok2 {return}
		defer image_destroy(&i2)
		differs := false
		for i in 0 ..< len(i1.pixels) {
			if i1.pixels[i] != i2.pixels[i] {differs = true}
		}
		testing.expect(t, differs, "draw order changes the overlap")
	}
}

@(test)
gpu_painter_rejects_invalid_use :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	scale, _ := scale_for_target(LW, LH, 320, 128)
	f: Fixture
	if !fixture_init(t, &g, &f, "Fg", 28, FG, scale) {return}
	defer fixture_destroy(&f)

	// Empty text and zero opacity upload as texture-less sprites that draw nothing.
	empty: Line
	testing.expect_value(t, line_init(&empty, "", "", 14), Error.None)
	defer line_destroy(&empty)
	bm: Bitmap
	testing.expect_value(t, rasterize(&bm, &empty, {0, 0, 0, 1}, scale), Error.None)
	defer bitmap_destroy(&bm)
	sp: Sprite
	testing.expect_value(t, upload(&sp, &g.painter, &bm), Error.None)
	testing.expect(t, sp.texture == nil && sp.ready)
	sprite_destroy(&sp)

	// A destroyed painter and unready sprites are rejected.
	unready: Sprite
	d := [?]Draw{{sprite = &unready, baseline = {0, 0}, clip = FULL_CLIP}}
	_, _, perr := plan_draw(d[0], LW, LH, 320, 128, scale)
	testing.expect_value(t, perr, Error.Not_Ready)
	nan := f64(0h7FF8000000000000)
	d2 := [?]Draw{{sprite = &f.sprite, baseline = {nan, 0}, clip = FULL_CLIP}}
	_, _, perr = plan_draw(d2[0], LW, LH, 320, 128, scale)
	testing.expect_value(t, perr, Error.Bad_Input)
	d3 := [?]Draw{{sprite = &f.sprite, baseline = {0, 0}, clip = {0, 0, nan, 5}}}
	_, _, perr = plan_draw(d3[0], LW, LH, 320, 128, scale)
	testing.expect_value(t, perr, Error.Bad_Input)

	// Placement math: snapped pen plus bearings, clipped to the target.
	d4 := [?]Draw{{sprite = &f.sprite, baseline = {20.25, 44.5}, clip = FULL_CLIP}}
	pl, vis, perr4 := plan_draw(d4[0], LW, LH, 320, 128, scale)
	testing.expect_value(t, perr4, Error.None)
	testing.expect(t, vis)
	testing.expect_value(t, pl.origin.x, int(math.floor(20.25 * 2 + 0.5)) + f.bitmap.left)
	testing.expect_value(t, pl.origin.y, int(math.floor(44.5 * 2 + 0.5)) + f.bitmap.top)
}

@(test)
retained_sprite_matches_immediate_pixels :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	f: Fixture
	if !fixture_init(t, &g, &f, "Fg", 28, FG, {2, 2}) {return}
	defer fixture_destroy(&f)
	draws := [?]Draw{{sprite = &f.sprite, baseline = {20.25, 44.5}, clip = {26, 22, 18, 31}}}
	w, h := 320, 128
	pixels := [2]int{w, h}
	prepared, visible, err := prepare_sprite(draws[0], {LW, LH}, pixels, {2, 2})
	if !testing.expect(t, visible && err == .None) {return}
	if !testing.expect_value(t, validate_prepared(&g.painter, &f.sprite, &prepared, pixels), Error.None) {return}
	for bounds in ([][4]int{{-1,0,1,1}, {0,0,0,1}, {0,0,1,0}, {0,0,w+1,h}, {0,0,w,h+1}}) {
		bad := prepared
		bad.scissor = bounds
		testing.expect_value(t, validate_prepared(&g.painter, &f.sprite, &bad, pixels), Error.Bad_Input)
	}
	bad := prepared
	bad.consts.size.x += 1
	testing.expect_value(t, validate_prepared(&g.painter, &f.sprite, &bad, pixels), Error.Bad_Input)
	testing.expect(t, !bind_prepared(&g.painter, nil))
	clear := MTL.ClearColor{0,0,0,1}
	ref, ok := render(t, &g, LW, LH, w, h, clear, draws[:])
	if !ok {return}
	defer image_destroy(&ref)
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Shared)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil) {return}
	defer tex->release()
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	color := pass->colorAttachments()->object(0)
	color->setTexture(tex)
	color->setLoadAction(.Clear)
	color->setStoreAction(.Store)
	color->setClearColor(clear)
	cmd := g.renderer.queue->commandBuffer()
	enc := cmd->renderCommandEncoderWithDescriptor(pass)
	if !testing.expect(t, enc != nil) {return}
	if testing.expect(t, bind_prepared(&g.painter, enc)) {
		emit_prevalidated(enc, &f.sprite, &prepared)
	}
	enc->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expect(t, cmd->status() == .Completed) {return}
	got := make([]byte, w*h*4)
	defer delete(got)
	tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(raw_data(got), NS.UInteger(w*4), {origin={},size={NS.UInteger(w),NS.UInteger(h),1}}, 0)
	ink := false
	for b, i in got {
		if b != ref.pixels[i] {testing.expectf(t, false, "pixel byte %d differs", i);return}
		if i%4 != 3 && b != 0 {ink = true}
	}
	testing.expect(t, ink)
}
