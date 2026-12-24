#+build darwin
package gputest

import "core:fmt"
import "core:math"
import "../gpu"

// Owned, tightly packed, top-down RGBA8. Free with image_destroy.
Image :: struct {
	size:  [2]int,
	bytes: []u8,
}

// Lent to a draw callback. Everything is borrowed until it returns.
Render_Target :: struct {
	renderer: ^gpu.Renderer,
	command:  ^gpu.Command,
	pass:     ^gpu.Pass, // loads what is already there
	size:     [2]int,
}

Difference :: struct {
	matched: bool, // sizes agree and no channel differs by more than the tolerance
	count:   int, // pixels over the tolerance
	worst:   int, // largest channel difference over the image, tolerated or not
	at:      [2]int, // first pixel with that difference
	got:     [4]u8,
	want:    [4]u8,
	bounds:  [4]int, // left, top, right, bottom around the pixels over the tolerance
	sizes:   [2][2]int, // got, want
}

image_destroy :: proc(i: ^Image, allocator := context.allocator) {
	if i != nil {
		delete(i.bytes, allocator)
		i^ = {}
	}
}

// Finishes a recording command with no open encoder: stages, commits, waits, reads and
// closes. The command is empty afterwards on every path.
finish_image :: proc(k: ^Command, size: [2]int, allocator := context.allocator) -> (img: Image, st: Status) {
	if k == nil {return {}, .Owner}
	st = stage_bgra(k, size)
	if st == .Ok {st = commit(k)}
	if st != .Ok {
		discard(k)
		return
	}
	st = wait(k)
	for st == .Pending {st = wait(k)}
	bytes: []u8
	if st == .Ok {bytes, st = take_bgra(k, allocator)}
	cl := close(k)
	if st == .Ok && cl != .Ok {
		delete(bytes, allocator)
		return {}, cl
	}
	if st != .Ok {return}
	for i := 0; i < len(bytes); i += 4 {bytes[i], bytes[i + 2] = bytes[i + 2], bytes[i]}
	return {size, bytes}, .Ok
}

// Clears a private target, lets draw record its passes, and reads the result. drawn is what
// draw returned; with false nothing is submitted and the image is empty.
render_image :: proc(f: ^Fixture, size: [2]int, clear: gpu.Clear_Color, draw: proc(t: Render_Target, user: rawptr) -> bool, user: rawptr, allocator := context.allocator) -> (img: Image, drawn: bool, st: Status) {
	c: Color
	st = make_color(f, &c, size, .Private)
	if st != .Ok {return}
	defer if r := release_color(&c); st == .Ok && r != .Ok {
		image_destroy(&img, allocator)
		st = r
	}
	k: Command
	st = begin(f, &k, &c, size)
	if st != .Ok {return}
	if _, st = open(&k, .Clear, clear); st == .Ok {st = end(&k)}
	p: ^gpu.Pass
	if st == .Ok {p, st = pass(&k, .Load)}
	if st != .Ok {
		discard(&k)
		return
	}
	drawn = draw == nil || draw({renderer(f), handle(&k), p, size}, user)
	if !drawn {
		st = discard(&k)
		return
	}
	img, st = finish_image(&k, size, allocator)
	return
}

// The pixel at x, y. Outside the image, or past the end of malformed bytes, it is zero.
pixel :: proc(i: Image, x, y: int) -> [4]u8 {
	if x < 0 || y < 0 || x >= i.size.x || y >= i.size.y {return {}}
	o := 4 * (y * i.size.x + x)
	if o < 0 || o + 4 > len(i.bytes) {return {}}
	return {i.bytes[o], i.bytes[o + 1], i.bytes[o + 2], i.bytes[o + 3]}
}

// The device pixel under a logical point.
sample :: proc(i: Image, x, y, scale: f64) -> [4]u8 {
	px, py := x * scale, y * scale
	if !(px >= 0 && px < f64(i.size.x) && py >= 0 && py < f64(i.size.y)) {return {}}
	return pixel(i, int(math.floor(px)), int(math.floor(py)))
}

@(private)
channel_distance :: proc(a, b: [4]u8) -> (worst: int) {
	for c in 0 ..< 4 {worst = max(worst, abs(int(a[c]) - int(b[c])))}
	return
}

// Pixels of box (left, top, right, bottom; clamped) within tolerance of color.
count_near :: proc(i: Image, box: [4]int, color: [4]u8, tolerance: int) -> (n: int) {
	for y in max(box[1], 0) ..< min(box[3], i.size.y) {
		for x in max(box[0], 0) ..< min(box[2], i.size.x) {
			if channel_distance(pixel(i, x, y), color) <= tolerance {n += 1}
		}
	}
	return
}

// Tolerance is the largest allowed difference of any channel, alpha included. Different sizes,
// empty images, wrong byte counts and a negative tolerance never match.
compare :: proc(got, want: Image, tolerance: int) -> (d: Difference) {
	d.sizes = {got.size, want.size}
	if got.size != want.size || got.size.x <= 0 || got.size.y <= 0 || len(got.bytes) != len(want.bytes) || len(got.bytes) != 4 * got.size.x * got.size.y || tolerance < 0 {return}
	for y in 0 ..< got.size.y {
		for x in 0 ..< got.size.x {
			a, b := pixel(got, x, y), pixel(want, x, y)
			e := channel_distance(a, b)
			if e > d.worst {d.worst, d.at, d.got, d.want = e, {x, y}, a, b}
			if e <= tolerance {continue}
			if d.count == 0 {d.bounds = {x, y, x + 1, y + 1}}
			d.bounds = {min(d.bounds[0], x), min(d.bounds[1], y), max(d.bounds[2], x + 1), max(d.bounds[3], y + 1)}
			d.count += 1
		}
	}
	d.matched = d.count == 0
	return
}

// One line for a test failure, written into buf.
describe :: proc(d: Difference, buf: []u8) -> string {
	if d.sizes[0] != d.sizes[1] {return fmt.bprintf(buf, "size %v, want %v", d.sizes[0], d.sizes[1])}
	if d.matched {return fmt.bprintf(buf, "images match, worst channel difference %d", d.worst)}
	if d.count == 0 {return fmt.bprint(buf, "images are empty or malformed, or the tolerance is negative")}
	return fmt.bprintf(buf, "%d pixels differ inside %v; worst %d at %v: got %v, want %v", d.count, d.bounds, d.worst, d.at, d.got, d.want)
}
