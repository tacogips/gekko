// Portable state for a canvas accessibility tree.
package nodes

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_CAPACITY :: 4096
MAX_DEPTH :: 8
MAX_TEXT :: 4096
MAX_ACTIONS :: 16
MAX_VALUE_NOTICES :: 8

Role :: enum u8 {Group, Button, Text, Image, Link}
Action :: enum u8 {Press, Show_Menu}
Rect :: struct {x, y, width, height: f64}
Camera :: struct {x, y, scale: f64}
Node :: struct {
	id, parent: u64,
	role: Role,
	name, value: string,
	frame: Rect,
	order: i64,
	actions: bit_set[Action; u8],
	disabled, selected: bool,
}
Event :: struct {id: u64, action: Action}
Error :: enum u8 {None, Not_Ready, Invalid, Full, No_Parent, Fixed_Field, Has_Children, Unknown, Allocation}

Identity :: struct {id, serial: u64}
Notices :: struct {
	layout, selection: bool,
	values: [MAX_VALUE_NOTICES]Identity,
	count: int,
}

@(private) Queued :: struct {event: Event, serial: u64, cancelled: bool}
@(private) Slot :: struct {
	node: Node,
	serial, mark: u64,
	depth: int,
	children: int,
	parent_index, next_free: i32,
}

// Store owns its slots, ID index, and all text. Keep it at a stable address.
Store :: struct {
	// lifetime: the caller owns the stable Store address until destroy.
	self: ^Store,
	allocator: runtime.Allocator,
	slots: []Slot,
	index: map[u64]i32,
	free_head: i32,
	serial, pass: u64,
	in_pass: bool,
	viewport: Rect,
	camera: Camera,
	dirty: Notices,
	queue: [MAX_ACTIONS]Queued,
	head, count: int,
}

valid_text :: proc(text: string, required: bool) -> bool {
	if (required && len(text) == 0) || len(text) > MAX_TEXT || !utf8.valid_string(text) {return false}
	for byte in transmute([]u8)text {
		if byte == 0 {return false}
	}
	return true
}

@(private)
bounded :: proc(value: f64, limit: f64) -> bool {
	return !math.is_nan(value) && value >= -limit && value <= limit
}

valid_rect :: proc(rect: Rect) -> bool {
	return bounded(rect.x, 1e9) && bounded(rect.y, 1e9) &&
	       rect.width > 0 && rect.width <= 1e9 && rect.height > 0 && rect.height <= 1e9
}

init :: proc(s: ^Store, capacity: int, viewport: Rect, allocator: runtime.Allocator) -> Error {
	if s == nil || s.self != nil {return .Not_Ready}
	if capacity < 1 || capacity > MAX_CAPACITY || !valid_rect(viewport) {return .Invalid}
	slots, slots_error := make([]Slot, capacity, allocator)
	if slots_error != nil || slots == nil {return .Allocation}
	// Reserve below the runtime map's growth threshold even at full capacity.
	index, index_error := make(map[u64]i32, 2 * capacity, allocator)
	if index_error != nil || index == nil {
		delete(slots, allocator)
		return .Allocation
	}
	for &slot, i in slots {slot.next_free = i32(i + 1)}
	slots[capacity - 1].next_free = -1
	s^ = {self = s, allocator = allocator, slots = slots, index = index,
	      viewport = viewport, camera = {scale = 1}}
	return .None
}

@(private)
ready :: proc(s: ^Store) -> bool {return s != nil && s.self == s}

destroy :: proc(s: ^Store) {
	if !ready(s) {return}
	for slot in s.slots {
		delete(slot.node.name, s.allocator)
		delete(slot.node.value, s.allocator)
	}
	delete(s.index)
	delete(s.slots, s.allocator)
	s^ = {}
}

viewport :: proc(s: ^Store) -> Rect {
	if !ready(s) {return {}}
	return s.viewport
}

set_view :: proc(s: ^Store, view: Rect, camera: Camera) -> Error {
	if !ready(s) {return .Not_Ready}
	if !valid_rect(view) || !bounded(camera.x, 1e9) || !bounded(camera.y, 1e9) ||
	   !(camera.scale > 0 && camera.scale <= 1e6) {return .Invalid}
	if s.viewport != view || s.camera != camera {
		s.viewport = view
		s.camera = camera
		s.dirty.layout = true
	}
	return .None
}

find :: proc(s: ^Store, id: u64) -> (i32, bool) {
	if !ready(s) {return -1, false}
	index, ok := s.index[id]
	return index, ok
}

// The returned text borrows the slot until its next put, removal, or destroy.
get :: proc(s: ^Store, index: i32) -> (Node, u64) {
	if !ready(s) || index < 0 || int(index) >= len(s.slots) {return {}, 0}
	slot := s.slots[index]
	return slot.node, slot.serial
}

@(private)
mark_path :: proc(s: ^Store, start: i32) {
	if !s.in_pass {return}
	for index := start; index >= 0; index = s.slots[index].parent_index {
		if s.slots[index].mark == s.pass {break}
		s.slots[index].mark = s.pass
	}
}

// Reading text without a separate value uses its name as the value.
reading_value :: proc(node: Node) -> string {
	return node.name if node.role == .Text && node.value == "" else node.value
}

@(private)
mark_value :: proc(s: ^Store, identity: Identity) {
	for existing in s.dirty.values[:s.dirty.count] {
		if existing == identity {return}
	}
	if s.dirty.count == len(s.dirty.values) {return}
	s.dirty.values[s.dirty.count] = identity
	s.dirty.count += 1
}

put :: proc(s: ^Store, node: Node) -> Error {
	if !ready(s) {return .Not_Ready}
	if node.id == 0 || node.role > max(Role) || transmute(u8)node.actions & ~u8(3) != 0 ||
	   !valid_rect(node.frame) || !valid_text(node.name, true) || !valid_text(node.value, false) {return .Invalid}

	index, exists := find(s, node.id)
	parent_index: i32 = -1
	depth := 1
	if exists {
		old := s.slots[index].node
		if old.parent != node.parent || old.role != node.role {return .Fixed_Field}
		if old == node {
			mark_path(s, index)
			return .None
		}
	} else {
		if node.parent != 0 {
			found, live := find(s, node.parent)
			if !live || s.slots[found].node.role != .Group {return .No_Parent}
			parent_index = found
			depth = s.slots[found].depth + 1
			if depth > MAX_DEPTH {return .Invalid}
		}
		if s.free_head < 0 || s.serial == max(u64) {return .Full}
		index = s.free_head
	}

	// Stage only changed text so geometry-only puts never allocate.
	slot := &s.slots[index] // lifetime: s owns a fixed-length slot array until destroy.
	name_changed, value_changed := slot.node.name != node.name, slot.node.value != node.value
	copied_name, copied_value: string
	published := false
	defer {
		if !published {
			delete(copied_name, s.allocator)
			delete(copied_value, s.allocator)
		}
	}
	if name_changed {
		err: runtime.Allocator_Error
		copied_name, err = strings.clone(node.name, s.allocator)
		if err != nil || len(copied_name) != len(node.name) {return .Allocation}
	}
	if value_changed && node.value != "" {
		err: runtime.Allocator_Error
		copied_value, err = strings.clone(node.value, s.allocator)
		if err != nil || len(copied_value) != len(node.value) {return .Allocation}
	}
	if !exists {
		s.index[node.id] = index
		if _, inserted := s.index[node.id]; !inserted {return .Allocation}
		s.free_head = slot.next_free
		s.serial += 1
		slot.serial = s.serial
		slot.parent_index = parent_index
		slot.depth = depth
		if parent_index >= 0 {s.slots[parent_index].children += 1}
	}
	old := slot.node
	if !exists || old.frame != node.frame || old.order != node.order || old.name != node.name ||
	   old.disabled != node.disabled || old.actions != node.actions ||
	   (node.role == .Text && (old.value == "") != (node.value == "")) {s.dirty.layout = true}
	if old.selected != node.selected {s.dirty.selection = true}
	if exists && reading_value(old) != reading_value(node) {mark_value(s, {node.id, slot.serial})}
	if exists && (old.disabled != node.disabled || old.actions != node.actions) {
		cancel_withdrawn_actions(s, slot.serial, node)
	}
	owned := node
	owned.name = copied_name if name_changed else old.name
	owned.value = copied_value if value_changed else old.value
	slot.node = owned
	published = true
	mark_path(s, index)
	if name_changed {delete(old.name, s.allocator)}
	if value_changed {delete(old.value, s.allocator)}
	return .None
}

@(private)
drop :: proc(s: ^Store, index: i32) {
	slot := &s.slots[index] // lifetime: s owns the fixed-length slots.
	parent := slot.parent_index
	if parent >= 0 && s.slots[parent].serial != 0 {s.slots[parent].children -= 1}
	if slot.node.selected {s.dirty.selection = true}
	s.dirty.layout = true
	retired := slot.node
	delete_key(&s.index, retired.id)
	slot^ = {next_free = s.free_head}
	s.free_head = index
	delete(retired.name, s.allocator)
	delete(retired.value, s.allocator)
}

remove :: proc(s: ^Store, id: u64) -> (i32, Error) {
	if !ready(s) {return -1, .Not_Ready}
	index, ok := find(s, id)
	if !ok {return -1, .Unknown}
	if s.slots[index].children != 0 {return -1, .Has_Children}
	drop(s, index)
	return index, .None
}

begin_pass :: proc(s: ^Store) -> bool {
	if !ready(s) || s.in_pass || s.pass == max(u64) {return false}
	s.pass += 1
	s.in_pass = true
	return true
}

// out must have room for the store's capacity. It receives the retired slots.
end_pass :: proc(s: ^Store, out: []i32) -> (int, bool) {
	if !ready(s) || !s.in_pass || len(out) < len(s.slots) {return 0, false}
	count := 0
	for slot, i in s.slots {
		if slot.serial == 0 || slot.mark == s.pass {continue}
		out[count] = i32(i)
		count += 1
		drop(s, i32(i))
	}
	s.in_pass = false
	return count, true
}

take_notices :: proc(s: ^Store) -> Notices {
	if !ready(s) {return {}}
	notices := s.dirty
	s.dirty = {}
	return notices
}

@(private)
clip :: proc(s: ^Store, frame: Rect) -> Rect {
	v, c := s.viewport, s.camera
	x := v.x + (frame.x - c.x) * c.scale
	y := v.y + (frame.y - c.y) * c.scale
	left, top := max(x, v.x), max(y, v.y)
	right := min(x + frame.width * c.scale, v.x + v.width)
	bottom := min(y + frame.height * c.scale, v.y + v.height)
	if right <= left || bottom <= top {return {}}
	return {left, top, right - left, bottom - top}
}

frame :: proc(s: ^Store, index: i32) -> Rect {
	node, serial := get(s, index)
	if serial == 0 {return {}}
	rect := clip(s, node.frame)
	if rect.width == 0 {return {}}
	for parent := s.slots[index].parent_index; parent >= 0; parent = s.slots[parent].parent_index {
		if clip(s, s.slots[parent].node.frame).width == 0 {return {}}
	}
	return rect
}

@(private) Ordered :: struct {index: i32, order: i64, serial: u64}

children :: proc(s: ^Store, parent: u64, out: []i32) -> int {
	if !ready(s) {return 0}
	ordered: [MAX_CAPACITY]Ordered
	count := 0
	for slot, i in s.slots {
		if slot.serial == 0 || slot.node.parent != parent || frame(s, i32(i)).width == 0 {continue}
		ordered[count] = {i32(i), slot.node.order, slot.serial}
		count += 1
	}
	slice.sort_by(ordered[:count], proc(a, b: Ordered) -> bool {
		return a.order < b.order || (a.order == b.order && a.serial < b.serial)
	})
	count = min(count, len(out))
	for entry, i in ordered[:count] {out[i] = entry.index}
	return count
}

@(private)
cancel_withdrawn_actions :: proc(s: ^Store, serial: u64, node: Node) {
	for offset in 0..<s.count {
		queued := &s.queue[(s.head + offset) % len(s.queue)] // lifetime: s owns the inline queue.
		if queued.serial == serial && (node.disabled || !(queued.event.action in node.actions)) {
			queued.cancelled = true
		}
	}
}

action_allowed :: proc(s: ^Store, index: i32, action: Action) -> bool {
	node, serial := get(s, index)
	return serial != 0 && action <= max(Action) && !node.disabled && action in node.actions
}

submit_action :: proc(s: ^Store, index: i32, action: Action) -> bool {
	if !action_allowed(s, index, action) || s.count == len(s.queue) || frame(s, index).width == 0 {return false}
	slot := s.slots[index]
	s.queue[(s.head + s.count) % len(s.queue)] = {event = {slot.node.id, action}, serial = slot.serial}
	s.count += 1
	return true
}

next_action :: proc(s: ^Store) -> (Event, bool) {
	if !ready(s) {return {}, false}
	for s.count > 0 {
		queued := s.queue[s.head]
		s.head = (s.head + 1) % len(s.queue)
		s.count -= 1
		if queued.cancelled {continue}
		index, found := find(s, queued.event.id)
		if found && s.slots[index].serial == queued.serial && action_allowed(s, index, queued.event.action) {
			return queued.event, true
		}
	}
	return {}, false
}
