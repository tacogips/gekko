#+build darwin
#+test
package gekko_scene_paint

// Shared test fixture: a real Metal renderer, fresh borrowed window.Frame values backed by
// a private BGRA8Unorm target, a retained-reference command and a fresh pass descriptor,
// readback of the composed pixels, a failing allocator and small scene builders. Nothing
// here substitutes images: every pixel the tests compare was composed by the production
// composite routine and read back from the GPU.

import "core:math"
import "core:mem"
import "core:testing"
import metal "../metal"
import ui "../ui"
import window "../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// ---- hook-neutral counters ----------------------------------------------------------------

HOOKS :: SCENE_PAINT_TEST_HOOKS

when SCENE_PAINT_TEST_HOOKS {
	cnt :: proc(e: Event) -> int {
		c := hooks_counts()
		return c[e]
	}
	reset_hooks :: proc() {
		hooks_reset()
	}
	arm :: proc(s: Site) {
		hooks_arm(s)
	}
	// Acquisitions that a preflight rejection must never perform.
	cold_acq :: proc() -> int {
		c := hooks_counts()
		return c[.Pipeline_New] + c[.Retain] + c[.Renderer_New] + c[.Sprite_New] + c[.Target_New] + c[.Buffer_New]
	}
} else {
	cnt :: proc(e: Event) -> int {
		return 0
	}
	reset_hooks :: proc() {}
	arm :: proc(s: Site) {}
	cold_acq :: proc() -> int {
		return 0
	}
}

// ---- images ---------------------------------------------------------------------------------

Image :: struct {
	data: []byte, // tight BGRA rows, owned with context.allocator
	w, h: int,
}

image_destroy :: proc(img: ^Image) {
	if img.data != nil {
		delete(img.data)
	}
	img^ = {}
}

// RGBA at (x, y); the bytes are BGRA.
pixel_at :: proc(img: Image, x, y: int) -> [4]int {
	o := (y * img.w + x) * 4
	return {int(img.data[o + 2]), int(img.data[o + 1]), int(img.data[o + 0]), int(img.data[o + 3])}
}

// Borrowed view of captured pixels (stride equals 4 * width by contract).
image_of :: proc(px: Pixels) -> Image {
	return Image{data = px.data, w = px.width, h = px.height}
}

image_equal :: proc(a, b: Image) -> bool {
	if a.w != b.w || a.h != b.h || len(a.data) != len(b.data) {
		return false
	}
	for i in 0 ..< len(a.data) {
		if a.data[i] != b.data[i] {
			return false
		}
	}
	return true
}

// Pixels that differ inside the half-open box [x0, x1) x [y0, y1).
diff_inside :: proc(a, b: Image, x0, y0, x1, y1: int) -> int {
	n := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			if pixel_at(a, x, y) != pixel_at(b, x, y) {
				n += 1
			}
		}
	}
	return n
}

// Pixels that differ anywhere outside the box.
diff_outside :: proc(a, b: Image, x0, y0, x1, y1: int) -> int {
	n := 0
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			if x >= x0 && x < x1 && y >= y0 && y < y1 {
				continue
			}
			if pixel_at(a, x, y) != pixel_at(b, x, y) {
				n += 1
			}
		}
	}
	return n
}

// ---- renderer and frames ----------------------------------------------------------------------

Fixture :: struct {
	renderer: metal.Renderer,
}

fixture_init :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	f^ = {}
	err := metal.renderer_init(&f.renderer)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		if len(err) > 0 {
			delete(err)
		}
		return false
	}
	return true
}

fixture_destroy :: proc(f: ^Fixture) {
	metal.renderer_destroy(&f.renderer)
}

Fixture_Frame :: struct {
	frame: window.Frame,
	tex:   ^MTL.Texture, // owned +1 until finish or drop
	buf:   ^MTL.Buffer, // created by finish
	pitch: int,
}

// A texture of an arbitrary format and usage on the renderer's device (+1).
make_texture :: proc(r: ^metal.Renderer, pw, ph: int, format: MTL.PixelFormat, usage: MTL.TextureUsage) -> ^MTL.Texture {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(pw), NS.UInteger(ph), false)
	if td == nil {
		return nil
	}
	td->setUsage(usage)
	td->setStorageMode(.Private)
	return r.device->newTextureWithDescriptor(td)
}

// Fresh frame on an arbitrary renderer. The caller keeps an autorelease pool open until it
// finishes or drops the frame (the descriptor and command are autoreleased).
frame_on :: proc(t: ^testing.T, r: ^metal.Renderer, lw, lh, scale: f64, pw, ph: int) -> (ff: Fixture_Frame, ok: bool) {
	if !testing.expect(t, pw > 0 && ph > 0 && pw <= MAX_AXIS && ph <= MAX_AXIS, "fixture extent") {
		return
	}
	tex := make_texture(r, pw, ph, metal.PIXEL_FORMAT, {.RenderTarget})
	if !testing.expect(t, tex != nil, "target texture") {
		return
	}
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	cmd := r.queue->commandBuffer()
	if !testing.expect(t, rpd != nil && cmd != nil, "pass descriptor and command") {
		tex->release()
		return
	}
	rpd->colorAttachments()->object(0)->setTexture(tex)
	ff.tex = tex
	ff.frame = window.Frame {
		renderer       = r,
		command_buffer = cmd,
		pass           = rpd,
		metrics        = window.Metrics{width = lw, height = lh, scale = scale, pixel_w = pw, pixel_h = ph},
		sequence       = 1,
	}
	return ff, true
}

fixture_frame :: proc(t: ^testing.T, f: ^Fixture, lw, lh, scale: f64, pw, ph: int) -> (ff: Fixture_Frame, ok: bool) {
	return frame_on(t, &f.renderer, lw, lh, scale, pw, ph)
}

// Frame sized for a scene (exact pixel product).
frame_for :: proc(t: ^testing.T, f: ^Fixture, s: Scene) -> (ff: Fixture_Frame, ok: bool) {
	pw := int(math.floor(s.width * s.scale + 0.5))
	ph := int(math.floor(s.height * s.scale + 0.5))
	return fixture_frame(t, f, s.width, s.height, s.scale, pw, ph)
}

// Appends the readback blit on the same command after the composite encoder ended, commits,
// waits, verifies completion and copies tight rows. Releases the texture and the buffer.
fixture_finish :: proc(t: ^testing.T, f: ^Fixture, ff: ^Fixture_Frame) -> (img: Image, ok: bool) {
	return finish_on(t, &f.renderer, ff)
}

finish_on :: proc(t: ^testing.T, r: ^metal.Renderer, ff: ^Fixture_Frame) -> (img: Image, ok: bool) {
	w, h := ff.frame.metrics.pixel_w, ff.frame.metrics.pixel_h
	pitch := (4 * w + 255) / 256 * 256
	defer {
		if ff.buf != nil {
			ff.buf->release()
		}
		if ff.tex != nil {
			ff.tex->release()
		}
		ff.buf, ff.tex = nil, nil
	}
	buf := r.device->newBufferWithLength(NS.UInteger(pitch * h), MTL.ResourceOptions{})
	if !testing.expect(t, buf != nil, "readback buffer") {
		return
	}
	ff.buf = buf
	ff.pitch = pitch
	cmd := ff.frame.command_buffer
	blit := cmd->blitCommandEncoder()
	if !testing.expect(t, blit != nil, "blit encoder") {
		return
	}
	blit->copyFromTexture(
		ff.tex,
		0,
		0,
		MTL.Origin{0, 0, 0},
		MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
		buf,
		0,
		NS.UInteger(pitch),
		NS.UInteger(pitch * h),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expectf(t, cmd->status() == .Completed && cmd->error() == nil, "command status %v", cmd->status()) {
		return
	}
	data, derr := make([]byte, 4 * w * h)
	if !testing.expect(t, derr == nil, "image allocation") {
		return
	}
	src := ([^]byte)(buf->contents())
	for y in 0 ..< h {
		copy(data[y * 4 * w:(y + 1) * 4 * w], src[y * pitch:y * pitch + 4 * w])
	}
	return Image{data = data, w = w, h = h}, true
}

// Abandons a frame without committing: the command is dropped.
fixture_drop :: proc(ff: ^Fixture_Frame) {
	if ff.buf != nil {
		ff.buf->release()
	}
	if ff.tex != nil {
		ff.tex->release()
	}
	ff^ = {}
}

pool_begin :: proc() -> ^NS.AutoreleasePool {
	return NS.AutoreleasePool.alloc()->init()
}

// ---- failing allocator -------------------------------------------------------------------------

// Fails the `fail_at`-th allocation (1-based) once; zero never fails. `count` counts every
// allocation request seen since the last reset.
Fail_Alloc :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
	failed:  int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	fa := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fa.count += 1
		if fa.fail_at != 0 && fa.count == fa.fail_at {
			fa.failed += 1
			return nil, .Out_Of_Memory
		}
	}
	return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

fail_alloc :: proc(fa: ^Fail_Alloc) -> mem.Allocator {
	if fa.backing.procedure == nil {
		fa.backing = context.allocator
	}
	return mem.Allocator{procedure = fail_alloc_proc, data = fa}
}

// ---- scenes -----------------------------------------------------------------------------------

Fill :: struct {
	r: ui.Rect,
	c: ui.Color,
}

// Starts from a zero ui.Window or reuses an initialized one, builds the fills in order and
// commits them. Returns false on any ui error.
commit_fills :: proc(w: ^ui.Window, vp: ui.Rect, fills: []Fill) -> bool {
	if !w.initialized {
		ui.window_init(w)
	}
	if ui.begin_frame(w, vp) != .None {
		return false
	}
	for f in fills {
		if ui.add_decoration(w, f.r, .Ordinary, f.c) != .None {
			ui.abort_frame(w)
			return false
		}
	}
	_, err := ui.commit_frame(w)
	return err == .None
}

scene_destroy :: proc(w: ^ui.Window) {
	ui.window_close(w)
}

// A red box and a translucent blue box overlapping it, in a 16 x 12 logical viewport.
STD_VIEWPORT :: ui.Rect{0, 0, 16, 12}
std_fills :: proc() -> [2]Fill {
	return {Fill{{2, 2, 6, 4}, {1, 0, 0, 1}}, Fill{{4, 3, 6, 4}, {0, 0, 1, 0.5}}}
}

commit_std :: proc(w: ^ui.Window) -> bool {
	f := std_fills()
	return commit_fills(w, STD_VIEWPORT, f[:])
}

mk_scene :: proc(w: ^ui.Window, gen: u64, labels: []Label, scale := 1.0, lw := 16.0, lh := 12.0) -> Scene {
	return Scene{scene = w, generation = gen, width = lw, height = lh, scale = scale, clear = {0, 0, 0, 1}, labels = labels}
}

lbl :: proc(s: string, x: f64 = 2, tint := ui.Color{1, 1, 1, 1}) -> Label {
	return Label{text = s, size_pt = 10, tint = tint, baseline = {x, 10}, clip = {0, 0, 16, 12}}
}

init_ok :: proc(t: ^testing.T, p: ^Painter, quads := 16, labels := 4, allocator := context.allocator) -> bool {
	return testing.expect_value(t, init(p, Config{max_quads = quads, max_labels = labels}, allocator), Error.None)
}

// Captures and requires success; the caller releases the returned pixels.
capture_ok :: proc(t: ^testing.T, p: ^Painter, s: Scene) -> (px: Pixels, ok: bool) {
	got, err := capture(p, s)
	if !testing.expect_value(t, err, Error.None) {
		return {}, false
	}
	return got, true
}

// Reference image: a fresh capture painter and the same scene. Owned with context.allocator.
reference_image :: proc(t: ^testing.T, s: Scene) -> (img: Image, ok: bool) {
	p: Painter
	if !init_ok(t, &p) {
		return
	}
	defer destroy(&p)
	px, cok := capture_ok(t, &p, s)
	if !cok {
		return
	}
	defer release(&px)
	data := make([]byte, len(px.data))
	copy(data, px.data)
	return Image{data = data, w = px.width, h = px.height}, true
}

st_of :: proc(p: ^Painter) -> ^State {
	return (^State)(p.state)
}

// Draws into a fresh fixture frame and reads it back. A rejected draw drops the frame.
draw_once :: proc(t: ^testing.T, f: ^Fixture, p: ^Painter, s: Scene) -> (img: Image, err: Error) {
	ff, ok := frame_for(t, f, s)
	if !ok {
		return {}, .Bad_Input
	}
	err = draw(p, ff.frame, s)
	if err != .None {
		fixture_drop(&ff)
		return {}, err
	}
	im, fok := fixture_finish(t, f, &ff)
	if !testing.expect(t, fok, "fixture_finish") {
		return {}, .GPU
	}
	return im, .None
}
