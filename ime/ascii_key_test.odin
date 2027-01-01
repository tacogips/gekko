#+test
#+build darwin
package gekko_ime

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ev "../tests/command_keys/events"

// The input source functions and AppKit events need the main thread, so these tests run only
// inline: tests/command_keys/check.py builds them that way and test:ime leaves them out.
// Without ODIN_TEST_INLINE nothing below is compiled; -vet still sees the imports used.
_ :: intrinsics.type_is_integer
_ :: runtime.Context
_ :: testing.T
_ :: NS.Object
_ :: ev.Answers

when #config(ODIN_TEST_INLINE, false) {

@(private = "file")
ANSI :: u32(40)

// The characters are those printed in the layouts of macOS, not output of the code under test.
@(test)
ascii_layouts :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	Key :: struct {code: u16, shift: bool}
	KEYS := [?]Key{{4, false}, {38, false}, {40, false}, {37, false}, {5, true}, {21, true}, {41, true}, {44, false}}
	Row :: struct {id: ^NS.String, name: string, want: [8]rune}
	for row in ([]Row{
		{NS.AT("com.apple.keylayout.ABC"), "ABC", {'h', 'j', 'k', 'l', 'G', '$', ':', '/'}},
		{NS.AT("com.apple.keylayout.Dvorak"), "Dvorak", {'d', 'h', 't', 'n', 'I', '$', 'S', 'z'}},
		// Without Command this is Dvorak. The Command plane would give h j k l.
		{NS.AT("com.apple.keylayout.DVORAK-QWERTYCMD"), "Dvorak - QWERTY Command", {'d', 'h', 't', 'n', 'I', '$', 'S', 'z'}},
		{NS.AT("com.apple.keylayout.German"), "German", {'h', 'j', 'k', 'l', 'G', '$', 'Ö', '-'}},
	}) {
		l, found := ev.layout_open(row.id)
		if !testing.expectf(t, found, "%s missing", row.name) {continue}
		defer ev.layout_close(&l)
		for k, i in KEYS {
			got, ok := layout_key(l.data, k.code, k.shift, ANSI)
			testing.expectf(t, ok && got == row.want[i], "%s code %d shift %v: %v, want %v", row.name, k.code, k.shift, got, row.want[i])
		}
	}
}

// The French circumflex key starts a composed letter when typed. As a command it is ^.
@(test)
ascii_dead_key :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	l, found := ev.layout_open(NS.AT("com.apple.keylayout.French"))
	if !testing.expect(t, found, "French missing") {return}
	defer ev.layout_close(&l)
	key, ok := layout_key(l.data, 33, false, ANSI)
	testing.expectf(t, ok && key == '^', "circumflex %v %v", key, ok)
}

@(test)
ascii_no_value :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	object := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSObject")), "new")
	defer intrinsics.objc_send(nil, object, "release")
	mouse := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSEvent")),
		"mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
		uint(1), NS.Point{}, u64(0), f64(0), int(0), (^NS.Object)(nil), int(0), int(1), f32(0))
	if !testing.expect(t, object != nil && mouse != nil) {return}
	for o in ([]^NS.Object{nil, object, mouse}) {
		key, ok := ascii_key(o)
		testing.expect(t, !ok && key == 0)
	}
	// Return, Tab, Delete, Escape, F1, arrows, and codes no keyboard sends.
	for code in ([]u16{36, 48, 51, 53, 122, 123, 124, 125, 126, 128, 200, max(u16)}) {
		a := ev.Answers{type = ev.DOWN, code = code, plain = NS.AT("j"), command = NS.AT("j")}
		// lifetime: a outlives the event in this iteration.
		e := ev.event(&a)
		defer ev.dispose(e)
		key, ok := ascii_key(e)
		testing.expectf(t, !ok && key == 0, "code %d gave %v", code, key)
	}
	_, ok := layout_key(nil, 38, false, ANSI)
	testing.expect(t, !ok)
}

// No key below gives ~, so neither the plain nor the Command character may be used. Command,
// Control, Option and Caps Lock change nothing, Shift does.
@(test)
ascii_uses_the_ascii_layout :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	l, found := ev.layout_ascii()
	if !testing.expect(t, found) {return}
	defer ev.layout_close(&l)
	keyboard := u32(ev.LMGetKbdType())
	OTHER :: ev.COMMAND | ev.CONTROL | ev.OPTION | u64(1 << 16)
	for code in ([]u16{0, 2, 4, 5, 7, 13, 15, 32, 34, 37, 38, 40, 41, 44, 21, 29}) {
		for flags in ([]u64{0, ev.SHIFT, OTHER, OTHER | ev.SHIFT}) {
			for type in ([]u64{ev.DOWN, ev.UP}) {
				a := ev.Answers{type = type, flags = flags, code = code, plain = NS.AT("~"), command = NS.AT("~")}
				// lifetime: a and its strings outlive the event in this iteration.
				e := ev.event(&a)
				defer ev.dispose(e)
				units, n := ev.translate(l.data, code, flags & ev.SHIFT, keyboard)
				if !testing.expect_value(t, n, uint(1)) {continue}
				saved := context
				context.allocator = runtime.panic_allocator()
				context.temp_allocator = runtime.panic_allocator()
				key, ok := ascii_key(e)
				context = saved
				testing.expectf(t, ok && key == rune(units[0]) && a.asks == 0, "code %d flags %x: %v asks %d", code, flags, key, a.asks)
			}
		}
	}
}

}
