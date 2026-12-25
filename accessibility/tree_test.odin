#+test
#+build darwin
package accessibility

// Groups and static text, read through the AppKit objects of a window that is
// never ordered, shown or activated. Role names are AppKit's role constants;
// the trees are written out by hand.

import "base:intrinsics"
import "core:fmt"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private = "file")
Id :: ^NS.Object

@(private = "file")
Hidden :: struct {window, view: rawptr, bridge: Bridge}

@(private = "file")
open_hidden :: proc(t: ^testing.T, h: ^Hidden) -> bool {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 alloc := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSWindow")), "alloc")
 h.window = intrinsics.objc_send(rawptr, cast(Id)(alloc), "initWithContentRect:styleMask:backing:defer:", NS.Rect{{100, 100}, {300, 300}}, uint(1), uint(2), bool(true))
 if h.window == nil {return false}
 intrinsics.objc_send(nil, cast(Id)(h.window), "setReleasedWhenClosed:", bool(false))
 h.view = intrinsics.objc_send(rawptr, cast(Id)(h.window), "contentView")
 testing.expect(t, !intrinsics.objc_send(bool, cast(Id)(h.window), "isVisible"))
 bridge_state(&h.bridge).view = h.view
 bridge_state(&h.bridge).allocator = context.allocator
 if h.view == nil || !native_attach(&h.bridge, h.view) {return false}
 bridge_state(&h.bridge).owner = rawptr(&h.bridge)
 return true
}

@(private = "file")
close_hidden :: proc(t: ^testing.T, h: ^Hidden) {
 detach(&h.bridge)
 testing.expect(t, !intrinsics.objc_send(bool, cast(Id)(h.window), "isVisible"))
 intrinsics.objc_send(nil, cast(Id)(h.window), "release")
}

@(private = "file")
scene := [?]Element {
 {id = 10, name = "Chat", x = 10, y = 10, width = 200, height = 200, enabled = true, role = .Group},
 {id = 11, name = "Hello", x = 20, y = 20, width = 100, height = 20, enabled = true, role = .Text, parent = 10},
 {id = 12, name = "Copy", x = 20, y = 50, width = 100, height = 20, enabled = true, role = .Button, parent = 10},
 {id = 13, name = "Sources", x = 20, y = 90, width = 150, height = 80, enabled = true, role = .Group, parent = 10},
 {id = 14, name = "Open", x = 30, y = 100, width = 80, height = 20, enabled = true, role = .Button, parent = 13},
 {id = 15, name = "Close", x = 220, y = 10, width = 60, height = 20, enabled = true, role = .Button},
}

@(private = "file")
list_of :: proc(obj: rawptr, selector: cstring) -> (out: [dynamic; MAX_ELEMENTS]rawptr, present: bool) {
 array: rawptr
 switch selector {
 case "accessibilityChildren": array = intrinsics.objc_send(rawptr, cast(Id)(obj), "accessibilityChildren")
 case "accessibilityChildrenInNavigationOrder": array = intrinsics.objc_send(rawptr, cast(Id)(obj), "accessibilityChildrenInNavigationOrder")
 }
 if array == nil {return out, false}
 count := intrinsics.objc_send(uint, cast(Id)(array), "count")
 for i in 0..<count {append(&out, intrinsics.objc_send(rawptr, cast(Id)(array), "objectAtIndex:", uint(i)))}
 return out, true
}

@(private = "file")
ids_of :: proc(obj: rawptr, selector: cstring = "accessibilityChildren") -> string {
 items, present := list_of(obj, selector)
 if !present {return "nil"}
 ids: [dynamic; MAX_ELEMENTS]u64
 for item in items {append(&ids, element_state(item).box.id)}
 return fmt.tprint(ids[:])
}

// The published element with this id, from the adapter's own item list.
@(private = "file")
item_of :: proc(h: ^Hidden, id: u64) -> rawptr {
 v := view_state(h.view)
 for i in 0..<v.count {if element_state(v.items[i]).box.id == id {return v.items[i]}}
 return nil
}

@(private = "file")
text_of :: proc(value: rawptr) -> string {
 if value == nil {return ""}
 return string(intrinsics.objc_send(cstring, cast(Id)(value), "UTF8String"))
}
@(private = "file")
parent_of :: proc(obj: rawptr) -> rawptr {return intrinsics.objc_send(rawptr, cast(Id)(obj), "accessibilityParent")}
@(private = "file")
press_of :: proc(obj: rawptr) -> bool {return intrinsics.objc_send(bool, cast(Id)(obj), "accessibilityPerformPress")}
@(private = "file")
press_offered :: proc(obj: rawptr) -> bool {
 return intrinsics.objc_send(bool, cast(Id)(obj), "isAccessibilitySelectorAllowed:", ObjC.sel_registerName("accessibilityPerformPress"))
}
@(private = "file")
centre_of :: proc(obj: rawptr) -> NS.Point {
 f := intrinsics.objc_send(NS.Rect, cast(Id)(obj), "accessibilityFrame")
 return {f.origin.x + f.size.width / 2, f.origin.y + f.size.height / 2}
}
@(private = "file")
hit :: proc(obj: rawptr, point: NS.Point) -> rawptr {
 return intrinsics.objc_send(rawptr, cast(Id)(obj), "accessibilityHitTest:", point)
}

@(test)
group_tree :: proc(t: ^testing.T) {
 pool := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(Id)(pool), "drain")
 h: Hidden
 if !open_hidden(t, &h) {testing.expect(t, false); return}
 defer close_hidden(t, &h)
 testing.expect(t, publish(&h.bridge, 1, scene[:]))

 testing.expect_value(t, ids_of(h.view), "[10, 15]")
 testing.expect_value(t, ids_of(h.view, "accessibilityChildrenInNavigationOrder"), "[10, 15]")
 testing.expect_value(t, ids_of(item_of(&h, 10)), "[11, 12, 13]")
 testing.expect_value(t, ids_of(item_of(&h, 10), "accessibilityChildrenInNavigationOrder"), "[11, 12, 13]")
 testing.expect_value(t, ids_of(item_of(&h, 13)), "[14]")

 ancestor := NSAccessibilityUnignoredAncestor(h.view)
 testing.expect(t, ancestor != nil)
 testing.expect(t, parent_of(item_of(&h, 10)) == ancestor && parent_of(item_of(&h, 15)) == ancestor)
 for id in ([3]u64{11, 12, 13}) {testing.expect(t, parent_of(item_of(&h, id)) == item_of(&h, 10))}
 testing.expect(t, parent_of(item_of(&h, 14)) == item_of(&h, 13))

 roles := [?]struct {id: u64, role: string} {{10, "AXGroup"}, {11, "AXStaticText"}, {12, "AXButton"}, {13, "AXGroup"}}
 for r in roles {
  testing.expect_value(t, text_of(intrinsics.objc_send(rawptr, cast(Id)(item_of(&h, r.id)), "accessibilityRole")), r.role)
 }
 text := item_of(&h, 11)
 testing.expect_value(t, text_of(intrinsics.objc_send(rawptr, cast(Id)(text), "accessibilityValue")), "Hello")
 testing.expect(t, intrinsics.objc_send(rawptr, cast(Id)(text), "accessibilityLabel") == nil)
 testing.expect_value(t, text_of(intrinsics.objc_send(rawptr, cast(Id)(item_of(&h, 10)), "accessibilityLabel")), "Chat")
 testing.expect(t, intrinsics.objc_send(rawptr, cast(Id)(item_of(&h, 10)), "accessibilityValue") == nil)
}

@(test)
group_hit_and_press :: proc(t: ^testing.T) {
 pool := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(Id)(pool), "drain")
 h: Hidden
 if !open_hidden(t, &h) {testing.expect(t, false); return}
 defer close_hidden(t, &h)
 testing.expect(t, publish(&h.bridge, 7, scene[:]))
 group := item_of(&h, 10)

 for id in ([2]u64{12, 14}) {
  target := item_of(&h, id)
  testing.expectf(t, hit(group, centre_of(target)) == target, "group hit test missed %d", id)
  testing.expectf(t, hit(h.view, centre_of(target)) == target, "view hit test missed %d", id)
 }
 // A part of the group with no element: 180 points below its top edge.
 frame := intrinsics.objc_send(NS.Rect, cast(Id)(group), "accessibilityFrame")
 testing.expect(t, hit(group, {frame.origin.x + 5, frame.origin.y + 10}) == group)

 testing.expect(t, press_of(item_of(&h, 14)))
 event, ok := next_press(&h.bridge)
 testing.expect(t, ok && event.id == 14 && event.generation == 7)
 for id in ([2]u64{10, 11}) {
  testing.expect(t, !press_of(item_of(&h, id)))
  testing.expect(t, !press_offered(item_of(&h, id)))
 }
 testing.expect(t, press_offered(item_of(&h, 14)))
 _, ok = next_press(&h.bridge)
 testing.expect(t, !ok)
}

@(test)
group_withdrawal :: proc(t: ^testing.T) {
 pool := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(Id)(pool), "drain")
 h: Hidden
 if !open_hidden(t, &h) {testing.expect(t, false); return}
 window := h.window
 generation: u64 = 0
 for step in 0..<3 {
  generation += 1
  testing.expect(t, publish(&h.bridge, generation, scene[:]))
  group := intrinsics.objc_send(rawptr, cast(Id)(item_of(&h, 10)), "retain")
  child := intrinsics.objc_send(rawptr, cast(Id)(item_of(&h, 12)), "retain")
  defer {intrinsics.objc_send(nil, cast(Id)(group), "release"); intrinsics.objc_send(nil, cast(Id)(child), "release")}
  switch step {
  case 0: generation += 1; testing.expect(t, publish(&h.bridge, generation, scene[:]))
  case 1: testing.expect(t, invalidate(&h.bridge))
  case 2: testing.expect(t, detach(&h.bridge))
  }
  children, present := list_of(group, "accessibilityChildren")
  testing.expectf(t, present && len(children) == 0, "step %d: a withdrawn group still has children", step)
  testing.expect(t, parent_of(group) == nil && parent_of(child) == nil)
  testing.expect(t, !press_of(group) && !press_of(child))
 }
 testing.expect(t, !intrinsics.objc_send(bool, cast(Id)(window), "isVisible"))
 intrinsics.objc_send(nil, cast(Id)(window), "release")
}

@(test)
parent_validation :: proc(t: ^testing.T) {
 pool := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(Id)(pool), "drain")
 h: Hidden
 if !open_hidden(t, &h) {testing.expect(t, false); return}
 defer close_hidden(t, &h)
 testing.expect(t, publish(&h.bridge, 1, scene[:]))

 group := Element{id = 1, name = "g", width = 10, height = 10, role = .Group}
 button := Element{id = 2, name = "b", width = 10, height = 10, role = .Button}
 bad := [?][2]Element {
  {{id = 1, name = "g", width = 10, height = 10, role = .Group, parent = 1}, button}, // self
  {{id = 2, name = "b", width = 10, height = 10, role = .Button, parent = 1}, group}, // later
  {group, {id = 2, name = "b", width = 10, height = 10, role = .Button, parent = 9}}, // missing
  {button, {id = 3, name = "c", width = 10, height = 10, role = .Button, parent = 2}}, // not a group
  {group, {id = 2, name = "t", width = 10, height = 10, role = .Text, checked = true}},
  {group, {id = 2, name = "t", width = 10, height = 10, role = .Text, selected = true}},
  {button, {id = 1, name = "g", width = 10, height = 10, role = .Group, checked = true}},
  {button, {id = 1, name = "g", width = 10, height = 10, role = .Group, selected = true}},
 }
 for &pair, i in bad {
  testing.expectf(t, !publish(&h.bridge, 2, pair[:]), "case %d was published", i)
  testing.expect_value(t, ids_of(h.view), "[10, 15]")
  testing.expect_value(t, bridge_state(&h.bridge).generation, u64(1))
 }
 // A group later in the real scene: 13 follows 12.
 moved := scene
 moved[2].parent = 13
 testing.expect(t, !publish(&h.bridge, 2, moved[:]))
 moved = scene
 moved[5].parent = 10
 testing.expect(t, !publish(&h.bridge, 1, moved[:]), "a changed parent at the same generation was accepted")
 testing.expect(t, publish(&h.bridge, 1, scene[:]))

 names: [65][8]u8
 chain: [65]Element
 for &e, i in chain {
  e = {id = u64(i + 1), name = fmt.bprintf(names[i][:], "n%d", i), width = 10, height = 10, role = .Group, parent = u64(i)}
 }
 testing.expect(t, publish(&h.bridge, 2, chain[:64]))
 testing.expect_value(t, ids_of(h.view), "[1]")
 testing.expect_value(t, ids_of(item_of(&h, 63)), "[64]")
 testing.expect(t, !publish(&h.bridge, 3, chain[:]))
 testing.expect_value(t, bridge_state(&h.bridge).generation, u64(2))
}

@(test)
flat_publication_unchanged :: proc(t: ^testing.T) {
 pool := intrinsics.objc_send(rawptr, cast(Id)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(Id)(pool), "drain")
 h: Hidden
 if !open_hidden(t, &h) {testing.expect(t, false); return}
 defer close_hidden(t, &h)
 flat := [?]Element {
  {id = 3, name = "c", width = 10, height = 10, role = .Checkbox, checked = true},
  {id = 1, name = "m", y = 20, width = 10, height = 10, role = .Menu_Item, enabled = true},
  {id = 2, name = "b", y = 40, width = 10, height = 10, role = .Button, enabled = true},
 }
 testing.expect(t, publish(&h.bridge, 1, flat[:]))
 testing.expect_value(t, ids_of(h.view), "[3, 1, 2]")
 testing.expect_value(t, ids_of(h.view, "accessibilityChildrenInNavigationOrder"), "[3, 1, 2]")
 for id in ([3]u64{1, 2, 3}) {testing.expect(t, parent_of(item_of(&h, id)) == NSAccessibilityUnignoredAncestor(h.view))}
}
