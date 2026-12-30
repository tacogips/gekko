#+build darwin
package accessibility

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import "nodes"

@(private) CANVAS_ROOT :: i32(-1)

@(private)
Canvas_Element_State :: struct {
	// lifetime: the canvas owns its stable address and clears this pointer on revocation.
	canvas: ^Canvas_State,
	// lifetime: each native object retains the attachment token through dealloc.
	attachment: rawptr,
	index: i32,
	serial: u64,
}

@(private)
canvas_element_state :: proc(object: rawptr) -> ^Canvas_Element_State {
	state: rawptr
	object_getInstanceVariable(object, "gekkoState", &state)
	return cast(^Canvas_Element_State)state
}

@(private)
canvas_live :: proc(object: rawptr) -> (s: ^Canvas_Element_State, node: Canvas_Node, live: bool) {
	if !NS.Thread.isMainThreadStatic() {return nil, {}, false}
	state := canvas_element_state(object)
	if state == nil || state.canvas == nil || state.canvas.self == nil {return nil, {}, false}
	if state.index == CANVAS_ROOT {return state, {role = .Group, name = state.canvas.name}, true}
	current, serial := nodes.get(&state.canvas.store, state.index)
	if serial == 0 || serial != state.serial {return nil, {}, false}
	return state, current, true
}

@(private)
canvas_revoke :: proc(owned: ^rawptr) {
	object := owned^
	if object == nil {return}
	state := canvas_element_state(object)
	state.canvas = nil
	owned^ = nil
	post_notification(object, "AXUIElementDestroyed")
	intrinsics.objc_send(nil, cast(^NS.Object)(object), "release")
}

@(private)
canvas_object :: proc(s: ^Canvas_State, index: i32) -> rawptr {
	// lifetime: all cache cells belong to s, protected by the view traversal.
	cell := &s.root
	serial: u64
	if index != CANVAS_ROOT {
		_, serial = nodes.get(&s.store, index)
		if serial == 0 {return nil}
		cell = &s.objects[index]
	}
	if cell^ != nil {return cell^}
	// Notifications can reenter a query while a host operation is active.
	if bridge_state(s.bridge).busy {return nil}
	cls := canvas_element_class()
	if cls == nil {return nil}
	state, err := new(Canvas_Element_State, runtime.heap_allocator())
	if err != nil || state == nil {return nil}
	object := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
	if object == nil {
		free(state, runtime.heap_allocator())
		return nil
	}
	state^ = {canvas = s, attachment = s.attachment, index = index, serial = serial}
	intrinsics.objc_send(nil, cast(^NS.Object)(state.attachment), "retain")
	if object_setInstanceVariable(object, "gekkoState", state) == nil {
		intrinsics.objc_send(nil, cast(^NS.Object)(state.attachment), "release")
		free(state, runtime.heap_allocator())
		intrinsics.objc_send(nil, cast(^NS.Object)(object), "release")
		return nil
	}
	cell^ = object
	return object
}

@(private)
canvas_ns_text :: proc(text: string) -> rawptr {
	if len(text) == 0 {return nil}
	obj := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "alloc")
	obj = intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "initWithBytes:length:encoding:", raw_data(text), uint(len(text)), uint(4))
	return intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "autorelease")
}

@(private)
canvas_role :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	_, node, live := canvas_live(self)
	if !live {return nil}
	switch node.role {
	case .Group: return ax_string("AXGroup")
	case .Button: return ax_string("AXButton")
	case .Text: return ax_string("AXStaticText")
	case .Image: return ax_string("AXImage")
	case .Link: return ax_string("AXLink")
	}
	return nil
}

@(private)
canvas_label :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	_, node, live := canvas_live(self)
	if !live || (node.role == .Text && node.value == "") {return nil}
	return canvas_ns_text(node.name)
}

@(private)
canvas_value :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	_, node, live := canvas_live(self)
	if !live {return nil}
	return canvas_ns_text(nodes.reading_value(node))
}

@(private)
canvas_enabled :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	_, node, live := canvas_live(self)
	return live && !node.disabled
}

@(private)
canvas_selected :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	_, node, live := canvas_live(self)
	return live && node.selected
}

@(private)
canvas_parent :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	state, node, live := canvas_live(self)
	if !live {return nil}
	s := state.canvas
	if state.index == CANVAS_ROOT {
		bs := bridge_state(s.bridge)
		view := cast(^View_State)bs.native
		view.traversals += 1
		defer view.traversals -= 1
		return NSAccessibilityUnignoredAncestor(bs.view)
	}
	if node.parent == 0 {return s.root}
	index, found := nodes.find(&s.store, node.parent)
	return s.objects[index] if found else nil
}

@(private)
canvas_screen_frame :: proc(s: ^Canvas_State, index: i32) -> NS.Rect {
	rect := nodes.viewport(&s.store) if index == CANVAS_ROOT else nodes.frame(&s.store, index)
	if rect.width == 0 {return {}}
	return view_rect_to_screen(bridge_state(s.bridge).view, rect.x, rect.y, rect.width, rect.height)
}

@(private)
canvas_frame :: proc "c" (self: rawptr, _: NS.SEL) -> NS.Rect {
	context = runtime.default_context()
	state, _, live := canvas_live(self)
	if !live {return {}}
	view := cast(^View_State)bridge_state(state.canvas.bridge).native
	view.traversals += 1
	defer view.traversals -= 1
	return canvas_screen_frame(state.canvas, state.index)
}

@(private)
canvas_children :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	state, node, live := canvas_live(self)
	result := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
	if !live || node.role != .Group || result == nil {return result}
	s := state.canvas
	view := cast(^View_State)bridge_state(s.bridge).native
	view.traversals += 1
	defer view.traversals -= 1
	indices: [nodes.MAX_CAPACITY]i32
	count := nodes.children(&s.store, node.id, indices[:])
	for index in indices[:count] {
		object := canvas_object(s, index)
		if object != nil {intrinsics.objc_send(nil, cast(^NS.Object)(result), "addObject:", object)}
	}
	return result
}

@(private)
canvas_contains :: proc(rect: NS.Rect, point: NS.Point) -> bool {
	return point.x >= rect.origin.x && point.x < rect.origin.x + rect.size.width &&
	       point.y >= rect.origin.y && point.y < rect.origin.y + rect.size.height
}

@(private)
canvas_hit_child :: proc(s: ^Canvas_State, parent: u64, point: NS.Point) -> rawptr {
	indices: [nodes.MAX_CAPACITY]i32
	count := nodes.children(&s.store, parent, indices[:])
	for i := count - 1; i >= 0; i -= 1 {
		index := indices[i]
		if !canvas_contains(canvas_screen_frame(s, index), point) {continue}
		object := canvas_object(s, index)
		if object == nil {continue}
		node, _ := nodes.get(&s.store, index)
		if node.role == .Group {
			if child := canvas_hit_child(s, node.id, point); child != nil {return child}
		}
		return object
	}
	return nil
}

@(private)
canvas_hit_test :: proc "c" (self: rawptr, _: NS.SEL, point: NS.Point) -> rawptr {
	context = runtime.default_context()
	state, node, live := canvas_live(self)
	if !live {return nil}
	s := state.canvas
	view := cast(^View_State)bridge_state(s.bridge).native
	view.traversals += 1
	defer view.traversals -= 1
	if !canvas_contains(canvas_screen_frame(s, state.index), point) {return nil}
	if node.role == .Group {
		if child := canvas_hit_child(s, node.id, point); child != nil {return child}
	}
	return self
}

@(private)
canvas_perform :: proc(self: rawptr, action: Canvas_Action) -> bool {
	state, _, live := canvas_live(self)
	if !live || state.index == CANVAS_ROOT {return false}
	s := state.canvas
	if !bridge_ready(s.bridge) || s.objects[state.index] != self ||
	   !nodes.submit_action(&s.store, state.index, action) {return false}
	wake_host(s.bridge)
	return true
}

@(private)
canvas_press_imp :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	return canvas_perform(self, .Press)
}

@(private)
canvas_menu_imp :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	return canvas_perform(self, .Show_Menu)
}

@(private)
canvas_selector_allowed :: proc "c" (self: rawptr, _: NS.SEL, selector: NS.SEL) -> bool {
	context = runtime.default_context()
	state, _, live := canvas_live(self)
	if !live {return false}
	press := ObjC.sel_registerName("accessibilityPerformPress")
	menu := ObjC.sel_registerName("accessibilityPerformShowMenu")
	if selector == press || selector == menu {
		action: Canvas_Action = .Press if selector == press else .Show_Menu
		store := &state.canvas.store // lifetime: the live canvas owns its store.
		return nodes.action_allowed(store, state.index, action) && nodes.frame(store, state.index).width > 0
	}
	sup := element_super(self)
	send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL, NS.SEL) -> bool)ObjC.objc_msgSendSuper
	return send(&sup, ObjC.sel_registerName("isAccessibilitySelectorAllowed:"), selector)
}

@(private)
canvas_dealloc :: proc "c" (self: rawptr, _: NS.SEL) {
	context = runtime.default_context()
	state := canvas_element_state(self)
	if state != nil {
		intrinsics.objc_send(nil, cast(^NS.Object)(state.attachment), "release")
		free(state, runtime.heap_allocator())
	}
	sup := element_super(self)
	send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, ObjC.sel_registerName("dealloc"))
}

@(private)
canvas_element_class :: proc() -> NS.Class {
	cls := ObjC.objc_getClass("GekkoCanvasElement")
	if cls != nil {return cls}
	base := intrinsics.objc_find_class("NSAccessibilityElement")
	if base == nil {return nil}
	cls = ObjC.objc_allocateClassPair(base, "GekkoCanvasElement", 0)
	if cls == nil {return nil}
	ok := class_addIvar(cls, "gekkoState", size_of(rawptr), 3, "^v")
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityRole"), auto_cast canvas_role, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityLabel"), auto_cast canvas_label, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityValue"), auto_cast canvas_value, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilityEnabled"), auto_cast canvas_enabled, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilitySelected"), auto_cast canvas_selected, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityParent"), auto_cast canvas_parent, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityFrame"), auto_cast canvas_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"), auto_cast canvas_children, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildrenInNavigationOrder"), auto_cast canvas_children, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityHitTest:"), auto_cast canvas_hit_test, "@@:{CGPoint=dd}")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityPerformPress"), auto_cast canvas_press_imp, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityPerformShowMenu"), auto_cast canvas_menu_imp, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilitySelectorAllowed:"), auto_cast canvas_selector_allowed, "B@::")) && ok
	ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("dealloc"), auto_cast canvas_dealloc, "v@:")) && ok
	if !ok {ObjC.objc_disposeClassPair(cls); return nil}
	ObjC.objc_registerClassPair(cls)
	return cls
}
