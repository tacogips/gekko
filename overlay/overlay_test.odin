#+test
#+build darwin
package gekko_overlay

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private = "file")
Id :: ^NS.Object

@(private = "file")
ensure_test_app :: proc() {
	cls := (Id)(ObjC.objc_lookUpClass("NSApplication"))
	if cls == nil {
		return
	}
	app := intrinsics.objc_send(Id, cls, "sharedApplication")
	if app != nil {
		// NSApplicationActivationPolicyProhibited = 2: no Dock icon during tests.
		_ = intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(2))
	}
}

@(private = "file")
near_rect :: proc(a, b: Rect, tol := 1e-6) -> bool {
	return math.abs(a.x - b.x) <= tol &&
		math.abs(a.y - b.y) <= tol &&
		math.abs(a.w - b.w) <= tol &&
		math.abs(a.h - b.h) <= tol
}

@(test)
coords_multi_screen_cocoa_roundtrip :: proc(t: ^testing.T) {
	primary_h := 900.0
	// Primary (0, 0, 1440, 900), plus second screens above, below, left, and above-left.
	cocoa_primary := Rect{0, 0, 1440, 900}
	cocoa_primary_vis := Rect{0, 70, 1440, 805} // 25pt menu bar at top, 70pt Dock at bottom
	cocoa_above := Rect{0, 900, 1920, 1080}
	cocoa_above_vis := Rect{0, 900, 1920, 1055}
	cocoa_below := Rect{0, -1080, 1920, 1080}
	cocoa_below_vis := Rect{0, -1080, 1920, 1055}
	cocoa_left := Rect{-1280, 100, 1280, 800}
	cocoa_left_vis := Rect{-1280, 100, 1280, 775}
	cocoa_above_left := Rect{-1280, 900, 1280, 720}

	screens := [?]Screen{
		screen_from_cocoa(cocoa_primary, cocoa_primary_vis, 2.0, primary_h),
		screen_from_cocoa(cocoa_above, cocoa_above_vis, 1.0, primary_h),
		screen_from_cocoa(cocoa_below, cocoa_below_vis, 2.0, primary_h),
		screen_from_cocoa(cocoa_left, cocoa_left_vis, 2.0, primary_h),
		screen_from_cocoa(cocoa_above_left, cocoa_above_left, 1.0, primary_h),
	}

	testing.expect_value(t, screens[0].frame, Rect{0, 0, 1440, 900})
	testing.expect_value(t, screens[0].visible, Rect{0, 25, 1440, 805})
	// Above primary: negative y.
	testing.expect_value(t, screens[1].frame, Rect{0, -1080, 1920, 1080})
	testing.expect_value(t, screens[1].visible, Rect{0, -1055, 1920, 1055})
	// Below primary: y >= primary_h.
	testing.expect_value(t, screens[2].frame, Rect{0, 900, 1920, 1080})
	testing.expect_value(t, screens[2].visible, Rect{0, 925, 1920, 1055})
	// Left of primary: negative x.
	testing.expect_value(t, screens[3].frame, Rect{-1280, 0, 1280, 800})
	testing.expect_value(t, screens[3].visible, Rect{-1280, 25, 1280, 775})
	// Above-left of primary: both x and y negative.
	testing.expect_value(t, screens[4].frame, Rect{-1280, -720, 1280, 720})

	// Self-inverse property across all quadrants and panel rectangles.
	samples := [?]Rect{
		cocoa_primary,
		cocoa_primary_vis,
		cocoa_above,
		cocoa_below,
		cocoa_left,
		cocoa_above_left,
		{100, -1060, 240, 180}, // panel on upper display
		{100, 920, 240, 180},   // panel on lower display
		{-300, 40, 240, 180},   // panel on left display
		{-500, -400, 240, 180}, // panel on upper-left display
	}
	for r in samples {
		testing.expect_value(t, from_cocoa(to_cocoa(r, primary_h), primary_h), r)
		testing.expect_value(t, to_cocoa(from_cocoa(r, primary_h), primary_h), r)
	}
	// Spot-check exact Cocoa values for negative top-left coordinates.
	testing.expect_value(t, to_cocoa(Rect{100, -1060, 100, 50}, primary_h), Rect{100, 1910, 100, 50})
	testing.expect_value(t, to_cocoa(Rect{100, 920, 100, 50}, primary_h), Rect{100, -70, 100, 50})
	testing.expect_value(t, to_cocoa(Rect{-300, 40, 100, 50}, primary_h), Rect{-300, 810, 100, 50})

	// Multi-screen lookup: interior points, negative points, boundary fallback, and invalid points.
	s, ok := screen_for_point(screens[:], 500, 400)
	testing.expect(t, ok && s.frame == screens[0].frame && s.scale == 2.0)
	s, ok = screen_for_point(screens[:], 500, -200)
	testing.expect(t, ok && s.frame == screens[1].frame && s.scale == 1.0)
	s, ok = screen_for_point(screens[:], 500, 1200)
	testing.expect(t, ok && s.frame == screens[2].frame)
	s, ok = screen_for_point(screens[:], -500, 300)
	testing.expect(t, ok && s.frame == screens[3].frame)
	s, ok = screen_for_point(screens[:], -500, -300)
	testing.expect(t, ok && s.frame == screens[4].frame)
	// Slightly outside left edge of left screen falls back to nearest screen (left).
	s, ok = screen_for_point(screens[:], -1300, 200)
	testing.expect(t, ok && s.frame == screens[3].frame)
	// Empty slice, malformed screens, and NaN/Inf fail cleanly.
	_, ok = screen_for_point(nil, 0, 0)
	testing.expect(t, !ok)
	bad_screens := [?]Screen{{frame = {0, 0, math.inf_f64(1), 900}, visible = {0, 0, 1440, 900}, scale = 1.0}}
	_, ok = screen_for_point(bad_screens[:], 100, 100)
	testing.expect(t, !ok)
	_, ok = screen_for_point(screens[:], math.nan_f64(), 0)
	testing.expect(t, !ok)
	_, ok = screen_for_point(screens[:], 0, math.inf_f64(1))
	testing.expect(t, !ok)
}

@(test)
overlay_hidden_panel_properties_and_pixel_copy :: proc(t: ^testing.T) {
	ensure_test_app()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	test_reset_counters(true)
	o: Overlay
	err := init(&o, {})
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	defer destroy(&o)
	test_keep_hidden(&o, true)

	st := state_of(&o)
	testing.expect(t, st != nil && st.panel != nil && st.view != nil)

	// Panel must stay hidden, borderless, non-activating, unable to become key or main,
	// joining all spaces and full-screen auxiliary.
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "isVisible"))
	style := intrinsics.objc_send(NS.UInteger, st.panel, "styleMask")
	testing.expect_value(t, style, STYLE_NONACTIVATING_PANEL)
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "canBecomeKeyWindow"))
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "canBecomeMainWindow"))
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "hidesOnDeactivate"))
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "isOpaque"))
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "ignoresMouseEvents"))
	testing.expect(t, intrinsics.objc_send(bool, st.panel, "acceptsMouseMovedEvents"))
	set_ignores_mouse_events(&o, true)
	testing.expect(t, ignores_mouse_events(&o))
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "acceptsMouseMovedEvents"))
	set_ignores_mouse_events(&o, false)
	testing.expect(t, !ignores_mouse_events(&o))
	testing.expect(t, intrinsics.objc_send(bool, st.panel, "acceptsMouseMovedEvents"))
	behavior := intrinsics.objc_send(NS.UInteger, st.panel, "collectionBehavior")
	testing.expect(t, behavior & COLLECTION_CAN_JOIN_ALL_SPACES != 0)
	testing.expect(t, behavior & COLLECTION_IGNORES_CYCLE != 0)
	testing.expect(t, behavior & COLLECTION_FULL_SCREEN_AUXILIARY != 0)
	testing.expect(t, !intrinsics.objc_send(bool, st.view, "acceptsFirstResponder"))
	testing.expect(t, !intrinsics.objc_send(bool, st.view, "isOpaque"))

	// Present a padded-stride 4x3 BGRA image at a custom level and frame.
	w, h, stride := 4, 3, 20 // 4 bytes padding per row
	pixels := make([]u8, h * stride)
	defer delete(pixels)
	for row in 0 ..< h {
		for col in 0 ..< w {
			off := row * stride + col * 4
			pixels[off + 0] = u8(10 + row * 10 + col) // B
			pixels[off + 1] = u8(40 + row * 10 + col) // G
			pixels[off + 2] = u8(80 + row * 10 + col) // R
			pixels[off + 3] = 255                     // A
		}
	}
	frame := Rect{120, 80, 40, 30}
	level := i32(1007)
	err = present(&o, Image{data = pixels, width = w, height = h, stride = stride}, frame, level)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}

	// Mutate source buffer right away to prove `present` copied the pixels.
	for i in 0 ..< len(pixels) {
		pixels[i] = 0xAA
	}

	// Panel stays hidden, has the requested level and converted Cocoa frame.
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "isVisible"))
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, st.panel, "level")), int(level))
	primary_h, ok := primary_screen_height()
	testing.expect(t, ok)
	got_ns := intrinsics.objc_send(NS.Rect, st.panel, "frame")
	got_frame := Rect{f64(got_ns.origin.x), f64(got_ns.origin.y), f64(got_ns.size.width), f64(got_ns.size.height)}
	want_cocoa := to_cocoa(frame, primary_h)
	testing.expectf(t, near_rect(got_frame, want_cocoa, 0.5), "got %v want %v", got_frame, want_cocoa)

	// Layer contents holds the copied CGImage with exact packed pixels.
	layer := intrinsics.objc_send(Id, st.view, "layer")
	testing.expect(t, layer != nil)
	contents := intrinsics.objc_send(rawptr, layer, "contents")
	testing.expect(t, contents != nil && contents == rawptr(st.image))
	cg_img := CG.ImageRef(contents)
	testing.expect_value(t, int(CG.ImageGetWidth(cg_img)), w)
	testing.expect_value(t, int(CG.ImageGetHeight(cg_img)), h)
	testing.expect_value(t, int(CG.ImageGetBytesPerRow(cg_img)), w * 4)

	prov := CG.ImageGetDataProvider(cg_img)
	testing.expect(t, prov != nil)
	copied := CG.DataProviderCopyData(prov)
	testing.expect(t, copied != nil)
	if copied != nil {
		defer CF.Release(CF.TypeRef(copied))
		testing.expect_value(t, int(CF.DataGetLength(copied)), w * h * 4)
		ptr := ([^]u8)(CF.DataGetBytePtr(copied))
		for row in 0 ..< h {
			for col in 0 ..< w {
				off := (row * w + col) * 4
				testing.expect_value(t, ptr[off + 0], u8(10 + row * 10 + col))
				testing.expect_value(t, ptr[off + 1], u8(40 + row * 10 + col))
				testing.expect_value(t, ptr[off + 2], u8(80 + row * 10 + col))
				testing.expect_value(t, ptr[off + 3], u8(255))
			}
		}
	}

	// Second present at y = 0 (top edge) replaces the CGImage cleanly without menu-bar clamping.
	tight := [16]u8{
		1, 2, 3, 255, 4, 5, 6, 255,
		7, 8, 9, 255, 10, 11, 12, 255,
	}
	top_frame := Rect{200, 0, 20, 20}
	err = present(&o, Image{data = tight[:], width = 2, height = 2, stride = 8}, top_frame, 1020)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, g_acquired[.Image], 2)
	testing.expect_value(t, g_released[.Image], 1)
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, st.panel, "level")), 1020)
	got_top_ns := intrinsics.objc_send(NS.Rect, st.panel, "frame")
	got_top := Rect{f64(got_top_ns.origin.x), f64(got_top_ns.origin.y), f64(got_top_ns.size.width), f64(got_top_ns.size.height)}
	testing.expectf(t, near_rect(got_top, to_cocoa(top_frame, primary_h), 0.5), "top edge got %v want %v", got_top, to_cocoa(top_frame, primary_h))

	hide(&o)
	testing.expect(t, !intrinsics.objc_send(bool, st.panel, "isVisible"))
	destroy(&o)
	testing.expect(t, o.state == nil)
	// Second destroy is a safe no-op.
	destroy(&o)
}

@(test)
overlay_object_release_and_fault_injection :: proc(t: ^testing.T) {
	ensure_test_app()

	// Normal lifecycle inside a scoped autorelease pool: every native object is released and deallocated.
	test_reset_counters(true)
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		o: Overlay
		testing.expect_value(t, init(&o, {}), Error.None)
		test_keep_hidden(&o, true)
		px := [16]u8{255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255}
		testing.expect_value(t, present(&o, Image{data = px[:], width = 2, height = 2, stride = 8}, Rect{10, 10, 20, 20}, 50), Error.None)
		destroy(&o)
	}
	for k in Object_Kind {
		testing.expectf(t, g_acquired[k] == g_released[k], "kind %v acquired=%d released=%d", k, g_acquired[k], g_released[k])
	}
	testing.expect_value(t, g_acquired[.Panel], 1)
	testing.expect_value(t, g_dealloc[.Panel], 1)
	testing.expect_value(t, g_dealloc[.View], 1)
	testing.expect_value(t, g_dealloc[.Tracking], 1)

	// Fault injection at every init seam: clean failure, zero handle, all partial objects released.
	for seam in 1 ..= 6 {
		test_reset_counters(true, seam)
		{
			pool := NS.AutoreleasePool.alloc()->init()
			defer pool->drain()
			o: Overlay
			err := init(&o, {})
			if seam <= 3 {
				testing.expect_value(t, err, Error.Native_Failure)
				testing.expect(t, o.state == nil)
			} else {
				testing.expect_value(t, err, Error.None)
				destroy(&o)
			}
		}
		for k in Object_Kind {
			testing.expectf(t, g_acquired[k] == g_released[k], "init seam %d kind %v acq=%d rel=%d", seam, k, g_acquired[k], g_released[k])
		}
		testing.expect_value(t, g_dealloc[.Panel], g_acquired[.Panel])
		testing.expect_value(t, g_dealloc[.View], g_acquired[.View])
		testing.expect_value(t, g_dealloc[.Tracking], g_acquired[.Tracking])
	}

	// Fault injection at every present seam after a valid present: previous image stays intact and nothing leaks.
	px := [16]u8{1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255}
	padded := [24]u8{
		20, 30, 40, 255, 50, 60, 70, 255, 0, 0, 0, 0,
		80, 90, 100, 255, 110, 120, 130, 255, 0, 0, 0, 0,
	}
	for seam in 1 ..= 5 {
		test_reset_counters(true, 0)
		{
			pool := NS.AutoreleasePool.alloc()->init()
			defer pool->drain()
			o: Overlay
			testing.expect_value(t, init(&o, {}), Error.None)
			set_unattended(&o, true)
			testing.expect(t, !is_visible(&o))
			testing.expect_value(t, present(&o, Image{data = px[:], width = 2, height = 2, stride = 8}, Rect{10, 10, 20, 20}, 20), Error.None)
			testing.expect(t, !is_visible(&o))
			st := state_of(&o)
			first_img := st.image
			layer := intrinsics.objc_send(Id, st.view, "layer")
			g_fault_at = seam
			g_fault_n = 0
			err := present(&o, Image{data = padded[:], width = 2, height = 2, stride = 12}, Rect{30, 30, 40, 40}, 40)
			if seam <= 4 {
				testing.expect_value(t, err, Error.Native_Failure)
				testing.expect(t, st.image == first_img)
				testing.expect(t, intrinsics.objc_send(rawptr, layer, "contents") == rawptr(first_img))
				prov := CG.ImageGetDataProvider(first_img)
				testing.expect(t, prov != nil)
				if prov != nil {
					copied := CG.DataProviderCopyData(prov)
					testing.expect(t, copied != nil)
					if copied != nil {
						defer CF.Release(CF.TypeRef(copied))
						testing.expect_value(t, int(CF.DataGetLength(copied)), len(px))
						ptr := ([^]u8)(CF.DataGetBytePtr(copied))
						for i in 0 ..< len(px) {
							testing.expect_value(t, ptr[i], px[i])
						}
					}
				}
			} else {
				testing.expect_value(t, err, Error.None)
				testing.expect(t, st.image != first_img)
			}
			testing.expect(t, !is_visible(&o))
			destroy(&o)
		}
		for k in Object_Kind {
			testing.expectf(t, g_acquired[k] == g_released[k], "present seam %d kind %v acq=%d rel=%d", seam, k, g_acquired[k], g_released[k])
		}
	}

	// Failing Odin allocator returns .Out_Of_Memory cleanly.
	failing_proc :: proc(
		_: rawptr, _: mem.Allocator_Mode, _: int, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location,
	) -> ([]byte, mem.Allocator_Error) {
		return nil, .Out_Of_Memory
	}
	bad_alloc := mem.Allocator{procedure = failing_proc}
	test_reset_counters(false)
	o: Overlay
	testing.expect_value(t, init(&o, {}, bad_alloc), Error.Out_Of_Memory)
	testing.expect(t, o.state == nil)
}

@(test)
overlay_pointer_and_scroll_hooks :: proc(t: ^testing.T) {
	ensure_test_app()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	Record :: struct {
		downs, moves, scrolls: int,
		dx, dy:                f64,
		last_x, last_y:        f64,
	}
	rec: Record
	hooks := Hooks{
		user = &rec,
		pointer_down = proc(user: rawptr, x, y: f64) {
			r := (^Record)(user)
			r.downs += 1
			r.last_x, r.last_y = x, y
		},
		pointer_move = proc(user: rawptr, x, y: f64) {
			r := (^Record)(user)
			r.moves += 1
			r.last_x, r.last_y = x, y
		},
		scroll = proc(user: rawptr, x, y, dx, dy: f64) {
			r := (^Record)(user)
			r.scrolls += 1
			r.last_x, r.last_y = x, y
			r.dx, r.dy = dx, dy
		},
	}

	test_reset_counters(false)
	o: Overlay
	testing.expect_value(t, init(&o, hooks), Error.None)
	test_keep_hidden(&o, true)
	px := [16]u8{1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255}
	testing.expect_value(t, present(&o, Image{data = px[:], width = 2, height = 2, stride = 8}, Rect{100, 100, 200, 120}, 10), Error.None)

	st := state_of(&o)
	view := st.view
	// Retain view briefly to verify stale delivery after destroy is ignored safely.
	intrinsics.objc_send(Id, view, "retain")
	defer intrinsics.objc_send(nil, view, "release")

	win_num := intrinsics.objc_send(NS.Integer, st.panel, "windowNumber")
	ev_cls := (Id)(ObjC.objc_lookUpClass("NSEvent"))
	// NSEventTypeLeftMouseDown = 1, NSEventTypeMouseMoved = 5.
	// View height is 120; Cocoa y=90 -> top-left y=30.
	down_ev := intrinsics.objc_send(
		Id, ev_cls,
		"mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
		NS.UInteger(1), NS.Point{25, 90}, NS.UInteger(0), f64(0), win_num, Id(nil), NS.Integer(1), NS.Integer(1), f32(1.0),
	)
	testing.expect(t, down_ev != nil)
	if down_ev != nil {
		intrinsics.objc_send(nil, view, "mouseDown:", down_ev)
		testing.expect_value(t, rec.downs, 1)
		testing.expect(t, math.abs(rec.last_x - 25) < 0.01 && math.abs(rec.last_y - 30) < 0.01)
	}

	move_ev := intrinsics.objc_send(
		Id, ev_cls,
		"mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
		NS.UInteger(5), NS.Point{60, 20}, NS.UInteger(0), f64(0), win_num, Id(nil), NS.Integer(2), NS.Integer(0), f32(0.0),
	)
	testing.expect(t, move_ev != nil)
	if move_ev != nil {
		intrinsics.objc_send(nil, view, "mouseMoved:", move_ev)
		testing.expect_value(t, rec.moves, 1)
		testing.expect(t, math.abs(rec.last_x - 60) < 0.01 && math.abs(rec.last_y - 100) < 0.01)
	}

	cg_scroll := CG.EventCreateScrollWheelEvent2(nil, .Pixel, 2, -24, 12, 0)
	testing.expect(t, cg_scroll != nil)
	if cg_scroll != nil {
		defer CF.Release(CF.TypeRef(cg_scroll))
		scroll_ev := intrinsics.objc_send(Id, ev_cls, "eventWithCGEvent:", cg_scroll)
		testing.expect(t, scroll_ev != nil)
		if scroll_ev != nil {
			intrinsics.objc_send(nil, view, "scrollWheel:", scroll_ev)
			testing.expect_value(t, rec.scrolls, 1)
			testing.expect_value(t, rec.dy, -24.0)
			testing.expect_value(t, rec.dx, 12.0)
		}
	}

	// After destroy, the retained view is unbound and ignores further events without touching freed memory.
	destroy(&o)
	if down_ev != nil {
		intrinsics.objc_send(nil, view, "mouseDown:", down_ev)
	}
	testing.expect_value(t, rec.downs, 1)
}

@(test)
overlay_validation_and_threads :: proc(t: ^testing.T) {
	ensure_test_app()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	test_reset_counters(false)
	testing.expect_value(t, init(nil, {}), Error.Nil_Overlay)

	o: Overlay
	px := [4]u8{1, 2, 3, 255}
	testing.expect_value(t, present(&o, Image{data = px[:], width = 1, height = 1, stride = 4}, Rect{0, 0, 10, 10}, 0), Error.Not_Initialized)

	testing.expect_value(t, init(&o, {}), Error.None)
	defer destroy(&o)
	test_keep_hidden(&o, true)
	testing.expect_value(t, init(&o, {}), Error.Already_Initialized)

	// Invalid frames and images.
	testing.expect_value(t, present(&o, Image{data = px[:], width = 1, height = 1, stride = 4}, Rect{0, 0, 0, 10}, 0), Error.Invalid_Argument)
	testing.expect_value(t, present(&o, Image{data = px[:], width = 1, height = 1, stride = 4}, Rect{math.nan_f64(), 0, 10, 10}, 0), Error.Invalid_Argument)
	testing.expect_value(t, present(&o, Image{data = px[:], width = 0, height = 1, stride = 4}, Rect{0, 0, 10, 10}, 0), Error.Invalid_Argument)
	testing.expect_value(t, present(&o, Image{data = px[:], width = 1, height = 1, stride = 2}, Rect{0, 0, 10, 10}, 0), Error.Invalid_Argument)
	testing.expect_value(t, present(&o, Image{data = px[:3], width = 1, height = 1, stride = 4}, Rect{0, 0, 10, 10}, 0), Error.Invalid_Argument)
	testing.expect_value(t, present(&o, Image{data = px[:], width = max(int) / 2, height = 1, stride = max(int)}, Rect{0, 0, 10, 10}, 0), Error.Invalid_Argument)

	// Live screen_at on main thread returns a valid display when one is attached.
	if scr, ok := screen_at(0, 0); ok {
		testing.expect(t, scr.frame.w > 0 && scr.frame.h > 0)
		testing.expect(t, scr.visible.w > 0 && scr.visible.h > 0)
		testing.expect(t, scr.scale >= 1.0)
	}

	// Off-main-thread rejection.
	Off_Main :: struct {
		init_err:    Error,
		present_err: Error,
		screen_ok:   bool,
		done:        u32,
	}
	res := new(Off_Main)
	defer free(res)
	// lifetime: `res` outlives `th`, which is joined via thread.destroy before `res` is freed.
	th := thread.create_and_start_with_poly_data(res, proc(r: ^Off_Main) {
		local: Overlay
		r.init_err = init(&local, {})
		p := [4]u8{0, 0, 0, 255}
		r.present_err = present(&local, Image{data = p[:], width = 1, height = 1, stride = 4}, Rect{0, 0, 10, 10}, 0)
		_, r.screen_ok = screen_at(0, 0)
		sync.atomic_store_explicit(&r.done, 1, .Release)
	})
	testing.expect(t, th != nil)
	if th != nil {
		thread.destroy(th)
		testing.expect_value(t, sync.atomic_load_explicit(&res.done, .Acquire), u32(1))
		testing.expect_value(t, res.init_err, Error.Not_Main_Thread)
		testing.expect_value(t, res.present_err, Error.Not_Main_Thread)
		testing.expect(t, !res.screen_ok)
	}
}
