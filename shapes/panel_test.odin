#+test
#+build darwin
package gekko_shapes

import "core:math"
import "core:testing"
import gpu "../gpu"
import gt "../gputest"

@(private = "file")
base_panel :: proc(scale: f64) -> Panel {
	return {
		rect = {16, 12, 32, 20}, radius = 6, border = 1, fill = {0, 0, 1, 1}, border_color = {1, 0, 0, 1},
		shadow = {offset = {0, 3}, blur = 4 / scale, color = {0, 0, 0, 0.5}},
	}
}

@(private = "file")
CLIP :: gpu.Rect{0, 0, 64, 48}

@(test)
panel_rules :: proc(t: ^testing.T) {
	out: [3]Inst
	good := base_panel(1)
	n, ok := panel_records(good, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 3)
	testing.expect_value(t, out[0].meta.x, u32(Shape.Shadow))
	testing.expect_value(t, out[1].meta.x, u32(Shape.Fill))
	testing.expect_value(t, out[2].meta.x, u32(Shape.Border))

	refuse :: proc(t: ^testing.T, p: Panel, clip: gpu.Rect, scale: f64, pixels: [2]int, loc := #caller_location) {
		out: [3]Inst
		n, ok := panel_records(p, clip, scale, pixels, &out)
		testing.expect(t, !ok && n == 0, loc = loc)
	}
	n, ok = panel_records(good, CLIP, 1, {64, 48}, nil)
	testing.expect(t, !ok && n == 0)
	nan, inf := math.nan_f64(), math.inf_f64(1)
	for s in ([]f64{0.2, 17, 0, -1, nan, inf}) {refuse(t, good, CLIP, s, {64, 48})}
	for px in ([][2]int{{0, 48}, {64, 0}, {16385, 48}, {64, 16385}}) {refuse(t, good, CLIP, 1, px)}
	for bad in ([]f64{nan, inf, -inf, f64(1 << 21)}) {
		for field in 0 ..< 9 {
			p, c := good, CLIP
			switch field {
			case 0: p.rect.x = bad
			case 1: p.rect.width = bad
			case 2: p.radius = bad
			case 3: p.border = bad
			case 4: p.shadow.blur = bad
			case 5: p.shadow.offset.x = bad
			case 6: p.shadow.offset.y = bad
			case 7: c.y = bad
			case 8: c.height = bad
			}
			refuse(t, p, c, 1, {64, 48})
		}
	}
	for field in 0 ..< 7 {
		p, c := good, CLIP
		switch field {
		case 0: p.rect.width = -1
		case 1: p.rect.height = -1
		case 2: p.radius = -1
		case 3: p.border = -1
		case 4: p.shadow.blur = -1
		case 5: c.width = -1
		case 6: c.height = -1
		}
		refuse(t, p, c, 1, {64, 48})
	}
	for field in 0 ..< 3 {
		p := good
		switch field {
		case 0: p.fill.r = 2
		case 1: p.border_color.a = -0.1
		case 2: p.shadow.color.g = math.nan_f32()
		}
		refuse(t, p, CLIP, 1, {64, 48})
	}

	// Nothing visible is ok with no records.
	away := good
	away.rect.x, away.shadow.offset = 500, {}
	n, ok = panel_records(away, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 0)
	clear := good
	clear.fill.a, clear.border_color.a, clear.shadow.color.a = 0, 0, 0
	n, ok = panel_records(clear, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 0)
	flat := good
	flat.rect.width = 0
	n, ok = panel_records(flat, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 0)
	plain := good
	plain.shadow, plain.border = {}, 0
	n, ok = panel_records(plain, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 1 && out[0].meta.x == u32(Shape.Fill))

	// Radius and border are clamped to half the short side.
	big := good
	big.radius, big.border, big.shadow = 100, 100, {}
	n, ok = panel_records(big, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 2)
	testing.expect_value(t, out[0].a.x, f32(10))
	testing.expect_value(t, out[1].a.y, f32(10))

	// Half-pixel edges round half up; a thin border is at least one pixel.
	half := Panel{rect = {0.25, 0.5, 10, 10}, border = 0.1, border_color = {1, 1, 1, 1}}
	n, ok = panel_records(half, CLIP, 1, {64, 48}, &out)
	testing.expect(t, ok && n == 1)
	testing.expect_value(t, out[0].b, [4]f32{0, 1, 10, 11})
	testing.expect_value(t, out[0].a.y, f32(1))
	n, ok = panel_records(half, CLIP, 2, {128, 96}, &out)
	testing.expect(t, ok && n == 1)
	testing.expect_value(t, out[0].b, [4]f32{1, 1, 21, 21})
}

// Draws the records over white and reads them back as RGBA.
@(private = "file")
render :: proc(t: ^testing.T, f: ^gt.Fixture, p: ^Painter, size: [2]int, count: int) -> gt.Image {
	Draw :: struct {p: ^Painter, count: int}
	d := Draw{p, count}
	img, drawn, st := gt.render_image(f, size, {1, 1, 1, 1}, proc(r: gt.Render_Target, user: rawptr) -> bool {
		d := (^Draw)(user)
		enc := gpu.begin_overlay(r.command, r.pass)
		if enc == nil {return false}
		defer gpu.end_overlay(enc)
		return emit(d.p, enc, r.size, 0, d.count)
	}, &d)
	testing.expect(t, drawn)
	testing.expect_value(t, st, gt.Status.Ok)
	return img
}

// Signed distance to a rounded box, found through the nearest corner centre. This is not the
// shader's formula.
@(private = "file")
box_distance :: proc(x, y: f64, r: [4]f64, radius: f64) -> f64 {
	ix0, iy0, ix1, iy1 := r[0] + radius, r[1] + radius, r[2] - radius, r[3] - radius
	cx, cy := clamp(x, ix0, ix1), clamp(y, iy0, iy1)
	if cx != x || cy != y {return math.sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy)) - radius}
	return -radius - min(x - ix0, ix1 - x, y - iy0, iy1 - y)
}

// A CPU f64 image of the panel over white, blended in paint order.
@(test)
panel_pixels :: proc(t: ^testing.T) {
	f: gt.Fixture
	testing.expect_value(t, gt.init(&f), gt.Status.Ok)
	defer gt.destroy(&f)
	p: Painter
	testing.expect(t, init(&p, gt.renderer(&f)))
	defer destroy(&p)
	for scale in ([2]f64{1, 2}) {
		size := [2]int{64, 48} * int(scale)
		recs: [3]Inst
		n, ok := panel_records(base_panel(scale), CLIP, scale, size, &recs)
		testing.expect(t, ok && n == 3)
		_, e := upload(&p, recs[:n])
		testing.expect(t, e == .None)
		img := render(t, &f, &p, size, n)
		defer gt.image_destroy(&img)

		want := gt.Image{size, make([]u8, 4 * size.x * size.y)}
		defer gt.image_destroy(&want)
		r := [4]f64{16, 12, 48, 32} * scale
		radius, stroke := 6 * scale, 1 * scale
		shadow := r + {0, 3 * scale, 0, 3 * scale}
		for y in 0 ..< size.y {
			for x in 0 ..< size.x {
				fx, fy := f64(x) + 0.5, f64(y) + 0.5
				// blur is 4/scale points, so 4 pixels at either scale.
				u := clamp((box_distance(fx, fy, shadow, radius) + 4) / 8, 0, 1)
				d := box_distance(fx, fy, r, radius)
				fill := clamp(0.5 - d, 0, 1)
				dark := (1 - u * u * (3 - 2 * u)) * (1 - fill) * 0.5
				edge := max(fill - clamp(0.5 - (d + stroke), 0, 1), 0)
				color := [3]f64{1, 1, 1} * (1 - dark)
				color = color * (1 - fill) + [3]f64{0, 0, 1} * fill
				color = color * (1 - edge) + [3]f64{1, 0, 0} * edge
				o := 4 * (y * size.x + x)
				for ch in 0 ..< 3 {want.bytes[o + ch] = u8(math.round(color[ch] * 255))}
				want.bytes[o + 3] = 255
			}
		}
		diff := gt.compare(img, want, 1)
		buf: [256]u8
		testing.expectf(t, diff.matched, "scale %v: %s", scale, gt.describe(diff, buf[:]))
	}
}

// A translucent panel keeps the same centre pixel with and without its black shadow.
@(test)
panel_translucent :: proc(t: ^testing.T) {
	f: gt.Fixture
	testing.expect_value(t, gt.init(&f), gt.Status.Ok)
	defer gt.destroy(&f)
	p: Painter
	testing.expect(t, init(&p, gt.renderer(&f)))
	defer destroy(&p)
	for scale in ([2]f64{1, 2}) {
		size := [2]int{64, 48} * int(scale)
		seen: [2][4]u8
		below: [2][4]u8
		for with, i in ([2]bool{false, true}) {
			panel := base_panel(scale)
			panel.border, panel.fill = 0, {0, 0, 1, 0.5}
			panel.shadow.color = {0, 0, 0, 1 if with else 0}
			recs: [3]Inst
			n, ok := panel_records(panel, CLIP, scale, size, &recs)
			testing.expect(t, ok && n == (2 if with else 1))
			_, e := upload(&p, recs[:n])
			testing.expect(t, e == .None)
			img := render(t, &f, &p, size, n)
			defer gt.image_destroy(&img)
			seen[i] = gt.sample(img, 32, 22, scale)
			below[i] = gt.sample(img, 32, 34, scale)
		}
		testing.expect_value(t, seen[1], seen[0])
		testing.expectf(t, below[1].r < below[0].r, "the shadow is missing below the panel: %v %v", below[0], below[1])
	}
}
