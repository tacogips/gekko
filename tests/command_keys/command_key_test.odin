#+build darwin
package command_keys_test

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import "core:unicode"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import ev "events"

ns :: proc(s: string) -> ^NS.String {
	o := intrinsics.objc_send(^NS.String, (^NS.Object)(intrinsics.objc_find_class("NSString")), "alloc")
	o = o->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)
	return intrinsics.objc_send(^NS.String, o, "autorelease")
}

BOTH :: ev.COMMAND | ev.SHIFT

real :: proc(type: uint, flags: u64, chars: ^NS.String, code: u16) -> ^NS.Object {
	return intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSEvent")),
		"keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
		type, NS.Point{}, flags, f64(0), int(0), (^NS.Object)(nil), chars, chars, bool(false), code)
}

@(test)
no_value :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	mouse := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSEvent")),
		"mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
		uint(1), NS.Point{}, ev.COMMAND, f64(0), int(0), (^NS.Object)(nil), int(0), int(1), f32(0))
	object := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSObject")), "new")
	defer intrinsics.objc_send(nil, object, "release")
	flags_changed := real(12, ev.COMMAND, ns(""), 55)
	unknown := real(10, ev.COMMAND, ns("x"), 200)
	testing.expect(t, mouse != nil && flags_changed != nil && unknown != nil, "real AppKit events created")
	Event_Case :: struct {name: string, event: ^NS.Object}
	for c in ([]Event_Case{{"nil event", nil}, {"non-event object", object}, {"mouse event", mouse},
	                      {"flags-changed event", flags_changed}, {"unknown key code", unknown}}) {
		k, ok := ime.command_key(c.event)
		testing.expect(t, !ok && k == 0, c.name)
	}
	high, low := u16(0xD83D), u16(0xDFFF)
	high_string := NS.String.alloc()->initWithCharacters(&high, 1)
	low_string := NS.String.alloc()->initWithCharacters(&low, 1)
	defer if high_string != nil do (^NS.Object)(high_string)->release()
	defer if low_string != nil do (^NS.Object)(low_string)->release()
	testing.expect(t, high_string != nil && low_string != nil, "surrogate strings created")
	String_Case :: struct {name: string, command: ^NS.String}
	for c in ([]String_Case{{"nil string", nil}, {"empty string", ns("")}, {"two letters", ns("ab")},
	                       {"surrogate pair", ns("😀")}, {"lone high surrogate", high_string},
	                       {"lone low surrogate", low_string}}) {
		a := ev.Answers{type = ev.DOWN, flags = ev.COMMAND, plain = ns("z"), command = c.command}
		// lifetime: a and its strings outlive the event within this case.
		e := ev.event(&a)
		defer ev.dispose(e)
		k, ok := ime.command_key(e)
		testing.expect(t, !ok && k == 0 && a.asks == 1, c.name)
	}
}

@(test)
chosen_characters :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	Row :: struct {plain, command: ^NS.String, flags, asked: u64, want: rune}
	for row in ([]Row{
		{ns("つ"), ns("z"), ev.COMMAND, ev.COMMAND, 'z'},
		{ns("っ"), ns("Z"), BOTH, BOTH, 'z'},
		{ns("k"), ns("v"), ev.COMMAND, ev.COMMAND, 'v'},
		{ns("Ñ"), ns("Ñ"), BOTH, BOTH, 'ñ'},
		{ns("["), ns("["), ev.COMMAND | ev.CONTROL | ev.OPTION | 1 << 16 | 1 << 23, ev.COMMAND, '['},
		{ns("["), ns("["), ev.CONTROL, ev.COMMAND, '['},
	}) {
		for type in ([]u64{ev.DOWN, ev.UP}) {
			a := ev.Answers{type = type, flags = row.flags, plain = row.plain, command = row.command}
			// lifetime: a and its strings outlive the event in this iteration.
			e := ev.event(&a)
			defer ev.dispose(e)
			saved := context
			context.allocator = runtime.panic_allocator()
			context.temp_allocator = runtime.panic_allocator()
			k, ok := ime.command_key(e)
			context = saved
			testing.expectf(t, ok && k == row.want && a.asked == row.asked && a.asks == 1, "%v %v asked %x", k, row.want, a.asked)
		}
	}
}

@(test)
layouts :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	CODES :: [?]u16{6, 9, 12, 1, 18, 19, 33}
	Row :: struct {id: ^NS.String, name: string, plain, command: [7]rune}
	for row in ([]Row{
		{ns("com.apple.keylayout.ABC"), "ABC", {'z','v','q','s','1','2','['}, {'z','v','q','s','1','2','['}},
		{ns("com.apple.keylayout.Dvorak"), "Dvorak", {';','k','\'','o','1','2','/'}, {';','k','\'','o','1','2','/'}},
		{ns("com.apple.keylayout.DVORAK-QWERTYCMD"), "DQ", {';','k','\'','o','1','2','/'}, {'z','v','q','s','1','2','['}},
		{ns("com.apple.keylayout.Russian"), "Russian", {'я','м','й','ы','1','2','х'}, {'z','v','q','s','1','2','['}},
		{ns("com.apple.keylayout.Greek"), "Greek", {'ζ','ω',';','σ','1','2','['}, {'z','v','q','s','1','2','['}},
		{ns("com.apple.keylayout.KANA"), "Kana", {'つ','ひ','た','と','ぬ','ふ','゛'}, {'z','v','q','s','1','2','['}},
	}) {
		l, found := ev.layout_open(row.id)
		if !testing.expectf(t, found, "%s missing", row.name) {continue}
		defer ev.layout_close(&l)
		for code, i in CODES {
			units, n := ev.translate(l.data, code, 0)
			testing.expectf(t, n == 1 && rune(units[0]) == row.plain[i], "%s code %d plain %v n %d", row.name, code, rune(units[0]), n)
			for flags in ([]u64{ev.COMMAND, BOTH, ev.COMMAND | ev.CONTROL}) {
				if flags == BOTH && i >= 4 || flags == BOTH && (row.command[i] < 'a') {continue}
				a := ev.Answers{type = ev.DOWN, flags = flags, code = code, layout = l.data}
				// lifetime: a and the open layout outlive the event in this iteration.
				e := ev.event(&a)
				defer ev.dispose(e)
				k, ok := ime.command_key(e)
				testing.expectf(t, ok && k == row.command[i], "%s code %d flags %x: %v", row.name, code, flags, k)
			}
		}
	}
}

@(test)
appkit_uses_the_command_plane :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	l, found := ev.layout_current()
	if !testing.expect(t, found) {return}
	defer ev.layout_close(&l)
	LETTERS := [?]u16{0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6}
	for code in LETTERS {
		units, n := ev.translate(l.data, code, ev.COMMAND)
		event := real(ev.DOWN, ev.COMMAND, ns("?"), code)
		testing.expect(t, event != nil, "real AppKit key event created")
		k, ok := ime.command_key(event)
		want := unicode.to_lower(rune(units[0]))
		single := n == 1 && !(0xD800 <= units[0] && units[0] <= 0xDFFF)
		testing.expectf(t, ok == single && (!ok || k == want), "code %d: %v, layout %v", code, k, want)
	}
}
