#+build darwin
#+test
package gekko_spawn_attrs

// Scripted posix_spawnattr calls: order, values, unwinding and both error codes. No process is
// started.

import "core:testing"

@(private = "file")
Call :: struct {
	op:    Operation,
	value: i64,
	slot:  ^rawptr,
}

@(private = "file")
Script :: struct {
	calls:        [16]Call,
	n:            int,
	fail:         Operation,
	code:         i32, // returned by `fail`
	destroy_code: i32,
}

@(private = "file", thread_local)
script: Script

@(private = "file")
record :: proc(op: Operation, slot: ^rawptr, value: i64) -> i32 {
	script.calls[script.n] = {op, value, slot}
	script.n += 1
	if op == .Destroy {
		return script.destroy_code
	}
	return script.code if script.fail == op else 0
}

@(private = "file")
fake := Native_Ops {
	init = proc(slot: ^rawptr) -> i32 {return record(.Init, slot, 0)},
	set_flags = proc(slot: ^rawptr, flags: i16) -> i32 {return record(.Set_Flags, slot, i64(flags))},
	set_group = proc(slot: ^rawptr, group: i32) -> i32 {return record(.Set_Process_Group, slot, i64(group))},
	set_default = proc(slot: ^rawptr, mask: u32) -> i32 {return record(.Set_Default_Signals, slot, i64(mask))},
	set_blocked = proc(slot: ^rawptr, mask: u32) -> i32 {return record(.Set_Blocked_Signals, slot, i64(mask))},
	destroy = proc(slot: ^rawptr) -> i32 {return record(.Destroy, slot, 0)},
}

@(private = "file")
destroys :: proc() -> (n: int) {
	for call in script.calls[:script.n] {
		n += 1 if call.op == .Destroy else 0
	}
	return
}

@(test)
init_orders_the_calls_and_borrows_one_slot :: proc(t: ^testing.T) {
	ops_seam = &fake
	defer ops_seam = nil
	script = {}
	attrs: Attrs
	testing.expect_value(t, attrs_init(&attrs, DEFAULT_CONFIG), Error{})
	want := [5]Call {
		{.Init, 0, &attrs.native},
		{.Set_Flags, 0x400e, &attrs.native},
		{.Set_Process_Group, 0, &attrs.native},
		{.Set_Default_Signals, 0xffff_ffff, &attrs.native},
		{.Set_Blocked_Signals, 0, &attrs.native},
	}
	testing.expect_value(t, script.n, len(want))
	for call, i in want {
		testing.expect_value(t, script.calls[i], call)
	}
	slot, err := attrs_borrow(&attrs)
	testing.expect_value(t, err, Error{})
	testing.expect(t, slot == &attrs.native)

	// Double init and a copied owner make no native call.
	testing.expect_value(t, attrs_init(&attrs, DEFAULT_CONFIG).status, Status.Already_Initialized)
	copied := attrs
	testing.expect_value(t, attrs_init(&copied, DEFAULT_CONFIG).status, Status.Copied_Owner)
	testing.expect_value(t, attrs_destroy(&copied).status, Status.Copied_Owner)
	stale, stale_err := attrs_borrow(&copied)
	testing.expect(t, stale == nil)
	testing.expect_value(t, stale_err.status, Status.Copied_Owner)
	testing.expect_value(t, script.n, 5)

	testing.expect_value(t, attrs_destroy(&attrs), Error{})
	testing.expect_value(t, attrs_destroy(&attrs), Error{})
	testing.expect_value(t, destroys(), 1)
	testing.expect(t, attrs == {})
	testing.expect_value(t, attrs_init(nil, DEFAULT_CONFIG).status, Status.Nil_Owner)
	testing.expect_value(t, attrs_destroy(nil).status, Status.Nil_Owner)
	_, nil_err := attrs_borrow(nil)
	testing.expect_value(t, nil_err.status, Status.Nil_Owner)

	script = {}
	testing.expect_value(t, attrs_init(&attrs, {group = 7, default_signals = 0x10, blocked_signals = 0x20}), Error{})
	testing.expect_value(t, script.calls[2].value, 7)
	testing.expect_value(t, script.calls[3].value, 0x10)
	testing.expect_value(t, script.calls[4].value, 0x20)
	testing.expect_value(t, attrs_destroy(&attrs), Error{})
}

@(test)
each_failed_step_unwinds_once :: proc(t: ^testing.T) {
	ops_seam = &fake
	defer ops_seam = nil
	steps := [5]Operation{.Init, .Set_Flags, .Set_Process_Group, .Set_Default_Signals, .Set_Blocked_Signals}
	for op, i in steps {
		for destroy_code in ([2]i32{0, 9}) {
			script = {fail = op, code = 22, destroy_code = destroy_code}
			attrs: Attrs
			err := attrs_init(&attrs, DEFAULT_CONFIG)
			want_cleanup := i32(0) if op == .Init else destroy_code
			testing.expect_value(t, err, Error{.Native, op, 22, want_cleanup})
			testing.expect_value(t, destroys(), 0 if op == .Init else 1)
			testing.expect_value(t, script.n, i + 1 + (0 if op == .Init else 1))
			testing.expect(t, attrs == {})
			slot, borrow_err := attrs_borrow(&attrs)
			testing.expect(t, slot == nil)
			testing.expect_value(t, borrow_err.status, Status.Not_Initialized)
			testing.expect_value(t, attrs_destroy(&attrs), Error{})
			testing.expect_value(t, destroys(), 0 if op == .Init else 1)
		}
	}
}

// What an adapter does with the owner: borrow for one launch, then destroy whatever happened.
@(test)
launch_outcomes_keep_both_results :: proc(t: ^testing.T) {
	ops_seam = &fake
	defer ops_seam = nil
	launch :: proc(t: ^testing.T, spawn_code: i32) -> (pid: int, code: i32, cleanup: Error) {
		attrs: Attrs
		testing.expect_value(t, attrs_init(&attrs, DEFAULT_CONFIG), Error{})
		slot, err := attrs_borrow(&attrs)
		testing.expect(t, err == {} && slot != nil)
		if spawn_code == 0 {
			pid = 4242
		}
		return pid, spawn_code, attrs_destroy(&attrs)
	}
	script = {}
	pid, code, cleanup := launch(t, 2)
	testing.expect(t, pid == 0 && code == 2 && cleanup == {})
	testing.expect_value(t, destroys(), 1)
	script = {destroy_code = 9}
	pid, code, cleanup = launch(t, 0)
	testing.expect(t, pid == 4242 && code == 0, "a cleanup failure must not lose the live child")
	testing.expect_value(t, cleanup, Error{.Native, .Destroy, 9, 0})
	testing.expect_value(t, destroys(), 1)
}
