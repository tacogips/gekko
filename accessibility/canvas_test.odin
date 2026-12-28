#+test
#+build darwin
package accessibility

import "base:intrinsics"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private) CANVAS_TEST_VIEW :: Canvas_Rect{10, 20, 100, 90}
@(private) Canvas_Test_Window :: struct {window, view: ^NS.Object, bridge: Bridge}

@(private)
canvas_test_open :: proc(t: ^testing.T, fixture: ^Canvas_Test_Window) -> bool {
	if !testing.expect(t, NSApplicationLoad()) {return false}
	intrinsics.objc_send(nil, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
	window_class := cast(^NS.Object)intrinsics.objc_find_class("NSWindow")
	obj := intrinsics.objc_send(^NS.Object, window_class, "alloc")
	window := intrinsics.objc_send(^NS.Object, obj, "initWithContentRect:styleMask:backing:defer:",
	                               NS.Rect{{100, 100}, {300, 300}}, uint(1), uint(2), bool(true))
	if !testing.expect(t, window != nil) {return false}
	intrinsics.objc_send(nil, window, "setReleasedWhenClosed:", bool(false))
	view := intrinsics.objc_send(^NS.Object, window, "contentView")
	if !testing.expect(t, attach_view(&fixture.bridge, rawptr(view))) {
		intrinsics.objc_send(nil, window, "release")
		return false
	}
	fixture.window, fixture.view = window, view
	return true
}

@(private)
canvas_test_close :: proc(fixture: ^Canvas_Test_Window) {
	detach(&fixture.bridge)
	intrinsics.objc_send(nil, fixture.window, "release")
}

@(private)
canvas_test_child :: proc(owner: ^NS.Object, index: uint) -> ^NS.Object {
	array := intrinsics.objc_send(^NS.Object, owner, "accessibilityChildren")
	if index >= intrinsics.objc_send(uint, array, "count") {return nil}
	return intrinsics.objc_send(^NS.Object, array, "objectAtIndex:", index)
}

@(private)
canvas_test_string :: proc(text: ^NS.Object) -> string {
	if text == nil {return ""}
	return string(intrinsics.objc_send(cstring, text, "UTF8String"))
}

@(test)
canvas_identity_and_moving_frames :: proc(t: ^testing.T) {
	pool := intrinsics.objc_send(^NS.Object, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	fixture: Canvas_Test_Window
	if !canvas_test_open(t, &fixture) {return}
	defer canvas_test_close(&fixture)
	c: Canvas
	if !testing.expect_value(t, canvas_attach(&c, &fixture.bridge, "Cards", CANVAS_TEST_VIEW, 4), Canvas_Error.None) {return}
	group := Canvas_Node{id = 1, name = "Stack", role = .Group, frame = {0, 0, 80, 70}}
	card := Canvas_Node{id = 2, parent = 1, name = "Card", value = "Draft", role = .Button,
	                    frame = {20, 30, 10, 8}, actions = {.Press, .Show_Menu}, selected = true}
	lower := card
	lower.id, lower.order = 3, -1
	for node in ([3]Canvas_Node{group, card, lower}) {testing.expect_value(t, canvas_put(&c, node), Canvas_Error.None)}
	testing.expect(t, canvas_commit(&c))
	s := canvas_state(&c)
	testing.expect(t, s.root == nil && s.objects[0] == nil && s.objects[1] == nil && s.objects[2] == nil)
	root := canvas_test_child(fixture.view, 0)
	if !testing.expect(t, root != nil && rawptr(root) == s.root) {return}
	parent := canvas_test_child(root, 0)
	if !testing.expect(t, parent != nil) {return}
	// The lower-ranked sibling is listed first and loses at an overlapping point.
	child := canvas_test_child(parent, 1)
	if !testing.expect(t, child != nil) {return}
	intrinsics.objc_send(nil, child, "retain")
	defer intrinsics.objc_send(nil, child, "release")
	testing.expect(t, intrinsics.objc_send(^NS.Object, child, "accessibilityParent") == parent)
	testing.expect_value(t, canvas_test_string(intrinsics.objc_send(^NS.Object, child, "accessibilityRole")), "AXButton")
	testing.expect_value(t, canvas_test_string(intrinsics.objc_send(^NS.Object, child, "accessibilityLabel")), "Card")
	testing.expect_value(t, canvas_test_string(intrinsics.objc_send(^NS.Object, child, "accessibilityValue")), "Draft")
	testing.expect(t, intrinsics.objc_send(bool, child, "isAccessibilitySelected"))
	first := intrinsics.objc_send(NS.Rect, child, "accessibilityFrame")
	testing.expect_value(t, first.size, NS.Size{10, 8})
	point := NS.Point{first.origin.x + 2, first.origin.y + 2}
	testing.expect(t, intrinsics.objc_send(^NS.Object, root, "accessibilityHitTest:", point) == child)

	card.frame.x += 5
	card.value = "Published"
	testing.expect_value(t, canvas_put(&c, card), Canvas_Error.None)
	testing.expect_value(t, canvas_set_view(&c, CANVAS_TEST_VIEW, {x = 1, scale = 1}), Canvas_Error.None)
	testing.expect(t, canvas_commit(&c, settled = false))
	testing.expect(t, canvas_test_child(parent, 1) == child)
	second := intrinsics.objc_send(NS.Rect, child, "accessibilityFrame")
	testing.expect_value(t, second.origin.x - first.origin.x, NS.Float(4))
	testing.expect_value(t, canvas_test_string(intrinsics.objc_send(^NS.Object, child, "accessibilityValue")), "Published")
	testing.expect(t, canvas_commit(&c))
	testing.expect(t, intrinsics.objc_send(bool, child, "isAccessibilitySelectorAllowed:", ObjC.sel_registerName("accessibilityPerformShowMenu")))
	testing.expect(t, intrinsics.objc_send(bool, child, "accessibilityPerformShowMenu"))
	event, ok := canvas_next_action(&c)
	testing.expect(t, ok && event == (Canvas_Event{2, .Show_Menu}))

	testing.expect_value(t, canvas_remove(&c, 2), Canvas_Error.None)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, child, "accessibilityFrame"), NS.Rect{})
	testing.expect(t, intrinsics.objc_send(^NS.Object, child, "accessibilityRole") == nil)
	testing.expect(t, !intrinsics.objc_send(bool, child, "accessibilityPerformPress"))
	testing.expect_value(t, canvas_put(&c, card), Canvas_Error.None)
	testing.expect(t, canvas_test_child(parent, 1) != child)
}

@(test)
canvas_reconciliation_and_bridge_detach :: proc(t: ^testing.T) {
	pool := intrinsics.objc_send(^NS.Object, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	fixture: Canvas_Test_Window
	if !canvas_test_open(t, &fixture) {return}
	defer canvas_test_close(&fixture)
	c: Canvas
	boxes := [1]Element{{id = 1, name = "Published", width = 8, height = 8, role = .Button, enabled = true}}
	testing.expect(t, publish(&fixture.bridge, 1, boxes[:]))
	if !testing.expect_value(t, canvas_attach(&c, &fixture.bridge, "Cards", CANVAS_TEST_VIEW, 4), Canvas_Error.None) {return}
	root := canvas_test_child(fixture.view, 1)
	if !testing.expect(t, root != nil && rawptr(root) == canvas_state(&c).root) {return}
	intrinsics.objc_send(nil, root, "retain")
	defer intrinsics.objc_send(nil, root, "release")
	array := intrinsics.objc_send(^NS.Object, fixture.view, "accessibilityChildren")
	intrinsics.objc_send(nil, fixture.view, "setAccessibilityChildren:", array)
	intrinsics.objc_send(nil, fixture.view, "setAccessibilityChildrenInNavigationOrder:", array)
	children := intrinsics.objc_send(^NS.Object, fixture.view, "accessibilityChildren")
	order := intrinsics.objc_send(^NS.Object, fixture.view, "accessibilityChildrenInNavigationOrder")
	for list in ([2]^NS.Object{children, order}) {
		testing.expect_value(t, intrinsics.objc_send(uint, list, "count"), uint(2))
		testing.expect(t, intrinsics.objc_send(^NS.Object, list, "objectAtIndex:", uint(0)) != root)
		testing.expect(t, intrinsics.objc_send(^NS.Object, list, "objectAtIndex:", uint(1)) == root)
	}
	testing.expect(t, invalidate(&fixture.bridge))
	testing.expect(t, canvas_test_child(fixture.view, 0) == root)
	testing.expect(t, detach(&fixture.bridge))
	testing.expect(t, !canvas_detach(&c))
	testing.expect(t, intrinsics.objc_send(^NS.Object, root, "accessibilityParent") == nil)
	testing.expect_value(t, intrinsics.objc_send(NS.Rect, root, "accessibilityFrame"), NS.Rect{})
}
