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

// The native owner must compare the actual object identity against its current
// children before passing current=true. Logical checkbox IDs are not identities.
@(private)
element_press :: proc(s: ^Element_State, receiver: rawptr, current: bool) -> bool {
 if s == nil || s.bridge == nil || !NS.Thread.isMainThreadStatic() {return false}
 b := s.bridge
 return submit_press(&bridge_state(b).queue, bridge_state(b).owner == rawptr(b) && !bridge_state(b).busy,
                     current && receiver == s.identity, s.box.enabled, s.box.id, s.generation, bridge_state(b).generation)
}

// Convert the top-left-origin model rectangle using the current bounds on every
// query; a view can change both its bounds and its window after publication.
@(private)
element_frame :: proc(s: ^Element_State) -> NS.Rect {
 if s == nil || s.bridge == nil || s.view == nil {return {}}
 view := s.view
 window := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "window")
 if window == nil {return {}}
 bounds := intrinsics.objc_send(NS.Rect, cast(^NS.Object)(view), "bounds")
 y := NS.Float(s.box.y)
 h := NS.Float(s.box.height)
 if !intrinsics.objc_send(bool, cast(^NS.Object)(view), "isFlipped") {y = bounds.size.height - y - h}
 rect := NS.Rect{{bounds.origin.x + NS.Float(s.box.x), bounds.origin.y + y}, {NS.Float(s.box.width), h}}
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
  }
 }
 return intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", name)
}
@(private)
element_label :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
 if s == nil {return nil}
 return s.label
}
@(private)
element_value :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := element_state(self)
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
 return NSAccessibilityUnignoredAncestor(s.view)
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
