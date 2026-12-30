#+test
#+build darwin
package window

import "base:intrinsics"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(test)
unattended_facts_truth_table :: proc(t: ^testing.T) {
	policies := [?]int{-1, 0, 1, 2, 3}
	visible := [?]int{0, 1, 5}
	rows, accepted := 0, 0
	for exists in ([]bool{false, true}) {
		for policy in policies {
			for bits in 0 ..< 8 {
				for v in visible {
					f := Unattended_Process_Facts{exists = exists, policy = policy, active = bits & 1 != 0, running = bits & 2 != 0, key_window = bits & 4 != 0, windows = 7, visible_windows = v}
					rows += 1
					got := unattended_facts_inert(f)
					if got {accepted += 1}
					want := exists && (policy == 1 || policy == 2) && bits == 0 && v == 0
					testing.expectf(t, got == want, "row %v: %v", f, got)
				}
			}
		}
	}
	testing.expect_value(t, rows, 240)
	testing.expect_value(t, accepted, 2)
	testing.expect(t, !unattended_facts_inert({}))
}

@(test)
unattended_facts_singleton_stays_strict :: proc(t: ^testing.T) {
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe({})), Singleton_Action.Create)
	for p in ([]int{-1, 0, 2, 3}) {
		testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe({exists = true, policy = p})), Singleton_Action.Reject_Config)
	}
	ok := Unattended_Process_Facts{exists = true, policy = 1, windows = 3}
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe(ok)), Singleton_Action.Reuse)
	a, r, k, v := ok, ok, ok, ok
	a.active, r.running, k.key_window, v.visible_windows = true, true, true, 1
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe(a)), Singleton_Action.Reject_Config)
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe(r)), Singleton_Action.Reject_Nested)
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe(k)), Singleton_Action.Reject_Config)
	testing.expect_value(t, unattended_singleton_decide(unattended_singleton_probe(v)), Singleton_Action.Reject_Config)
}

// A stand-in for NSApp. The first answer to each question is inert, except for the windows;
// every later answer is not. It counts the questions.
@(private = "file")
Facts_Fake :: struct {policy, active, running, key, windows, visible: int, list: ^NS.Object}
@(private = "file")
g_facts: Facts_Fake

@(private = "file")
fake_class :: proc(name: cstring, add: proc(c: NS.Class)) -> NS.Class {
	c := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), name, 0)
	if c == nil {return nil}
	add(c)
	ObjC.objc_registerClassPair(c)
	return c
}
@(private = "file")
fake_method :: proc(c: NS.Class, sel: cstring, imp: rawptr, types: cstring) {
	ObjC.class_addMethod(c, ObjC.sel_registerName(sel), auto_cast imp, types)
}
@(private = "file")
fake_visible :: proc(c: NS.Class) {
	fake_method(c, "isVisible", rawptr(proc "c" (self: rawptr, _: rawptr) -> bool {g_facts.visible += 1; return true}), "B@:")
}

LONG_CLASS :: "GekkoFactsWindowWithANameThatIsLongerThanFortyEightBytesInTotal"

@(test)
unattended_facts_come_from_one_reading :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	app_class := fake_class("GekkoFactsApp", proc(c: NS.Class) {
		fake_method(c, "activationPolicy", rawptr(proc "c" (self: rawptr, _: rawptr) -> NS.Integer {g_facts.policy += 1; return 1 if g_facts.policy == 1 else 2}), "q@:")
		fake_method(c, "isActive", rawptr(proc "c" (self: rawptr, _: rawptr) -> bool {g_facts.active += 1; return g_facts.active > 1}), "B@:")
		fake_method(c, "isRunning", rawptr(proc "c" (self: rawptr, _: rawptr) -> bool {g_facts.running += 1; return g_facts.running > 1}), "B@:")
		fake_method(c, "keyWindow", rawptr(proc "c" (self: rawptr, _: rawptr) -> rawptr {g_facts.key += 1; return nil if g_facts.key == 1 else self}), "@@:")
		fake_method(c, "windows", rawptr(proc "c" (self: rawptr, _: rawptr) -> rawptr {g_facts.windows += 1; return g_facts.list}), "@@:")
	})
	shown := fake_class("GekkoFactsShown", fake_visible)
	long := fake_class(LONG_CLASS, fake_visible)
	hidden := fake_class("GekkoFactsHidden", proc(c: NS.Class) {
		fake_method(c, "isVisible", rawptr(proc "c" (self: rawptr, _: rawptr) -> bool {g_facts.visible += 1; return false}), "B@:")
	})
	if !testing.expect(t, app_class != nil && shown != nil && long != nil && hidden != nil) {return}
	new_object :: proc(c: NS.Class) -> ^NS.Object {return intrinsics.objc_send(^NS.Object, (^NS.Object)(c), "new")}
	app := new_object(app_class)
	defer app->release()
	list := new_object(intrinsics.objc_find_class("NSMutableArray"))
	defer list->release()
	for c in ([]NS.Class{hidden, shown, long, shown, shown, shown}) {
		win := new_object(c)
		intrinsics.objc_send(nil, list, "addObject:", win)
		win->release()
	}
	g_facts = {list = list}
	f := unattended_facts_of(app)
	seen := g_facts
	testing.expect(t, !unattended_facts_inert(f)) // five visible windows
	buf: [512]u8
	text := unattended_facts_text(buf[:], f)
	testing.expect(t, g_facts == seen, "the decision or the text asked the application again")
	testing.expect_value(t, seen, Facts_Fake{1, 1, 1, 1, 1, 6, list})
	testing.expect(t, f.exists && f.policy == 1 && !f.active && !f.running && !f.key_window)
	testing.expect_value(t, f.windows, 6)
	testing.expect_value(t, f.visible_windows, 5)
	names := [?]string{"GekkoFactsShown", LONG_CLASS[:UNATTENDED_CLASS_BYTES], "GekkoFactsShown", "GekkoFactsShown"}
	for want, i in names {
		c := f.visible_classes[i]
		testing.expect_value(t, string(c.bytes[:c.len]), want)
	}
	testing.expect(t, strings.contains(text, "policy=1 ") && strings.contains(text, "visible=5 ") && strings.contains(text, "GekkoFactsShown"), text)
	small: [8]u8
	testing.expect(t, len(unattended_facts_text(small[:], f)) <= len(small))
	testing.expect_value(t, unattended_facts_of(nil), Unattended_Process_Facts{})
}

@(test)
unattended_facts_created_truth_table :: proc(t: ^testing.T) {
	rows, accepted := 0, 0
	for set_ok in ([]bool{false, true}) {
		for policy in ([]int{-1, 0, 1, 2, 3}) {
			for bits in 0 ..< 16 {
				f := Unattended_Process_Facts{exists = true, policy = policy, active = bits & 1 != 0,
					running = bits & 2 != 0, key_window = bits & 4 != 0, visible_windows = int(bits >> 3)}
				rows += 1
				got := unattended_created_ok(set_ok, f)
				if got {accepted += 1}
				want := set_ok && (policy == 1 || policy == 2) && bits == 0
				testing.expectf(t, got == want, "set_ok=%v row %v: %v", set_ok, f, got)
			}
		}
	}
	testing.expect_value(t, rows, 160)
	testing.expect_value(t, accepted, 2)
	testing.expect(t, !unattended_created_ok(true, {}))
}
