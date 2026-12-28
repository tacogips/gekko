#+test
package window

import "base:intrinsics"
import "core:math"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"

@(test)
pinch_phase_table :: proc(t: ^testing.T) {
	priority := [?]struct {bit: u64, phase: Pinch_Phase}{
		{16, .Cancelled}, {8, .Ended}, {1, .Began}, {4, .Changed},
	}
	for bits in u64(0) ..< 64 {
		want: Pinch_Phase
		for entry in priority {
			if bits & entry.bit != 0 {
				want = entry.phase
				break
			}
		}
		want_delivery := want != .None || bits == 0
		phase, deliver := pinch_phase(bits)
		testing.expectf(t, phase == want && deliver == want_delivery, "phase bits %d: got %v/%v", bits, phase, deliver)
	}
}

@(test)
pinch_reads_a_native_event :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	base := intrinsics.objc_find_class("NSObject")
	cls := ObjC.objc_allocateClassPair(base, "GekkoInputPinchProbe", 0)
	if !testing.expect(t, cls != nil) {return}
	phase :: proc "c" (_: ^NS.Object, _: NS.SEL) -> u64 {return 9}
	delta :: proc "c" (_: ^NS.Object, _: NS.SEL) -> f64 {return -1.25}
	flags :: proc "c" (_: ^NS.Object, _: NS.SEL) -> u64 {return 1 << 18 | 1 << 20 | 8}
	if !testing.expect(t,
		bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("phase"), auto_cast phase, "Q@:")) &&
		bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("magnification"), auto_cast delta, "d@:")) &&
		bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("modifierFlags"), auto_cast flags, "Q@:"))) {
		ObjC.objc_disposeClassPair(cls)
		return
	}
	ObjC.objc_registerClassPair(cls)
	// lifetime: the test owns this +1 instance across synchronous decoding.
	obj := ObjC.class_createInstance(cls, 0)
	if !testing.expect(t, obj != nil) {return}
	defer ObjC.object_dispose(obj)
	event := (^AK.Event)(obj)
	pinch, ok := read_pinch(event, 7, 13)
	testing.expect(t, ok)
	testing.expect_value(t, pinch, Pinch{.Ended, 7, 13, -1.25, {.Control, .Command}, 1 << 18 | 1 << 20 | 8})
	_, ok = read_pinch(event, math.nan_f64(), 13)
	testing.expect(t, !ok)
}

@(test)
extra_hooks_deliver_and_stop :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	heard: Input_Probe
	// lifetime: this fixture's window borrows the backend and probe until the test returns.
	w := Window{phase = .Live, callbacks = true, ctx = context, b = &f.b, user = &heard,
	            hooks = input_probe_hooks()}
	testing.expect(t, send_synthetic_pinch(&w, .Changed, 15, 23, 0.5, {.Option}))
	testing.expect(t, !send_synthetic_pinch(&w, .Changed, 15, 23, math.inf_f64(1)))
	testing.expect(t, !send_synthetic_pinch(&w, .Changed, math.nan_f64(), 23, 0.5))
	button := Button_Event{.Middle, {kind = .Drag, x = 21, y = -3, modifiers = {.Shift}, flags = 1 << 17}}
	testing.expect(t, window_deliver_button(&w, button))
	testing.expect_value(t, heard.pinch, Pinch{.Changed, 15, 23, 0.5, {.Option}, 1 << 19})
	testing.expect_value(t, heard.button, button)
	testing.expect(t, !w.native_state.synthetic_pinch)
	request_close(&w)
	testing.expect(t, !send_synthetic_pinch(&w, .Ended, 15, 23, 0))
	testing.expect(t, !window_deliver_button(&w, button))
	testing.expect_value(t, heard.pinches, 1)
	testing.expect_value(t, heard.buttons, 1)
	testing.expect_value(t, heard.primary, 0)
	testing.expect_value(t, w.depth, 0)
}
