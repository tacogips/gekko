#+build darwin
#+test
package gekko_text

// Real Metal readback of `encode_composite` against the standalone two-pass reference
// (metal.encode_quads, then `encode`) on independent private targets, plus failure
// atomicity on a sentinel image. No window or drawable; a missing GPU fails the tests.
// Wrong-device rejection needs a second Metal device and is covered only by a fake
// device identity on the sprite record (see composite_rejects_without_touching_target).

import "base:runtime"
import "core:fmt"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private = "file")
Target :: struct {
	tex:    ^MTL.Texture,
	buffer: ^MTL.Buffer,
	w, h:   int,
	stride: int,
}

@(private = "file")
target_init :: proc(
	t: ^testing.T,
	g: ^Gpu,
	tg: ^Target,
	w, h: int,
	usage := MTL.TextureUsage{.RenderTarget},
	format := metal.PIXEL_FORMAT,
) -> bool {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage(usage)
	td->setStorageMode(.Private)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return false
	}
	stride := align_up_test(4 * w, 256)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		tex->release()
		return false
	}
	tg^ = {tex, buffer, w, h, stride}
	return true
}

@(private = "file")
target_destroy :: proc(tg: ^Target) {
	if tg.tex != nil {tg.tex->release()}
	if tg.buffer != nil {tg.buffer->release()}
	tg^ = {}
}

// Reference: separate Clear/Store quad pass, then Load/Store sprite pass (none when no
// draw is visible), then blit and read.
@(private = "file")
render_two_pass :: proc(
	t: ^testing.T,
	g: ^Gpu,
	tg: ^Target,
	lsize: [2]f64,
	clear: MTL.ClearColor,
	quads: []metal.Quad,
	draws: []Draw,
) -> (
	img: Image,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tg.tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	enc_ok, msg := metal.encode_quads(&g.renderer, cmd, rpd, lsize.x, lsize.y, quads, clear)
	if !testing.expectf(t, enc_ok, "encode_quads: %s", msg) {
		return
	}
	if err := encode(&g.painter, cmd, tg.tex, lsize, draws); !testing.expectf(t, err == .None, "encode: %v", err) {
		return
	}
	return blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
}

@(private = "file")
render_fused :: proc(
	t: ^testing.T,
	g: ^Gpu,
	tg: ^Target,
	lsize: [2]f64,
	clear: MTL.ClearColor,
	quads: []metal.Quad,
	draws: []Draw,
) -> (
	img: Image,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tg.tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	if err := encode_composite(&g.painter, cmd, rpd, lsize, quads, draws, clear); !testing.expectf(t, err == .None, "encode_composite: %v", err) {
		return
	}
	return blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
}

// Exact comparison; reports the first differing coordinate, channel and the maximum delta.
@(private = "file")
images_equal :: proc(t: ^testing.T, name: string, a, b: Image) -> bool {
	if !testing.expectf(t, a.w == b.w && a.h == b.h && len(a.pixels) == len(b.pixels), "%s: image sizes differ", name) {
		return false
	}
	first, count, max_delta := -1, 0, 0
	for i in 0 ..< len(a.pixels) {
		d := abs(int(a.pixels[i]) - int(b.pixels[i]))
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
			"%s: %d bytes differ; first at (%d,%d) channel %s (two-pass %d, fused %d); max delta %d",
			name,
			count,
			pixel % a.w,
			pixel / a.w,
			channels[first % 4],
			a.pixels[first],
			b.pixels[first],
			max_delta,
		)
		return false
	}
	return true
}

@(private = "file")
images_differ :: proc(a, b: Image) -> bool {
	for i in 0 ..< len(a.pixels) {
		if a.pixels[i] != b.pixels[i] {return true}
	}
	return false
}

// Renders both paths on independent targets and requires identical bytes. The fused
// image is returned (caller destroys) for further checks.
@(private = "file")
check_pair :: proc(
	t: ^testing.T,
	g: ^Gpu,
	ta, tb: ^Target,
	name: string,
	lsize: [2]f64,
	clear: MTL.ClearColor,
	quads: []metal.Quad,
	draws: []Draw,
) -> (
	fused: Image,
	ok: bool,
) {
	ref, ok1 := render_two_pass(t, g, ta, lsize, clear, quads, draws)
	if !ok1 {return}
	defer image_destroy(&ref)
	fused, ok = render_fused(t, g, tb, lsize, clear, quads, draws)
	if !ok {return}
	if !images_equal(t, name, ref, fused) {
		image_destroy(&fused)
		return {}, false
	}
	return fused, true
}

// `visible` drawable quads with skipped records interspersed (zero alpha, NaN width,
// empty clip, invalid color). Translucent, differently colored, heavily overlapping.
@(private = "file")
build_quads :: proc(visible: int) -> []metal.Quad {
	nan := f64(0h7FF8000000000000)
	out := make([dynamic]metal.Quad, 0, visible + visible / 3 + 2)
	skip := 0
	for i in 0 ..< visible {
		if i % 3 == 1 {
			q := metal.Quad {
				bounds = {0, 0, 50, 20},
				clip   = FULL_CLIP,
				rgba   = {1, 0, 0, 1},
			}
			switch skip % 4 {
			case 0:
				q.rgba[3] = 0
			case 1:
				q.bounds.width = nan
			case 2:
				q.clip.width = 0
			case 3:
				q.rgba[0] = 2
			}
			skip += 1
			append(&out, q)
		}
		append(
			&out,
			metal.Quad {
				bounds = {f64(i * 7 % 90), f64(i * 5 % 40), 45, 26},
				clip = FULL_CLIP,
				rgba = {f32(i % 5) / 4, f32(i % 3) / 2, f32(i % 7) / 6, 0.25 + f32(i % 4) / 10},
			},
		)
	}
	return out[:]
}

@(private = "file")
skipped_quads :: proc() -> [4]metal.Quad {
	nan := f64(0h7FF8000000000000)
	base := metal.Quad {
		bounds = {0, 0, 50, 20},
		clip   = FULL_CLIP,
		rgba   = {1, 0, 0, 1},
	}
	q := [4]metal.Quad{base, base, base, base}
	q[0].rgba[3] = 0
	q[1].bounds.height = nan
	q[2].clip.height = -1
	q[3].rgba[1] = f32(nan)
	return q
}

@(private = "file")
reversed_quads :: proc(q: []metal.Quad) -> []metal.Quad {
	out := make([]metal.Quad, len(q))
	for v, i in q {
		out[len(q) - 1 - i] = v
	}
	return out
}

@(private = "file")
reversed_draws :: proc(d: []Draw) -> []Draw {
	out := make([]Draw, len(d))
	for v, i in d {
		out[len(d) - 1 - i] = v
	}
	return out
}

@(private = "file")
FIXTURE_COUNT :: 4

// Fixtures 0..2 carry ink, fixture 3 is the textureless empty sprite.
@(private = "file")
fixtures_init :: proc(t: ^testing.T, g: ^Gpu, fx: ^[FIXTURE_COUNT]Fixture, scale: [2]f64) -> (n: int, ok: bool) {
	Spec :: struct {
		text: string,
		size: f64,
		rgba: [4]f32,
	}
	specs := [FIXTURE_COUNT]Spec{{"Fg", 28, {0.9, 0.2, 0.1, 0.8}}, {"Ag", 36, {0.1, 0.2, 0.9, 0.7}}, {"Wm", 24, {0.1, 0.8, 0.2, 0.6}}, {"", 14, {0, 0, 0, 1}}}
	for s, i in specs {
		if !fixture_init(t, g, &fx[i], s.text, s.size, s.rgba, scale) {
			return n, false
		}
		n += 1
	}
	return n, true
}

// Overlapping translucent sprites: distinct fractional clips, negative origins, a half
// pixel tie, a larger clip after a small one, a sub-pixel clip, an empty sprite and a
// fully clipped draw.
@(private = "file")
build_draws :: proc(fx: ^[FIXTURE_COUNT]Fixture) -> [9]Draw {
	s0, s1, s2, e := &fx[0].sprite, &fx[1].sprite, &fx[2].sprite, &fx[3].sprite
	return [9]Draw {
		{sprite = s0, baseline = {10.25, 30.5}, clip = FULL_CLIP},
		{sprite = s1, baseline = {14.5, 32.25}, clip = {8.25, 6.5, 40.5, 20.25}},
		{sprite = s2, baseline = {12, 28}, clip = {0, 0, 150, 60}},
		{sprite = s0, baseline = {-9.5, 12.25}, clip = FULL_CLIP},
		{sprite = s1, baseline = {60.75, 40.5}, clip = {55.25, 10.25, 30.5, 14.5}},
		{sprite = s2, baseline = {20.25, 44.5}, clip = {0.25, 0.25, 0.5, 0.5}},
		{sprite = e, baseline = {30, 30}, clip = FULL_CLIP},
		{sprite = s0, baseline = {30.5, 20.5}, clip = FULL_CLIP},
		{sprite = s1, baseline = {30, 30}, clip = {500, 500, 10, 10}},
	}
}

@(test)
composite_matches_two_pass :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	for factor in 1 ..= 2 {
		W, H := int(LW) * factor, int(LH) * factor
		lsize := [2]f64{LW, LH}
		scale, sok := scale_for_target(LW, LH, W, H)
		testing.expect(t, sok)
		fx: [FIXTURE_COUNT]Fixture
		made, fok := fixtures_init(t, &g, &fx, scale)
		defer for i in 0 ..< made {fixture_destroy(&fx[i])}
		if !fok {return}
		ta, tb: Target
		if !target_init(t, &g, &ta, W, H) {return}
		defer target_destroy(&ta)
		if !target_init(t, &g, &tb, W, H) {return}
		defer target_destroy(&tb)

		all := build_draws(&fx)
		inert := [?]Draw{all[6], all[8]} // empty sprite and fully clipped text
		draw_sets := [?][]Draw{all[:], nil, inert[:]}
		clears := [?]MTL.ClearColor{{0, 0, 0, 0}, {0.2, 0.4, 0.6, 1}}
		counts := [?]int{0, 1, 127, 128, 255}

		for n in counts {
			quads := build_quads(n)
			defer delete(quads)
			for clear, ci in clears {
				for ds, di in draw_sets {
					name := fmt.tprintf("%dx quads=%d clear=%d draws=%d", factor, n, ci, di)
					img, ok := check_pair(t, &g, &ta, &tb, name, lsize, clear, quads, ds)
					if ok {image_destroy(&img)}
				}
			}
		}

		// Every quad skipped: the pass still clears, and sprites still draw.
		sk := skipped_quads()
		for ds, di in draw_sets {
			name := fmt.tprintf("%dx all-skipped draws=%d", factor, di)
			img, ok := check_pair(t, &g, &ta, &tb, name, lsize, clears[1], sk[:], ds)
			if ok {image_destroy(&img)}
		}

		// Ordering: reversing either group changes overlapping pixels, and each order
		// still matches its own two-pass reference.
		clear := clears[1]
		quads := build_quads(128)
		defer delete(quads)
		rq := reversed_quads(quads)
		defer delete(rq)
		rd := reversed_draws(all[:])
		defer delete(rd)
		fwd, ok1 := check_pair(t, &g, &ta, &tb, "order forward", lsize, clear, quads, all[:])
		if !ok1 {return}
		defer image_destroy(&fwd)
		rev_q, ok2 := check_pair(t, &g, &ta, &tb, "order reversed quads", lsize, clear, rq, all[:])
		if !ok2 {return}
		defer image_destroy(&rev_q)
		rev_d, ok3 := check_pair(t, &g, &ta, &tb, "order reversed draws", lsize, clear, quads, rd)
		if !ok3 {return}
		defer image_destroy(&rev_d)
		testing.expectf(t, images_differ(fwd, rev_q), "%dx: reversing quads must change overlap pixels", factor)
		testing.expectf(t, images_differ(fwd, rev_d), "%dx: reversing sprites must change overlap pixels", factor)

		// Pixels outside every clip stay at the background: a single clipped draw.
		clipped := [?]Draw{{sprite = all[0].sprite, baseline = {10.25, 30.5}, clip = {14, 10, 14, 20}}}
		blank, bok := render_fused(t, &g, &tb, lsize, clear, nil, nil)
		if !bok {return}
		defer image_destroy(&blank)
		cimg, cok := check_pair(t, &g, &ta, &tb, "single clipped draw", lsize, clear, nil, clipped[:])
		if !cok {return}
		defer image_destroy(&cimg)
		x0, y0, x1, y1 := 14 * factor, 10 * factor, 28 * factor, 30 * factor
		outside_changed := 0
		inside_changed := 0
		for y in 0 ..< H {
			for x in 0 ..< W {
				changed := px(cimg, x, y) != px(blank, x, y)
				if x >= x0 && x < x1 && y >= y0 && y < y1 {
					if changed {inside_changed += 1}
				} else if changed {
					outside_changed += 1
				}
			}
		}
		testing.expectf(t, outside_changed == 0, "%dx: %d pixels changed outside the clip", factor, outside_changed)
		testing.expectf(t, inside_changed > 0, "%dx: expected ink inside the clip", factor)
	}
}

@(test)
composite_known_pixels_and_cpu_model :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	lsize := [2]f64{LW, LH}
	scale, _ := scale_for_target(LW, LH, W, H)
	fx: [FIXTURE_COUNT]Fixture
	made, fok := fixtures_init(t, &g, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	tg: Target
	if !target_init(t, &g, &tg, W, H) {return}
	defer target_destroy(&tg)

	// Independent known pixels: one opaque quad over an opaque clear, no sprites.
	clear := MTL.ClearColor{0.2, 0.4, 0.6, 1}
	quad := [?]metal.Quad{{bounds = {10, 10, 20, 10}, clip = FULL_CLIP, rgba = {1, 0, 0, 1}}}
	img, ok := render_fused(t, &g, &tg, lsize, clear, quad[:], nil)
	if ok {
		defer image_destroy(&img)
		testing.expect_value(t, px(img, 30, 24), [4]int{255, 0, 0, 255})
		testing.expect_value(t, px(img, 0, 0), [4]int{51, 102, 153, 255})
		testing.expect_value(t, px(img, 19, 24), [4]int{51, 102, 153, 255})
		testing.expect_value(t, px(img, 20, 24), [4]int{255, 0, 0, 255})
		testing.expect_value(t, px(img, 59, 39), [4]int{255, 0, 0, 255})
		testing.expect_value(t, px(img, 60, 39), [4]int{51, 102, 153, 255})
	}

	// Sprites over the clear: the existing CPU source-over model.
	all := build_draws(&fx)
	three := [?]Draw{all[0], all[1], all[2]}
	bms := [?]^Bitmap{&fx[0].bitmap, &fx[1].bitmap, &fx[2].bitmap}
	img2, ok2 := render_fused(t, &g, &tg, lsize, clear, nil, three[:])
	if ok2 {
		defer image_destroy(&img2)
		model := cpu_model(clear, LW, LH, W, H, three[:], bms[:])
		defer delete(model)
		expect_matches_model(t, "fused sprites", img2, model, 2)
	}

	// Stale pixels are cleared even with two empty slices.
	seeded, sok := render_fused(t, &g, &tg, lsize, clear, quad[:], three[:])
	if sok {image_destroy(&seeded)}
	empty, eok := render_fused(t, &g, &tg, lsize, {0.4, 0.2, 0.8, 1}, nil, nil)
	if eok {
		defer image_destroy(&empty)
		uniform := true
		first := px(empty, 0, 0)
		for y in 0 ..< H {
			for x in 0 ..< W {
				if px(empty, x, y) != first {uniform = false}
			}
		}
		testing.expect(t, uniform, "empty composite clears the whole target")
		testing.expect_value(t, first, [4]int{102, 51, 204, 255})
	}
}

@(private = "file")
Counting :: struct {
	backing: runtime.Allocator,
	calls:   int,
}

@(private = "file")
counting_proc :: proc(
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
	c := (^Counting)(data)
	c.calls += 1
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
composite_makes_no_odin_allocations :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	scale, _ := scale_for_target(LW, LH, W, H)
	fx: [FIXTURE_COUNT]Fixture
	made, fok := fixtures_init(t, &g, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	tg: Target
	if !target_init(t, &g, &tg, W, H) {return}
	defer target_destroy(&tg)
	quads := build_quads(255)
	defer delete(quads)
	all := build_draws(&fx)

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tg.tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil) {return}

	c := Counting {
		backing = context.allocator,
	}
	err: Error
	{
		context.allocator = runtime.Allocator {
			procedure = counting_proc,
			data      = &c,
		}
		context.temp_allocator = context.allocator
		err = encode_composite(&g.painter, cmd, rpd, {LW, LH}, quads, all[:], {0, 0, 0, 1})
	}
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.calls, 0)
	// The command buffer is still usable after encoding: append the blit and finish.
	img, ok := blit_and_read(t, cmd, tg.tex, tg.buffer, W, H, tg.stride)
	if ok {image_destroy(&img)}
}

// Paints a nonuniform opaque image through the quad pass, as the sentinel.
@(private = "file")
seed_sentinel :: proc(t: ^testing.T, g: ^Gpu, tg: ^Target) -> (img: Image, ok: bool) {
	seed := [?]metal.Quad {
		{bounds = {0, 0, 80, 32}, clip = FULL_CLIP, rgba = {1, 0, 0, 1}},
		{bounds = {80, 0, 80, 32}, clip = FULL_CLIP, rgba = {0, 1, 0, 1}},
		{bounds = {0, 32, 80, 32}, clip = FULL_CLIP, rgba = {0, 0, 1, 1}},
		{bounds = {30, 10, 70, 40}, clip = FULL_CLIP, rgba = {1, 1, 0, 0.5}},
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tg.tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil) {return}
	enc_ok, msg := metal.encode_quads(&g.renderer, cmd, rpd, LW, LH, seed[:], {0.1, 0.2, 0.3, 1})
	if !testing.expectf(t, enc_ok, "seed: %s", msg) {return}
	return blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
}

// A rejected composite must leave descriptor fields untouched and encode nothing: a
// blit appended to the same command buffer then reads back exactly the sentinel.
@(private = "file")
expect_rejected :: proc(
	t: ^testing.T,
	tg: ^Target,
	sentinel: ^Image,
	name: string,
	p: ^Painter,
	lsize: [2]f64,
	quads: []metal.Quad,
	draws: []Draw,
	clear: MTL.ClearColor,
	want: Error,
	queue: ^MTL.CommandQueue,
	override := "",
	triangles: []metal.Triangle = nil,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	marker := MTL.ClearColor{0.25, 0.5, 0.75, 1}
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := rpd->colorAttachments()->object(0)
	att->setTexture(tg.tex)
	att->setLoadAction(.Load)
	att->setStoreAction(.DontCare)
	att->setClearColor(marker)
	switch override {
	case "width": rpd->setRenderTargetWidth(1)
	case "height": rpd->setRenderTargetHeight(1)
	case "array": rpd->setRenderTargetArrayLength(2)
	case "level": att->setLevel(1)
	case "slice": att->setSlice(1)
	case "plane": att->setDepthPlane(1)
	case "resolve": att->setResolveTexture(tg.tex)
	case "color": rpd->colorAttachments()->object(1)->setTexture(tg.tex)
	case "color resolve": rpd->colorAttachments()->object(1)->setResolveTexture(tg.tex)
	case "depth resolve": rpd->depthAttachment()->setResolveTexture(tg.tex)
	case "stencil resolve": rpd->stencilAttachment()->setResolveTexture(tg.tex)
	}
	cmd := queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {return}

	err := encode_composite(p, cmd, rpd, lsize, quads, draws, clear, triangles)
	testing.expectf(t, err == want, "%s: got %v want %v", name, err, want)
	testing.expectf(t, att->texture() == tg.tex, "%s: texture binding changed", name)
	testing.expectf(t, att->loadAction() == .Load, "%s: load action changed", name)
	testing.expectf(t, att->storeAction() == .DontCare, "%s: store action changed", name)
	testing.expectf(t, att->clearColor() == marker, "%s: clear color changed", name)

	img, ok := blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
	if !ok {return}
	defer image_destroy(&img)
	if sentinel != nil {
		bad := 0
		for i in 0 ..< len(img.pixels) {
			if img.pixels[i] != sentinel.pixels[i] {bad += 1}
		}
		testing.expectf(t, bad == 0, "%s: %d sentinel bytes changed", name, bad)
	}
}

@(test)
composite_rejects_without_touching_target :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	lsize := [2]f64{LW, LH}
	scale, _ := scale_for_target(LW, LH, W, H)
	fx: [FIXTURE_COUNT]Fixture
	made, fok := fixtures_init(t, &g, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	// A sprite rasterized for a 1x target is stale on this 2x target.
	scale1, _ := scale_for_target(LW, LH, int(LW), int(LH))
	stale: Fixture
	if !fixture_init(t, &g, &stale, "Fg", 28, FG, scale1) {return}
	defer fixture_destroy(&stale)

	tg: Target
	if !target_init(t, &g, &tg, W, H) {return}
	defer target_destroy(&tg)
	sentinel, sok := seed_sentinel(t, &g, &tg)
	if !sok {return}
	defer image_destroy(&sentinel)

	nan := f64(0h7FF8000000000000)
	quads := build_quads(130)
	defer delete(quads)
	good := build_draws(&fx)
	clear := MTL.ClearColor{0.9, 0.8, 0.7, 1}
	q := g.renderer.queue
	p := &g.painter

	// A valid draw first, then the failing one: nothing may be encoded.
	bad_draws :: proc(good: [9]Draw, bad: Draw) -> [3]Draw {
		return {good[0], good[1], bad}
	}
	// Records that look like a sprite but are inconsistent.
	self_sample := Sprite {
		texture = tg.tex,
		device  = g.renderer.device,
		width   = W,
		height  = H,
		scale   = scale,
		ready   = true,
	} // not owned: never destroyed
	wrong_size := fx[0].sprite
	wrong_size.width += 1
	wrong_device := fx[0].sprite
	wrong_device.device = (^MTL.Device)(uintptr(0x10)) // identity only, never dereferenced
	destroyed: Sprite

	Case :: struct {
		name: string,
		draw: Draw,
		want: Error,
	}
	cases := [?]Case {
		{"stale scale", {sprite = &stale.sprite, baseline = {10, 20}, clip = FULL_CLIP}, .Stale_Scale},
		{"destroyed sprite", {sprite = &destroyed, baseline = {10, 20}, clip = FULL_CLIP}, .Not_Ready},
		{"nil sprite", {sprite = nil, baseline = {10, 20}, clip = FULL_CLIP}, .Not_Ready},
		{"nan baseline", {sprite = &fx[0].sprite, baseline = {nan, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"overflow baseline", {sprite = &fx[0].sprite, baseline = {1e300, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"scaled overflow baseline", {sprite = &fx[0].sprite, baseline = {2e9, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"nan clip", {sprite = &fx[0].sprite, baseline = {10, 20}, clip = {0, 0, nan, 5}}, .Bad_Input},
		{"infinite clip edge", {sprite = &fx[0].sprite, baseline = {10, 20}, clip = {1e308, 0, 1e308, 5}}, .Bad_Input},
		{"wrong device", {sprite = &wrong_device, baseline = {10, 20}, clip = FULL_CLIP}, .Metal},
		{"inconsistent size", {sprite = &wrong_size, baseline = {10, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"samples the target", {sprite = &self_sample, baseline = {10, 20}, clip = FULL_CLIP}, .Bad_Input},
	}
	for c in cases {
		ds := bad_draws(good, c.draw)
		expect_rejected(t, &tg, &sentinel, c.name, p, lsize, quads, ds[:], clear, c.want, q)
	}

	// Argument and target errors, with visible quads and a valid draw available.
	ok_draws := [?]Draw{good[0], good[1]}
	expect_rejected(t, &tg, &sentinel, "nan clear", p, lsize, quads, ok_draws[:], {nan, 0, 0, 1}, .Bad_Input, q)
	expect_rejected(t, &tg, &sentinel, "infinite clear", p, lsize, quads, ok_draws[:], {0, 0, 0, f64(0h7FF0000000000000)}, .Bad_Input, q)
	expect_rejected(t, &tg, &sentinel, "zero logical width", p, {0, LH}, quads, ok_draws[:], clear, .Bad_Input, q)
	expect_rejected(t, &tg, &sentinel, "nan logical height", p, {LW, nan}, quads, ok_draws[:], clear, .Bad_Input, q)
	expect_rejected(t, &tg, &sentinel, "negative logical width", p, {-LW, LH}, quads, ok_draws[:], clear, .Bad_Input, q)
	var_painter: Painter // zero record: not ready
	expect_rejected(t, &tg, &sentinel, "unready painter", &var_painter, lsize, quads, ok_draws[:], clear, .Not_Ready, q)
	expect_rejected(t, &tg, &sentinel, "nil painter", nil, lsize, quads, ok_draws[:], clear, .Not_Ready, q)

	overrides := [?]string{"width", "height", "array", "level", "slice", "plane",
	                         "resolve", "color", "color resolve", "depth resolve", "stencil resolve"}
	for override in overrides {
		expect_rejected(t, &tg, &sentinel, override, p, lsize, quads, ok_draws[:], clear, .Metal, q, override)
	}

	// Nil command buffer, descriptor and attachment texture.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		cmd := q->commandBuffer()
		testing.expect_value(t, encode_composite(p, nil, rpd, lsize, quads, ok_draws[:], clear), Error.Bad_Input)
		testing.expect_value(t, encode_composite(p, cmd, nil, lsize, quads, ok_draws[:], clear), Error.Bad_Input)
		testing.expect_value(t, encode_composite(p, cmd, rpd, lsize, quads, ok_draws[:], clear), Error.Bad_Input)
	}

	// Targets with an incompatible format or without render-target usage. There is no way
	// to seed them through this renderer, so only the error and descriptor are checked.
	wrong_format, wrong_usage: Target
	if target_init(t, &g, &wrong_format, W, H, {.RenderTarget}, MTL.PixelFormat.RGBA8Unorm) {
		defer target_destroy(&wrong_format)
		expect_rejected(t, &wrong_format, nil, "rgba8 target", p, lsize, quads, ok_draws[:], clear, .Metal, q)
	}
	if target_init(t, &g, &wrong_usage, W, H, {.ShaderRead}) {
		defer target_destroy(&wrong_usage)
		expect_rejected(t, &wrong_usage, nil, "target without render usage", p, lsize, quads, ok_draws[:], clear, .Metal, q)
	}

	// No regular blit from a multisample texture. Check descriptor state
	// directly, then reuse the same command buffer for the sentinel read.
	{
		NS.scoped_autoreleasepool()
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(W), NS.UInteger(H), false)
		td->setTextureType(._2DMultisample)
		td->setSampleCount(4)
		td->setStorageMode(.Private)
		td->setUsage({.RenderTarget})
		ms := g.renderer.device->newTextureWithDescriptor(td)
		if !testing.expect(t, ms != nil) {return}
		defer ms->release()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(ms)
		att->setLoadAction(.DontCare)
		cmd := q->commandBuffer()
		testing.expect_value(t, encode_composite(p, cmd, rpd, lsize, quads, ok_draws[:], clear), Error.Metal)
		testing.expect(t, att->texture() == ms && att->loadAction() == .DontCare)
		img, ok := blit_and_read(t, cmd, tg.tex, tg.buffer, tg.w, tg.h, tg.stride)
		if !ok {return}
		defer image_destroy(&img)
		testing.expect(t, !images_differ(sentinel, img))
	}

	// A valid composite still succeeds afterwards on the same target.
	tb: Target
	if target_init(t, &g, &tb, W, H) {
		defer target_destroy(&tb)
		img, ok := render_fused(t, &g, &tb, lsize, clear, quads, ok_draws[:])
		if ok {image_destroy(&img)}
	}
}

@(test)
composite_clip_pixel_box_matches_quad_pixel_box :: proc(t: ^testing.T) {
	clips := [?]metal.Rect {
		FULL_CLIP,
		{0, 0, LW, LH},
		{-10, -10, LW + 20, LH + 20},
		{0, 0, 0, 10},
		{0, 0, 10, 0},
		{10, 10, -5, 10},
		{0.25, 0.25, 0.5, 0.5},
		{0.25, 0.25, 0.25, 0.25},
		{0.1, 0.1, 0.1, 0.1},
		{10.5, 12.25, 1.0, 1.0},
		{10.5, 12.25, 0.5, 0.5},
		{-5.25, 3.75, 20.5, 15.25},
		{LW - 0.5, LH - 0.5, 10, 10},
		{LW, 0, 10, 10},
		{0, LH, 10, 10},
		{14.3333333333, 9.6666666667, 27.125, 11.875},
	}
	for factor in 1 ..= 2 {
		W, H := int(LW) * factor, int(LH) * factor
		for c in clips {
			got, got_ok := clip_pixel_box(c, LW, LH, W, H)
			want, want_ok := metal.quad_pixel_box(
				metal.Quad{bounds = {0, 0, LW, LH}, clip = c, rgba = {1, 1, 1, 1}},
				LW,
				LH,
				W,
				H,
			)
			testing.expectf(t, got_ok == want_ok, "factor=%d clip=%v ok: got %v want %v", factor, c, got_ok, want_ok)
			if got_ok && want_ok {
				testing.expectf(t, got == want, "factor=%d clip=%v box: got %v want %v", factor, c, got, want)
			}
		}
	}
	// Invalid target extents must return ok=false, matching quad_pixel_box.
	nan := f64(0h7FF8000000000000)
	_, ok1 := clip_pixel_box(FULL_CLIP, 0, LH, 160, 64)
	_, ok2 := clip_pixel_box(FULL_CLIP, LW, nan, 160, 64)
	_, ok3 := clip_pixel_box(FULL_CLIP, LW, LH, 0, 64)
	testing.expect(t, !ok1 && !ok2 && !ok3)
}

@(test)
composite_batch_boundaries_and_overflow :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	lsize := [2]f64{LW, LH}
	scale, _ := scale_for_target(LW, LH, W, H)
	fx: [FIXTURE_COUNT]Fixture
	made, fok := fixtures_init(t, &g, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	ta, tb: Target
	if !target_init(t, &g, &ta, W, H) {return}
	defer target_destroy(&ta)
	if !target_init(t, &g, &tb, W, H) {return}
	defer target_destroy(&tb)

	clear := MTL.ClearColor{0.15, 0.25, 0.35, 1}
	quads := build_quads(8)
	defer delete(quads)

	// Build `target_vis` visible draws with interleaved empty sprites and clipped-out draws,
	// including texture runs and scissor transitions crossing the 64 and 127 boundaries.
	make_boundary_draws :: proc(
		fx: ^[FIXTURE_COUNT]Fixture,
		target_vis: int,
		same_tex_across_cap: bool,
	) -> (
		draws: [dynamic]Draw,
		bitmaps: [dynamic]^Bitmap,
	) {
		clips := [3]metal.Rect{FULL_CLIP, {10, 6, 120, 48}, {24, 12, 90, 36}}
		for v in 0 ..< target_vis {
			if v % 9 == 4 {
				append(&draws, Draw{sprite = &fx[3].sprite, baseline = {20, 30}, clip = FULL_CLIP})
				append(&bitmaps, &fx[3].bitmap)
			}
			if v % 11 == 7 {
				append(&draws, Draw{sprite = &fx[0].sprite, baseline = {20, 30}, clip = {500, 500, 10, 10}})
				append(&bitmaps, &fx[0].bitmap)
			}
			fi := v % 3
			if same_tex_across_cap && (v >= 62 && v <= 66 || v >= 125 && v <= 129) {
				fi = 1
			}
			ci := 0
			if v % 5 == 2 || v == 126 || v == 128 {
				ci = 1
			} else if v == 127 {
				ci = 2
			}
			d := Draw {
				sprite   = &fx[fi].sprite,
				baseline = {12.25 + f64(v * 17 % 100), 22.5 + f64(v * 13 % 30)},
				clip     = clips[ci],
			}
			append(&draws, d)
			append(&bitmaps, &fx[fi].bitmap)
		}
		// Trailing invisible draws after the last visible draw.
		append(&draws, Draw{sprite = &fx[3].sprite, baseline = {10, 20}, clip = FULL_CLIP})
		append(&bitmaps, &fx[3].bitmap)
		append(&draws, Draw{sprite = &fx[2].sprite, baseline = {10, 20}, clip = {900, 900, 10, 10}})
		append(&bitmaps, &fx[2].bitmap)
		return
	}

	counts := [?]int{0, 1, 63, 64, 65, 126, 127, 128, 254, 255, 257}
	for n in counts {
		for same_run in ([?]bool{false, true}) {
			draws, bitmaps := make_boundary_draws(&fx, n, same_run)
			defer delete(draws)
			defer delete(bitmaps)

			// Verify exact visible count.
			vis := 0
			for d in draws {
				_, ok, err := plan_draw(d, LW, LH, W, H, scale)
				testing.expect_value(t, err, Error.None)
				if ok {vis += 1}
			}
			testing.expectf(t, vis == n, "n=%d same_run=%v: expected %d visible, got %d", n, same_run, n, vis)

			name := fmt.tprintf("boundary vis=%d same_run=%v", n, same_run)
			img, ok := check_pair(t, &g, &ta, &tb, name, lsize, clear, quads, draws[:])
			if ok {image_destroy(&img)}

			// Also verify against the independent CPU model (no quads) at key capacity edges.
			if !same_run && (n == 65 || n == 127 || n == 128 || n == 257) {
				fimg, fok2 := render_fused(t, &g, &tb, lsize, clear, nil, draws[:])
				if fok2 {
					defer image_destroy(&fimg)
					model := cpu_model(clear, LW, LH, W, H, draws[:], bitmaps[:])
					defer delete(model)
					expect_matches_model(t, name, fimg, model, 2)
				}
			}
		}
	}
}

@(test)
composite_overflow_preflight_rejection_and_zero_allocs :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	W, H := 320, 128
	lsize := [2]f64{LW, LH}
	scale, _ := scale_for_target(LW, LH, W, H)
	fx: [FIXTURE_COUNT]Fixture
	made, fok := fixtures_init(t, &g, &fx, scale)
	defer for i in 0 ..< made {fixture_destroy(&fx[i])}
	if !fok {return}
	scale1, _ := scale_for_target(LW, LH, int(LW), int(LH))
	stale: Fixture
	if !fixture_init(t, &g, &stale, "Fg", 28, FG, scale1) {return}
	defer fixture_destroy(&stale)

	tg: Target
	if !target_init(t, &g, &tg, W, H) {return}
	defer target_destroy(&tg)
	sentinel, sok := seed_sentinel(t, &g, &tg)
	if !sok {return}
	defer image_destroy(&sentinel)

	quads := build_quads(16)
	defer delete(quads)
	clear := MTL.ClearColor{0.8, 0.7, 0.6, 1}
	q := g.renderer.queue
	p := &g.painter

	// 130 visible draws (past SPRITE_BATCH_CAP = 127) plus one invalid final draw.
	prefix := make([dynamic]Draw, 0, 132)
	defer delete(prefix)
	for i in 0 ..< 130 {
		append(&prefix, Draw{
			sprite   = &fx[i % 3].sprite,
			baseline = {12.25 + f64(i * 11 % 100), 26.5 + f64(i * 7 % 25)},
			clip     = FULL_CLIP,
		})
	}
	// Make the 130th draw use fx[0] so the bad same-texture case hits prev_tex!
	prefix[129].sprite = &fx[0].sprite

	wrong_size_same_tex := fx[0].sprite
	wrong_size_same_tex.width += 1
	wrong_device_same_tex := fx[0].sprite
	wrong_device_same_tex.device = (^MTL.Device)(uintptr(0x20))
	self_sample := Sprite {
		texture = tg.tex,
		device  = g.renderer.device,
		width   = W,
		height  = H,
		scale   = scale,
		ready   = true,
	}
	nan := f64(0h7FF8000000000000)

	Bad_Case :: struct {
		name: string,
		draw: Draw,
		want: Error,
	}
	bad_cases := [?]Bad_Case {
		{"overflow nan baseline", {sprite = &fx[0].sprite, baseline = {nan, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"overflow stale scale", {sprite = &stale.sprite, baseline = {10, 20}, clip = FULL_CLIP}, .Stale_Scale},
		{"overflow same-tex wrong size", {sprite = &wrong_size_same_tex, baseline = {10, 20}, clip = FULL_CLIP}, .Bad_Input},
		{"overflow same-tex wrong device", {sprite = &wrong_device_same_tex, baseline = {10, 20}, clip = FULL_CLIP}, .Metal},
		{"overflow samples target", {sprite = &self_sample, baseline = {10, 20}, clip = FULL_CLIP}, .Bad_Input},
	}
	for bc in bad_cases {
		ds := make([dynamic]Draw, len(prefix) + 1)
		defer delete(ds)
		copy(ds[:len(prefix)], prefix[:])
		ds[len(prefix)] = bc.draw
		expect_rejected(t, &tg, &sentinel, bc.name, p, lsize, quads, ds[:], clear, bc.want, q)
	}

	// Standalone encode also rejects an invalid final draw past capacity.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		ds := make([dynamic]Draw, len(prefix) + 1)
		defer delete(ds)
		copy(ds[:len(prefix)], prefix[:])
		ds[len(prefix)] = Draw{sprite = &stale.sprite, baseline = {10, 20}, clip = FULL_CLIP}
		cmd := q->commandBuffer()
		testing.expect_value(t, encode(p, cmd, tg.tex, lsize, ds[:]), Error.Stale_Scale)
	}

	// Zero Odin heap allocations on both sides of capacity (60 and 257 visible draws),
	// for both encode_composite and standalone encode.
	for count in ([?]int{60, 257}) {
		ds := make([dynamic]Draw, 0, count + 20)
		defer delete(ds)
		for i in 0 ..< count {
			if i % 15 == 5 {
				append(&ds, Draw{sprite = &fx[3].sprite, baseline = {10, 20}, clip = FULL_CLIP})
			}
			append(&ds, Draw{
				sprite   = &fx[i % 3].sprite,
				baseline = {12.25 + f64(i * 17 % 100), 26.5 + f64(i * 13 % 25)},
				clip     = i % 4 == 3 ? metal.Rect{10, 8, 120, 48} : FULL_CLIP,
			})
		}

		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd->colorAttachments()->object(0)->setTexture(tg.tex)
		cmd := q->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}

		c := Counting{backing = context.allocator}
		err1, err2: Error
		{
			context.allocator = runtime.Allocator{procedure = counting_proc, data = &c}
			context.temp_allocator = context.allocator
			err1 = encode_composite(p, cmd, rpd, lsize, quads, ds[:], clear)
			err2 = encode(p, cmd, tg.tex, lsize, ds[:])
		}
		testing.expectf(t, err1 == .None, "count=%d encode_composite: %v", count, err1)
		testing.expectf(t, err2 == .None, "count=%d encode: %v", count, err2)
		testing.expectf(t, c.calls == 0, "count=%d expected 0 Odin allocations, got %d", count, c.calls)
		img, ok := blit_and_read(t, cmd, tg.tex, tg.buffer, W, H, tg.stride)
		if ok {image_destroy(&img)}
	}
}

@(test)
composite_flat_shader_and_scissor_edge_cases :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	clear := MTL.ClearColor{0.18, 0.28, 0.38, 1}
	for factor in 1 ..= 2 {
		W, H := int(LW) * factor, int(LH) * factor
		lsize := [2]f64{LW, LH}
		scale, _ := scale_for_target(LW, LH, W, H)
		fx: [FIXTURE_COUNT]Fixture
		made, fok := fixtures_init(t, &g, &fx, scale)
		defer for i in 0 ..< made {fixture_destroy(&fx[i])}
		if !fok {return}
		ta, tb: Target
		if !target_init(t, &g, &ta, W, H) {return}
		defer target_destroy(&ta)
		if !target_init(t, &g, &tb, W, H) {return}
		defer target_destroy(&tb)

		one_px := 1.0 / f64(factor)
		s0, s1, s2 := &fx[0].sprite, &fx[1].sprite, &fx[2].sprite
		draws := [?]Draw {
			// Negative origin with full clip and with fractional clip.
			{sprite = s0, baseline = {-6.5, 10.25}, clip = FULL_CLIP},
			{sprite = s0, baseline = {-4.25, 14.5}, clip = {1.25, 2.75, 18.5, 22.5}},
			// Half-pixel snapping ties.
			{sprite = s1, baseline = {20.25, 30.25}, clip = FULL_CLIP},
			{sprite = s1, baseline = {20.5, 30.5}, clip = FULL_CLIP},
			// 1-device-pixel wide and 1-device-pixel tall clips through ink.
			{sprite = s0, baseline = {50, 36}, clip = {56, 10, one_px, 40}},
			{sprite = s0, baseline = {50, 36}, clip = {45, 26, 40, one_px}},
			// Clipped on all 4 sides simultaneously inside the sprite bounds.
			{sprite = s1, baseline = {80, 42}, clip = {84.25, 24.75, 14.5, 12.25}},
			// Repeated texture with different clips, then restored full clip.
			{sprite = s2, baseline = {105, 38}, clip = {108, 22, 16, 18}},
			{sprite = s2, baseline = {108, 40}, clip = FULL_CLIP},
			// Sub-pixel clip and transparent overlap.
			{sprite = s0, baseline = {110.75, 41.25}, clip = {112.25, 24.25, 0.5, 0.5}},
		}
		bms := [?]^Bitmap{
			&fx[0].bitmap, &fx[0].bitmap,
			&fx[1].bitmap, &fx[1].bitmap,
			&fx[0].bitmap, &fx[0].bitmap,
			&fx[1].bitmap,
			&fx[2].bitmap, &fx[2].bitmap,
			&fx[0].bitmap,
		}

		name := fmt.tprintf("flat+scissor edge cases %dx", factor)
		fused, ok := check_pair(t, &g, &ta, &tb, name, lsize, clear, nil, draws[:])
		if !ok {return}
		defer image_destroy(&fused)

		model := cpu_model(clear, LW, LH, W, H, draws[:], bms[:])
		defer delete(model)
		expect_matches_model(t, name, fused, model, 2)

		// Reversed order must also match both two-pass and CPU model.
		rd := reversed_draws(draws[:])
		defer delete(rd)
		rb := make([]^Bitmap, len(bms))
		defer delete(rb)
		for b, i in bms {
			rb[len(bms) - 1 - i] = b
		}
		rname := fmt.tprintf("flat+scissor edge cases reversed %dx", factor)
		rfused, rok := check_pair(t, &g, &ta, &tb, rname, lsize, clear, nil, rd)
		if !rok {return}
		defer image_destroy(&rfused)
		rmodel := cpu_model(clear, LW, LH, W, H, rd, rb)
		defer delete(rmodel)
		expect_matches_model(t, rname, rfused, rmodel, 2)
		testing.expectf(t, images_differ(fused, rfused), "%dx: reversed edge-case draws must differ", factor)
	}
}

@(test)
composite_rejects_stale_triangle_scissor :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	tg: Target
	if !target_init(t, &g, &tg, 16, 16) {return}
	defer target_destroy(&tg)
	sentinel, ok := seed_sentinel(t, &g, &tg)
	if !ok {return}
	defer image_destroy(&sentinel)
	triangles := [1]metal.Triangle{{scissor = {0, 0, 32, 32}}}
	expect_rejected(t, &tg, &sentinel, "stale triangle scissor", &g.painter, {16, 16}, nil, nil, {0, 0, 0, 1}, .Bad_Input, g.renderer.queue, "", triangles[:])
}
