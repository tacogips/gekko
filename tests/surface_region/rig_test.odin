#+build darwin
#+test
package surface_region_tests

// Offscreen harness: a gputest fixture owns the frame, a surface compositor the sources.
// Needs -define:SURFACE_TEST_HOOKS=true and ODIN_TEST_THREADS=1 (process-wide counters).

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import "core:time"
import gpu "../../gpu"
import "../../gputest"
import "../../surface"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

BACK :: [4]u8{10, 20, 30, 40} // BGRA of the frame before any region

Rig :: struct {
	fixture: gputest.Fixture,
	comp:    surface.Compositor,
}

rig_init :: proc(t: ^testing.T, r: ^Rig) -> bool {
	surface.hooks_reset()
	if !testing.expect_value(t, gputest.init(&r.fixture), gputest.Status.Ok) {return false}
	if testing.expect_value(t, surface.init(&r.comp, gputest.renderer(&r.fixture)), surface.Error.None) {
		return true
	}
	testing.expect_value(t, gputest.destroy(&r.fixture), gputest.Status.Ok)
	return false
}

rig_destroy :: proc(t: ^testing.T, r: ^Rig) {
	surface.destroy(&r.comp)
	testing.expect_value(t, gputest.destroy(&r.fixture), gputest.Status.Ok)
}

// Distinct for every pixel below 64 x 64 and for every tag. BGRA.
texel :: proc(x, y, tag: int) -> [4]u8 {
	return {u8(x * 4 + 1), u8(y * 4 + 2), u8(tag * 60 + 5), u8(255 - x - y)}
}

write :: proc(tex: ^gpu.Texture, size: [2]int, bytes: []u8) {
	tex->replaceRegion(
		MTL.Region{size = {NS.UInteger(size.x), NS.UInteger(size.y), 1}}, 0, raw_data(bytes), NS.UInteger(size.x * 4),
	)
}

// The CPU is the producer, so the source is complete before any command reads it.
source_make :: proc(t: ^testing.T, r: ^Rig, target: ^surface.Target, size: [2]int, tag: int) -> bool {
	if !testing.expect_value(t, surface.ensure(&r.comp, target, size), surface.Error.None) {return false}
	bytes, err := make([]u8, size.x * size.y * 4)
	if !testing.expect_value(t, err, nil) {return false}
	defer delete(bytes)
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			p := texel(x, y, tag)
			copy(bytes[(y * size.x + x) * 4:], p[:])
		}
	}
	write(target.tex, size, bytes)
	return true
}

Frame :: struct {
	color: gputest.Color,
	cmd:   gputest.Command,
	open:  surface.Open_Frame,
	size:  [2]int,
	submitted: bool,
	waited: bool,
}

frame_begin :: proc(t: ^testing.T, r: ^Rig, f: ^Frame, size: [2]int, logical: [2]f64) -> bool {
	f.size = size
	if !testing.expect_value(t, gputest.make_color(&r.fixture, &f.color, size, .Shared), gputest.Status.Ok) {return false}
	bytes, err := make([]u8, size.x * size.y * 4)
	if !testing.expect_value(t, err, nil) {return false}
	defer delete(bytes)
	for i := 0; i < len(bytes); i += 4 {
		p := BACK
		copy(bytes[i:], p[:])
	}
	write(gputest.target(&f.color), size, bytes)
	if !testing.expect_value(t, gputest.begin(&r.fixture, &f.cmd, &f.color, size), gputest.Status.Ok) {return false}
	enc, st := gputest.open(&f.cmd, .Load)
	if !testing.expect_value(t, st, gputest.Status.Ok) {return false}
	f.open = {gputest.handle(&f.cmd), enc, gputest.target(&f.color), logical}
	return true
}

frame_commit :: proc(t: ^testing.T, f: ^Frame) -> bool {
	if !testing.expect_value(t, gputest.end(&f.cmd), gputest.Status.Ok) {return false}
	f.submitted = testing.expect_value(t, gputest.commit(&f.cmd), gputest.Status.Ok)
	return f.submitted
}

frame_wait :: proc(f: ^Frame) -> gputest.Status {
	// Metal's blocking wait includes completion handlers. Keep waiting if the fixture sees Pending.
	status := gputest.wait(&f.cmd)
	for status == .Pending {
		status = gputest.wait(&f.cmd)
	}
	f.waited = true
	return status
}

frame_collect :: proc(t: ^testing.T, f: ^Frame) -> []u8 {
	if !testing.expect_value(t, frame_wait(f), gputest.Status.Ok) {return nil}
	bytes, st := gputest.take_bgra(&f.cmd)
	testing.expect_value(t, st, gputest.Status.Ok)
	return bytes
}

// Register before beginning so partial setup and early returns also release the fixture's owners.
frame_finish :: proc(t: ^testing.T, f: ^Frame) {
	if f.submitted {
		if !f.waited {frame_wait(f)}
		testing.expect_value(t, gputest.close(&f.cmd), gputest.Status.Ok)
	} else {
		testing.expect_value(t, gputest.discard(&f.cmd), gputest.Status.Ok)
	}
	testing.expect_value(t, gputest.release_color(&f.color), gputest.Status.Ok)
}

Mailbox :: struct {
	calls, completed: u32,
	block:            ^NS.Block,
}

// lifetime: the mailbox is on the test's stack; every test waits for its commands to be
// finished or disposed before it returns.
mailbox_init :: proc(t: ^testing.T, m: ^Mailbox) -> bool {
	m.block = NS.Block_createLocalWithParam(m, proc "c" (user: rawptr, cmd: ^gpu.Command) {
		context = runtime.default_context()
		m := (^Mailbox)(user)
		if cmd->status() == .Completed {intrinsics.atomic_add(&m.completed, 1)}
		intrinsics.atomic_add_explicit(&m.calls, 1, .Release)
	})
	return testing.expect(t, m.block != nil)
}

mailbox_wait :: proc(t: ^testing.T, m: ^Mailbox, calls: u32) {
	start := time.tick_now()
	for intrinsics.atomic_load_explicit(&m.calls, .Acquire) < calls && time.tick_since(start) < 2 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, intrinsics.atomic_load(&m.calls), calls)
	testing.expect_value(t, intrinsics.atomic_load(&m.completed), calls)
}

at :: proc(bytes: []u8, w, x, y: int) -> [4]u8 {
	i := (y * w + x) * 4
	return {bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]}
}

// Independent of production: a pixel belongs to a rectangle when its center does.
inside :: proc(r: gpu.Rect, logical: [2]f64, size: [2]int, x, y: int) -> bool {
	cx := (f64(x) + 0.5) * logical.x / f64(size.x)
	cy := (f64(y) + 0.5) * logical.y / f64(size.y)
	return cx >= r.x && cx < r.x + r.width && cy >= r.y && cy < r.y + r.height
}
