#+build darwin
#+test
package gekko_scene_paint

// Shared helpers of the real-pixel evidence tests (pixels_test, stability_test, hit_test).
// Every image here comes from paint.capture or from paint.draw into a fixture frame: real
// composed BGRA bytes, never a synthetic substitute. Image, image_destroy, pixel_at and the
// Fixture family are defined by fixture_test.odin.
//
// Evidence: each paired comparison saves both raw images and a JSON record under the
// directory in SCENE_PAINT_EVIDENCE. The fallback is scene-paint-evidence.<ns> under
// RAVEN_RUN_DIR, TMPDIR, or /tmp, in that order.
//
//   <test>.<tag>.<a_name>.bgra, <test>.<tag>.<b_name>.bgra, <test>.<tag>.json
//
// JSON fields: schema ("scene-paint-pixel-evidence-1"), test, tag, scale, width, height,
// stride (4 * width, tight), format ("BGRA8_Unorm"), a {name, file, fnv64}, b {name, file,
// fnv64}, masks [{x0, y0, x1, y1, scale, pixels}], diff_in_mask, diff_out_mask,
// samples [{x, y, a [r,g,b,a], b [r,g,b,a]}], note.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import ui "../ui"

C2_Fill :: struct {
	r: ui.Rect,
	c: ui.Color,
}

C2_Env :: struct {
	win: ui.Window,
	p:   Painter,
	gen: u64,
}

// Independent coverage mask: the pixels whose centers (i + 0.5) / scale lie in the half-open
// logical interval [x0, x1) x [y0, y1), intersected with the w x h target.
C2_Mask :: struct {
	x0, y0, x1, y1: f64,
	scale:          f64,
	w, h:           int,
}

C2_Sample :: struct {
	x, y: int,
}

C2_Diff :: struct {
	in_mask, out_mask: int, // differing pixels inside the union of masks and outside it
	mask_pixels:       int,
}

// ---- scene and painter ------------------------------------------------------------------

c2_commit :: proc(t: ^testing.T, w: ^ui.Window, vp: ui.Rect, fills: []C2_Fill) -> bool {
	if !testing.expect_value(t, ui.begin_frame(w, vp), ui.Frame_Error.None) {
		return false
	}
	for f in fills {
		if !testing.expect_value(t, ui.add_decoration(w, f.r, .Ordinary, f.c), ui.Frame_Error.None) {
			ui.abort_frame(w)
			return false
		}
	}
	_, err := ui.commit_frame(w)
	return testing.expect_value(t, err, ui.Frame_Error.None)
}

c2_env_init :: proc(t: ^testing.T, e: ^C2_Env, vp: ui.Rect, fills: []C2_Fill, max_labels := 4) -> bool {
	e^ = {}
	ui.window_init(&e.win)
	if !c2_commit(t, &e.win, vp, fills) {
		ui.window_close(&e.win)
		return false
	}
	if !testing.expect_value(t, init(&e.p, Config{max_quads = 64, max_labels = max_labels}), Error.None) {
		ui.window_close(&e.win)
		return false
	}
	return true
}

c2_env_destroy :: proc(e: ^C2_Env) {
	destroy(&e.p)
	ui.window_close(&e.win)
}

c2_next :: proc(e: ^C2_Env) -> u64 {
	e.gen += 1
	return e.gen
}

c2_scene :: proc(e: ^C2_Env, gen: u64, lw, lh, scale: f64, clear: ui.Color, labels: []Label) -> Scene {
	return Scene{scene = &e.win, generation = gen, width = lw, height = lh, scale = scale, clear = clear, labels = labels}
}

// Captures and returns the held pixel owner. Checks tight stride, dimensions and format.
c2_cap_raw :: proc(t: ^testing.T, e: ^C2_Env, s: Scene) -> (px: Pixels, ok: bool) {
	err: Error
	px, err = capture(&e.p, s)
	if !testing.expect_value(t, err, Error.None) {
		return {}, false
	}
	good := px.format == .BGRA8_Unorm && px.width > 0 && px.height > 0 && px.stride == 4 * px.width && len(px.data) == px.stride * px.height
	if !testing.expectf(t, good, "bad pixel layout: %dx%d stride %d len %d format %v", px.width, px.height, px.stride, len(px.data), px.format) {
		release(&px)
		return {}, false
	}
	return px, true
}

c2_clone :: proc(px: Pixels) -> Image {
	d := make([]byte, len(px.data))
	copy(d, px.data)
	return Image{data = d, w = px.width, h = px.height}
}

c2_cap :: proc(t: ^testing.T, e: ^C2_Env, s: Scene) -> (img: Image, ok: bool) {
	px, got := c2_cap_raw(t, e, s)
	if !got {
		return {}, false
	}
	img = c2_clone(px)
	release(&px)
	return img, true
}

c2_equal :: proc(a, b: Image) -> bool {
	return a.w == b.w && a.h == b.h && len(a.data) == len(b.data) && mem.compare(a.data, b.data) == 0
}

// ---- masks and diffs --------------------------------------------------------------------

c2_mask :: proc(clip: ui.Rect, scale: f64, w, h: int) -> C2_Mask {
	x0, y0 := f64(clip.left), f64(clip.top)
	return C2_Mask{x0 = x0, y0 = y0, x1 = x0 + f64(clip.width), y1 = y0 + f64(clip.height), scale = scale, w = w, h = h}
}

c2_in_mask :: proc(m: C2_Mask, x, y: int) -> bool {
	if x < 0 || y < 0 || x >= m.w || y >= m.h {
		return false
	}
	cx := (f64(x) + 0.5) / m.scale
	cy := (f64(y) + 0.5) / m.scale
	return cx >= m.x0 && cx < m.x1 && cy >= m.y0 && cy < m.y1
}

c2_in_any :: proc(ms: []C2_Mask, x, y: int) -> bool {
	for m in ms {
		if c2_in_mask(m, x, y) {
			return true
		}
	}
	return false
}

c2_px_differs :: proc(a, b: Image, x, y: int) -> bool {
	o := (y * a.w + x) * 4
	return a.data[o] != b.data[o] || a.data[o + 1] != b.data[o + 1] || a.data[o + 2] != b.data[o + 2] || a.data[o + 3] != b.data[o + 3]
}

// Differing pixels inside the union of `ms` and outside it. Images must have equal size.
c2_diff :: proc(a, b: Image, ms: []C2_Mask) -> C2_Diff {
	d: C2_Diff
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			inside := c2_in_any(ms, x, y)
			if inside {
				d.mask_pixels += 1
			}
			if c2_px_differs(a, b, x, y) {
				if inside {
					d.in_mask += 1
				} else {
					d.out_mask += 1
				}
			}
		}
	}
	return d
}

// Differing pixels inside one mask.
c2_diff_in :: proc(a, b: Image, m: C2_Mask) -> int {
	n := 0
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			if c2_in_mask(m, x, y) && c2_px_differs(a, b, x, y) {
				n += 1
			}
		}
	}
	return n
}

// Differing pixels in one column / row range of the whole image.
c2_diff_col :: proc(a, b: Image, x: int) -> int {
	n := 0
	for y in 0 ..< a.h {
		if c2_px_differs(a, b, x, y) {
			n += 1
		}
	}
	return n
}

c2_diff_row :: proc(a, b: Image, y: int) -> int {
	n := 0
	for x in 0 ..< a.w {
		if c2_px_differs(a, b, x, y) {
			n += 1
		}
	}
	return n
}

// Allowed per-channel distance, in bytes, for source-over rounding.
c2_near :: proc(got: [4]int, want: [4]int, tol := 1) -> bool {
	for i in 0 ..< 4 {
		d := got[i] - want[i]
		if d < 0 {
			d = -d
		}
		if d > tol {
			return false
		}
	}
	return true
}

c2_byte :: proc(v: f64) -> int {
	return int(v * 255 + 0.5)
}

// ---- evidence ---------------------------------------------------------------------------

@(private = "file")
ev_dir: string

c2_fnv64 :: proc(data: []byte) -> u64 {
	h := u64(0xcbf29ce484222325)
	for b in data {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	return h
}

c2_evidence_dir :: proc() -> string {
	if len(ev_dir) > 0 {
		return ev_dir
	}
	// Process lifetime storage outside the test allocator so leak tracking stays exact.
	context.allocator = runtime.heap_allocator()
	d := os.get_env_alloc("SCENE_PAINT_EVIDENCE", context.allocator)
	if len(d) == 0 {
		delete(d)
		parent := os.get_env_alloc("RAVEN_RUN_DIR", context.allocator)
		if len(parent) == 0 {
			delete(parent)
			parent = os.get_env_alloc("TMPDIR", context.allocator)
		}
		d = fmt.aprintf("%s/scene-paint-evidence.%d", parent if len(parent) > 0 else "/tmp", i64(time.now()._nsec))
		delete(parent)
	}
	_ = os.make_directory_all(d)
	ev_dir = d
	return ev_dir
}

@(private = "file")
write_file :: proc(t: ^testing.T, path: string, data: []byte) {
	err := os.write_entire_file(path, data)
	testing.expectf(t, err == nil, "evidence write %s: %v", path, err)
}

// Saves both raw images, the masks, per-sample RGBA values and the diff counts.
c2_evidence :: proc(
	t: ^testing.T,
	test, tag: string,
	scale: f64,
	a_name: string,
	a: Image,
	b_name: string,
	b: Image,
	ms: []C2_Mask,
	samples: []C2_Sample,
	note: string,
) {
	dir := c2_evidence_dir()
	base := fmt.tprintf("%s/%s.%s", dir, test, tag)
	a_file := fmt.tprintf("%s.%s.bgra", base, a_name)
	b_file := fmt.tprintf("%s.%s.bgra", base, b_name)
	write_file(t, a_file, a.data)
	write_file(t, b_file, b.data)
	d: C2_Diff
	if a.w == b.w && a.h == b.h {
		d = c2_diff(a, b, ms)
	}
	sb := strings.builder_make(context.temp_allocator)
	// Braces go through %s: Odin's printf never needs them escaped that way.
	LB :: "{"
	RB :: "}"
	fmt.sbprintf(&sb, "%s\n  \"schema\": \"scene-paint-pixel-evidence-1\",\n  \"test\": %q,\n  \"tag\": %q,\n", LB, test, tag)
	fmt.sbprintf(&sb, "  \"scale\": %v,\n  \"width\": %d,\n  \"height\": %d,\n  \"stride\": %d,\n  \"format\": \"BGRA8_Unorm\",\n", scale, a.w, a.h, 4 * a.w)
	fmt.sbprintf(&sb, "  \"a\": %s\"name\": %q, \"file\": %q, \"fnv64\": \"%016x\", \"width\": %d, \"height\": %d%s,\n", LB, a_name, a_file, c2_fnv64(a.data), a.w, a.h, RB)
	fmt.sbprintf(&sb, "  \"b\": %s\"name\": %q, \"file\": %q, \"fnv64\": \"%016x\", \"width\": %d, \"height\": %d%s,\n", LB, b_name, b_file, c2_fnv64(b.data), b.w, b.h, RB)
	fmt.sbprintf(&sb, "  \"masks\": [")
	for m, i in ms {
		n := 0
		for y in 0 ..< m.h {
			for x in 0 ..< m.w {
				if c2_in_mask(m, x, y) {
					n += 1
				}
			}
		}
		if i > 0 {
			fmt.sbprintf(&sb, ", ")
		}
		fmt.sbprintf(&sb, "%s\"x0\": %v, \"y0\": %v, \"x1\": %v, \"y1\": %v, \"scale\": %v, \"pixels\": %d%s", LB, m.x0, m.y0, m.x1, m.y1, m.scale, n, RB)
	}
	fmt.sbprintf(&sb, "],\n  \"diff_in_mask\": %d,\n  \"diff_out_mask\": %d,\n  \"mask_pixels\": %d,\n  \"samples\": [", d.in_mask, d.out_mask, d.mask_pixels)
	for s, i in samples {
		if i > 0 {
			fmt.sbprintf(&sb, ", ")
		}
		pa, pb: [4]int
		if s.x >= 0 && s.x < a.w && s.y >= 0 && s.y < a.h {
			pa = pixel_at(a, s.x, s.y)
		}
		if s.x >= 0 && s.x < b.w && s.y >= 0 && s.y < b.h {
			pb = pixel_at(b, s.x, s.y)
		}
		fmt.sbprintf(&sb, "%s\"x\": %d, \"y\": %d, \"a\": [%d, %d, %d, %d], \"b\": [%d, %d, %d, %d]%s", LB, s.x, s.y, pa[0], pa[1], pa[2], pa[3], pb[0], pb[1], pb[2], pb[3], RB)
	}
	fmt.sbprintf(&sb, "],\n  \"note\": %q\n%s\n", note, RB)
	write_file(t, fmt.tprintf("%s.json", base), transmute([]byte)strings.to_string(sb))
}
