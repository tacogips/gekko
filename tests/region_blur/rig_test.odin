#+build darwin
#+test
package region_blur_tests

// Device harness: a gputest fixture owns destinations, commands and readback; a
// surface compositor owns the source target. Submitted work always reaches a
// terminal state before a helper returns.

import "core:testing"
import gpu "../../gpu"
import "../../gputest"
import rb "../../region_blur"
import "../../surface"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Rig :: struct {
	fixture: gputest.Fixture,
	comp:    surface.Compositor,
	target:  surface.Target,
	blur:    rb.Blurrer,
	source:  surface.Source,
	size:    [2]int,
}

rig_init :: proc(t: ^testing.T, r: ^Rig, size: [2]int) -> bool {
	if !testing.expect_value(t, gputest.init(&r.fixture), gputest.Status.Ok) {return false}
	renderer := gputest.renderer(&r.fixture)
	if !testing.expect_value(t, surface.init(&r.comp, renderer), surface.Error.None) {return false}
	if !testing.expect_value(t, rb.init(&r.blur, renderer), rb.Error.None) {return false}
	return rig_resize(t, r, size)
}

rig_resize :: proc(t: ^testing.T, r: ^Rig, size: [2]int) -> bool {
	r.size = size
	if !testing.expect_value(t, surface.ensure(&r.comp, &r.target, size), surface.Error.None) {return false}
	source, err := surface.source(&r.comp, &r.target)
	r.source = source
	return testing.expect_value(t, err, surface.Error.None)
}

rig_destroy :: proc(t: ^testing.T, r: ^Rig) {
	rb.retire_all(&r.blur)
	testing.expect_value(t, rb.destroy(&r.blur), rb.Error.None)
	surface.release(&r.target)
	surface.destroy(&r.comp)
	testing.expect_value(t, gputest.destroy(&r.fixture), gputest.Status.Ok)
}

write_texture :: proc(tex: ^gpu.Texture, size: [2]int, bytes: []u8) {
	tex->replaceRegion(
		MTL.Region{size = {NS.UInteger(size.x), NS.UInteger(size.y), 1}},
		0,
		raw_data(bytes),
		NS.UInteger(size.x * 4),
	)
}

// The producer is the CPU: the source is complete before any command samples it.
rig_fill_source :: proc(t: ^testing.T, r: ^Rig, bytes: []u8) -> bool {
	view, err := surface.borrow(r.source)
	if !testing.expect_value(t, err, surface.Error.None) {return false}
	write_texture(view.texture, r.size, bytes)
	return true
}

// Fills a BGRA image from a procedure of the pixel.
image :: proc(size: [2]int, pixel: proc(x, y: int, size: [2]int) -> [4]u8) -> []u8 {
	out := make([]u8, size.x * size.y * 4)
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			p := pixel(x, y, size)
			copy(out[(y * size.x + x) * 4:], p[:])
		}
	}
	return out
}

Frame :: struct {
	color: gputest.Color,
	cmd:   gputest.Command,
}

// Makes a destination holding `initial` and a recording command on it.
frame_begin :: proc(t: ^testing.T, r: ^Rig, f: ^Frame, size: [2]int, initial: []u8) -> bool {
	if !testing.expect_value(t, gputest.make_color(&r.fixture, &f.color, size, .Shared), gputest.Status.Ok) {
		return false
	}
	write_texture(gputest.target(&f.color), size, initial)
	return testing.expect_value(t, gputest.begin(&r.fixture, &f.cmd, &f.color, size), gputest.Status.Ok)
}

frame_pass :: proc(t: ^testing.T, f: ^Frame) -> ^gpu.Pass {
	pass, st := gputest.pass(&f.cmd, .Load)
	testing.expect_value(t, st, gputest.Status.Ok)
	return pass
}

// Commit, wait to a terminal state, read back and release. The caller deletes.
frame_finish :: proc(t: ^testing.T, f: ^Frame) -> []u8 {
	testing.expect_value(t, gputest.commit(&f.cmd), gputest.Status.Ok)
	return frame_collect(t, f)
}

frame_collect :: proc(t: ^testing.T, f: ^Frame) -> []u8 {
	st := gputest.wait(&f.cmd)
	for st == .Pending {st = gputest.wait(&f.cmd)}
	testing.expect_value(t, st, gputest.Status.Ok)
	bytes, taken := gputest.take_bgra(&f.cmd)
	testing.expect_value(t, taken, gputest.Status.Ok)
	testing.expect_value(t, gputest.close(&f.cmd), gputest.Status.Ok)
	testing.expect_value(t, gputest.release_color(&f.color), gputest.Status.Ok)
	return bytes
}

frame_discard :: proc(t: ^testing.T, f: ^Frame) {
	testing.expect_value(t, gputest.discard(&f.cmd), gputest.Status.Ok)
	testing.expect_value(t, gputest.release_color(&f.color), gputest.Status.Ok)
}

// One complete frame of regions over `initial`; retires the ticket.
render :: proc(t: ^testing.T, r: ^Rig, initial: []u8, regions: []rb.Region) -> []u8 {
	NS.scoped_autoreleasepool()
	f: Frame
	if !frame_begin(t, r, &f, r.size, initial) {return nil}
	ticket, err := rb.draw(&r.blur, r.source, gputest.handle(&f.cmd), frame_pass(t, &f), r.size, regions)
	testing.expect_value(t, err, rb.Error.None)
	out := frame_finish(t, &f)
	testing.expect_value(t, rb.retire(&r.blur, ticket), rb.Error.None)
	return out
}

shape_of :: proc(r: rb.Region) -> Shape {
	return Shape {
		bx = r.bounds.x,
		by = r.bounds.y,
		bw = r.bounds.width,
		bh = r.bounds.height,
		cx = r.clip.x,
		cy = r.clip.y,
		cw = r.clip.width,
		ch = r.clip.height,
		corner = r.corner_radius,
		sigma = r.radius,
		tint = {f64(r.tint.r), f64(r.tint.g), f64(r.tint.b), f64(r.tint.a)},
		opacity = f64(r.opacity),
	}
}

// The design's tolerance table, in 8-bit levels.
tolerances :: proc(radius: f64) -> [Coverage_Class]f64 {
	base := f64(2) if radius <= 8 else 4
	return {.Outside = 0, .Full = base, .Straight_Partial = base, .Corner_Partial = base + 24}
}

// Compare a readback with the oracle and report the measured maxima on failure.
expect_oracle :: proc(
	t: ^testing.T,
	name: string,
	src, dst, got: []u8,
	size: [2]int,
	regions: []rb.Region,
	tolerance: [Coverage_Class]f64,
	loc := #caller_location,
) -> (worst: [Coverage_Class]f64) {
	if len(got) != size.x * size.y * 4 {
		testing.expectf(t, false, "%s: no readback", name, loc = loc)
		return
	}
	shapes := make([]Shape, len(regions))
	defer delete(shapes)
	for r, i in regions {shapes[i] = shape_of(r)}
	e := oracle_compose(src, dst, size.x, size.y, shapes)
	defer oracle_free(&e)
	c := oracle_compare(e, got, size.x, size.y, tolerance)
	testing.expectf(
		t,
		c.over == 0,
		"oracle mismatch %s: %d pixels over tolerance, first (%d, %d) got %v want %v, worst %v",
		name,
		c.over,
		c.x,
		c.y,
		c.got,
		c.want,
		c.worst,
		loc = loc,
	)
	return c.worst
}

whole :: proc(size: [2]int, radius: f64) -> rb.Region {
	rect := gpu.Rect{0, 0, f64(size.x), f64(size.y)}
	return {bounds = rect, clip = rect, radius = radius, opacity = 1}
}
