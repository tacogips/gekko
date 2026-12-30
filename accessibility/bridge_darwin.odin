#+build darwin
package accessibility

import "base:runtime"
import "core:math"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import win "../window"

MAX_ELEMENTS :: 64
Press_Wake :: #type proc(user: rawptr)

Role :: enum u8 {
 Checkbox, // AXCheckBox; the value is checked
 Menu_Item, // AXMenuItem: a row of a menu
 Button, // AXButton: a row or control of any other popup
 Group, // AXGroup: a popup or section; other elements name it as parent
 Text, // AXStaticText: read, never pressed; the name is its value
}

// Element describes a top-left-origin rectangle in view points.
Element :: struct {
 id: u64,
 name: string,
 x, y, width, height: f64,
 checked, enabled: bool,
 role: Role,
 selected: bool, // the highlighted row; not for Checkbox
 parent: u64, // 0: the view. Otherwise the id of a Group earlier in the same slice
}
Checkbox :: Element

// Bridge must remain at a stable address from attach until detach. All calls
// are main-thread only. Detach in the window close hook while its view is live.
// Opaque, naturally aligned caller-owned storage. Its layout is private to this package.
Bridge :: distinct [((size_of(Bridge_State) + 7) / 8)]u64

@(private)
Bridge_State :: struct {
 owner: rawptr,
 view: rawptr,
 native: rawptr,
 busy: bool,
 has_generation: bool,
 has_snapshot: bool,
 generation: u64,
 count: int,
 boxes: [MAX_ELEMENTS]Element,
 queue: Press_Queue,
 wake: Press_Wake,
 // lifetime: the host owns wake_user until replacement or detach.
 wake_user: rawptr,
 // lifetime: canvas hosts keep stable storage until either side detaches.
 canvases: [MAX_CANVASES]rawptr,
 allocator: runtime.Allocator,
}

@(private)
bridge_state :: proc(b: ^Bridge) -> ^Bridge_State {
 return cast(^Bridge_State)b
}

// Native adapter contract (implemented in the companion Darwin native pass):
// native_attach(^Bridge, rawptr) -> bool installs atomically and sets native;
// native_publish(^Bridge, u64, []Checkbox) -> bool stages and commits atomically,
// revoking old identities before release and posting the prescribed notifications;
// native_invalidate(^Bridge) revokes current identities without allocation;
// native_detach(^Bridge) restores the view and posts the populated detach notification.
// Native press callbacks check bridge ownership, busy, current object identity,
// generation and enabled state with press_allowed before enqueue_press.

attach :: proc(b: ^Bridge, w: ^win.Window) -> bool {
 if w == nil || !NS.Thread.isMainThreadStatic() {return false}
 return attach_view(b, rawptr(win.native_view(w)))
}

when ODIN_TEST {
 // Allows external native tests to use an offscreen NSView without a renderer.
 test_attach_view :: proc(b: ^Bridge, view: rawptr) -> bool {return attach_view(b, view)}
}

@(private)
attach_view :: proc(b: ^Bridge, view: rawptr) -> bool {
 if b == nil || view == nil || !NS.Thread.isMainThreadStatic() || bridge_state(b).owner != nil || bridge_state(b).busy {return false}
 bridge_state(b).busy = true
 if !native_attach(b, view) {bridge_state(b).busy = false; return false}
 bridge_state(b).view = view
 bridge_state(b).owner = rawptr(b)
 bridge_state(b).allocator = runtime.heap_allocator()
 bridge_state(b).busy = false
 return true
}

@(private)
bridge_ready :: proc(b: ^Bridge) -> bool {
 if b == nil || !NS.Thread.isMainThreadStatic() || bridge_state(b).owner != rawptr(b) || bridge_state(b).busy {return false}
 s := cast(^View_State)bridge_state(b).native
 return s != nil && s.traversals == 0
}

@(private)
clear_boxes :: proc(b: ^Bridge) {
 for i in 0..<bridge_state(b).count {delete(bridge_state(b).boxes[i].name, bridge_state(b).allocator); bridge_state(b).boxes[i] = {}}
 bridge_state(b).count = 0
 bridge_state(b).has_snapshot = false
}

detach :: proc(b: ^Bridge) -> bool {
 if !bridge_ready(b) {return false}
 bridge_state(b).busy = true
 for c in bridge_state(b).canvases {if c != nil {canvas_detach_ready(canvas_state(cast(^Canvas)c))}}
 native_detach(b)
 clear_boxes(b)
 b^ = {}
 return true
}

@(private)
valid_checkbox :: proc(c: Checkbox) -> bool {
 if len(c.name) == 0 || !utf8.valid_string(c.name) {return false}
 for codepoint in c.name {if codepoint == 0 {return false}}
 for v in ([4]f64{c.x, c.y, c.width, c.height}) {
  if math.is_nan(v) || math.is_inf(v) {return false}
 }
 if c.role > max(Role) || c.role == .Checkbox && c.selected || c.role != .Checkbox && c.checked {return false}
 if (c.role == .Group || c.role == .Text) && c.selected {return false}
 return c.width > 0 && c.height > 0
}

// A parent is a group earlier in the same publication, so there is no cycle and
// no orphan. An element with id 0 cannot be a parent.
@(private)
valid_parents :: proc(boxes: []Checkbox) -> bool {
 for c, i in boxes {
  if c.parent == 0 {continue}
  found := false
  for earlier in boxes[:i] {
   if earlier.id == c.parent {found = earlier.role == .Group; break}
  }
  if !found {return false}
 }
 return true
}

@(private)
same_checkbox :: proc(a, b: Checkbox) -> bool {
 return a.id == b.id && a.name == b.name && a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height && a.checked == b.checked && a.enabled == b.enabled && a.role == b.role && a.selected == b.selected && a.parent == b.parent
}

// publish copies its inputs. A failed publication leaves the previous snapshot
// intact. Replaying the exact current snapshot at its generation is a no-op.
publish :: proc(b: ^Bridge, generation: u64, boxes: []Checkbox) -> bool {
 if !bridge_ready(b) || len(boxes) > len(bridge_state(b).boxes) {if AX_TEST_POSTS {fmt.eprintln("panel: publish rejected bridge readiness or count")}; return false}
 for c, i in boxes {
  if !valid_checkbox(c) {if AX_TEST_POSTS {fmt.eprintfln("panel: publish rejected invalid checkbox %d", i)}; return false}
  for j in 0..<i {if boxes[j].id == c.id {return false}}
 }
 if !valid_parents(boxes) {if AX_TEST_POSTS {fmt.eprintln("panel: publish rejected an invalid parent")}; return false}
 if bridge_state(b).has_generation && generation <= bridge_state(b).generation {
  if generation != bridge_state(b).generation || !bridge_state(b).has_snapshot || len(boxes) != bridge_state(b).count {return false}
  for c, i in boxes {if !same_checkbox(c, bridge_state(b).boxes[i]) {return false}}
  return true
 }
 bridge_state(b).busy = true
 defer bridge_state(b).busy = false
 candidate: [MAX_ELEMENTS]Element
 copied := 0
 defer {for i in 0..<copied {delete(candidate[i].name, bridge_state(b).allocator)}}
 for c, i in boxes {
  candidate[i] = c
  candidate[i].name = strings.clone(c.name, bridge_state(b).allocator)
  if len(candidate[i].name) != len(c.name) {if AX_TEST_POSTS {fmt.eprintfln("panel: publish name copy failed %d", i)}; return false}
  copied += 1
 }
 if !native_publish(b, generation, candidate[:len(boxes)]) {if AX_TEST_POSTS {fmt.eprintln("panel: native publication failed")}; return false}
 clear_boxes(b)
 bridge_state(b).boxes = candidate
 bridge_state(b).count = len(boxes)
 copied = 0
 bridge_state(b).generation = generation
 bridge_state(b).has_generation = true
 bridge_state(b).has_snapshot = true
 return true
}

// invalidate preserves the generation high-water mark and accepted presses.
invalidate :: proc(b: ^Bridge) -> bool {
 if !bridge_ready(b) {return false}
 bridge_state(b).busy = true
 populated := bridge_state(b).count > 0
 native_invalidate(b)
 clear_boxes(b)
 if populated {layout_changed(NSAccessibilityUnignoredAncestor(bridge_state(b).view), nil)}
 bridge_state(b).busy = false
 return true
}

next_press :: proc(b: ^Bridge) -> (Press, bool) {
 if !bridge_ready(b) {return {}, false}
 return dequeue_press(&bridge_state(b).queue)
}

// Example: keep Bridge in stable window-owned storage; attach after creation.
// Stage []Checkbox{{id = 1, name = "One", width = 20, height = 20, enabled = true},
//                  {id = 2, name = "Two", x = 30, width = 20, height = 20, enabled = true}}.
// In the frame disposition callback discard staging on abandonment; after a
// submission publish a fresh generation, invalidating on failure. Drain
// next_press and apply only events for the last successfully published frame.
// Call detach from the close hook before the window tears down its view.

// Installs a synchronous wake invoked after an accessibility action is queued.
// The host owns user until replacement or detach. The callback must not close
// the window; bridge and canvas API calls are refused while it runs.
wake_on_press :: proc(b: ^Bridge, call: Press_Wake, user: rawptr) -> bool {
 if !bridge_ready(b) {return false}
 bridge_state(b).wake = call
 bridge_state(b).wake_user = user if call != nil else nil
 return true
}

@(private)
wake_host :: proc(b: ^Bridge) {
 s := bridge_state(b)
 if s.wake == nil {return}
 s.busy = true
 defer s.busy = false
 s.wake(s.wake_user)
}
