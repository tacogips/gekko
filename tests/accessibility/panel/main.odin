#+build darwin
package main

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ax "../../../accessibility"
import win "../../../window"
import fx "../../../window/fixture"
import gm "../../../metal"

when ax.AX_TEST_POSTS {
 Post :: struct {target: rawptr, name: cstring, children: [8]rawptr, count: uint, payload: [16]rawptr, payload_count: uint}
 observed_view: Id
 posts: [32]Post
 post_count: int
 record_post :: proc(target: rawptr, name: cstring, info: rawptr) {
  fmt.eprintfln("panel: post callback stage notification=%s", string(name))
  if post_count < len(posts) {
   post := &posts[post_count]
   post^ = Post{target=target, name=name}
   children := intrinsics.objc_send(Id, observed_view, "accessibilityChildren")
   if info != nil {
    key := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("AXUIElements"))
    payload := intrinsics.objc_send(Id, Id(info), "objectForKey:", key)
    post.payload_count = intrinsics.objc_send(uint, payload, "count")
    for i in 0..<min(int(post.payload_count), len(post.payload)) {post.payload[i] = rawptr(intrinsics.objc_send(Id, payload, "objectAtIndex:", uint(i)))}
   }
   post.count = intrinsics.objc_send(uint, children, "count")
   for i in 0..<min(int(post.count), len(post.children)) {
    post.children[i] = rawptr(intrinsics.objc_send(Id, children, "objectAtIndex:", uint(i)))
   }
  }
  post_count += 1
 }
 post_is :: proc(index: int, target: rawptr, name: string) -> bool {
  return index < post_count && index < len(posts) && posts[index].target == target && string(posts[index].name) == name
 }
}
Id :: ^NS.Object
App :: struct {
 bridge: ax.Bridge,
 fixture: fx.Fixture,
 w: ^win.Window,
 staged: [2]ax.Checkbox,
 stage, pending, draws, dispositions, ticks: int,
 handled_stage: int,
 old, current, retained: Id,
 foreign_a, foreign_b, foreign_view: Id,
 failed, closed: bool,
}
check :: proc(a: ^App, ok: bool, message: string) {
 if !ok {
  fmt.eprintfln("panel: failure stage=%d pending=%d ticks=%d: %s", a.stage, a.pending, a.ticks, message)
  a.failed = true
  if a.w != nil {win.request_close(a.w)}
 }
}
child :: proc(a: ^App) -> Id {
 view := Id(win.native_view(a.w))
 children := intrinsics.objc_send(Id, view, "accessibilityChildren")
 count := intrinsics.objc_send(uint, children, "count")
 cls := ObjC.objc_getClass("GekkoAccessibilityElement")
 if cls == nil {return nil}
 for i in 0..<count {
  item := intrinsics.objc_send(Id, children, "objectAtIndex:", i)
  if intrinsics.objc_send(bool, item, "isKindOfClass:", cls) {return item}
 }
 return nil
}
press :: proc(element: Id) -> bool {
 if element == nil {return false}
 return intrinsics.objc_send(bool, element, "accessibilityPerformPress")
}
empty :: proc(a: ^App) -> bool {_, ok := ax.next_press(&a.bridge); return !ok}
foreign import appkit "system:AppKit.framework"
@(default_calling_convention="c") foreign appkit {
 NSAccessibilityUnignoredChildren :: proc(children: Id) -> Id ---
}
walk :: proc(node, target: Id, depth: int) -> int {
 seen: [256]Id
 used := 0
 return walk_seen(node, target, depth, &seen, &used)
}
walk_seen :: proc(node, target: Id, depth: int, seen: ^[256]Id, used: ^int) -> int {
 if node == nil || depth > 32 || used^ >= len(seen^) {return 0}
 for i in 0..<used^ {if seen^[i] == node {return 0}}
 seen^[used^] = node; used^ += 1
 if !intrinsics.objc_send(bool, node, "respondsToSelector:", ObjC.sel_registerName("accessibilityChildren")) {return 0}
 raw_children := intrinsics.objc_send(Id, node, "accessibilityChildren")
 children := NSAccessibilityUnignoredChildren(raw_children)
 count := intrinsics.objc_send(uint, children, "count")
 found := 0
 for i in 0..<count {
  item := intrinsics.objc_send(Id, children, "objectAtIndex:", i)
  if item == target {found += 1} else if item != node {found += walk_seen(item, target, depth+1, seen, used)}
 }
 return found
}
traversal_parent :: proc(node, target: Id, depth: int) -> Id {
 seen: [256]Id
 used := 0
 return traversal_parent_seen(node, target, depth, &seen, &used)
}
traversal_parent_seen :: proc(node, target: Id, depth: int, seen: ^[256]Id, used: ^int) -> Id {
 if node == nil || depth > 32 || used^ >= len(seen^) {return nil}
 for i in 0..<used^ {if seen^[i] == node {return nil}}
 seen^[used^] = node; used^ += 1
 if !intrinsics.objc_send(bool, node, "respondsToSelector:", ObjC.sel_registerName("accessibilityChildren")) {return nil}
 raw_children := intrinsics.objc_send(Id, node, "accessibilityChildren")
 children := NSAccessibilityUnignoredChildren(raw_children)
 count := intrinsics.objc_send(uint, children, "count")
 for i in 0..<count {
  item := intrinsics.objc_send(Id, children, "objectAtIndex:", i)
  if item == target {return node}
  if item != node {
   parent := traversal_parent_seen(item, target, depth+1, seen, used)
   if parent != nil {return parent}
  }
 }
 return nil
}
verify_tree :: proc(a: ^App, element: Id) {
 view := Id(win.native_view(a.w))
 panel := intrinsics.objc_send(Id, view, "window")
 // The traversal must also be safe when AppKit reaches an actual leaf.
 if intrinsics.objc_send(bool, element, "respondsToSelector:", ObjC.sel_registerName("accessibilityChildren")) {
  leaf_children := intrinsics.objc_send(Id, element, "accessibilityChildren")
  check(a, intrinsics.objc_send(uint, leaf_children, "count") == 0, "checkbox has no accessibility children")
 }
 check(a, walk(element, view, 0) == 0, "leaf traversal terminates")
 check(a, walk(panel, element, 0) == 1, "panel traversal discovers checkbox once")
 parent := intrinsics.objc_send(Id, element, "accessibilityParent")
 check(a, parent != nil && parent == traversal_parent(panel, element, 0), "checkbox exposed parent")
 navigation := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
 check(a, intrinsics.objc_send(bool, navigation, "containsObject:", element), "navigation discovers checkbox")
 if a.foreign_a != nil {
  check(a, intrinsics.objc_send(uint, navigation, "count") == 4, "navigation has foreign and current children exactly once")
  check(a, intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(0)) == a.foreign_b, "foreign navigation first")
  check(a, intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(1)) == a.foreign_a, "foreign navigation second")
  check(a, intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(2)) == element, "checkbox follows foreign navigation")
 }
 children := intrinsics.objc_send(Id, view, "accessibilityChildren")
 count := intrinsics.objc_send(uint, children, "count")
 if a.foreign_a != nil {
  check(a, count == 4, "attached children contain foreign and published elements")
  if count >= 2 {check(a, intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_a && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(1)) == a.foreign_b, "attached foreign children retain order")}
 }
 if count >= 2 {
  second := intrinsics.objc_send(Id, children, "objectAtIndex:", count-1)
  check(a, intrinsics.objc_send(bool, navigation, "containsObject:", second), "navigation discovers disabled checkbox")
  if a.foreign_a != nil && intrinsics.objc_send(uint, navigation, "count") == 4 {check(a, intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(3)) == second, "disabled checkbox follows enabled checkbox")}
  check(a, intrinsics.objc_send(Id, second, "accessibilityParent") == traversal_parent(panel, second, 0), "disabled checkbox exposed parent")
  check(a, walk(panel, second, 0) == 1, "panel traversal discovers disabled checkbox once")
 }
 check(a, intrinsics.objc_send(bool, element, "isAccessibilityEnabled"), "checkbox enabled")
 role := intrinsics.objc_send(Id, element, "accessibilityRole")
 expected_role := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("AXCheckBox"))
 check(a, intrinsics.objc_send(bool, role, "isEqualToString:", expected_role), "checkbox role")
 label := intrinsics.objc_send(Id, element, "accessibilityLabel")
 expected_label := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("First"))
 check(a, intrinsics.objc_send(bool, label, "isEqualToString:", expected_label), "checkbox copied label")
 value := intrinsics.objc_send(Id, element, "accessibilityValue")
 check(a, intrinsics.objc_send(i32, value, "intValue") == 0, "checkbox value")
 bounds := intrinsics.objc_send(NS.Rect, view, "bounds")
 y := bounds.origin.y
 if !intrinsics.objc_send(bool, view, "isFlipped") {y += bounds.size.height - 20}
 origin := NS.Point{bounds.origin.x, y}
 corner := NS.Point{bounds.origin.x + 20, y + 20}
 origin = intrinsics.objc_send(NS.Point, view, "convertPoint:toView:", origin, Id(nil))
 corner = intrinsics.objc_send(NS.Point, view, "convertPoint:toView:", corner, Id(nil))
 origin = intrinsics.objc_send(NS.Point, panel, "convertPointToScreen:", origin)
 corner = intrinsics.objc_send(NS.Point, panel, "convertPointToScreen:", corner)
 frame := intrinsics.objc_send(NS.Rect, element, "accessibilityFrame")
 check(a, frame.origin.x == origin.x && frame.origin.y == origin.y && frame.origin.x + frame.size.width == corner.x && frame.origin.y + frame.size.height == corner.y, "checkbox screen corners")
}
drain :: proc(a: ^App, generation: u64) {
 event, ok := ax.next_press(&a.bridge)
 check(a, ok && event.id == 1 && event.generation == generation, "press attribution")
 check(a, empty(a), "queue drained")
}
init :: proc(w: ^win.Window, u: rawptr, n: win.Native, r: ^gm.Renderer) -> bool {
 a := (^App)(u); a.w = w
 fmt.eprintln("panel: init callback")
 view := Id(win.native_view(w))
 a.foreign_view = intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSButton")), "new")
 intrinsics.objc_send(nil, a.foreign_view, "setAccessibilityElement:", bool(true))
 intrinsics.objc_send(nil, view, "addSubview:", a.foreign_view)
 when ax.AX_TEST_POSTS {observed_view = view}
 panel := intrinsics.objc_send(Id, view, "window")
 children := intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 1 && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_view, "implicit child before attach")
 implicit_order := intrinsics.objc_send(Id, intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder"), "copy")
 defer intrinsics.objc_send(nil, implicit_order, "release")
 check(a, walk(panel, a.foreign_view, 0) == 1, "implicit window discovery before attach")
 implicit_attached := ax.attach(&a.bridge, w)
 check(a, implicit_attached, "implicit attach")
 if !implicit_attached {return false}
 children = intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 1 && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_view, "implicit child while attached")
 check(a, walk(panel, a.foreign_view, 0) == 1, "implicit window discovery while attached")
 second_implicit := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSButton")), "new")
 intrinsics.objc_send(nil, second_implicit, "setAccessibilityElement:", bool(true))
 intrinsics.objc_send(nil, view, "addSubview:", second_implicit)
 children = intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 2 && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_view && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(1)) == second_implicit, "implicit added child order")
 navigation_implicit := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
 check(a, intrinsics.objc_send(uint, navigation_implicit, "count") == 2 && intrinsics.objc_send(Id, navigation_implicit, "objectAtIndex:", uint(0)) == a.foreign_view && intrinsics.objc_send(Id, navigation_implicit, "objectAtIndex:", uint(1)) == second_implicit, "implicit added child navigation")
 check(a, walk(panel, second_implicit, 0) == 1, "implicit added child window traversal")
 intrinsics.objc_send(nil, second_implicit, "removeFromSuperview")
 intrinsics.objc_send(nil, second_implicit, "release")
 check(a, ax.detach(&a.bridge), "implicit detach")
 children = intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 1 && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_view, "implicit child after detach")
 check(a, walk(panel, a.foreign_view, 0) == 1, "implicit window discovery after detach")
 check(a, intrinsics.objc_send(bool, intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder"), "isEqualToArray:", implicit_order), "implicit navigation restored")
 when ax.AX_TEST_POSTS {check(a, post_count == 0, "empty implicit attach and detach are silent")}
 check(a, intrinsics.objc_send(Id, a.foreign_view, "superview") == view, "implicit foreign view remains attached")
 single := [1]Id{a.foreign_view}
 single_children := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSArray")), "arrayWithObjects:count:", &single[0], uint(1))
 intrinsics.objc_send(nil, view, "setAccessibilityChildren:", single_children)
 check(a, ax.attach(&a.bridge, w), "single explicit attach")
 second_explicit := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSButton")), "new")
 intrinsics.objc_send(nil, second_explicit, "setAccessibilityElement:", bool(true))
 intrinsics.objc_send(nil, view, "addSubview:", second_explicit)
 children = intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 1 && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_view, "explicit added child excluded")
 navigation_explicit := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
 check(a, intrinsics.objc_send(uint, navigation_explicit, "count") == 1 && intrinsics.objc_send(Id, navigation_explicit, "objectAtIndex:", uint(0)) == a.foreign_view, "explicit added child navigation excluded")
 check(a, walk(panel, a.foreign_view, 0) == 1 && walk(panel, second_explicit, 0) == 0, "explicit added child window traversal")
 intrinsics.objc_send(nil, second_explicit, "removeFromSuperview")
 intrinsics.objc_send(nil, second_explicit, "release")
 check(a, ax.detach(&a.bridge), "single explicit detach")
 when ax.AX_TEST_POSTS {post_count = 0}
 a.foreign_a = intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSObject")), "new")
 a.foreign_b = intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSObject")), "new")
 array := Id(intrinsics.objc_find_class("NSArray"))
 foreign_items := [2]Id{a.foreign_a, a.foreign_b}
 foreign_children := intrinsics.objc_send(Id, array, "arrayWithObjects:count:", &foreign_items[0], uint(2))
 reverse := [2]Id{a.foreign_b, a.foreign_a}
 order := intrinsics.objc_send(Id, array, "arrayWithObjects:count:", &reverse[0], uint(2))
 intrinsics.objc_send(nil, view, "setAccessibilityChildren:", foreign_children)
 intrinsics.objc_send(nil, view, "setAccessibilityChildrenInNavigationOrder:", order)
 check(a, intrinsics.objc_send(bool, intrinsics.objc_send(Id, view, "accessibilityChildren"), "isEqualToArray:", foreign_children), "explicit children before attach")
 check(a, intrinsics.objc_send(bool, intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder"), "isEqualToArray:", order), "explicit navigation before attach")
 check(a, walk(panel, a.foreign_view, 0) == 0, "explicit children hide foreign subview before attach")
 if !ax.attach(&a.bridge, w) {return false}
 children = intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(bool, children, "isEqualToArray:", foreign_children), "empty bridge preserves explicit children order")
 navigation := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
 check(a, intrinsics.objc_send(bool, navigation, "isEqualToArray:", order), "empty bridge preserves explicit navigation order")
 check(a, walk(panel, a.foreign_view, 0) == 0, "explicit window discovery while attached")
 return fx.install_tick(&a.fixture, w, tick, a)
}
draw :: proc(w: ^win.Window, u: rawptr, f: win.Frame) -> bool {
 a := (^App)(u); a.draws += 1; a.pending = a.stage
 fmt.eprintfln("panel: draw callback stage=%d", a.stage)
 if a.stage > 0 && a.handled_stage != a.stage {
  check(a, win.defer_frame(w), "defer unsolicited frame until stage is inspected")
  return true
 }
 a.staged = [2]ax.Checkbox{
  {id=1, name="First", width=20, height=20, enabled=true},
  {id=2, name="Second", x=30, width=20, height=20, checked=true, enabled=false},
 }
 if a.stage == 1 {a.staged[0].name = "Abandoned"; check(a, win.defer_frame(w), "defer frame")}
 if a.stage == 3 {a.staged[0].width = 0}
 return true
}
disposition :: proc(u: rawptr, sequence: u32, committed: bool) {
 a := (^App)(u); a.dispositions += 1
 stage := a.pending
 fmt.eprintfln("panel: disposition callback stage=%d committed=%v", stage, committed)
 if a.failed {win.request_close(a.w); return}
 if stage > 0 && a.handled_stage != stage {
  check(a, !committed, "unsolicited frame abandoned")
  return
 }
 if stage == 1 {check(a, !committed, "abandoned disposition"); a.stage = 2; return}
 check(a, committed, "submitted disposition")
 if !committed {return}
 generation := u64(stage + 1)
 when ax.AX_TEST_POSTS {post_count = 0}
 fmt.eprintfln("panel: publish stage=%d generation=%d", stage, generation)
 label_bytes := [5]u8{'F', 'i', 'r', 's', 't'}
 a.staged[0].name = string(label_bytes[:])
 accepted := ax.publish(&a.bridge, generation, a.staged[:])
 if stage == 3 {
  check(a, !accepted, "invalid publication rejected")
  check(a, ax.invalidate(&a.bridge), "invalidate rejected frame")
 } else {check(a, accepted, "publish submitted frame")}
 if accepted {
  when ax.AX_TEST_POSTS {
   posted_first := child(a)
   parent := intrinsics.objc_send(rawptr, posted_first, "accessibilityParent")
   check(a, post_count == 1 && post_is(0, parent, "AXLayoutChanged"), "changed publication posts layout on parent")
   published_children := intrinsics.objc_send(Id, Id(win.native_view(a.w)), "accessibilityChildren")
   published_count := intrinsics.objc_send(uint, published_children, "count")
   check(a, posts[0].count >= 2 && posts[0].count == published_count && posts[0].count <= uint(len(posts[0].children)) && posts[0].children[posts[0].count-2] == rawptr(posted_first) && posts[0].children[posts[0].count-1] == rawptr(intrinsics.objc_send(Id, published_children, "objectAtIndex:", published_count-1)), "layout notification observes fresh children")
   check(a, posts[0].payload_count == 2 && posts[0].payload[0] == rawptr(posted_first) && posts[0].payload[1] == rawptr(intrinsics.objc_send(Id, published_children, "objectAtIndex:", published_count-1)), "layout notification payload contains fresh children")
   post_count = 0
  }
  label_bytes[0] = 'X'
  first := child(a)
  label := intrinsics.objc_send(Id, first, "accessibilityLabel")
  expected := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("First"))
  check(a, intrinsics.objc_send(bool, label, "isEqualToString:", expected), "published label survives input mutation")
  a.staged[0].name = "First"
  fmt.eprintfln("panel: replay publish stage=%d", stage)
  check(a, ax.publish(&a.bridge, generation, a.staged[:]), "identical publication accepted")
  check(a, child(a) == first, "identical publication preserves identity")
  changed := a.staged
  changed[0].checked = !changed[0].checked
  check(a, !ax.publish(&a.bridge, generation, changed[:]), "changed snapshot at same generation rejected")
  check(a, !ax.publish(&a.bridge, generation - 1, a.staged[:]), "older generation rejected")
  changed = a.staged
  changed[1].id = changed[0].id
  check(a, !ax.publish(&a.bridge, generation + 1, changed[:]), "duplicate IDs rejected")
  check(a, child(a) == first, "rejected publications preserve child")
  when ax.AX_TEST_POSTS {
   check(a, post_count == 0, "identical replay posts no notifications")
   if stage == 4 {
    a.staged[0].checked = true
    fmt.eprintfln("panel: updated publish stage=%d", stage)
    check(a, ax.publish(&a.bridge, generation + 1, a.staged[:]), "updated value publication")
    updated := child(a)
    parent := intrinsics.objc_send(rawptr, updated, "accessibilityParent")
    check(a, post_count == 2 && post_is(0, parent, "AXLayoutChanged") && post_is(1, rawptr(updated), "AXValueChanged"), "updated value posts layout then value on current targets")
   }
  }
 }
 a.stage += 1
}
close :: proc(w: ^win.Window, u: rawptr, n: win.Native, reason: win.Reason) {
 a := (^App)(u)
 fmt.eprintfln("panel: close callback stage=%d failed=%v", a.stage, a.failed)
 if a.failed {
  _ = ax.detach(&a.bridge)
  a.closed = true
  _ = fx.close(&a.fixture, w)
  return
 }
 view := Id(win.native_view(w))
 parent := intrinsics.objc_send(rawptr, a.retained, "accessibilityParent")
 when ax.AX_TEST_POSTS {post_count = 0}
 _ = parent
 check(a, ax.detach(&a.bridge), "detach")
 when ax.AX_TEST_POSTS {
  check(a, post_count == 1 && post_is(0, parent, "AXLayoutChanged"), "live detach posts layout on parent")
  check(a, posts[0].count == 2 && posts[0].children[0] == rawptr(a.foreign_a) && posts[0].children[1] == rawptr(a.foreign_b), "detach notification observes restored children")
 }
 children := intrinsics.objc_send(Id, view, "accessibilityChildren")
 check(a, intrinsics.objc_send(uint, children, "count") == 2, "detach restores explicit children count")
 if intrinsics.objc_send(uint, children, "count") == 2 {
  check(a, intrinsics.objc_send(Id, children, "objectAtIndex:", uint(0)) == a.foreign_a && intrinsics.objc_send(Id, children, "objectAtIndex:", uint(1)) == a.foreign_b, "detach restores explicit children order")
 }
 check(a, walk(intrinsics.objc_send(Id, view, "window"), a.foreign_view, 0) == 0, "detach restores explicit window discovery")
 check(a, intrinsics.objc_send(Id, a.foreign_view, "superview") == view, "detach preserves foreign superview")
 navigation := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
 check(a, intrinsics.objc_send(uint, navigation, "count") == 2, "detach restores foreign navigation")
 check(a, intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(0)) == a.foreign_b && intrinsics.objc_send(Id, navigation, "objectAtIndex:", uint(1)) == a.foreign_a, "detach preserves foreign navigation order")
 check(a, !press(a.retained), "retained child after detach")
 reattached := ax.attach(&a.bridge, w)
 check(a, reattached, "reattach after detach")
 if reattached {check(a, ax.detach(&a.bridge), "detach after reattach")}
 // The caller allocator may disappear before detach and before the native child.
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 saved_allocator := context.allocator
 context.allocator = mem.dynamic_arena_allocator(&arena)
 arena_attached := ax.attach(&a.bridge, w)
 check(a, arena_attached, "arena attach")
 if arena_attached {
  boxes := [1]ax.Checkbox{{id=91, name="Arena child", width=20, height=20, enabled=true}}
  check(a, ax.publish(&a.bridge, 1, boxes[:]), "arena publication")
 }
 context.allocator = saved_allocator
 arena_child := child(a)
 if arena_child != nil {intrinsics.objc_send(nil, arena_child, "retain")}
 check(a, arena_child != nil, "arena child retained")
 mem.dynamic_arena_destroy(&arena)
 if arena_attached {check(a, ax.detach(&a.bridge), "detach after arena destruction")}
 if arena_child != nil {
  check(a, !press(arena_child), "arena child revoked after detach")
  label := intrinsics.objc_send(Id, arena_child, "accessibilityLabel")
  check(a, label != nil, "arena child label survives")
  expected := intrinsics.objc_send(Id, Id(ObjC.objc_getClass("NSString")), "stringWithUTF8String:", cstring("Arena child"))
  check(a, intrinsics.objc_send(bool, label, "isEqualToString:", expected), "arena child label remains intact")
  intrinsics.objc_send(nil, arena_child, "release")
 }
 // Exercise repeated class registration and disposal on the same native view.
 for _ in 0..<32 {
  attached := ax.attach(&a.bridge, w)
  check(a, attached, "repeated attach")
  if !attached {break}
  check(a, ax.detach(&a.bridge), "repeated detach")
 }
 a.closed = true
 _ = fx.close(&a.fixture, w)
}
tick :: proc(u: rawptr, rep: fx.Report) {
 a := (^App)(u); a.ticks += 1
 if a.failed {win.request_close(a.w); return}
 if a.ticks > 500 {check(a, false, "tick limit exceeded"); return}
 if a.stage == 0 || a.handled_stage == a.stage {return}
 a.handled_stage = a.stage
 fmt.eprintfln("panel: tick callback stage=%d tick=%d", a.stage, a.ticks)
 switch a.stage {
 case 1:
  fmt.eprintln("panel: inspecting initial child")
  a.old = child(a); check(a, a.old != nil, "initial child")
  if a.failed {return}
  if a.old != nil {intrinsics.objc_send(nil, a.old, "retain")}
  view := Id(win.native_view(a.w))
  array := Id(intrinsics.objc_find_class("NSArray"))
  foreign_items := [2]Id{a.foreign_a, a.foreign_b}
  foreign_children := intrinsics.objc_send(Id, array, "arrayWithObjects:count:", &foreign_items[0], uint(2))
  reverse := [2]Id{a.foreign_b, a.foreign_a}
  order := intrinsics.objc_send(Id, array, "arrayWithObjects:count:", &reverse[0], uint(2))
  // Resetting explicit children to nil must leave the published elements reachable.
  intrinsics.objc_send(nil, view, "setAccessibilityChildren:", Id(nil))
  fmt.eprintln("panel: inspect implicit children traversal")
  check(a, walk(intrinsics.objc_send(Id, view, "window"), a.old, 0) == 1, "implicit children preserve published checkbox")
  check(a, walk(intrinsics.objc_send(Id, view, "window"), a.foreign_view, 0) == 1, "implicit children preserve foreign subview")
  fmt.eprintln("panel: inspected implicit children traversal")
  implicit_navigation := intrinsics.objc_send(Id, view, "accessibilityChildrenInNavigationOrder")
  check(a, intrinsics.objc_send(bool, implicit_navigation, "containsObject:", a.old), "implicit navigation discovers checkbox")
  intrinsics.objc_send(nil, view, "setAccessibilityChildren:", foreign_children)
  check(a, intrinsics.objc_send(bool, intrinsics.objc_send(Id, view, "accessibilityChildren"), "containsObject:", a.foreign_a), "explicit foreign child visible while attached")
  intrinsics.objc_send(nil, view, "setAccessibilityChildren:", Id(nil))
  fmt.eprintln("panel: inspect reset children traversal")
  check(a, walk(intrinsics.objc_send(Id, view, "window"), a.old, 0) == 1, "explicit to implicit reset preserves checkbox")
  check(a, walk(intrinsics.objc_send(Id, view, "window"), a.foreign_view, 0) == 1, "reset preserves implicit foreign subview")
  fmt.eprintln("panel: inspected reset children traversal")
  intrinsics.objc_send(nil, view, "setAccessibilityChildren:", foreign_children)
  intrinsics.objc_send(nil, view, "setAccessibilityChildrenInNavigationOrder:", order)
  panel := intrinsics.objc_send(Id, view, "window")
  intrinsics.objc_send(nil, view, "setAccessibilityElement:", bool(true))
  check(a, walk(panel, view, 0) == 1, "exposed view appears in unignored tree")
  verify_tree(a, a.old)
  intrinsics.objc_send(nil, view, "setAccessibilityElement:", bool(false))
  check(a, walk(panel, view, 0) == 0, "ignored view absent from unignored tree")
  check(a, walk(panel, a.old, 0) == 1, "ignored view promotes checkbox")
  verify_tree(a, a.old)
  intrinsics.objc_send(nil, view, "setAccessibilityElement:", bool(true))
  fmt.eprintln("panel: verifying initial tree")
  verify_tree(a, a.old)
  fmt.eprintln("panel: initial tree verified")
  children := intrinsics.objc_send(Id, view, "accessibilityChildren")
  count := intrinsics.objc_send(uint, children, "count")
  if count >= 2 {
   disabled := intrinsics.objc_send(Id, children, "objectAtIndex:", count-1)
   disabled_role := intrinsics.objc_send(Id, disabled, "accessibilityRole")
   expected_role := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("AXCheckBox"))
   check(a, intrinsics.objc_send(bool, disabled_role, "isEqualToString:", expected_role), "disabled checkbox role")
   check(a, !intrinsics.objc_send(bool, disabled, "isAccessibilityEnabled"), "disabled checkbox")
   label := intrinsics.objc_send(Id, disabled, "accessibilityLabel")
   expected := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("Second"))
   check(a, intrinsics.objc_send(bool, label, "isEqualToString:", expected), "disabled checkbox label")
   value := intrinsics.objc_send(Id, disabled, "accessibilityValue")
   check(a, intrinsics.objc_send(i32, value, "intValue") == 1, "disabled checked value")
   check(a, !press(disabled) && empty(a), "disabled press rejected")
  }
  fmt.eprintfln("panel: request display stage=%d", a.stage)
  win.request_display(a.w)
 case 2:
  check(a, child(a) == a.old, "abandon preserves child")
  check(a, press(a.old), "abandoned frame preserves press")
  drain(a, 1)
  for _ in 0..<16 {check(a, press(a.old), "press accepted until queue full")}
  check(a, !press(a.old), "full queue rejects press")
  for _ in 0..<15 {
   event, ok := ax.next_press(&a.bridge)
   check(a, ok && event.id == 1 && event.generation == 1, "full queue preserves attribution")
  }
  // Leave one event queued across replacement to check its original generation.
  fmt.eprintfln("panel: request display stage=%d", a.stage)
  win.request_display(a.w)
 case 3:
  a.current = child(a); check(a, a.current != nil && a.current != a.old, "replacement child")
  if a.current != nil {intrinsics.objc_send(nil, a.current, "retain")}
  check(a, !press(a.old), "old child rejected")
  drain(a, 1)
  check(a, !press(a.old) && empty(a), "old child rejected with empty queue")
  panel := intrinsics.objc_send(Id, Id(win.native_view(a.w)), "window")
  intrinsics.objc_send(nil, panel, "setFrameOrigin:", NS.Point{120, 140})
  verify_tree(a, a.current)
  check(a, walk(panel, a.old, 0) == 0, "replacement removes old checkbox from panel traversal")
  check(a, press(a.current), "replacement press")
  drain(a, 3); win.request_display(a.w)
 case 4:
  check(a, child(a) == nil, "invalid frame removed children")
  check(a, !press(a.current), "invalidated child rejected")
  check(a, empty(a), "invalidated queue empty")
  fmt.eprintfln("panel: request display stage=%d", a.stage)
  win.request_display(a.w)
 case 5:
  a.retained = child(a); check(a, a.retained != nil, "republished child")
  if a.retained != nil {intrinsics.objc_send(nil, a.retained, "retain")}
  fmt.eprintfln("panel: request close stage=%d", a.stage)
  win.request_close(a.w)
 }
}
reconcile :: proc(u: rawptr, r: ^gm.Renderer, s: win.Gpu_Snapshot) -> bool {return true}
release :: proc(u: rawptr, r: ^gm.Renderer) {}
main :: proc() {
 a: App
 when ax.AX_TEST_POSTS {ax.test_post_observer = record_post}
 hooks := win.Retained_Hooks{live=win.Hooks{init=init, draw=draw, close=close}, disposition=disposition, reconcile=reconcile, release=release}
 fmt.eprintln("panel: starting modal run")
 result := win.run_retained(win.Config{title="Accessibility panel", width=320, height=180, utility_panel=true}, hooks, &a, 1_000_000)
 for result.status == .Pending {result = win.retirement_progress(result.owner)}
 a.w = nil
 if a.retained != nil {
  check(&a, !press(a.retained), "retained child rejects press after retirement")
  label := intrinsics.objc_send(Id, a.retained, "accessibilityLabel")
  check(&a, label != nil, "retained child remains queryable after retirement")
 }
 if a.old != nil {intrinsics.objc_send(nil, a.old, "release")}
 if a.current != nil {intrinsics.objc_send(nil, a.current, "release")}
 if a.retained != nil {intrinsics.objc_send(nil, a.retained, "release")}
 if a.foreign_view != nil {intrinsics.objc_send(nil, a.foreign_view, "release")}
 if a.foreign_a != nil {intrinsics.objc_send(nil, a.foreign_a, "release")}
 if a.foreign_b != nil {intrinsics.objc_send(nil, a.foreign_b, "release")}
 fmt.eprintfln("panel: result status=%v closed=%v failed=%v draws=%d dispositions=%d stage=%d", result.status, a.closed, a.failed, a.draws, a.dispositions, a.stage)
 if result.status != .Done || !win.result_ok(result.result) || a.failed || !a.closed || a.draws != a.dispositions || a.stage != 5 {fmt.eprintln("accessibility panel failed"); os.exit(1)}
 fmt.println("ACCESSIBILITY_PANEL_OK")
}
