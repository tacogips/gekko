#+build darwin
package accessibility

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import view_objc "system:objc"
foreign import view_appkit "system:AppKit.framework"
@(private, default_calling_convention = "c")
foreign view_appkit {
 NSAccessibilityPostNotification :: proc(element, notification: rawptr) ---
 NSAccessibilityPostNotificationWithUserInfo :: proc(element, notification, info: rawptr) ---
}
AX_TEST_POSTS :: #config(AX_TEST_POSTS, false)
when AX_TEST_POSTS {
 test_post_observer: proc(target: rawptr, name: cstring, info: rawptr)
}
@(private) post_notification :: proc(target: rawptr, name: cstring, info: rawptr = nil) {
 when AX_TEST_POSTS {
  if test_post_observer != nil {test_post_observer(target, name, info)}
 }
 notification := ax_string(name)
 if info != nil {NSAccessibilityPostNotificationWithUserInfo(target, notification, info)} else {NSAccessibilityPostNotification(target, notification)}
}
@(private) ax_string :: proc(value: cstring) -> rawptr {
 return intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", value)
}
@(private) layout_changed :: proc(parent: rawptr, s: ^View_State) {
 if parent == nil {return}
 if s != nil && s.count > 0 {
  children := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
  for i in 0..<s.count {intrinsics.objc_send(rawptr, cast(^NS.Object)(children), "addObject:", s.items[i])}
  info := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSDictionary")), "dictionaryWithObject:forKey:", children, ax_string("AXUIElements"))
  post_notification(parent, "AXLayoutChanged", info)
 } else {post_notification(parent, "AXLayoutChanged")}
}
@(private, default_calling_convention = "c")
foreign view_objc {
 object_getClass :: proc(object: rawptr) -> NS.Class ---
 object_setClass :: proc(object: rawptr, cls: NS.Class) -> NS.Class ---
 objc_getAssociatedObject :: proc(object, key: rawptr) -> rawptr ---
 objc_setAssociatedObject :: proc(object, key, value: rawptr, policy: uint) ---
}

@(private) view_key: u8
@(private) view_class_serial: u64
@(private) View_State :: struct {
 bridge: ^Bridge,
 attachment: rawptr,
 original, subclass: NS.Class,
 items: [MAX_ELEMENTS]rawptr,
 count: int,
 reading_children, reading_navigation: bool,
 implicit_children: bool,
 traversals: int,
}
@(private) view_state :: proc(view: rawptr) -> ^View_State {
 return cast(^View_State)objc_getAssociatedObject(view, &view_key)
}
@(private) inherited_get :: proc(view: rawptr, selector: cstring) -> rawptr {
 s := view_state(view)
 if s == nil {return nil}
 sup := ObjC.objc_super{receiver = cast(ObjC.id)view, super_class = s.original}
 send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL) -> rawptr)ObjC.objc_msgSendSuper
 return send(&sup, ObjC.sel_registerName(selector))
}
@(private) inherited_set :: proc(view: rawptr, selector: cstring, value: rawptr) {
 s := view_state(view)
 if s == nil {return}
 sup := ObjC.objc_super{receiver = cast(ObjC.id)view, super_class = s.original}
 send := cast(proc "c" (^ObjC.objc_super, ObjC.SEL, rawptr))ObjC.objc_msgSendSuper
 send(&sup, ObjC.sel_registerName(selector), value)
}
@(private) foreign_list :: proc(array: rawptr, attachment: rawptr) -> rawptr {
 if array == nil {return nil}
 result := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
 count := intrinsics.objc_send(uint, cast(^NS.Object)(array), "count")
 cls := element_class()
 canvas_cls := ObjC.objc_getClass("GekkoCanvasElement")
 for i in 0..<count {
  item := intrinsics.objc_send(rawptr, cast(^NS.Object)(array), "objectAtIndex:", i)
  owned := false
  if intrinsics.objc_send(bool, cast(^NS.Object)(item), "isKindOfClass:", cls) {
   state := element_state(item)
   owned = state != nil && state.attachment == attachment
  }
  if !owned && canvas_cls != nil && intrinsics.objc_send(bool, cast(^NS.Object)(item), "isKindOfClass:", canvas_cls) {
   state := canvas_element_state(item)
   owned = state != nil && state.attachment == attachment
  }
  if !owned {intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "addObject:", item)}
 }
 return result
}
@(private) current_foreign_children :: proc(view: rawptr, s: ^View_State) -> rawptr {
 result := foreign_list(inherited_get(view, "accessibilityChildren"), s.attachment)
 if result == nil {result = intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")}
 if s.implicit_children {
  subviews := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "subviews")
  candidates := subviews
  count := intrinsics.objc_send(uint, cast(^NS.Object)(candidates), "count")
  for i in 0..<count {
   child := intrinsics.objc_send(rawptr, cast(^NS.Object)(candidates), "objectAtIndex:", i)
   if !intrinsics.objc_send(bool, cast(^NS.Object)(subviews), "containsObject:", child) {continue}
   if !intrinsics.objc_send(bool, cast(^NS.Object)(result), "containsObject:", child) {intrinsics.objc_send(nil, cast(^NS.Object)(result), "addObject:", child)}
  }
 }
 // Implicit AppKit children can include the view or an ancestor. AppKit
 // expands ignored children recursively before a caller can detect cycles.
 ancestor := view
 for ancestor != nil {
  intrinsics.objc_send(nil, cast(^NS.Object)(result), "removeObjectIdenticalTo:", ancestor)
  ancestor = intrinsics.objc_send(rawptr, cast(^NS.Object)(ancestor), "superview")
 }
 window := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "window")
 if window != nil {intrinsics.objc_send(nil, cast(^NS.Object)(result), "removeObjectIdenticalTo:", window)}
 return result
}
@(private) view_children :: proc "c" (view: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := view_state(view)
 if s == nil || s.reading_children {return nil}
 s.reading_children = true
 s.traversals += 1
 defer {s.reading_children = false; s.traversals -= 1}
 result := current_foreign_children(view, s)
 for i in 0..<s.count {
  if top_level(s.items[i]) {intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "addObject:", s.items[i])}
 }
 append_canvas_roots(s.bridge, result)
 return result
}
// The view lists only elements without a parent; groups list the others.
@(private) top_level :: proc(item: rawptr) -> bool {
 state := element_state(item)
 return state == nil || state.box.parent == 0
}
@(private) view_navigation :: proc "c" (view: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 s := view_state(view)
 if s == nil || s.reading_navigation {return nil}
 s.reading_navigation = true
 s.traversals += 1
 defer {s.reading_navigation = false; s.traversals -= 1}
 children := current_foreign_children(view, s)
 order := foreign_list(inherited_get(view, "accessibilityChildrenInNavigationOrder"), s.attachment)
 if order == nil {order = children}
 result := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
 for list in ([2]rawptr{order, children}) {
  if list == nil {continue}
  count := intrinsics.objc_send(uint, cast(^NS.Object)(list), "count")
  for i in 0..<count {
   item := intrinsics.objc_send(rawptr, cast(^NS.Object)(list), "objectAtIndex:", i)
   if list == order && children != nil && !intrinsics.objc_send(bool, cast(^NS.Object)(children), "containsObject:", item) {continue}
   if !intrinsics.objc_send(bool, cast(^NS.Object)(result), "containsObject:", item) {intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "addObject:", item)}
  }
 }
 if s != nil {for i in 0..<s.count {
  if top_level(s.items[i]) {intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "addObject:", s.items[i])}
 }}
 append_canvas_roots(s.bridge, result)
 return result
}
@(private) view_set_children :: proc "c" (view: rawptr, _: NS.SEL, value: rawptr) {
 context = runtime.default_context()
 s := view_state(view)
 if s == nil {return}
 s.traversals += 1
 defer s.traversals -= 1
 s.implicit_children = value == nil
 inherited_set(view, "setAccessibilityChildren:", foreign_list(value, s.attachment))
}
@(private) view_set_navigation :: proc "c" (view: rawptr, _: NS.SEL, value: rawptr) {
 context = runtime.default_context()
 s := view_state(view)
 if s == nil {return}
 s.traversals += 1
 defer s.traversals -= 1
 inherited_set(view, "setAccessibilityChildrenInNavigationOrder:", foreign_list(value, s.attachment))
}

@(private) native_attach :: proc(b: ^Bridge, view: rawptr) -> bool {
 if view_state(view) != nil {return false}
 s := new(View_State, runtime.heap_allocator())
 if s == nil {return false}
 s.bridge = b
 // Reserve before calling native getters, which may reenter attachment.
 objc_setAssociatedObject(view, &view_key, s, 0)
 installed := false
 defer {if !installed {objc_setAssociatedObject(view, &view_key, nil, 0)}}
 s.original = object_getClass(view)
 view_class_serial += 1
 s.attachment = intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSObject")), "new")
 if s.attachment == nil {free(s, runtime.heap_allocator()); return false}
 // objc_send has a fixed signature and cannot call NSString's variadic
 // formatter correctly on arm64. The serial is process-local and unique.
 name: [64]u8
 _ = fmt.bprintf(name[:len(name)-1], "GekkoView_%d", view_class_serial)
 s.subclass = ObjC.objc_allocateClassPair(s.original, cast(cstring)&name[0], 0)
 if s.subclass == nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(s.attachment), "release"); free(s, runtime.heap_allocator()); return false}
 ok := bool(ObjC.class_addMethod(s.subclass, ObjC.sel_registerName("accessibilityChildren"), auto_cast view_children, "@@:"))
 ok = bool(ObjC.class_addMethod(s.subclass, ObjC.sel_registerName("accessibilityChildrenInNavigationOrder"), auto_cast view_navigation, "@@:")) && ok
 ok = bool(ObjC.class_addMethod(s.subclass, ObjC.sel_registerName("setAccessibilityChildren:"), auto_cast view_set_children, "v@:@")) && ok
 ok = bool(ObjC.class_addMethod(s.subclass, ObjC.sel_registerName("setAccessibilityChildrenInNavigationOrder:"), auto_cast view_set_navigation, "v@:@")) && ok
 // The IME adapter checks conformance on the view's exact runtime class.
 if protocol := ObjC.objc_getProtocol("NSTextInputClient"); protocol != nil {
  for cls := s.original; cls != nil; cls = ObjC.class_getSuperclass(cls) {
   if ObjC.class_conformsToProtocol(cls, protocol) {
    ok = ObjC.class_addProtocol(s.subclass, protocol) && ok
    break
   }
  }
 }
 if !ok {ObjC.objc_disposeClassPair(s.subclass); intrinsics.objc_send(rawptr, cast(^NS.Object)(s.attachment), "release"); free(s, runtime.heap_allocator()); return false}
 ObjC.objc_registerClassPair(s.subclass)
 object_setClass(view, s.subclass)
 installed = true
 bridge_state(b).native = s
 return true
}
@(private) native_invalidate :: proc(b: ^Bridge) {
 s := cast(^View_State)bridge_state(b).native
 if s == nil {return}
 for i in 0..<s.count {
  element_revoke(element_state(s.items[i]))
  intrinsics.objc_send(rawptr, cast(^NS.Object)(s.items[i]), "release")
  s.items[i] = nil
 }
 s.count = 0
}
@(private) native_publish :: proc(b: ^Bridge, generation: u64, boxes: []Checkbox) -> bool {
 s := cast(^View_State)bridge_state(b).native
 if s == nil {return false}
 items: [MAX_ELEMENTS]rawptr
 for box, i in boxes {
  items[i] = element_create(b, bridge_state(b).view, generation, box)
  if items[i] == nil {
   for j in 0..<i {element_revoke(element_state(items[j])); intrinsics.objc_send(rawptr, cast(^NS.Object)(items[j]), "release")}
   return false
  }
 }
 old_count := s.count
 native_invalidate(b)
 s.items = items
 s.count = len(boxes)
 if old_count > 0 || s.count > 0 {layout_changed(NSAccessibilityUnignoredAncestor(bridge_state(b).view), s)}
 for box, i in boxes {
  if !box.selected {continue}
  was := false
  for old in bridge_state(b).boxes[:bridge_state(b).count] {if old.id == box.id {was = old.selected}}
  if was {continue}
  #partial switch box.role {
  case .Menu_Item: post_notification(items[i], "AXMenuItemSelected")
  case .Button:
   parent := NSAccessibilityUnignoredAncestor(bridge_state(b).view)
   if box.parent != 0 {parent = element_group(element_state(items[i]))}
   if parent != nil {post_notification(parent, "AXSelectedChildrenChanged")}
  }
 }
 for box, i in boxes {
  for old in bridge_state(b).boxes[:bridge_state(b).count] {
   if old.id == box.id && box.role == .Checkbox && old.checked != box.checked {post_notification(items[i], "AXValueChanged"); break}
  }
 }
 return true
}
@(private) native_detach :: proc(b: ^Bridge) {
 s := cast(^View_State)bridge_state(b).native
 if s == nil {return}
 populated := s.count > 0
 parent := NSAccessibilityUnignoredAncestor(bridge_state(b).view)
 if populated && parent != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(parent), "retain")}
 native_invalidate(b)
 object_setClass(bridge_state(b).view, s.original)
 objc_setAssociatedObject(bridge_state(b).view, &view_key, nil, 0)
 // This private subclass has no instances once the view's class is restored.
 // Release it on every detach so repeated attachments do not leak classes.
 ObjC.objc_disposeClassPair(s.subclass)
 if populated && parent != nil {layout_changed(parent, nil); intrinsics.objc_send(rawptr, cast(^NS.Object)(parent), "release")}
 intrinsics.objc_send(rawptr, cast(^NS.Object)(s.attachment), "release")
 free(s, runtime.heap_allocator())
 bridge_state(b).native = nil
}
