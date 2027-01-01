#+build darwin
package text_field_tests

// An unshown view with a scripted input method. Messages are real Objective-C sends;
// nothing is posted, no window is ordered and the system pasteboard is never used.
// Run with ODIN_TEST_INLINE=true and ODIN_TEST_THREADS=1 (AppKit is main-thread).

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ime "../../ime"
import tf "../../text_field"
import events "../command_keys/events"

Rig :: struct {
	view, window:  ^NS.Object,
	slot:          tf.Slot,
	discards:      int,
	invalidations: int,
	on_discard:    proc(r: ^Rig),
	script:        proc(r: ^Rig), // runs inside interpretKeyEvents:
	ctx:           runtime.Context,
	board:         [256]u8,
	board_len:     int,
	board_present: bool,
	fail_write:    bool,
	changes:       int,
	committed:     int, // changes with committed_changed
	refusals:      [16]tf.Refusal,
	refused:       int,
	settled:       int,
	deny:          bool, // for permit hooks
	permits:       int,
	user:          rawptr, // per-test data
}

@(private)
g_rig: ^Rig
@(private)
g_class: NS.Class
@(private)
g_context_object: ^NS.Object

@(private)
imp_discard :: proc "c" (self: rawptr, _: NS.SEL) {
	if g_rig == nil {
		return
	}
	context = g_rig.ctx
	g_rig.discards += 1
	if g_rig.on_discard != nil {
		g_rig.on_discard(g_rig)
	}
}

@(private)
imp_invalidate :: proc "c" (self: rawptr, _: NS.SEL) {
	if g_rig != nil {
		g_rig.invalidations += 1
	}
}

@(private)
imp_input_context :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	return rawptr(g_context_object)
}

@(private)
imp_interpret :: proc "c" (self: rawptr, _: NS.SEL, events: rawptr) {
	if g_rig == nil || g_rig.script == nil {
		return
	}
	context = g_rig.ctx
	g_rig.script(g_rig)
}

class_object :: proc(name: cstring) -> ^NS.Object {
	return (^NS.Object)(rawptr(ObjC.objc_lookUpClass(name)))
}

@(private)
register_classes :: proc() {
	if g_class != nil {
		return
	}
	app := intrinsics.objc_send(^NS.Object, class_object("NSApplication"), "sharedApplication")
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(2)) // prohibited

	ctx_class := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoTextFieldTestContext", 0)
	ObjC.class_addMethod(ctx_class, intrinsics.objc_find_selector("discardMarkedText"), auto_cast imp_discard, "v@:")
	ObjC.class_addMethod(ctx_class, intrinsics.objc_find_selector("invalidateCharacterCoordinates"), auto_cast imp_invalidate, "v@:")
	ObjC.objc_registerClassPair(ctx_class)
	g_context_object = intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(ctx_class)), "new")

	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoTextFieldTestView", 0)
	assert(tf.install_class(cls))
	ObjC.class_addMethod(cls, intrinsics.objc_find_selector("inputContext"), auto_cast imp_input_context, "@@:")
	ObjC.class_addMethod(cls, intrinsics.objc_find_selector("interpretKeyEvents:"), auto_cast imp_interpret, "v@:@")
	ObjC.objc_registerClassPair(cls)
	g_class = cls
}

make_view :: proc() -> ^NS.Object {
	register_classes()
	view := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(g_class)), "alloc")
	return intrinsics.objc_send(^NS.Object, view, "initWithFrame:", NS.Rect{{0, 0}, {300, 120}})
}

rig_init :: proc(t: ^testing.T, r: ^Rig) {
	r.ctx = context
	g_rig = r
	r.view = make_view()
	window := intrinsics.objc_send(^NS.Object, class_object("NSWindow"), "alloc")
	// Borderless, buffered, deferred. It is never ordered front.
	r.window = intrinsics.objc_send(^NS.Object, window, "initWithContentRect:styleMask:backing:defer:",
		NS.Rect{{100, 200}, {300, 120}}, NS.UInteger(0), NS.UInteger(2), NS.BOOL(true))
	intrinsics.objc_send(nil, r.window, "setReleasedWhenClosed:", NS.BOOL(false))
	intrinsics.objc_send(nil, r.window, "setContentView:", r.view)
	testing.expect_value(t, tf.slot_init(&r.slot, r.view), tf.Error.None)
}

rig_destroy :: proc(t: ^testing.T, r: ^Rig) {
	r.on_discard = nil
	if r.slot.view != nil { // a test may have destroyed the slot itself
		done, err := tf.slot_show(&r.slot, nil, .Cancel)
		testing.expect(t, done && err == .None, "rig: release the view")
		testing.expect_value(t, tf.slot_destroy(&r.slot), tf.Error.None)
	}
	intrinsics.objc_send(nil, r.window, "release")
	intrinsics.objc_send(nil, r.view, "release")
	g_rig = nil
}

// ---- hooks ------------------------------------------------------------------

clipboard :: proc(r: ^Rig) -> tf.Clipboard {
	return tf.Clipboard {
		user = r,
		read = proc(user: rawptr, allocator: runtime.Allocator) -> (data: []u8, present, ok: bool) {
			r := (^Rig)(user)
			if !r.board_present {
				return nil, false, true
			}
			out, err := make([]u8, r.board_len, allocator)
			if err != nil {
				return nil, false, false
			}
			copy(out, r.board[:r.board_len])
			return out, true, true
		},
		write = proc(user: rawptr, value: string) -> bool {
			r := (^Rig)(user)
			if r.fail_write || len(value) > len(r.board) {
				return false
			}
			r.board_len = copy(r.board[:], value)
			r.board_present = true
			return true
		},
	}
}

put_board :: proc(r: ^Rig, value: string) {
	r.board_len = copy(r.board[:], value)
	r.board_present = true
}

hooks :: proc(r: ^Rig) -> tf.Hooks {
	return tf.Hooks {
		user = r,
		changed = proc(user: rawptr, c: tf.Change) {
			r := (^Rig)(user)
			r.changes += 1
			if c.committed_changed {
				r.committed += 1
			}
		},
		refused = proc(user: rawptr, why: tf.Refusal) {
			r := (^Rig)(user)
			if r.refused < len(r.refusals) {
				r.refusals[r.refused] = why
			}
			r.refused += 1
		},
		settled = proc(user: rawptr) {
			(^Rig)(user).settled += 1
		},
	}
}

config :: proc(r: ^Rig, multiline := false, limit := 4096) -> tf.Config {
	return tf.Config {
		multiline = multiline,
		limit = limit,
		undo_bytes = 2 * limit,
		resolve = .Commit,
		clipboard = clipboard(r),
	}
}

// Initializes a field and shows it.
open :: proc(t: ^testing.T, r: ^Rig, f: ^tf.Field, c: tf.Config, value := "") {
	testing.expect_value(t, tf.init(f, c, hooks(r), value), tf.Error.None)
	done, err := tf.slot_show(&r.slot, f)
	testing.expect(t, done && err == .None, "show the field")
}

close_field :: proc(t: ^testing.T, r: ^Rig, f: ^tf.Field) {
	if tf.slot_active(&r.slot) == f {
		done, err := tf.slot_show(&r.slot, nil, .Cancel)
		testing.expect(t, done && err == .None, "detach the field")
	}
	testing.expect_value(t, tf.destroy(f), tf.Error.None)
}

// ---- native messages ---------------------------------------------------------

NONE :: ime.MISSING

ns_range :: proc(r: ime.Range) -> NS._NSRange {
	return NS._NSRange{NS.UInteger(r.location), NS.UInteger(r.length)}
}

@(private)
ns_string :: proc(value: string) -> ^NS.String {
	return NS.String.alloc()->initWithBytes(raw_data(value), NS.UInteger(len(value)), NS.UTF8StringEncoding)
}

type :: proc(r: ^Rig, value: string, repl := NONE) {
	s := ns_string(value)
	intrinsics.objc_send(nil, r.view, "insertText:replacementRange:", (^NS.Object)(s), ns_range(repl))
	(^NS.Object)(s)->release()
}

mark :: proc(r: ^Rig, value: string, selected := NONE, repl := NONE) {
	s := ns_string(value)
	sel := selected
	if ime.is_missing(sel) {
		units := 0
		for c in value {
			units += 2 if c >= 0x10000 else 1
		}
		sel = {uint(units), 0}
	}
	intrinsics.objc_send(nil, r.view, "setMarkedText:selectedRange:replacementRange:", (^NS.Object)(s), ns_range(sel), ns_range(repl))
	(^NS.Object)(s)->release()
}

command :: proc(r: ^Rig, name: string) {
	cname := strings.clone_to_cstring(name, context.temp_allocator)
	intrinsics.objc_send(nil, r.view, "doCommandBySelector:", ObjC.sel_registerName(cname))
}

action :: proc(r: ^Rig, name: string) {
	cname := strings.clone_to_cstring(name, context.temp_allocator)
	intrinsics.objc_send(nil, r.view, "performSelector:withObject:", ObjC.sel_registerName(cname), (^NS.Object)(nil))
}

// One performKeyEquivalent:, Command by default, on a layout with one character for the key.
equivalent :: proc(r: ^Rig, chars: string, code: u16, flags := events.COMMAND) -> bool {
	return equivalent_on(r, chars, chars, code, flags)
}

// One performKeyEquivalent: whose plain and Command characters are chosen apart.
equivalent_on :: proc(r: ^Rig, plain, command: string, code: u16, flags := events.COMMAND) -> bool {
	p, c := ns_string(plain), ns_string(command)
	defer {
		(^NS.Object)(p)->release()
		(^NS.Object)(c)->release()
	}
	a := events.Answers{type = events.DOWN, flags = flags, code = code, plain = p, command = c}
	// lifetime: this call owns a, p and c until the chosen event is disposed.
	e := events.event(&a)
	defer events.dispose(e)
	return bool(intrinsics.objc_send(NS.BOOL, r.view, "performKeyEquivalent:", e))
}

// One keyDown: whose interpretation runs `script`.
key :: proc(r: ^Rig, script: proc(r: ^Rig)) {
	r.script = script
	event := intrinsics.objc_send(^NS.Object, class_object("NSObject"), "new")
	intrinsics.objc_send(nil, r.view, "keyDown:", event)
	intrinsics.objc_send(nil, event, "release")
	r.script = nil
}

selected_range :: proc(r: ^Rig) -> NS._NSRange {
	return intrinsics.objc_send(NS._NSRange, r.view, "selectedRange")
}

first_rect :: proc(r: ^Rig, range: ime.Range) -> (rect: NS.Rect, actual: NS._NSRange) {
	rect = intrinsics.objc_send(NS.Rect, r.view, "firstRectForCharacterRange:actualRange:", ns_range(range), &actual)
	return
}

caret :: proc(f: ^tf.Field) -> int {
	_, c := tf.selection(f)
	return c
}
