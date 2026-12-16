#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(private = "file")
valid :: proc() -> Layout_Input {
	return {fourcc = FOURCC_BGRA, width = 3, height = 2, pitch = 16, data_size = 28, has_surface = true}
}

@(test)
test_layout_exact_span_boundary :: proc(t: ^testing.T) {
	v := valid()
	p := plan_layout(v)
	testing.expect_value(t, p.status, Status.Ok)
	testing.expect_value(t, p.path, Path.Direct)
	testing.expect_value(t, p.row, u64(12))
	testing.expect_value(t, p.packed, u64(24))
	testing.expect_value(t, p.span, u64(28))
	v.data_size = 27
	testing.expect_value(t, plan_layout(v).status, Status.Layout)
	v.data_size = 29
	testing.expect_value(t, plan_layout(v).status, Status.Ok)
}

@(test)
test_layout_precedence_and_failure_zero :: proc(t: ^testing.T) {
	v := valid()
	v.policy = 2
	v.fourcc = 0
	testing.expect_value(t, plan_layout(v).status, Status.Input)
	v.policy = 0
	testing.expect_value(t, plan_layout(v).status, Status.Format)
	v.fourcc = FOURCC_BGRA
	v.planar = true
	testing.expect_value(t, plan_layout(v).status, Status.Format)
	v.planar = false
	v.width = 0
	v.pitch = 0
	testing.expect_value(t, plan_layout(v).status, Status.Dimensions)
	v.width = 16385
	testing.expect_value(t, plan_layout(v).status, Status.Dimensions)
	v = valid()
	v.extended = true
	p := plan_layout(v)
	testing.expect_value(t, p.status, Status.Layout)
	testing.expect_value(t, p, Layout_Plan{status = .Layout})
}

@(test)
test_layout_overflow_and_pitch :: proc(t: ^testing.T) {
	v := valid()
	v.pitch = 11
	testing.expect_value(t, plan_layout(v).status, Status.Layout)
	v.pitch = SIGNED_MAX + 1
	v.height = 1
	testing.expect_value(t, plan_layout(v).status, Status.Overflow)
	v.pitch = SIGNED_MAX
	v.height = 16384
	v.data_size = max(u64)
	testing.expect_value(t, plan_layout(v).status, Status.Overflow)
	v.height = 1
	testing.expect_value(t, plan_layout(v).status, Status.Ok)
}

@(test)
test_layout_copy_rules :: proc(t: ^testing.T) {
	v := valid()
	v.has_surface = false
	testing.expect_value(t, plan_layout(v).status, Status.Not_Shareable)
	v.policy = 1
	testing.expect_value(t, plan_layout(v).path, Path.Copy)
	v.height = 1
	v.pitch = 65537
	v.data_size = 70000
	testing.expect_value(t, plan_layout(v).status, Status.Layout)
	v.pitch = 18
	testing.expect_value(t, plan_layout(v).status, Status.Layout)
	v.pitch = 65536
	v.width = 3
	testing.expect_value(t, plan_layout(v).status, Status.Ok)
}

@(private = "file")
live_state :: proc(cap: int) -> State {
	s := State {
		last_epoch = 1,
	}
	apply(&s, Step{op = .Init, capacity_arg = u64(cap), renderer_ready = true})
	return s
}

@(test)
test_slot_scan_wide_capacity :: proc(t: ^testing.T) {
	s := live_state(MAX_SLOTS)
	testing.expect_value(t, s.active_owner, u64(2))
	for i in 0 ..< MAX_SLOTS {
		r := apply(&s, Step{op = .Acquire, layout_path = .Direct})
		testing.expect_value(t, r.status, Status.Ok)
		testing.expect_value(t, int(r.index), i)
	}
	testing.expect_value(t, apply(&s, Step{op = .Acquire, layout_path = .Direct}).status, Status.Full)
	testing.expect_value(t, apply(&s, Step{op = .Destroy}).status, Status.Busy)
	for i in 0 ..< MAX_SLOTS {
		tk := Ticket{owner = 2, generation = 1, slot = u32(i)}
		r := apply(&s, Step{op = .Cancel, ticket = tk})
		testing.expect_value(t, r.status, Status.Ok)
		testing.expect_value(t, apply(&s, Step{op = .Cancel, ticket = tk}).status, Status.Duplicate)
	}
	ok, why := invariant(&s)
	testing.expectf(t, ok, "%s", why)
	testing.expect_value(t, apply(&s, Step{op = .Destroy}).status, Status.Ok)
}

@(test)
test_generation_saturation_and_exhaustion :: proc(t: ^testing.T) {
	s := live_state(2)
	s.slots[0].gen = max(u64) - 1
	r := apply(&s, Step{op = .Acquire, layout_path = .Copy})
	testing.expect_value(t, r.ticket.generation, max(u64))
	apply(&s, Step{op = .Cancel, ticket = r.ticket})
	r2 := apply(&s, Step{op = .Acquire, layout_path = .Copy})
	testing.expect_value(t, r2.index, u32(1))
	r3 := apply(&s, Step{op = .Acquire, layout_path = .Copy})
	// Slot 0 is vacant but saturated and slot 1 is live: Exhausted, never Full.
	testing.expect_value(t, r3.status, Status.Exhausted)
	apply(&s, Step{op = .Cancel, ticket = r2.ticket})
	s.slots[1].gen = max(u64)
	testing.expect_value(t, apply(&s, Step{op = .Acquire, layout_path = .Copy}).status, Status.Exhausted)

	e := State {
		last_epoch = max(u64),
	}
	res := apply(&e, Step{op = .Init, capacity_arg = 1, renderer_ready = true})
	testing.expect_value(t, res.status, Status.Exhausted)
	testing.expect_value(t, e.last_epoch, max(u64))
	testing.expect_value(t, res.fx, Effects{})
}

@(test)
test_failed_init_burns_epoch :: proc(t: ^testing.T) {
	s := State{}
	r := apply(&s, Step{op = .Init, capacity_arg = 1, renderer_ready = true, init_fail_at = 3})
	testing.expect_value(t, r.status, Status.Mapping)
	testing.expect_value(t, s.last_epoch, u64(1))
	testing.expect_value(t, s.active_owner, u64(0))
	testing.expect_value(t, r.fx, Effects{epoch = 1, pool_acq = 2, pool_rel = 2})
	r = apply(&s, Step{op = .Init, capacity_arg = 1, renderer_ready = true})
	testing.expect_value(t, r.status, Status.Ok)
	testing.expect_value(t, s.active_owner, u64(2))
	for at in 1 ..< 8 {
		f := State{}
		apply(&f, Step{op = .Init, capacity_arg = 1, renderer_ready = true, init_fail_at = u8(at)})
		testing.expect_value(t, f.last_epoch, u64(1))
		testing.expect_value(t, f.active_owner, u64(0))
	}
}

@(test)
test_ledger_through_lifecycle :: proc(t: ^testing.T) {
	s := live_state(2)
	tot: Effects
	step :: proc(s: ^State, tot: ^Effects, st: Step) -> Result {
		r := apply(s, st)
		effects_add(tot, r.fx)
		return r
	}
	step(&s, &tot, Step{op = .Init, capacity_arg = 2, renderer_ready = true})
	// The live_state helper already initialised s; the repeated Init is Busy and adds nothing.
	tot = {pool_acq = POOL_OBLIGATIONS}
	a := step(&s, &tot, Step{op = .Acquire, layout_path = .Direct})
	b := step(&s, &tot, Step{op = .Acquire, layout_path = .Copy})
	step(&s, &tot, Step{op = .Draw, ticket = a.ticket})
	step(&s, &tot, Step{op = .Draw, ticket = b.ticket})
	testing.expect(t, ledger_balanced(&s, tot))
	testing.expect_value(t, step(&s, &tot, Step{op = .Poll, ticket = a.ticket, cmd = .Submitted}).status, Status.Pending)
	testing.expect(t, ledger_balanced(&s, tot))
	// B completes before A: reordered completion.
	testing.expect_value(t, step(&s, &tot, Step{op = .Poll, ticket = b.ticket, cmd = .Completed}).status, Status.Ok)
	testing.expect(t, ledger_balanced(&s, tot))
	c := step(&s, &tot, Step{op = .Acquire, layout_path = .Direct})
	testing.expect_value(t, c.ticket.slot, b.ticket.slot)
	testing.expect_value(t, c.ticket.generation, u64(2))
	// The stale B ticket cannot release C.
	testing.expect_value(t, step(&s, &tot, Step{op = .Poll, ticket = b.ticket, cmd = .Completed}).status, Status.Stale)
	testing.expect_value(t, step(&s, &tot, Step{op = .Poll, ticket = a.ticket, cmd = .Error}).status, Status.GPU_Error)
	testing.expect_value(t, step(&s, &tot, Step{op = .Cancel, ticket = c.ticket}).status, Status.Ok)
	testing.expect(t, ledger_balanced(&s, tot))
	testing.expect_value(t, step(&s, &tot, Step{op = .Destroy}).status, Status.Ok)
	testing.expect_value(t, tot.pool_acq, tot.pool_rel)
	testing.expect_value(t, tot.input_acq, tot.input_rel)
	testing.expect_value(t, tot.image_acq, tot.image_rel)
	testing.expect_value(t, tot.cmd_acq, tot.cmd_rel)
}

@(test)
test_bound_cancel_requires_not_enqueued :: proc(t: ^testing.T) {
	s := live_state(1)
	a := apply(&s, Step{op = .Acquire, layout_path = .Direct})
	apply(&s, Step{op = .Draw, ticket = a.ticket})
	for obs in ([?]Cmd_Obs{.Submitted, .Completed, .Error, .Unknown}) {
		testing.expect_value(t, apply(&s, Step{op = .Cancel, ticket = a.ticket, cmd = obs}).status, Status.Phase)
	}
	r := apply(&s, Step{op = .Cancel, ticket = a.ticket, cmd = .Not_Enqueued})
	testing.expect_value(t, r.status, Status.Ok)
	testing.expect_value(t, r.fx.cmd_rel, u64(1))
	testing.expect_value(t, r.fx.flush, u64(1))
}

@(test)
test_rejection_precedence :: proc(t: ^testing.T) {
	s := live_state(1)
	before := s
	testing.expect_value(t, apply(&s, Step{op = .Acquire, identity_bad = true, reentrant = true}).status, Status.Owner)
	testing.expect_value(t, apply(&s, Step{op = .Acquire, reentrant = true}).status, Status.Busy)
	testing.expect_value(t, apply(&s, Step{op = .Acquire, source_nil = true, layout_status = .Layout}).status, Status.Input)
	testing.expect_value(t, apply(&s, Step{op = .Poll, ticket = {owner = 9}}).status, Status.Owner)
	testing.expect_value(t, apply(&s, Step{op = .Poll, ticket = {owner = 2, generation = 0}}).status, Status.Stale)
	testing.expect_value(t, apply(&s, Step{op = .Poll, ticket = {owner = 2, generation = 1, slot = 5}}).status, Status.Stale)
	testing.expect_value(t, s, before)
}
