#+test
#+build darwin
package accessibility

// Native elements on a view that is in no window. The expected strings are the values
// AppKit's role constants print.

import "base:intrinsics"
import "core:fmt"
import "core:testing"
import NS "core:sys/darwin/Foundation"

@(private = "file")
string_of :: proc(obj: rawptr, selector: cstring) -> string {
 value: rawptr
 switch selector {
 case "accessibilityRole": value = intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "accessibilityRole")
 case "accessibilityLabel": value = intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "accessibilityLabel")
 }
 if value == nil {return ""}
 return string(intrinsics.objc_send(cstring, cast(^NS.Object)(value), "UTF8String"))
}

@(private = "file")
value_of :: proc(obj: rawptr) -> rawptr {return intrinsics.objc_send(rawptr, cast(^NS.Object)(obj), "accessibilityValue")}
@(private = "file")
selected_of :: proc(obj: rawptr) -> bool {return intrinsics.objc_send(bool, cast(^NS.Object)(obj), "isAccessibilitySelected")}
@(private = "file")
enabled_of :: proc(obj: rawptr) -> bool {return intrinsics.objc_send(bool, cast(^NS.Object)(obj), "isAccessibilityEnabled")}

// A bridge on a bare NSView, set up as attach would without a window.
@(private = "file")
bare_bridge :: proc(t: ^testing.T, b: ^Bridge) -> (view: rawptr, ok: bool) {
 testing.expect(t, NSApplicationLoad())
 intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 view = intrinsics.objc_send(rawptr, cast(^NS.Object)(intrinsics.objc_find_class("NSView")), "new")
 if view == nil {return nil, false}
 bridge_state(b).view = view
 bridge_state(b).allocator = context.allocator
 if !native_attach(b, view) {
  intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "release")
  return nil, false
 }
 bridge_state(b).owner = rawptr(b)
 return view, true
}

@(test)
row_roles_on_native_elements :: proc(t: ^testing.T) {
 b: Bridge
 view, ok := bare_bridge(t, &b)
 testing.expect(t, ok)
 if !ok {return}
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "release")
 defer detach(&b)

 cases := [?]struct {box: Element, role: string, value, selected, enabled: bool} {
  {{name="Check", role=.Checkbox, checked=true, enabled=true}, "AXCheckBox", true, false, true},
  {{name="Menu row", role=.Menu_Item, selected=true, enabled=true}, "AXMenuItem", false, true, true},
  {{name="Dimmed row", role=.Menu_Item}, "AXMenuItem", false, false, false},
  {{name="Button row", role=.Button, selected=true}, "AXButton", false, true, false},
 }
 for c, i in cases {
  element := element_create(&b, view, 1, c.box)
  testing.expect(t, element != nil)
  if element == nil {continue}
  testing.expectf(t, string_of(element, "accessibilityRole") == c.role, "case %d role %q", i, string_of(element, "accessibilityRole"))
  testing.expectf(t, string_of(element, "accessibilityLabel") == c.box.name, "case %d label", i)
  testing.expectf(t, (value_of(element) != nil) == c.value, "case %d value", i)
  if c.value {testing.expect_value(t, intrinsics.objc_send(i32, cast(^NS.Object)(value_of(element)), "intValue"), i32(1))}
  testing.expectf(t, selected_of(element) == c.selected, "case %d selected", i)
  testing.expectf(t, enabled_of(element) == c.enabled, "case %d enabled", i)
  element_revoke(element_state(element))
  testing.expectf(t, !selected_of(element) && !enabled_of(element), "case %d: a revoked element still answers true", i)
  intrinsics.objc_send(rawptr, cast(^NS.Object)(element), "release")
 }
}

@(test)
publication_holds_64_elements :: proc(t: ^testing.T) {
 b: Bridge
 view, ok := bare_bridge(t, &b)
 testing.expect(t, ok)
 if !ok {return}
 defer intrinsics.objc_send(rawptr, cast(^NS.Object)(view), "release")
 defer detach(&b)

 names: [65][8]u8
 rows: [65]Element
 for &row, i in rows {
  row = {id=u64(i + 1), name=fmt.bprintf(names[i][:], "r%d", i), width=10, height=10, role=.Menu_Item, enabled=true}
 }
 rows[0].selected = true
 testing.expect(t, publish(&b, 1, rows[:64]))
 testing.expect_value(t, bridge_state(&b).count, 64)
 testing.expect(t, !publish(&b, 2, rows[:]))
 testing.expect_value(t, bridge_state(&b).count, 64)
 testing.expect_value(t, bridge_state(&b).generation, u64(1))
 // One rejected element leaves the old snapshot complete.
 rows[63].checked = true
 testing.expect(t, !publish(&b, 3, rows[:64]))
 testing.expect_value(t, bridge_state(&b).generation, u64(1))
 testing.expect(t, !bridge_state(&b).boxes[63].checked)
}
