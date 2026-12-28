#+test
package nodes

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"

@(private) TEST_VIEW :: Rect{100, 50, 200, 100}

@(private)
test_node :: proc(id: u64) -> Node {
	return {id = id, name = "Card", role = .Button, frame = {20, 30, 40, 10}, actions = {.Press}}
}

@(test)
camera_clip_and_reading_order :: proc(t: ^testing.T) {
	s: Store
	if !testing.expect_value(t, init(&s, 5, TEST_VIEW, context.allocator), Error.None) {return}
	defer destroy(&s)
	group := Node{id = 1, role = .Group, name = "Group", frame = {10, 20, 100, 40}}
	testing.expect_value(t, put(&s, group), Error.None)
	first := test_node(2)
	first.parent = 1
	first.order = 7
	second, third := first, first
	second.id, third.id, third.order = 3, 4, -1
	for node in ([3]Node{first, second, third}) {testing.expect_value(t, put(&s, node), Error.None)}
	first_index, found := find(&s, 2)
	if !testing.expect(t, found) {return}
	second_index, _ := find(&s, 3)
	third_index, _ := find(&s, 4)
	indices: [5]i32
	testing.expect_value(t, set_view(&s, TEST_VIEW, {10, 20, 2}), Error.None)
	testing.expect_value(t, frame(&s, first_index), Rect{120, 70, 80, 20})
	testing.expect_value(t, children(&s, 1, indices[:]), 3)
	testing.expect_value(t, indices[0], third_index)
	testing.expect_value(t, indices[1], first_index)
	testing.expect_value(t, indices[2], second_index)
	testing.expect_value(t, set_view(&s, TEST_VIEW, {60, 20, 2}), Error.None)
	testing.expect_value(t, frame(&s, first_index), Rect{})
	testing.expect_value(t, children(&s, 1, indices[:]), 0)
	testing.expect_value(t, set_view(&s, TEST_VIEW, {59, 20, 2}), Error.None)
	testing.expect_value(t, frame(&s, first_index), Rect{100, 70, 2, 20})
	group.frame.x = 400
	testing.expect_value(t, put(&s, group), Error.None)
	testing.expect_value(t, frame(&s, first_index), Rect{})
}

@(test)
queued_identity_revoked :: proc(t: ^testing.T) {
	s: Store
	if !testing.expect_value(t, init(&s, 1, TEST_VIEW, context.allocator), Error.None) {return}
	defer destroy(&s)
	node := test_node(7)
	node.actions = {.Press, .Show_Menu}
	testing.expect_value(t, put(&s, node), Error.None)
	index, _ := find(&s, 7)
	testing.expect(t, submit_action(&s, index, .Press))
	_, err := remove(&s, 7)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, put(&s, node), Error.None)
	index, _ = find(&s, 7)
	_, old := next_action(&s)
	testing.expect(t, !old, "reused id must not deliver a stale press")
	testing.expect(t, submit_action(&s, index, .Show_Menu))
	event, ok := next_action(&s)
	testing.expect(t, ok && event == (Event{7, .Show_Menu}))
	testing.expect(t, submit_action(&s, index, .Press))
	node.disabled = true
	testing.expect_value(t, put(&s, node), Error.None)
	testing.expect(t, !submit_action(&s, index, .Press))
	node.disabled = false
	testing.expect_value(t, put(&s, node), Error.None)
	_, ok = next_action(&s)
	testing.expect(t, !ok, "re-enabling a node must not deliver a withdrawn press")
	testing.expect(t, submit_action(&s, index, .Press))
	node.actions = {.Show_Menu}
	testing.expect_value(t, put(&s, node), Error.None)
	_, ok = next_action(&s)
	testing.expect(t, !ok)
}

@(test)
pass_keeps_ancestors :: proc(t: ^testing.T) {
	s: Store
	if !testing.expect_value(t, init(&s, 4, TEST_VIEW, context.allocator), Error.None) {return}
	defer destroy(&s)
	group := test_node(1)
	group.role = .Group
	testing.expect_value(t, put(&s, group), Error.None)
	two, three := test_node(2), test_node(3)
	two.parent, three.parent = 1, 1
	for node in ([3]Node{two, three, test_node(4)}) {testing.expect_value(t, put(&s, node), Error.None)}
	testing.expect(t, begin_pass(&s))
	testing.expect(t, !begin_pass(&s))
	testing.expect_value(t, put(&s, two), Error.None)
	removed: [4]i32
	count, ok := end_pass(&s, removed[:])
	testing.expect(t, ok && count == 2)
	for id in ([4]u64{1, 2, 3, 4}) {
		_, found := find(&s, id)
		testing.expect_value(t, found, id <= 2)
	}
	testing.expect(t, begin_pass(&s))
	count, ok = end_pass(&s, removed[:])
	testing.expect(t, ok && count == 2)
	testing.expect_value(t, len(s.index), 0)
}

@(private)
Budget :: struct {backing: runtime.Allocator, remaining: int}

@(private)
allocate_with_budget :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
                             old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	b := cast(^Budget)data // lifetime: the test keeps its budget alive until destroy.
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.remaining == 0 {return nil, .Out_Of_Memory}
		b.remaining -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
allocation_rollback :: proc(t: ^testing.T) {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	for limit in 0..<3 {
		budget := Budget{backing, limit}
		// lifetime: the loop owns budget for this store's entire lifetime.
		allocator := runtime.Allocator{allocate_with_budget, &budget}
		s: Store
		result := init(&s, 1, TEST_VIEW, allocator)
		testing.expect_value(t, result, Error.None if limit == 2 else Error.Allocation)
		destroy(&s)
		testing.expect_value(t, len(tracking.allocation_map), 0)
	}
	budget := Budget{backing, 10}
	// lifetime: the test owns budget until the store is destroyed.
	allocator := runtime.Allocator{allocate_with_budget, &budget}
	s: Store
	if !testing.expect_value(t, init(&s, 1, TEST_VIEW, allocator), Error.None) {return}
	baseline := len(tracking.allocation_map)
	before := test_node(1)
	before.value = "Old value"
	after := before
	after.name, after.value = "New name", "New value"
	for limit in 0..<2 {
		budget.remaining = limit
		testing.expect_value(t, put(&s, before), Error.Allocation)
		testing.expect_value(t, len(s.index), 0)
		testing.expect_value(t, len(tracking.allocation_map), baseline)
	}
	budget.remaining = 2
	testing.expect_value(t, put(&s, before), Error.None)
	_ = take_notices(&s)
	index, _ := find(&s, before.id)
	for limit in 0..<2 {
		budget.remaining = limit
		testing.expect_value(t, put(&s, after), Error.Allocation)
		current, _ := get(&s, index)
		testing.expect_value(t, current, before)
		testing.expect_value(t, take_notices(&s), Notices{})
		testing.expect_value(t, len(tracking.allocation_map), baseline + 2)
	}
	budget.remaining = 0
	before.frame.x += 1
	testing.expect(t, put(&s, before) == .None, "moving an element must not allocate")
	budget.remaining = 2
	testing.expect_value(t, put(&s, after), Error.None)
	destroy(&s)
	testing.expect_value(t, len(tracking.allocation_map), 0)
	testing.expect_value(t, len(tracking.bad_free_array), 0)
}

@(test)
limits_and_fixed_fields :: proc(t: ^testing.T) {
	s: Store
	testing.expect_value(t, init(&s, 0, TEST_VIEW, context.allocator), Error.Invalid)
	testing.expect_value(t, init(&s, 4097, TEST_VIEW, context.allocator), Error.Invalid)
	if !testing.expect_value(t, init(&s, 4096, TEST_VIEW, context.allocator), Error.None) {return}
	defer destroy(&s)
	testing.expect_value(t, set_view(&s, TEST_VIEW, {0, 0, 0}), Error.Invalid)
	testing.expect_value(t, set_view(&s, TEST_VIEW, {math.nan_f64(), 0, 1}), Error.Invalid)
	group := test_node(1)
	group.role = .Group
	for id: u64 = 1; id <= 9; id += 1 {
		group.id, group.parent = id, id - 1
		testing.expect_value(t, put(&s, group), Error.None if id <= 8 else Error.Invalid)
	}
	group.id, group.parent = 1, 0
	group.role = .Image
	testing.expect_value(t, put(&s, group), Error.Fixed_Field)
	group.role, group.parent = .Group, 2
	testing.expect_value(t, put(&s, group), Error.Fixed_Field)
	group.id, group.parent = 10, 11
	testing.expect_value(t, put(&s, group), Error.No_Parent)
	group.parent, group.frame.x = 0, math.nan_f64()
	testing.expect_value(t, put(&s, group), Error.Invalid)
	_, err := remove(&s, 1)
	testing.expect_value(t, err, Error.Has_Children)
	testing.expect_value(t, len(s.index), 8)
}

@(test)
notices_are_bounded_and_coalesced :: proc(t: ^testing.T) {
	s: Store
	if !testing.expect_value(t, init(&s, 10, TEST_VIEW, context.allocator), Error.None) {return}
	defer destroy(&s)
	for id: u64 = 1; id <= 10; id += 1 {testing.expect_value(t, put(&s, test_node(id)), Error.None)}
	initial := take_notices(&s)
	testing.expect_value(t, initial, Notices{layout = true})
	for id: u64 = 1; id <= 10; id += 1 {
		node := test_node(id)
		node.value, node.selected = "New", true
		testing.expect_value(t, put(&s, node), Error.None)
		testing.expect_value(t, put(&s, node), Error.None)
		node.value = "Newer"
		testing.expect_value(t, put(&s, node), Error.None)
	}
	testing.expect_value(t, set_view(&s, TEST_VIEW, {3, 4, 1}), Error.None)
	dirty := take_notices(&s)
	testing.expect(t, dirty.layout && dirty.selection)
	testing.expect_value(t, dirty.count, 8)
	for identity, i in dirty.values {
		testing.expect_value(t, identity.id, u64(i + 1))
	}
	testing.expect_value(t, take_notices(&s), Notices{})
}
