#+build darwin
package main

import "base:intrinsics"
import "core:fmt"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import gm "../../../metal"
import win "../../../window"

Trial :: struct {
	original, side, next: Paint,
	number: NS.Integer,
	frame: NS.Rect,
	window: ^AK.Window, // lifetime: borrowed from the window session through its close
	queued, refused, checked: bool,
	side_closed, old_closed, new_closed: int,
}

Paint :: struct {
	test: ^Trial, // lifetime: main owns the trial until run returns
	w: ^win.Window, // lifetime: borrowed through close
	color: [4]u8, // BGRA8
	buffer: ^MTL.Buffer, // owned through GPU completion
	committed, read: bool,
	committed_sequence: u32,
	size: int,
}

class_a, class_b: NS.Class

marker :: proc "c" (_: rawptr, _: NS.SEL) -> bool {return true}

install_a :: proc(c: NS.Class) -> bool {
	class_a = c
	return bool(ObjC.class_addMethod(c, ObjC.sel_registerName("gekkoSideFixtureA"), auto_cast marker, "B@:"))
}

install_b :: proc(c: NS.Class) -> bool {
	class_b = c
	return bool(ObjC.class_addMethod(c, ObjC.sel_registerName("gekkoSideFixtureB"), auto_cast marker, "B@:"))
}

draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	p := (^Paint)(user)
	if p.buffer != nil || p.read do return false
	target := win.unattended_target(w)
	state := win.unattended_window_state(w)
	if target.path != .Offscreen || target.texture == nil || state != {} {
		fmt.eprintf("unattended readback unavailable: color=%v path=%v window=%v\n", p.color, target.path, state)
		return false
	}
	att := f.pass->colorAttachments()->object(0)
	if att == nil || att->texture() != target.texture do return false
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	c := p.color
	att->setClearColor({f64(c[2]) / 255, f64(c[1]) / 255, f64(c[0]) / 255, 1})
	enc := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if enc == nil do return false
	enc->endEncoding()
	// A one-pixel copy with a padded row; the render target itself supplies the sample.
	buf := f.renderer.device->newBufferWithLength(256, {.HazardTrackingModeTracked})
	if buf == nil do return false
	if buf->contents() == nil {
		buf->release()
		return false
	}
	blit := f.command_buffer->blitCommandEncoder()
	if blit == nil {
		buf->release()
		return false
	}
	blit->copyFromTexture(target.texture, 0, 0, {0, 0, 0}, {1, 1, 1}, buf, 0, 256, 256)
	blit->endEncoding()
	p.buffer, p.size = buf, f.metrics.pixel_w
	return true
}

disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	p := (^Paint)(user)
	p.committed = committed
	if committed {
		p.committed_sequence = sequence
	} else if p.buffer != nil {
		p.buffer->release()
		p.buffer = nil
	}
}

read :: proc(p: ^Paint) -> bool {
	if p.read do return true
	gpu := win.gpu_snapshot(p.w)
	if !p.committed || gpu.finished < gpu.submitted || p.buffer == nil do return false
	px := (^([4]u8))(p.buffer->contents())
	p.read = gpu.failed == 0 && px^ == p.color
	return p.read
}

close_paint :: proc(w: ^win.Window, user: rawptr, n: win.Native, reason: win.Reason) {
	p := (^Paint)(user)
	if p.buffer != nil {
		p.buffer->release()
		p.buffer = nil
	}
	t := p.test
	if p == &t.original && reason == .Replaced do t.old_closed += 1
	if p == &t.next do t.new_closed += 1
}

init_paint :: proc(w: ^win.Window, user: rawptr, n: win.Native, r: ^gm.Renderer) -> bool {
	p := (^Paint)(user)
	p.w = w
	return true
}

paint_hooks :: proc() -> win.Hooks {
	return {init = init_paint, draw = draw, close = close_paint, disposition = disposition}
}

title_is :: proc(w: ^AK.Window, title: string) -> bool {
	s := intrinsics.objc_send(^NS.String, w, "title")
	return s != nil && s->odinString() == title
}

init_original :: proc(w: ^win.Window, user: rawptr, n: win.Native, r: ^gm.Renderer) -> bool {
	p := (^Paint)(user)
	t := p.test
	p.w = w
	t.window = n.window
	_, e, _ := win.side_open(w, {
		width = 160, min_width = 120, content_min = 240,
		closed = proc(user: rawptr, result: win.Result) {
			p := (^Paint)(user)
			if win.result_ok(result) do p.test.side_closed += 1
		},
	}, paint_hooks(), &t.side)
	if e != .None do return false
	t.number = intrinsics.objc_send(NS.Integer, n.window, "windowNumber")
	t.frame = intrinsics.objc_send(NS.Rect, n.window, "frame")
	v := win.native_view(w)
	return title_is(n.window, "Gekko side fixture") && win.native_window(t.side.w) == n.window &&
		ObjC.object_getClass(ObjC.id(v)) == class_a
}

service :: proc(w: ^win.Window, user: rawptr) {
	p := (^Paint)(user)
	t := p.test
	if t.refused {
		win.request_close(w)
		return
	}
	if !t.queued {
		if !read(&t.original) || !read(&t.side) do return
		h := paint_hooks()
		h.unattended_service = service
		r := win.replace_content(w, {
			hooks = h, user = &t.next, installer = install_b,
			refused = proc(w: ^win.Window, user: rawptr, why: win.Replace_Refusal) {
				(^Paint)(user).test.refused = true
			},
		})
		t.queued = r == .None
		if !t.queued do win.request_close(w)
		return
	}
	if !read(&t.next) do return
	n := win.native_window(w)
	l, ok := win.side_frame(w)
	t.checked = ok && l.fits && l.side.w == 160 && l.content.w == 474 &&
		t.original.size == t.next.size && t.side.size > 0 && t.side.size < t.original.size &&
		t.next.committed_sequence == t.original.committed_sequence + 1 && win.side_of(w) == t.side.w &&
		n == t.window && t.number == intrinsics.objc_send(NS.Integer, n, "windowNumber") &&
		t.frame == intrinsics.objc_send(NS.Rect, n, "frame") && title_is(n, "Gekko side fixture") &&
		class_a != class_b && ObjC.object_getClass(ObjC.id(win.native_view(w))) == class_b
	win.request_close(w)
}

main :: proc() {
	NS.scoped_autoreleasepool()
	t: Trial
	t.original = {test = &t, color = {0, 0, 255, 255}}
	t.side = {test = &t, color = {255, 0, 0, 255}}
	t.next = {test = &t, color = {0, 255, 0, 255}}
	h := paint_hooks()
	h.init = init_original
	h.unattended_service = service
	result := win.run({title = "Gekko side fixture", width = 640, height = 420, unattended = true, installer = install_a}, h, &t.original)
	if !win.result_ok(result) || t.refused || !t.checked || t.side_closed != 1 || t.old_closed != 1 || t.new_closed != 1 {
		fmt.eprintf("GEKKO SIDE FAIL result=%v diag=%v read=%v/%v/%v refused=%v checked=%v closes=%v/%v/%v\n",
			result.failure, win.result_diag(&result), t.original.read, t.side.read, t.next.read,
			t.refused, t.checked, t.old_closed, t.side_closed, t.new_closed)
		os.exit(1)
	}
	fmt.println("GEKKO SIDE NATIVE PASS")
}
