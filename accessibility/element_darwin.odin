#+build darwin
package accessibility

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import "core:fmt"

// Element_State belongs to the native element, not to the bridge. The owner
// revokes it before releasing its reference to the element.
@(private)
Element_State :: struct {
 bridge: ^Bridge,
 attachment: rawptr,
 view: rawptr,
 identity: rawptr,
 label: rawptr,
 generation: u64,
 box: Checkbox,
}

@(private)
element_revoke :: proc(s: ^Element_State) {
 if s == nil {return}
 s.bridge = nil
 s.view = nil
}

@(private)
pressable :: proc(role: Role) -> bool {
 return role == .Checkbox || role == .Menu_Item || role == .Button
}

// The native owner must compare the actual object identity against its current
// children before passing current=true. Logical checkbox IDs are not identities.
@(private)
element_press :: proc(s: ^Element_State, receiver: rawptr, current: bool) -> bool {
 if s == nil || s.bridge == nil || !NS.Thread.isMainThreadStatic() {return false}
 b := s.bridge
 accepted := submit_press(&bridge_state(b).queue, bridge_state(b).owner == rawptr(b) && !bridge_state(b).busy,
                     current && receiver == s.identity, s.box.enabled && pressable(s.box.role), s.box.id, s.generation, bridge_state(b).generation)
 if accepted {wake_host(b)}
 return accepted
}

// Convert the top-left-origin model rectangle using the current bounds on every
// query; a view can change both its bounds and its window after publication.
@(private)
element_frame :: proc(s: ^Element_State) -> NS.Rect {
 if s == nil || s.bridge == nil || s.view == nil {return {}}
 return view_rect_to_screen(s.view, s.box.x, s.box.y, s.box.width, s.box.height)
}

@(private)
view_rect_to_screen :: proc(view: rawptr, x, top, width, height: f64) -> NS.Rect {
 window := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "window")
 if window == nil {return {}}
 bounds := intrinsics.objc_send(NS.Rect, cast(^NS.Object)(view), "bounds")
 y := NS.Float(top)
 h := NS.Float(height)
 if !intrinsics.objc_send(bool, cast(^NS.Object)(view), "isFlipped") {y = bounds.size.height - y - h}
 rect := NS.Rect{{bounds.origin.x + NS.Float(x), bounds.origin.y + y}, {NS.Float(width), h}}
 rect = intrinsics.objc_send(NS.Rect, cast(^NS.Object)(view), "convertRect:toView:", rect, rawptr(nil))
 return intrinsics.objc_send(NS.Rect, cast(^NS.Object)(window), "convertRectToScreen:", rect)
}

// Each Objective-C object owns its state until deallocation, even after revoke.
import "base:runtime"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import element_objc "system:objc"
foreign import element_appkit "system:AppKit.framework"
@(private, default_calling_convention = "c")
foreign element_objc {
 class_addIvar :: proc(cls: NS.Class, name: cstring, size: uint, alignment: u8, types: cstring) -> bool ---
 object_getInstanceVariable :: proc(obj: rawptr, name: cstring, value: ^rawptr) -> rawptr ---
 object_setInstanceVariable :: proc(obj: rawptr, name: cstring, value: rawptr) -> rawptr ---
}
@(private, default_calling_convention = "c")
foreign element_appkit {
 NSAccessibilityUnignoredAncestor :: proc(object: rawptr) -> rawptr ---
}

@(private)
element_state :: proc(self: rawptr) -> ^Element_State {
 p: rawptr
 object_getInstanceVariable(self, "gekkoState", &p)
 return cast(^Element_State)p
}

@(private)
element_role :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 name: cstring = "AXCheckBox"
 if s != nil {
  switch s.box.role {
  case .Checkbox:
  case .Menu_Item: name = "AXMenuItem"
  case .Button: name = "AXButton"
  case .Group: name = "AXGroup"
  case .Text: name = "AXStaticText"
  }
 }
 return intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", name)
}
@(private)
element_label :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s == nil || s.box.role == .Text {return nil} // static text is read from its value
 return s.label
}
@(private)
element_value :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s != nil && s.box.role == .Text {return s.label}
 if s == nil || s.box.role != .Checkbox {return nil}
 return intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSNumber")), "numberWithInt:", i32(s.box.checked))
}
@(private)
element_enabled :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
 context = runtime.default_context()
 s := element_state(self)
 return s != nil && s.bridge != nil && s.box.enabled
}
@(private)
element_selected :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
 context = runtime.default_context()
 s := element_state(self)
 return s != nil && s.bridge != nil && s.box.selected
}
@(private)
element_parent :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s == nil || s.bridge == nil || s.view == nil {return nil}
 if s.box.parent != 0 {return element_group(s)}
 return NSAccessibilityUnignoredAncestor(s.view)
}

// The group of a child is looked up in the current publication on each query, so
// no element keeps a reference to another and there is no retain cycle.
@(private)
element_group :: proc(s: ^Element_State) -> rawptr {
 v := view_state(s.view)
 if v == nil {return nil}
 for i in 0..<v.count {
  other := element_state(v.items[i])
  if other != nil && other.bridge != nil && other.box.role == .Group && other.box.id == s.box.parent {return v.items[i]}
 }
 return nil
}

// A group's elements in publication order. Never nil; empty after withdrawal.
@(private)
element_group_children :: proc(s: ^Element_State) -> rawptr {
 result := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
 if s.bridge == nil || s.view == nil || s.box.id == 0 {return result}
 v := view_state(s.view)
 if v == nil {return result}
 for i in 0..<v.count {
  other := element_state(v.items[i])
  if other != nil && other.box.parent == s.box.id {intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "addObject:", v.items[i])}
 }
 return result
}

@(private)
element_super :: proc "c" (self: rawptr) -> ObjC.objc_super {
 context = runtime.default_context()
 return {receiver = cast(ObjC.id)self, super_class = intrinsics.objc_find_class("NSAccessibilityElement")}
}
@(private)
element_children :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s != nil && s.box.role == .Group {return element_group_children(s)}
 sup := element_super(self)
 send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL) -> rawptr)ObjC.objc_msgSendSuper
 return send(&sup, ObjC.sel_registerName("accessibilityChildren"))
}
// NSAccessibilityElement does not search its children, which would hide the
// elements of a group from the pointer. The point is in screen coordinates.
@(private)
element_hit_test :: proc "c" (self: rawptr, _: NS.SEL, point: NS.Point) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s == nil || s.box.role != .Group {
  sup := element_super(self)
  send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL, NS.Point) -> rawptr)ObjC.objc_msgSendSuper
  return send(&sup, ObjC.sel_registerName("accessibilityHitTest:"), point)
 }
 children := element_group_children(s)
 count := intrinsics.objc_send(uint, cast(^NS.Object)(children), "count")
 for i := int(count) - 1; i >= 0; i -= 1 {
  child := intrinsics.objc_send(rawptr, cast(^NS.Object)(children), "objectAtIndex:", uint(i))
  frame := element_frame(element_state(child))
  if point.x >= frame.origin.x && point.x < frame.origin.x + frame.size.width &&
     point.y >= frame.origin.y && point.y < frame.origin.y + frame.size.height {
   return element_hit_test(child, nil, point)
  }
 }
 return self
}
@(private)
element_selector_allowed :: proc "c" (self: rawptr, _: NS.SEL, selector: NS.SEL) -> bool {
 context = runtime.default_context()
 s := element_state(self)
 if s != nil && !pressable(s.box.role) && selector == ObjC.sel_registerName("accessibilityPerformPress") {return false}
 sup := element_super(self)
 send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL, NS.SEL) -> bool)ObjC.objc_msgSendSuper
 return send(&sup, ObjC.sel_registerName("isAccessibilitySelectorAllowed:"), selector)
}
@(private)
element_frame_imp :: proc "c" (self: rawptr, _: NS.SEL) -> NS.Rect {
 context = runtime.default_context()
 return element_frame(element_state(self))
}
@(private)
element_press_imp :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
 context = runtime.default_context()
 return element_press(element_state(self), self, true)
}
@(private)
element_dealloc :: proc "c" (self: rawptr, _: NS.SEL) {
 context = runtime.default_context()
 s := element_state(self)
 if s != nil {
  if s.attachment != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(s.attachment), "release")}
  if s.label != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(s.label), "release")}
  free(s, runtime.heap_allocator())
 }
 sup := ObjC.objc_super{receiver = cast(ObjC.id)self, super_class = intrinsics.objc_find_class("NSAccessibilityElement")}
 send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL))ObjC.objc_msgSendSuper
 send(&sup, ObjC.sel_registerName("dealloc"))
}

@(private)
element_class :: proc() -> NS.Class {
 // This class is registered at runtime, so a cached lookup can retain the
 // initial miss when a later publication creates another element.
 cls := ObjC.objc_getClass("GekkoAccessibilityElement")
 if cls != nil {return cls}
 base := intrinsics.objc_find_class("NSAccessibilityElement")
 if base == nil {return nil}
 cls = ObjC.objc_allocateClassPair(base, "GekkoAccessibilityElement", 0)
 if cls == nil {return nil}
 ok := class_addIvar(cls, "gekkoState", size_of(rawptr), 3, "^v")
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityRole"), auto_cast element_role, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityLabel"), auto_cast element_label, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityValue"), auto_cast element_value, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilityEnabled"), auto_cast element_enabled, "B@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilitySelected"), auto_cast element_selected, "B@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityParent"), auto_cast element_parent, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityFrame"), auto_cast element_frame_imp, "{CGRect={CGPoint=dd}{CGSize=dd}}@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityPerformPress"), auto_cast element_press_imp, "B@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"), auto_cast element_children, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityHitTest:"), auto_cast element_hit_test, "@@:{CGPoint=dd}")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilitySelectorAllowed:"), auto_cast element_selector_allowed, "B@::")) && ok
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("dealloc"), auto_cast element_dealloc, "v@:")) && ok
 if !ok {ObjC.objc_disposeClassPair(cls); return nil}
 ObjC.objc_registerClassPair(cls)
 return cls
}

// Returns a retained object. The caller revokes its state before releasing it.
@(private)
element_create :: proc(b: ^Bridge, view: rawptr, generation: u64, box: Checkbox) -> rawptr {
 cls := element_class()
 if cls == nil {if AX_TEST_POSTS {fmt.eprintln("panel: element class unavailable")}; return nil}
 s := new(Element_State, runtime.heap_allocator())
 if s == nil {return nil}
 s.bridge, s.view, s.generation, s.box = b, view, generation, box
 s.box.name = ""
 str := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "alloc")
 s.label = intrinsics.objc_send(rawptr, cast(^NS.Object)(str), "initWithBytes:length:encoding:", raw_data(box.name), len(box.name), uint(4))
 if s.label == nil {if AX_TEST_POSTS {fmt.eprintln("panel: element label creation failed")}; free(s, runtime.heap_allocator()); return nil}
 obj := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "alloc")
 obj = intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "init")
 if obj == nil {if AX_TEST_POSTS {fmt.eprintln("panel: element initialization failed")}; intrinsics.objc_send(rawptr, cast(^NS.Object)(s.label), "release"); free(s, runtime.heap_allocator()); return nil}
 s.attachment = intrinsics.objc_send(rawptr, cast(^NS.Object)(view_state(view).attachment), "retain")
 s.identity = obj
 object_setInstanceVariable(obj, "gekkoState", s)
 return obj
}
