#+build darwin
package main

// External consumer of the public projected API on real Metal. It plays the
// frame owner with the stable gputest fixture: fills known source patterns
// with fixture draws, encodes projected planes/links between adjacent host
// passes on borrowed commands, submits, waits, completes and reads pixels
// back, comparing against independently computed expectations. Exit 0 and
// PROJECTED_CONSUMER_OK only after every check and teardown succeeds.
//
//   consumer                  run all checks
//   consumer --expect FILE   also compare the canonical probe pixel with a
//                             text expectation file (width=, height=, x=, y=,
//                             bgra=B,G,R,A lines); a mismatch prints
//                             PIXEL_MISMATCH field=... and exits nonzero.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:thread"
import proj ".."
import gpu "../../gpu"
import gt "../../gputest"

Expect :: struct {
	enabled: bool,
	width:   int,
	height:  int,
	x:       int,
	y:       int,
	bgra:    [4]u8,
}

Ctx :: struct {
	ok:       bool,
	checks:   int,
	fx:       gt.Fixture,
	pass:     proj.Pass,
	expect:   Expect,
	src_red:  gt.Color,
	src_blue: gt.Color,
	src_grn:  gt.Color,
	src_semi: gt.Color,
	src_marg: gt.Color,
	src_chk:  gt.Color,
	src_probe: gt.Color,
	dst16:    gt.Color,
	dst8:     gt.Color,
}

check :: proc(c: ^Ctx, cond: bool, format: string, args: ..any) {
	c.checks += 1
	if !cond {
		c.ok = false
		fmt.eprintfln("FAIL: %s", fmt.tprintf(format, ..args))
	}
}

parse_expect :: proc(c: ^Ctx, path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("expect: cannot read %s: %v", path, err)
		return false
	}
	defer delete(data, context.allocator)
	text := string(data)
	fields := 0
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {continue}
		kv := strings.split(line, "=", context.temp_allocator)
		if len(kv) != 2 {
			fmt.eprintfln("expect: bad line %q", line)
			return false
		}
		val := strings.trim_space(kv[1])
		switch strings.trim_space(kv[0]) {
		case "width":
			v, ok := strconv.parse_int(val)
			if !ok {fmt.eprintfln("expect: bad width"); return false}
			c.expect.width = v
			fields += 1
		case "height":
			v, ok := strconv.parse_int(val)
			if !ok {fmt.eprintfln("expect: bad height"); return false}
			c.expect.height = v
			fields += 1
		case "x":
			v, ok := strconv.parse_int(val)
			if !ok {fmt.eprintfln("expect: bad x"); return false}
			c.expect.x = v
			fields += 1
		case "y":
			v, ok := strconv.parse_int(val)
			if !ok {fmt.eprintfln("expect: bad y"); return false}
			c.expect.y = v
			fields += 1
		case "bgra":
			parts := strings.split(val, ",", context.temp_allocator)
			if len(parts) != 4 {
				fmt.eprintfln("expect: bad bgra")
				return false
			}
			for ptxt, i in parts {
				v, ok := strconv.parse_int(strings.trim_space(ptxt))
				if !ok || v < 0 || v > 255 {
					fmt.eprintfln("expect: bad bgra channel")
					return false
				}
				c.expect.bgra[i] = u8(v)
			}
			fields += 1
		case:
			fmt.eprintfln("expect: unknown field %q", kv[0])
			return false
		}
	}
	if fields != 5 {
		fmt.eprintfln("expect: want 5 fields, got %d", fields)
		return false
	}
	c.expect.enabled = true
	return true
}

pixel_at :: proc(px: []u8, size: [2]int, x, y: int) -> [4]u8 {
	o := (y * size.x + x) * 4
	return {px[o], px[o + 1], px[o + 2], px[o + 3]}
}

expect_pixel :: proc(c: ^Ctx, px: []u8, size: [2]int, x, y: int, want: [4]u8, tol: int, label: string) {
	if px == nil {
		check(c, false, "%s: no pixels at (%d,%d)", label, x, y)
		return
	}
	got := pixel_at(px, size, x, y)
	ok := true
	for i in 0 ..< 4 {
		d := int(got[i]) - int(want[i])
		if d < 0 {d = -d}
		if d > tol {ok = false}
	}
	check(c, ok, "%s pixel (%d,%d): got %v want %v tol %d", label, x, y, got, want, tol)
}

// BGRA byte color from premultiplied RGBA floats in [0,1].
bgra :: proc(r, g, b, a: f32) -> [4]u8 {
	q := proc(v: f32) -> u8 {return u8(math.round(f64(v) * 255))}
	return {q(b), q(g), q(r), q(a)}
}

nx :: proc(x, w: int) -> f32 {return 2 * f32(x) / f32(w) - 1}
ny :: proc(y, h: int) -> f32 {return 1 - 2 * f32(y) / f32(h)}

plane_rect :: proc(tex: ^gpu.Texture, l, t, r, b: int, size: [2]int, z: f32, opacity: f32, clip: gpu.Pixel_Box) -> proj.Plane {
	return proj.Plane {
		corners = {
			{nx(l, size.x), ny(t, size.y), z, 1},
			{nx(r, size.x), ny(t, size.y), z, 1},
			{nx(r, size.x), ny(b, size.y), z, 1},
			{nx(l, size.x), ny(b, size.y), z, 1},
		},
		uv = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		opacity = opacity,
		clip = clip,
		texture = tex,
	}
}

full_clip :: proc(size: [2]int) -> gpu.Pixel_Box {
	return {0, 0, size.x, size.y}
}

seg :: proc(ax, ay, bx, by: f32, z: f32, rgba: [4]f32, size: [2]int) -> proj.Segment {
	return proj.Segment {
		endpoints = {{ax, ay, z, 1}, {bx, by, z, 1}},
		rgba = rgba,
		clip = full_clip(size),
	}
}

// Render quads into a color with one fixture command (pattern preparation).
fill_quads :: proc(c: ^Ctx, color: ^gt.Color, size: [2]int, clear: gpu.Clear_Color, quads: []gpu.Quad) {
	k: gt.Command
	if st := gt.begin(&c.fx, &k, color, size); st != .Ok {
		check(c, false, "fill begin: %v", st)
		return
	}
	enc, st := gt.open(&k, .Clear, clear)
	check(c, st == .Ok, "fill open: %v", st)
	if st == .Ok && len(quads) > 0 {
		gt.emit_quads_counted(gt.renderer(&c.fx), enc, {f64(size.x), f64(size.y)}, size, quads)
	}
	if est := gt.end(&k); est != .Ok {
		check(c, false, "fill end: %v", est)
		gt.discard(&k)
		return
	}
	if cst := gt.commit(&k); cst != .Ok {
		check(c, false, "fill commit: %v", cst)
		gt.discard(&k)
		return
	}
	for {
		wst := gt.wait(&k)
		if wst == .Pending {continue}
		check(c, wst == .Ok, "fill wait: %v", wst)
		break
	}
	check(c, gt.close(&k) == .Ok, "fill close")
}

quad_rect :: proc(l, t, r, b: int, rgba: [4]f32) -> gpu.Quad {
	rect := gpu.Rect{f64(l), f64(t), f64(r - l), f64(b - t)}
	return gpu.Quad{bounds = rect, clip = rect, rgba = rgba}
}

// One full projected render between adjacent host passes. Returns owned
// BGRA bytes (delete with delete(px)) or nil after recording a failure.
render :: proc(c: ^Ctx, dst: ^gt.Color, size: [2]int, bg: gpu.Clear_Color, planes: []proj.Plane, links: []proj.Segment, before: []gpu.Quad, after: []gpu.Quad, slot: int) -> []u8 {
	tok, aerr := proj.acquire(&c.pass, slot, size)
	if aerr != .None {
		check(c, false, "acquire slot %d: %v", slot, aerr)
		return nil
	}
	k: gt.Command
	if st := gt.begin(&c.fx, &k, dst, size); st != .Ok {
		check(c, false, "begin: %v", st)
		proj.cancel(&c.pass, tok)
		return nil
	}
	fail := proc(c: ^Ctx, k: ^gt.Command, tok: proj.Token, format: string, args: ..any) {
		check(c, false, format, ..args)
		gt.discard(k)
		if cerr := proj.cancel(&c.pass, tok); cerr != .None {
			// A committed token can no longer be cancelled here; that is a
			// harness bug, not an expected path.
		}
	}
	enc, st := gt.open(&k, .Clear, bg)
	if st != .Ok {
		fail(c, &k, tok, "open clear: %v", st)
		return nil
	}
	if len(before) > 0 {
		gt.emit_quads_counted(gt.renderer(&c.fx), enc, {f64(size.x), f64(size.y)}, size, before)
	}
	if est := gt.end(&k); est != .Ok {
		fail(c, &k, tok, "end before: %v", est)
		return nil
	}
	frame := proj.Frame{renderer = gt.renderer(&c.fx), command = gt.handle(&k), target = gt.target(dst), pixels = size}
	if eerr := proj.encode(&c.pass, tok, frame, planes, links); eerr != .None {
		fail(c, &k, tok, "encode: %v", eerr)
		return nil
	}
	enc2, st2 := gt.open(&k, .Load, {})
	if st2 != .Ok {
		fail(c, &k, tok, "open after: %v", st2)
		return nil
	}
	if len(after) > 0 {
		gt.emit_quads_counted(gt.renderer(&c.fx), enc2, {f64(size.x), f64(size.y)}, size, after)
	}
	if est := gt.end(&k); est != .Ok {
		fail(c, &k, tok, "end after: %v", est)
		return nil
	}
	if sst := gt.stage_bgra(&k, size); sst != .Ok {
		fail(c, &k, tok, "stage: %v", sst)
		return nil
	}
	if cst := gt.commit(&k); cst != .Ok {
		fail(c, &k, tok, "commit: %v", cst)
		return nil
	}
	if serr := proj.submitted(&c.pass, tok); serr != .None {
		check(c, false, "submitted: %v", serr)
	}
	for {
		wst := gt.wait(&k)
		if wst == .Pending {continue}
		check(c, wst == .Ok, "wait: %v", wst)
		break
	}
	if cerr := proj.complete(&c.pass, tok); cerr != .None {
		check(c, false, "complete: %v", cerr)
	}
	px, tst := gt.take_bgra(&k)
	check(c, tst == .Ok, "take: %v", tst)
	check(c, gt.close(&k) == .Ok, "close")
	return px
}

solid :: proc(c: ^Ctx, color: ^gt.Color, size: [2]int, clear: gpu.Clear_Color) {
	st := gt.make_color(&c.fx, color, size, .Private, sampled = true)
	check(c, st == .Ok, "make_color %v sampled: %v", size, st)
	if st == .Ok {
		fill_quads(c, color, size, clear, nil)
	}
}

// ---- pixel scenes ------------------------------------------------------------------

scene_expect :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	pl := plane_rect(gt.target(&c.src_probe), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	px := render(c, &c.dst16, size, {0, 0, 0, 1}, []proj.Plane{pl}, nil, nil, nil, 0)
	defer delete(px)
	expect_pixel(c, px, size, 8, 8, {30, 60, 90, 255}, 0, "probe")
	if c.expect.enabled && px != nil {
		e := c.expect
		mismatch := proc(c: ^Ctx, field: string, expected, actual: int) {
			c.ok = false
			fmt.eprintfln("PIXEL_MISMATCH field=%s expected=%d actual=%d", field, expected, actual)
		}
		if e.width != size.x {mismatch(c, "width", e.width, size.x)}
		if e.height != size.y {mismatch(c, "height", e.height, size.y)}
		if e.x < 0 || e.x >= size.x || e.y < 0 || e.y >= size.y {
			mismatch(c, "x", e.x, e.x)
		} else {
			got := pixel_at(px, size, e.x, e.y)
			for i in 0 ..< 4 {
				if got[i] != e.bgra[i] {
					mismatch(c, fmt.tprintf("bgra[%d]", i), int(e.bgra[i]), int(got[i]))
					break
				}
			}
		}
	}
}

scene_overlap :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	bg := gpu.Clear_Color{30.0/255, 20.0/255, 10.0/255, 1}
	red := plane_rect(gt.target(&c.src_red), 2, 2, 12, 12, size, 0.2, 1, full_clip(size))
	blue := plane_rect(gt.target(&c.src_blue), 6, 6, 14, 14, size, 0.8, 1, full_clip(size))
	px := render(c, &c.dst16, size, bg, []proj.Plane{red, blue}, nil, nil, nil, 0)
	defer delete(px)
	expect_pixel(c, px, size, 8, 8, {220, 30, 30, 255}, 0, "overlap AB later blue")
	expect_pixel(c, px, size, 3, 3, {30, 30, 200, 255}, 0, "overlap A only")
	expect_pixel(c, px, size, 15, 15, {10, 20, 30, 255}, 0, "overlap bg")
	px2 := render(c, &c.dst16, size, bg, []proj.Plane{blue, red}, nil, nil, nil, 0)
	defer delete(px2)
	expect_pixel(c, px2, size, 8, 8, {30, 30, 200, 255}, 0, "overlap BA later red")
}

scene_alpha :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	bg := gpu.Clear_Color{30.0/255, 20.0/255, 10.0/255, 1}
	semi := plane_rect(gt.target(&c.src_semi), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	px := render(c, &c.dst16, size, bg, []proj.Plane{semi}, nil, nil, nil, 0)
	defer delete(px)
	// Premultiplied (25,50,100,128) over BGRA (10,20,30,255), within one step.
	expect_pixel(c, px, size, 8, 8, {105, 60, 40, 255}, 1, "semi blend")

	marg := plane_rect(gt.target(&c.src_marg), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	px2 := render(c, &c.dst16, size, bg, []proj.Plane{marg}, nil, nil, nil, 0)
	defer delete(px2)
	expect_pixel(c, px2, size, 2, 8, {10, 20, 30, 255}, 0, "transparent margin keeps bg")
	expect_pixel(c, px2, size, 12, 8, {40, 40, 210, 255}, 1, "margin opaque half")

	half := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 0.5, full_clip(size))
	px3 := render(c, &c.dst16, size, bg, []proj.Plane{half}, nil, nil, nil, 0)
	defer delete(px3)
	expect_pixel(c, px3, size, 8, 8, {20, 25, 115, 255}, 1, "opacity half")
}

scene_links :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	bg := gpu.Clear_Color{10.0/255, 10.0/255, 10.0/255, 1}
	left := plane_rect(gt.target(&c.src_red), 0, 0, 8, 16, size, 0.2, 1, full_clip(size))
	y := ny(8, 16) // center of row 8 is ny at 8.5; seg endpoints use pixel-center NDC below
	yc := 1 - 2 * f32(8.5) / 16
	_ = y
	front := seg(-1, yc, 1, yc, 0.1, {0, 200.0/255, 0, 1}, size)
	behind := seg(-1, yc, 1, yc, 0.9, {220.0/255, 0, 0, 1}, size)
	equal := seg(-1, yc, 1, yc, 0.2, {220.0/255, 200.0/255, 0, 1}, size)

	px := render(c, &c.dst16, size, bg, []proj.Plane{left}, []proj.Segment{front, behind}, nil, nil, 0)
	defer delete(px)
	expect_pixel(c, px, size, 4, 8, {0, 200, 0, 255}, 1, "front link over plane")
	expect_pixel(c, px, size, 12, 8, {0, 0, 220, 255}, 1, "behind link wins right of plane")
	expect_pixel(c, px, size, 4, 4, {30, 30, 200, 255}, 1, "plane above link")

	px2 := render(c, &c.dst16, size, bg, []proj.Plane{left}, []proj.Segment{behind, front}, nil, nil, 0)
	defer delete(px2)
	expect_pixel(c, px2, size, 12, 8, {0, 200, 0, 255}, 1, "reversed links front last right")
	expect_pixel(c, px2, size, 4, 8, {0, 200, 0, 255}, 1, "reversed links front left")

	px3 := render(c, &c.dst16, size, bg, []proj.Plane{left}, []proj.Segment{equal}, nil, nil, 0)
	defer delete(px3)
	expect_pixel(c, px3, size, 4, 8, {0, 200, 220, 255}, 1, "equal depth link passes")
}

// Farther-later depth replacement and the depth coverage rule:
//  - red(z=0.2) then blue(z=0.8): the later farther plane replaces depth,
//    so a z=0.5 connector is visible over blue but occluded over red.
//  - alpha==0 margin / opacity==0 write no depth; partial alpha does.
scene_depth_rules :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	bg := gpu.Clear_Color{30.0/255, 20.0/255, 10.0/255, 1}
	yc := 1 - 2 * f32(8.5) / 16
	green := seg(-1, yc, 1, yc, 0.5, {0, 200.0/255, 0, 1}, size)
	red := plane_rect(gt.target(&c.src_red), 2, 2, 12, 12, size, 0.2, 1, full_clip(size))
	blue := plane_rect(gt.target(&c.src_blue), 6, 6, 14, 14, size, 0.8, 1, full_clip(size))
	px := render(c, &c.dst16, size, bg, []proj.Plane{red, blue}, []proj.Segment{green}, nil, nil, 0)
	defer delete(px)
	expect_pixel(c, px, size, 8, 8, {0, 200, 0, 255}, 1, "farther-later replaces depth, link visible over blue")
	expect_pixel(c, px, size, 4, 8, {30, 30, 200, 255}, 1, "link occluded over red-only depth")
	expect_pixel(c, px, size, 8, 4, {30, 30, 200, 255}, 1, "red above link row")

	// alpha==0 margin (src_marg left half transparent) writes no depth:
	// red(z=0.2) depth survives the margin, occluding a z=0.35 link on
	// the left; on the right the opaque half writes z=0.5, passing it.
	link35 := seg(-1, yc, 1, yc, 0.35, {0, 200.0/255, 0, 1}, size)
	red_full := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.2, 1, full_clip(size))
	marg := plane_rect(gt.target(&c.src_marg), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	px2 := render(c, &c.dst16, size, bg, []proj.Plane{red_full, marg}, []proj.Segment{link35}, nil, nil, 0)
	defer delete(px2)
	expect_pixel(c, px2, size, 2, 8, {30, 30, 200, 255}, 1, "alpha0 margin no depth write, link occluded")
	expect_pixel(c, px2, size, 12, 8, {0, 200, 0, 255}, 1, "opaque margin writes depth, link passes")

	// opacity==0 likewise writes no depth: blue(z=0.2) survives an
	// opacity-0 red plane at z=0.5, occluding the z=0.35 link.
	blue_full := plane_rect(gt.target(&c.src_blue), 0, 0, 16, 16, size, 0.2, 1, full_clip(size))
	ghost := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 0, full_clip(size))
	px3 := render(c, &c.dst16, size, bg, []proj.Plane{blue_full, ghost}, []proj.Segment{link35}, nil, nil, 0)
	defer delete(px3)
	expect_pixel(c, px3, size, 8, 8, {220, 30, 30, 255}, 1, "opacity0 no depth write, link occluded")

	// Partial alpha (semi, alpha 128) does write depth at z=0.5: a
	// farther z=0.8 link is occluded, a nearer z=0.35 link passes.
	y4 := 1 - 2 * f32(4.5) / 16
	y12 := 1 - 2 * f32(12.5) / 16
	far_red := seg(-1, y4, 1, y4, 0.8, {220.0/255, 0, 0, 1}, size)
	near_grn := seg(-1, y12, 1, y12, 0.35, {0, 200.0/255, 0, 1}, size)
	semi := plane_rect(gt.target(&c.src_semi), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	px4 := render(c, &c.dst16, size, bg, []proj.Plane{semi}, []proj.Segment{far_red, near_grn}, nil, nil, 0)
	defer delete(px4)
	expect_pixel(c, px4, size, 8, 4, {105, 60, 40, 255}, 1, "partial alpha writes depth, far link occluded")
	expect_pixel(c, px4, size, 8, 12, {0, 200, 0, 255}, 1, "partial alpha, near link passes")
}

scene_perspective :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	pl := proj.Plane {
		corners = {{-1, 1, 0.5, 1}, {2, 2, 1, 2}, {2, -2, 1, 2}, {-1, -1, 0.5, 1}},
		uv = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		opacity = 1,
		clip = full_clip(size),
		texture = gt.target(&c.src_chk),
	}
	px := render(c, &c.dst16, size, {0, 0, 0, 1}, []proj.Plane{pl}, nil, nil, nil, 0)
	defer delete(px)
	// Perspective-correct UV at (9,0) is left of the checker seam; affine
	// interpolation would sample the blue texel instead.
	expect_pixel(c, px, size, 9, 0, {0, 0, 220, 255}, 1, "perspective left texel")
	expect_pixel(c, px, size, 15, 0, {220, 0, 0, 255}, 1, "perspective right texel")
	expect_pixel(c, px, size, 0, 15, {0, 200, 0, 255}, 1, "perspective bottom-left texel")
}

scene_clip_and_near :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	bg := gpu.Clear_Color{10.0/255, 20.0/255, 30.0/255, 1}
	near_pl := proj.Plane {
		corners = {{-1, 1, -0.5, 1}, {1, 1, 0.5, 1}, {1, -1, 0.5, 1}, {-1, -1, -0.5, 1}},
		uv = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		opacity = 1,
		clip = full_clip(size),
		texture = gt.target(&c.src_grn),
	}
	px := render(c, &c.dst16, size, bg, []proj.Plane{near_pl}, nil, nil, nil, 0)
	defer delete(px)
	expect_pixel(c, px, size, 12, 8, {30, 180, 30, 255}, 1, "near-plane crossing right")
	// The z<0 side is clipped away entirely, not depth-clamped to 0:
	// the pixel keeps the exact clear color.
	expect_pixel(c, px, size, 3, 8, {30, 20, 10, 255}, 0, "near-plane negative side clipped to bg")

	// A connector crossing the near plane (z=-0.5 to z=0.5) is clipped
	// at the plane: visible only where z >= 0 along the segment.
	{
		yc := 1 - 2 * f32(8.5) / 16
		cross := proj.Segment {
			endpoints = {{-1, yc, -0.5, 1}, {1, yc, 0.5, 1}},
			rgba = {0, 200.0/255, 0, 1},
			clip = full_clip(size),
		}
		pxn := render(c, &c.dst16, size, bg, nil, []proj.Segment{cross}, nil, nil, 0)
		defer delete(pxn)
		expect_pixel(c, pxn, size, 12, 8, {0, 200, 0, 255}, 1, "near-crossing link right visible")
		expect_pixel(c, pxn, size, 3, 8, {30, 20, 10, 255}, 0, "near-crossing link left clipped")
	}

	big := plane_rect(gt.target(&c.src_blue), -4, -4, 20, 20, size, 0.5, 1, full_clip(size))
	px2 := render(c, &c.dst16, size, bg, []proj.Plane{big}, nil, nil, nil, 0)
	defer delete(px2)
	expect_pixel(c, px2, size, 0, 0, {220, 30, 30, 255}, 1, "offscreen extent corner")
	expect_pixel(c, px2, size, 15, 15, {220, 30, 30, 255}, 1, "offscreen extent corner 2")

	clipped := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 1, {4, 4, 12, 12})
	px3 := render(c, &c.dst16, size, bg, []proj.Plane{clipped}, nil, nil, nil, 0)
	defer delete(px3)
	expect_pixel(c, px3, size, 8, 8, {30, 30, 200, 255}, 1, "clip inside")
	expect_pixel(c, px3, size, 2, 2, {30, 20, 10, 255}, 0, "clip outside keeps bg")

	// Partially-offscreen scissors clamp in signed arithmetic: negative
	// left/top clamp to 0 and right/bottom past the extent clamp to it.
	neg := plane_rect(gt.target(&c.src_blue), 0, 0, 16, 16, size, 0.5, 1, {-4, -4, 8, 8})
	px4 := render(c, &c.dst16, size, bg, []proj.Plane{neg}, nil, nil, nil, 0)
	defer delete(px4)
	expect_pixel(c, px4, size, 0, 0, {220, 30, 30, 255}, 1, "partial clip neg origin inside")
	expect_pixel(c, px4, size, 7, 7, {220, 30, 30, 255}, 1, "partial clip neg edge inside")
	expect_pixel(c, px4, size, 8, 0, {30, 20, 10, 255}, 0, "partial clip right of box bg")
	expect_pixel(c, px4, size, 0, 8, {30, 20, 10, 255}, 0, "partial clip below box bg")
	over := plane_rect(gt.target(&c.src_blue), 0, 0, 16, 16, size, 0.5, 1, {8, 8, 30, 30})
	px5 := render(c, &c.dst16, size, bg, []proj.Plane{over}, nil, nil, nil, 0)
	defer delete(px5)
	expect_pixel(c, px5, size, 8, 8, {220, 30, 30, 255}, 1, "partial clip over edge inside")
	expect_pixel(c, px5, size, 15, 15, {220, 30, 30, 255}, 1, "partial clip far corner inside")
	expect_pixel(c, px5, size, 7, 15, {30, 20, 10, 255}, 0, "partial clip left of box bg")
	expect_pixel(c, px5, size, 15, 7, {30, 20, 10, 255}, 0, "partial clip above box bg")

	// Mixed batch: a completely-offscreen plane and link are skipped
	// without disturbing slot-local instance indexing (i, pn+j) of the
	// visible items behind them.
	{
		yc8 := 1 - 2 * f32(8.5) / 16
		y2 := 1 - 2 * f32(2.5) / 16
		skip_pl := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 1, {20, 20, 30, 30})
		vis_pl := plane_rect(gt.target(&c.src_blue), 8, 0, 16, 16, size, 0.5, 1, full_clip(size))
		skip_lk := seg(-1, y2, 1, y2, 0.1, {220.0/255, 0, 0, 1}, size)
		skip_lk.clip = {20, 20, 30, 30}
		vis_lk := seg(0, yc8, 1, yc8, 0.1, {0, 200.0/255, 0, 1}, size)
		px6 := render(c, &c.dst16, size, bg, []proj.Plane{skip_pl, vis_pl}, []proj.Segment{skip_lk, vis_lk}, nil, nil, 0)
		defer delete(px6)
		expect_pixel(c, px6, size, 4, 8, {30, 20, 10, 255}, 0, "mixed batch skipped plane leaves bg")
		expect_pixel(c, px6, size, 12, 4, {220, 30, 30, 255}, 1, "mixed batch visible plane indexed right")
		expect_pixel(c, px6, size, 12, 8, {0, 200, 0, 255}, 1, "mixed batch visible link indexed right")
		expect_pixel(c, px6, size, 4, 2, {30, 20, 10, 255}, 0, "mixed batch skipped link leaves bg")
	}
}

scene_adjacent_resize :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	before := []gpu.Quad{quad_rect(0, 0, 3, 3, {1, 0, 0, 1})}
	after := []gpu.Quad{quad_rect(13, 13, 16, 16, {0, 1, 0, 1})}
	pl := plane_rect(gt.target(&c.src_blue), 6, 6, 10, 10, size, 0.5, 1, full_clip(size))
	px := render(c, &c.dst16, size, {0, 0, 0, 1}, []proj.Plane{pl}, nil, before, after, 1)
	defer delete(px)
	expect_pixel(c, px, size, 1, 1, {0, 0, 255, 255}, 0, "adjacent before survives")
	expect_pixel(c, px, size, 8, 8, {220, 30, 30, 255}, 1, "adjacent center projected")
	expect_pixel(c, px, size, 14, 14, {0, 255, 0, 255}, 0, "adjacent after survives")

	small := [2]int{8, 8}
	pl8 := plane_rect(gt.target(&c.src_red), 0, 0, 8, 8, small, 0.5, 1, full_clip(small))
	px8 := render(c, &c.dst8, small, {0, 0, 0, 1}, []proj.Plane{pl8}, nil, nil, nil, 0)
	defer delete(px8)
	expect_pixel(c, px8, small, 4, 4, {30, 30, 200, 255}, 1, "resized extent renders")
}

// Two tokens on one command, retired out of order; submitted peak reaches 2.
scene_concurrent :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	tok0, e0 := proj.acquire(&c.pass, 0, size)
	tok1, e1 := proj.acquire(&c.pass, 1, size)
	check(c, e0 == .None && e1 == .None, "concurrent acquire: %v %v", e0, e1)
	k: gt.Command
	if st := gt.begin(&c.fx, &k, &c.dst16, size); st != .Ok {
		check(c, false, "concurrent begin: %v", st)
		proj.cancel(&c.pass, tok0)
		proj.cancel(&c.pass, tok1)
		return
	}
	_, st := gt.open(&k, .Clear, {0, 0, 0, 1})
	check(c, st == .Ok, "concurrent open: %v", st)
	check(c, gt.end(&k) == .Ok, "concurrent end clear")
	frame := proj.Frame{renderer = gt.renderer(&c.fx), command = gt.handle(&k), target = gt.target(&c.dst16), pixels = size}
	red := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.4, 1, full_clip(size))
	blue := plane_rect(gt.target(&c.src_blue), 8, 0, 16, 16, size, 0.6, 1, full_clip(size))
	check(c, proj.encode(&c.pass, tok0, frame, []proj.Plane{red}, nil) == .None, "concurrent encode 0")
	check(c, proj.encode(&c.pass, tok1, frame, []proj.Plane{blue}, nil) == .None, "concurrent encode 1")
	check(c, gt.stage_bgra(&k, size) == .Ok, "concurrent stage")
	check(c, gt.commit(&k) == .Ok, "concurrent commit")
	check(c, proj.submitted(&c.pass, tok0) == .None, "concurrent submitted 0")
	check(c, proj.submitted(&c.pass, tok1) == .None, "concurrent submitted 1")
	snap, _ := proj.stats(&c.pass)
	check(c, snap.submitted_peak == 2 && snap.submitted_current == 2, "concurrent peak: %v", snap)
	for {
		wst := gt.wait(&k)
		if wst == .Pending {continue}
		check(c, wst == .Ok, "concurrent wait: %v", wst)
		break
	}
	// Out-of-order retirement: slot 1 completes before slot 0.
	check(c, proj.complete(&c.pass, tok1) == .None, "concurrent complete 1 first")
	check(c, proj.complete(&c.pass, tok0) == .None, "concurrent complete 0 second")
	px, tst := gt.take_bgra(&k)
	check(c, tst == .Ok, "concurrent take: %v", tst)
	check(c, gt.close(&k) == .Ok, "concurrent close")
	defer delete(px)
	expect_pixel(c, px, size, 4, 8, {30, 30, 200, 255}, 1, "concurrent left red")
	expect_pixel(c, px, size, 12, 8, {220, 30, 30, 255}, 1, "concurrent right blue")
}

// Precommit fixture discard + cancel of an Encoded reservation: encode a
// real batch (slot Encoded, pins held), discard the unsubmitted fixture
// command, then cancel releases the pins and the slot is reusable.
scene_discard_encoded :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	tok, aerr := proj.acquire(&c.pass, 0, size)
	check(c, aerr == .None, "discard-encoded acquire: %v", aerr)
	k: gt.Command
	if st := gt.begin(&c.fx, &k, &c.dst16, size); st != .Ok {
		check(c, false, "discard-encoded begin: %v", st)
		proj.cancel(&c.pass, tok)
		return
	}
	_, ost := gt.open(&k, .Clear, {0, 0, 0, 1})
	check(c, ost == .Ok, "discard-encoded open: %v", ost)
	check(c, gt.end(&k) == .Ok, "discard-encoded end clear")
	frame := proj.Frame{renderer = gt.renderer(&c.fx), command = gt.handle(&k), target = gt.target(&c.dst16), pixels = size}
	pl := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
	check(c, proj.encode(&c.pass, tok, frame, []proj.Plane{pl}, nil) == .None, "discard-encoded encode")
	check(c, proj.destroy(&c.pass) == .Busy, "encoded slot pins held: destroy busy")
	check(c, gt.discard(&k) == .Ok, "discard-encoded fixture discard")
	check(c, proj.cancel(&c.pass, tok) == .None, "cancel encoded after discard")
	check(c, proj.cancel(&c.pass, tok) == .Busy, "duplicate cancel after encoded discard")
	tok2, aerr2 := proj.acquire(&c.pass, 0, size)
	check(c, aerr2 == .None && tok2.gen == tok.gen + 1, "slot reusable after encoded discard: %v", aerr2)
	check(c, proj.cancel(&c.pass, tok2) == .None, "cancel reused reservation")
}

// ---- error paths -------------------------------------------------------------------

failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free {return nil, nil}
	return nil, .Out_Of_Memory
}

Thread_Arg :: struct {
	pass: ^proj.Pass,
	err:  proj.Error,
}

thread_main :: proc(data: rawptr) {
	arg := (^Thread_Arg)(data)
	_, arg.err = proj.stats(arg.pass)
}

scene_errors :: proc(c: ^Ctx) {
	size := [2]int{16, 16}
	// Zero and copied handles.
	{
		zp: proj.Pass
		zs, zerr := proj.stats(&zp)
		check(c, zerr == .Closed && zs == proj.Stats{}, "zero pass stats: %v", zerr)
	}
	{
		cp := c.pass
		cs, cerr := proj.stats(&cp)
		check(c, cerr == .Owner && cs == proj.Stats{}, "copied handle stats: %v", cerr)
	}
	// Wrong thread.
	{
		arg := Thread_Arg{pass = &c.pass, err = .None}
		th := thread.create_and_start_with_data(&arg, thread_main)
		thread.join(th)
		thread.destroy(th)
		check(c, arg.err == .Owner, "wrong thread stats: %v", arg.err)
	}
	// Allocator rollback leaves a retryable zero handle.
	{
		rp: proj.Pass
		fail := mem.Allocator{procedure = failing_allocator}
		check(c, proj.init(&rp, gt.renderer(&c.fx), 4, fail) == .Allocation, "failing allocator init")
		_, serr := proj.stats(&rp)
		check(c, serr == .Closed, "rolled back handle closed: %v", serr)
		check(c, proj.init(&rp, gt.renderer(&c.fx), 4, context.allocator) == .None, "retry init after rollback")
		check(c, proj.destroy(&rp) == .None, "destroy retried pass")
	}
	// Busy teardown on a temporary pass, then clean teardown.
	{
		rp: proj.Pass
		check(c, proj.init(&rp, gt.renderer(&c.fx), 4, context.allocator) == .None, "temp init")
		rtok, _ := proj.acquire(&rp, 0, size)
		check(c, proj.destroy(&rp) == .Busy, "busy destroy")
		check(c, proj.cancel(&rp, rtok) == .None, "temp cancel")
		check(c, proj.destroy(&rp) == .None, "temp destroy")
		// Stale identity after reinit at the same address.
		check(c, proj.init(&rp, gt.renderer(&c.fx), 4, context.allocator) == .None, "reinit same address")
		check(c, proj.cancel(&rp, rtok) == .Stale, "old token stale after reinit")
		check(c, proj.destroy(&rp) == .None, "reinit destroy")
	}
	// Malformed tokens against the live pass.
	{
		tok, _ := proj.acquire(&c.pass, 0, size)
		check(c, proj.cancel(&c.pass, proj.Token{}) == .Owner, "zero token owner")
		bad := tok
		bad.slot = 5
		check(c, proj.cancel(&c.pass, bad) == .Stale, "slot range stale")
		bad = tok
		bad.gen = 0
		check(c, proj.cancel(&c.pass, bad) == .Stale, "zero gen stale")
		bad = tok
		bad.gen += 1
		check(c, proj.cancel(&c.pass, bad) == .Stale, "future gen stale")
		bad = tok
		bad.pass_id += 1
		check(c, proj.cancel(&c.pass, bad) == .Stale, "pass id stale")
		// Encode admission failures keep the reservation and counters.
		k: gt.Command
		check(c, gt.begin(&c.fx, &k, &c.dst16, size) == .Ok, "error begin")
		frame := proj.Frame{renderer = gt.renderer(&c.fx), command = gt.handle(&k), target = gt.target(&c.dst16), pixels = size}
		good := plane_rect(gt.target(&c.src_red), 0, 0, 16, 16, size, 0.5, 1, full_clip(size))
		before, _ := proj.stats(&c.pass)
		enc_err := proc(c: ^Ctx, p: ^proj.Pass, tok: proj.Token, f: proj.Frame, pl: []proj.Plane, lk: []proj.Segment) -> proj.Error {
			return proj.encode(p, tok, f, pl, lk)
		}
		no_tex := good
		no_tex.texture = nil
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{no_tex}, nil) == .Bad_Input, "nil texture")
		bad_op := good
		bad_op.opacity = 2
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{good, bad_op}, nil) == .Bad_Input, "malformed last item")
		nan_pl := good
		nan_pl.corners[0][0] = transmute(f32)u32(0x7fc00000)
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{nan_pl}, nil) == .Bad_Input, "NaN corner")
		sub_pl := good
		sub_pl.uv[0][0] = transmute(f32)u32(1)
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{sub_pl}, nil) == .Bad_Input, "subnormal uv")
		check(c, enc_err(c, &c.pass, tok, frame, nil, nil) == .Empty, "empty batch")
		offscreen := good
		offscreen.clip = {20, 20, 30, 30}
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{offscreen}, nil) == .Empty, "all clips empty")
		alias_pl := good
		alias_pl.texture = gt.target(&c.dst16)
		check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{alias_pl}, nil) == .Alias, "target alias")
		{
			unsampled: gt.Color
			check(c, gt.make_color(&c.fx, &unsampled, {4, 4}, .Private, sampled = false) == .Ok, "unsampled source")
			uns := good
			uns.texture = gt.target(&unsampled)
			check(c, enc_err(c, &c.pass, tok, frame, []proj.Plane{uns}, nil) == .Unsupported, "unreadable source")
			check(c, gt.release_color(&unsampled) == .Ok, "release unsampled")
		}
		many, _ := make([]proj.Plane, 65, context.allocator)
		defer delete(many, context.allocator)
		for i in 0 ..< len(many) {many[i] = good}
		check(c, enc_err(c, &c.pass, tok, frame, many, nil) == .Capacity, "over capacity")
		wrong_px := frame
		wrong_px.pixels = {8, 8}
		check(c, enc_err(c, &c.pass, tok, wrong_px, []proj.Plane{good}, nil) == .Bad_Input, "pixel mismatch")
		no_rend := frame
		no_rend.renderer = nil
		check(c, enc_err(c, &c.pass, tok, no_rend, []proj.Plane{good}, nil) == .Bad_Input, "nil frame renderer")
		after, _ := proj.stats(&c.pass)
		check(c, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws, "error counters unchanged %v -> %v", before, after)
		_, busy_err := proj.acquire(&c.pass, 0, size)
		check(c, busy_err == .Busy, "slot still reserved after errors")
		check(c, proj.cancel(&c.pass, tok) == .None, "cancel reserved after errors")
		check(c, proj.cancel(&c.pass, tok) == .Busy, "duplicate cancel busy")
		check(c, gt.discard(&k) == .Ok, "discard error command")
	}
}

// ---- setup, main, teardown ---------------------------------------------------------

run :: proc(c: ^Ctx) {
	if st := gt.init(&c.fx); st != .Ok {
		check(c, false, "fixture init: %v", st)
		return
	}
	c.ok = true
	rend := gt.renderer(&c.fx)
	if rend == nil {
		check(c, false, "fixture renderer nil")
		gt.destroy(&c.fx)
		return
	}
	check(c, proj.init(&c.pass, rend, 64, context.allocator) == .None, "pass init")
	check(c, proj.init(&c.pass, rend, 64, context.allocator) == .Busy, "double init busy")
	{
		snap, serr := proj.stats(&c.pass)
		check(c, serr == .None && snap.capacity == 64 && snap.resident_bytes == 2 * 64 * 128, "initial stats: %v %v", snap, serr)
		_, berr := proj.acquire(&c.pass, 0, {0, 16})
		check(c, berr == .Bad_Input, "acquire zero extent: %v", berr)
		_, serr2 := proj.acquire(&c.pass, 7, {16, 16})
		check(c, serr2 == .Bad_Input, "acquire bad slot: %v", serr2)
	}
	// Sources and destinations.
	solid(c, &c.src_red, {4, 4}, {200.0/255, 30.0/255, 30.0/255, 1})
	solid(c, &c.src_blue, {4, 4}, {30.0/255, 30.0/255, 220.0/255, 1})
	solid(c, &c.src_grn, {4, 4}, {30.0/255, 180.0/255, 30.0/255, 1})
	solid(c, &c.src_probe, {4, 4}, {90.0/255, 60.0/255, 30.0/255, 1})
	solid(c, &c.src_semi, {4, 4}, {25.0/255, 50.0/255, 100.0/255, 128.0/255})
	{
		st := gt.make_color(&c.fx, &c.src_marg, {8, 8}, .Private, sampled = true)
		check(c, st == .Ok, "margin source: %v", st)
		if st == .Ok {
			quads := []gpu.Quad{quad_rect(4, 0, 8, 8, {210.0/255, 40.0/255, 40.0/255, 1})}
			fill_quads(c, &c.src_marg, {8, 8}, {0, 0, 0, 0}, quads)
		}
	}
	{
		st := gt.make_color(&c.fx, &c.src_chk, {8, 8}, .Private, sampled = true)
		check(c, st == .Ok, "checker source: %v", st)
		if st == .Ok {
			quads := []gpu.Quad{
				quad_rect(4, 0, 8, 4, {0, 0, 220.0/255, 1}),
				quad_rect(0, 4, 4, 8, {0, 200.0/255, 0, 1}),
				quad_rect(4, 4, 8, 8, {220.0/255, 200.0/255, 0, 1}),
			}
			fill_quads(c, &c.src_chk, {8, 8}, {220.0/255, 0, 0, 1}, quads)
		}
	}
	{
		st := gt.make_color(&c.fx, &c.dst16, {16, 16}, .Private)
		check(c, st == .Ok, "dst16: %v", st)
		st8 := gt.make_color(&c.fx, &c.dst8, {8, 8}, .Private)
		check(c, st8 == .Ok, "dst8: %v", st8)
	}
	scene_expect(c)
	scene_overlap(c)
	scene_alpha(c)
	scene_links(c)
	scene_depth_rules(c)
	scene_perspective(c)
	scene_clip_and_near(c)
	scene_adjacent_resize(c)
	scene_concurrent(c)
	scene_discard_encoded(c)
	scene_errors(c)

	// Final counter assertions before teardown.
	snap, serr := proj.stats(&c.pass)
	check(c, serr == .None, "final stats: %v", serr)
	check(c, snap.unsafe_reuse == 0, "unsafe reuse zero: %v", snap.unsafe_reuse)
	check(c, snap.buffer_reuses > 0, "buffer reuse after warmup: %v", snap.buffer_reuses)
	check(c, snap.depth_reuses > 0, "depth reuse: %v", snap.depth_reuses)
	check(c, snap.depth_allocations >= 2, "depth allocations: %v", snap.depth_allocations)
	check(c, snap.submitted_peak == 2, "submitted peak two: %v", snap.submitted_peak)
	check(c, snap.submitted_current == 0, "submitted drained: %v", snap.submitted_current)
	check(c, snap.plane_draws > 0 && snap.link_draws > 0, "draw counters: %v", snap)
	check(c, snap.uploaded_bytes > 0 && snap.uploaded_bytes % 128 == 0, "uploaded bytes: %v", snap.uploaded_bytes)
	check(c, !snap.overflow, "no counter overflow")

	// Teardown: colors first, then the pass, then the fixture.
	for col in ([6]^gt.Color{&c.src_red, &c.src_blue, &c.src_grn, &c.src_semi, &c.src_marg, &c.src_chk}) {
		check(c, gt.release_color(col) == .Ok, "release source")
	}
	check(c, gt.release_color(&c.src_probe) == .Ok, "release probe source")
	check(c, gt.release_color(&c.dst16) == .Ok, "release dst16")
	check(c, gt.release_color(&c.dst8) == .Ok, "release dst8")
	check(c, proj.destroy(&c.pass) == .None, "pass destroy")
	_, derr := proj.stats(&c.pass)
	check(c, derr == .Closed, "stats after destroy closed: %v", derr)
	check(c, gt.destroy(&c.fx) == .Ok, "fixture destroy")
}

main :: proc() {
	c: Ctx
	c.ok = true
	args := os.args
	ai := 1
	for ai < len(args) {
		if args[ai] == "--expect" && ai + 1 < len(args) {
			if !parse_expect(&c, args[ai + 1]) {
				os.exit(1)
			}
			ai += 2
		} else {
			fmt.eprintfln("usage: consumer [--expect FILE]")
			os.exit(2)
		}
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	run(&c)
	leaked := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaked > 0 || bad > 0 {
		fmt.eprintfln("memory: %d leaked allocations, %d bad frees", leaked, bad)
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		c.ok = false
	}
	if !c.ok {
		os.exit(1)
	}
	fmt.println("PROJECTED_CONSUMER_OK")
}
