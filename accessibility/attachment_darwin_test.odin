#+test
#+build darwin
package accessibility

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import "core:testing"

// The test runner can dead-strip AppKit when its classes are referenced only
// by name. A direct framework reference loads the classes before lookup.
foreign import attachment_appkit "system:AppKit.framework"
@(default_calling_convention = "c")
foreign attachment_appkit {
 NSApplicationLoad :: proc() -> bool ---
}

@(test)
attachment_filter_keeps_other_bridge :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 cls := intrinsics.objc_find_class("NSView")
 testing.expect(t, cls != nil)
 if cls == nil {return}
 v1 := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 v2 := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 testing.expect(t, v1 != nil && v2 != nil)
 if v1 == nil || v2 == nil {
  if v1 != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(v1), "release")}
  if v2 != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(v2), "release")}
  return
 }
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(v1), "release")
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(v2), "release")
 a, b: Bridge
 bridge_state(&a).view, bridge_state(&b).view = v1, v2
 ok1 := native_attach(&a, v1)
 ok2 := native_attach(&b, v2)
 testing.expect(t, ok1 && ok2)
 if !ok1 || !ok2 {
  if ok1 {native_detach(&a)}
  if ok2 {native_detach(&b)}
  return
 }
 defer native_detach(&a)
 defer native_detach(&b)
 old := element_create(&a, v1, 1, {name = "old"})
 other := element_create(&b, v2, 1, {name = "other"})
 testing.expect(t, old != nil && other != nil)
 if old == nil || other == nil {
  if old != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(old), "release")}
  if other != nil {intrinsics.objc_send(rawptr, cast(^NS.Object)(other), "release")}
  return
 }
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(old), "release")
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(other), "release")
 element_revoke(element_state(old))
 list := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSMutableArray")), "array")
 intrinsics.objc_send(rawptr, cast(^NS.Object)(list), "addObject:", old)
 intrinsics.objc_send(rawptr, cast(^NS.Object)(list), "addObject:", other)
 filtered := foreign_list(list, view_state(v1).attachment)
 testing.expect_value(t, intrinsics.objc_send(uint, cast(^NS.Object)(filtered), "count"), uint(1))
 testing.expect(t, intrinsics.objc_send(rawptr, cast(^NS.Object)(filtered), "objectAtIndex:", uint(0)) == other)
}

// The inherited getters execute while the adapter subclass is on the stack.
@(private) traversal_test_bridge: ^Bridge
@(private) traversal_test_attempts: int
@(private) traversal_test_detached: bool
@(private) traversal_test_get :: proc "c" (view: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 traversal_test_attempts += 1
 if detach(traversal_test_bridge) {traversal_test_detached = true}
 return nil
}

@(test)
traversal_rejects_reentrant_detach :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 base := intrinsics.objc_find_class("NSView")
 cls := ObjC.objc_allocateClassPair(base, "GekkoTraversalDetachTest", 0)
 testing.expect(t, cls != nil)
 if cls == nil {return}
 ok := bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"), auto_cast traversal_test_get, "@@:"))
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildrenInNavigationOrder"), auto_cast traversal_test_get, "@@:")) && ok
 if !ok {ObjC.objc_disposeClassPair(cls); testing.expect(t, false); return}
 ObjC.objc_registerClassPair(cls)
 view := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 if view == nil {ObjC.objc_disposeClassPair(cls); testing.expect(t, false); return}
 defer {intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "release"); ObjC.objc_disposeClassPair(cls)}
 b: Bridge
 bridge_state(&b).view = view
 bridge_state(&b).owner = rawptr(&b)
 testing.expect(t, native_attach(&b, view))
 if bridge_state(&b).native == nil {return}
 traversal_test_bridge = &b
 traversal_test_attempts = 0
 traversal_test_detached = false
 defer traversal_test_bridge = nil
 intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildren")
 intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 testing.expect_value(t, traversal_test_attempts, 3)
 testing.expect(t, !traversal_test_detached && view_state(view) != nil)
 testing.expect(t, detach(&b))
 testing.expect(t, view_state(view) == nil)
 testing.expect(t, !detach(&b))
}

@(private) reconciliation_children: rawptr
@(private) reconciliation_order: rawptr
@(private) reconciliation_get_children :: proc "c" (_: rawptr, _: NS.SEL) -> rawptr {return reconciliation_children}
@(private) reconciliation_get_order :: proc "c" (_: rawptr, _: NS.SEL) -> rawptr {return reconciliation_order}

@(test)
navigation_uses_current_foreign_children :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoReconciliationTest", 0)
 testing.expect(t, cls != nil)
 if cls == nil {return}
 ok := bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"), auto_cast reconciliation_get_children, "@@:"))
 ok = bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildrenInNavigationOrder"), auto_cast reconciliation_get_order, "@@:")) && ok
 if !ok {ObjC.objc_disposeClassPair(cls); testing.expect(t, false); return}
 ObjC.objc_registerClassPair(cls)
 view := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 parent := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 first := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 second := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 defer {intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "release"); intrinsics.objc_send(rawptr, cast(^NS.Object)(parent), "release"); intrinsics.objc_send(rawptr, cast(^NS.Object)(first), "release"); intrinsics.objc_send(rawptr, cast(^NS.Object)(second), "release"); ObjC.objc_disposeClassPair(cls)}
 pool := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(^NS.Object)(pool), "drain")
 intrinsics.objc_send(nil, cast(^NS.Object)(parent), "addSubview:", view)
 b: Bridge
 bridge_state(&b).view = view
 testing.expect(t, native_attach(&b, view))
 if bridge_state(&b).native == nil {return}
 defer native_detach(&b)
 defer {reconciliation_children = nil; reconciliation_order = nil}
 array_class := intrinsics.objc_find_class("NSMutableArray")
 children := intrinsics.objc_send(rawptr, cast(^NS.Object)(array_class), "array")
 order := intrinsics.objc_send(rawptr, cast(^NS.Object)(array_class), "array")
 for item in ([4]rawptr{first, second, view, parent}) {intrinsics.objc_send(nil, cast(^NS.Object)(children), "addObject:", item)}
 for item in ([4]rawptr{parent, second, view, first}) {intrinsics.objc_send(nil, cast(^NS.Object)(order), "addObject:", item)}
 reconciliation_children = children
 reconciliation_order = order
 result := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 testing.expect_value(t, intrinsics.objc_send(uint, cast(^NS.Object)(result), "count"), uint(2))
 testing.expect(t, intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "objectAtIndex:", uint(0)) == second)
 reconciliation_order = nil
 result = intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 testing.expect_value(t, intrinsics.objc_send(uint, cast(^NS.Object)(result), "count"), uint(2))
 testing.expect(t, intrinsics.objc_send(rawptr, cast(^NS.Object)(result), "objectAtIndex:", uint(0)) == first)
 reconciliation_order = order
 reconciliation_children = nil
 result = intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 testing.expect_value(t, intrinsics.objc_send(uint, cast(^NS.Object)(result), "count"), uint(0))
 reconciliation_children = intrinsics.objc_send(rawptr, cast(^NS.Object)(array_class), "array")
 result = intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 testing.expect_value(t, intrinsics.objc_send(uint, cast(^NS.Object)(result), "count"), uint(0))
}

@(private) setter_probe :: proc "c" (_: rawptr, _: NS.SEL, _: NS.Class) -> bool {
 context = runtime.default_context()
 traversal_test_attempts += 1
 if detach(traversal_test_bridge) {traversal_test_detached = true}
 return false
}

@(test)
setter_rejects_reentrant_detach :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoSetterDetachTest", 0)
 if cls == nil {testing.expect(t, false); return}
 if !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("isKindOfClass:"), auto_cast setter_probe, "B@:#")) {ObjC.objc_disposeClassPair(cls); testing.expect(t, false); return}
 ObjC.objc_registerClassPair(cls)
 item := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 view := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 defer {intrinsics.objc_send(nil, cast(^NS.Object)(view), "release"); intrinsics.objc_send(nil, cast(^NS.Object)(item), "release"); ObjC.objc_disposeClassPair(cls)}
 pool := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
 defer intrinsics.objc_send(nil, cast(^NS.Object)(pool), "drain")
 b: Bridge
 bridge_state(&b).view = view
 bridge_state(&b).owner = rawptr(&b)
 if !native_attach(&b, view) {testing.expect(t, false); return}
 traversal_test_bridge = &b
 traversal_test_attempts = 0
 traversal_test_detached = false
 defer traversal_test_bridge = nil
 list := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSArray")), "arrayWithObject:", item)
 intrinsics.objc_send(nil, cast(^NS.Object)(view), "setAccessibilityChildren:", list)
 intrinsics.objc_send(nil, cast(^NS.Object)(view), "setAccessibilityChildrenInNavigationOrder:", list)
 testing.expect(t, traversal_test_attempts >= 2 && !traversal_test_detached)
 testing.expect(t, intrinsics.objc_send(bool, cast(^NS.Object)(inherited_get(view, "accessibilityChildren")), "isEqualToArray:", list))
 testing.expect(t, intrinsics.objc_send(bool, cast(^NS.Object)(inherited_get(view, "accessibilityChildrenInNavigationOrder")), "isEqualToArray:", list))
 testing.expect(t, detach(&b))
}

@(test)
explicit_empty_does_not_expose_later_subview :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 view := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 child := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSButton")), "new")
 defer {intrinsics.objc_send(nil, cast(^NS.Object)(view), "release"); intrinsics.objc_send(nil, cast(^NS.Object)(child), "release")}
 empty := intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSArray")), "array")
 intrinsics.objc_send(nil, cast(^NS.Object)(view), "setAccessibilityChildren:", empty)
 b: Bridge
 bridge_state(&b).view = view
 if !native_attach(&b, view) {testing.expect(t, false); return}
 defer native_detach(&b)
 intrinsics.objc_send(nil, cast(^NS.Object)(view), "addSubview:", child)
 children := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildren")
 navigation := intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildrenInNavigationOrder")
 for list in ([2]rawptr{children, navigation}) {
  testing.expect(t, !intrinsics.objc_send(bool, cast(^NS.Object)(list), "containsObject:", child))
 }
}

@(private) nested_attach_bridge: ^Bridge
@(private) nested_attach_succeeded: bool
@(private) nested_attach_calls: int
@(private) nested_attach_get :: proc "c" (view: rawptr, _: NS.SEL) -> rawptr {
 context = runtime.default_context()
 nested_attach_calls += 1
 if nested_attach_bridge != nil && native_attach(nested_attach_bridge, view) {nested_attach_succeeded = true}
 return nil
}

@(test)
attachment_blocks_reentry_from_native_getter :: proc(t: ^testing.T) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoNestedAttachTest", 0)
 if cls == nil {testing.expect(t, false); return}
 if !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"), auto_cast nested_attach_get, "@@:")) {ObjC.objc_disposeClassPair(cls); testing.expect(t, false); return}
 ObjC.objc_registerClassPair(cls)
 view := intrinsics.objc_send(rawptr, cast(^NS.Object)(cls), "new")
 defer {intrinsics.objc_send(nil, cast(^NS.Object)(view), "release"); ObjC.objc_disposeClassPair(cls)}
 outer, nested: Bridge
 bridge_state(&outer).view = view
 bridge_state(&nested).view = view
 nested_attach_bridge = &nested
 nested_attach_calls = 0
 nested_attach_succeeded = false
 defer nested_attach_bridge = nil
 attached := native_attach(&outer, view)
 // Attachment no longer reads children: doing so cannot distinguish an
 // explicit list from AppKit's implicit children. Exercise reentry when
 // the first real traversal invokes the inherited getter instead.
 testing.expect(t, attached && nested_attach_calls == 0)
 if attached {
  _ = intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "accessibilityChildren")
  testing.expect(t, nested_attach_calls == 1 && !nested_attach_succeeded)
  testing.expect(t, rawptr(view_state(view)) == bridge_state(&outer).native)
  native_detach(&outer)
 }
 testing.expect(t, view_state(view) == nil && object_getClass(view) == cls)
}
