#+build darwin
package accessibility

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import "nodes"

MAX_CANVASES :: 4

Canvas_Role :: nodes.Role
Canvas_Action :: nodes.Action
Canvas_Rect :: nodes.Rect
Canvas_Camera :: nodes.Camera
Canvas_Node :: nodes.Node
Canvas_Event :: nodes.Event
Canvas_Error :: nodes.Error

// Keep the canvas at a stable address until it or its bridge is detached.
// Like Bridge, the canvas is main-thread only and is initially zeroed.
Canvas :: distinct [((size_of(Canvas_State) + 7) / 8)]u64

@(private)
Canvas_State :: struct {
	// lifetime: the calling host owns these addresses until either side detaches.
	self: rawptr,
	bridge: ^Bridge,
	allocator: runtime.Allocator,
	store: nodes.Store,
	name: string,
	root: rawptr,
	objects: []rawptr,
	// lifetime: View_State owns this token until all of its canvases detach.
	attachment: rawptr,
	bridge_slot: int,
}

@(private)
canvas_state :: proc(c: ^Canvas) -> ^Canvas_State {return cast(^Canvas_State)c}

@(private)
canvas_ready :: proc(c: ^Canvas) -> bool {
	return c != nil && NS.Thread.isMainThreadStatic() && canvas_state(c).self == rawptr(c) && bridge_ready(canvas_state(c).bridge)
}

canvas_attach :: proc(c: ^Canvas, b: ^Bridge, name: string, viewport: Canvas_Rect, capacity: int, allocator := context.allocator) -> Canvas_Error {
	if !bridge_ready(b) || c == nil || canvas_state(c).self != nil {return .Not_Ready}
	if !nodes.valid_text(name, true) || !nodes.valid_rect(viewport) ||
	   capacity < 1 || capacity > nodes.MAX_CAPACITY {return .Invalid}
	bs := bridge_state(b)
	slot := -1
	for current, i in bs.canvases {
		if current == nil {slot = i; break}
	}
	if slot < 0 {return .Full}

	bs.busy = true
	defer bs.busy = false
	label, label_error := strings.clone(name, allocator)
	if label_error != nil || len(label) != len(name) {return .Allocation}
	objects, objects_error := make([]rawptr, capacity, allocator)
	if objects_error != nil || objects == nil {
		delete(label, allocator)
		return .Allocation
	}
	s := canvas_state(c)
	if err := nodes.init(&s.store, capacity, viewport, allocator); err != .None {
		delete(objects, allocator)
		delete(label, allocator)
		return err
	}
	s.self, s.bridge, s.allocator = rawptr(c), b, allocator
	s.name, s.objects, s.bridge_slot = label, objects, slot
	s.attachment = (cast(^View_State)bs.native).attachment
	bs.canvases[slot] = rawptr(c)
	layout_changed(NSAccessibilityUnignoredAncestor(bs.view), nil)
	return .None
}

@(private)
canvas_detach_ready :: proc(s: ^Canvas_State) {
	c := cast(^Canvas)s.self // lifetime: host's canvas is valid until this call clears it.
	bs := bridge_state(s.bridge)
	bs.canvases[s.bridge_slot] = nil
	s.self = nil
	for &object in s.objects {canvas_revoke(&object)}
	canvas_revoke(&s.root)
	nodes.destroy(&s.store)
	delete(s.objects, s.allocator)
	delete(s.name, s.allocator)
	c^ = {}
	layout_changed(NSAccessibilityUnignoredAncestor(bs.view), nil)
}

canvas_detach :: proc(c: ^Canvas) -> bool {
	if !canvas_ready(c) {return false}
	s := canvas_state(c)
	bs := bridge_state(s.bridge)
	bs.busy = true
	defer bs.busy = false
	canvas_detach_ready(s)
	return true
}

canvas_set_view :: proc(c: ^Canvas, viewport: Canvas_Rect, camera: Canvas_Camera) -> Canvas_Error {
	if !canvas_ready(c) {return .Not_Ready}
	return nodes.set_view(&canvas_state(c).store, viewport, camera)
}

canvas_put :: proc(c: ^Canvas, node: Canvas_Node) -> Canvas_Error {
	if !canvas_ready(c) {return .Not_Ready}
	s := canvas_state(c)
	bs := bridge_state(s.bridge)
	bs.busy = true
	defer bs.busy = false
	return nodes.put(&s.store, node)
}

canvas_remove :: proc(c: ^Canvas, id: u64) -> Canvas_Error {
	if !canvas_ready(c) {return .Not_Ready}
	s := canvas_state(c)
	bs := bridge_state(s.bridge)
	bs.busy = true
	defer bs.busy = false
	index, err := nodes.remove(&s.store, id)
	if err == .None {canvas_revoke(&s.objects[index])}
	return err
}

canvas_begin_pass :: proc(c: ^Canvas) -> bool {
	return canvas_ready(c) && nodes.begin_pass(&canvas_state(c).store)
}

canvas_end_pass :: proc(c: ^Canvas) -> (removed: int, ok: bool) {
	if !canvas_ready(c) {return 0, false}
	s := canvas_state(c)
	bs := bridge_state(s.bridge)
	bs.busy = true
	defer bs.busy = false
	retired: [nodes.MAX_CAPACITY]i32
	count, ended := nodes.end_pass(&s.store, retired[:])
	if !ended {return 0, false}
	for index in retired[:count] {canvas_revoke(&s.objects[index])}
	return count, true
}

canvas_commit :: proc(c: ^Canvas, settled := true) -> bool {
	if !canvas_ready(c) {return false}
	if !settled {return true}
	s := canvas_state(c)
	bs := bridge_state(s.bridge)
	bs.busy = true
	defer bs.busy = false
	dirty := nodes.take_notices(&s.store)
	if s.root == nil {return true}
	if dirty.layout {post_notification(s.root, "AXLayoutChanged")}
	if dirty.selection {post_notification(s.root, "AXSelectedChildrenChanged")}
	for identity in dirty.values[:dirty.count] {
		index, found := nodes.find(&s.store, identity.id)
		if !found || s.objects[index] == nil {continue}
		_, serial := nodes.get(&s.store, index)
		if serial == identity.serial {post_notification(s.objects[index], "AXValueChanged")}
	}
	return true
}

canvas_next_action :: proc(c: ^Canvas) -> (Canvas_Event, bool) {
	if !canvas_ready(c) {return {}, false}
	return nodes.next_action(&canvas_state(c).store)
}

@(private)
append_canvas_roots :: proc(b: ^Bridge, result: rawptr) {
	if result == nil {return}
	for c in bridge_state(b).canvases {
		if c == nil {continue}
		root := canvas_object(canvas_state(cast(^Canvas)c), CANVAS_ROOT)
		if root != nil {intrinsics.objc_send(nil, cast(^NS.Object)(result), "addObject:", root)}
	}
}
