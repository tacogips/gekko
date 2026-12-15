package gputest_lifecycle

import "core:testing"

// Directed tests of the shared transition function. These run without a GPU.

@(private = "file")
step :: proc(s: ^State, op: Op, slot := 0, cidx := 0, gen: u64 = 0, parent: u64 = 0, outcome := Outcome.Success, storage := Storage.None) -> (Status, Effects) {
	inp := Input {
		op                  = op,
		color_index         = cidx,
		storage             = storage,
		expected_gen        = gen,
		expected_parent_gen = parent,
		outcome             = outcome,
		callback_ok         = true,
	}
	return apply(s, Step{slot = slot, inp = inp})
}

@(private = "file")
expect_inv :: proc(t: ^testing.T, s: ^State, loc := #caller_location) {
	ok, why := invariant(s)
	testing.expect(t, ok, why, loc = loc)
}

@(private = "file")
ready_state :: proc(t: ^testing.T, storage: Storage) -> State {
	s := initial()
	st, _ := step(&s, .Init)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Make_Color, 0, parent = s.f.gen, storage = storage)
	testing.expect_value(t, st, Status.Ok)
	return s
}

@(test)
success_and_reuse :: proc(t: ^testing.T) {
	s := ready_state(t, .Private)
	for round in 0 ..< 3 {
		st, fx := step(&s, .Begin, 0, 0, parent = s.c[0].gen)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, fx.pin, u64(1))
		gen := s.k[0].gen
		testing.expect(t, gen != 0)
		fixture := s.f.gen
		for op in ([?]Op{.Handle, .Pass}) {
			st, _ = step(&s, op, 0, gen = gen, parent = fixture)
			testing.expect_value(t, st, Status.Ok)
		}
		st, fx = step(&s, .Open, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, fx.open, u64(1))
		// Encoding forbids pass, commit and stage but permits handle.
		st, _ = step(&s, .Handle, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		st, fx = step(&s, .Commit, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase)
		testing.expect_value(t, fx, Effects{})
		st, fx = step(&s, .End, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, fx.end, u64(1))
		st, fx = step(&s, .Stage, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, fx.blit, u64(1))
		st, _ = step(&s, .Stage, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // duplicate stage
		st, _ = step(&s, .Take, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // premature
		st, _ = step(&s, .Commit, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		st, _ = step(&s, .Commit, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // duplicate commit
		st, _ = step(&s, .Discard, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // post-submit discard
		st, _ = step(&s, .Wait, 0, gen = gen, parent = fixture, outcome = .Pending)
		testing.expect_value(t, st, Status.Pending)
		testing.expect_value(t, s.k[0].phase, Phase.Submitted)
		st, _ = step(&s, .Wait, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		st, _ = step(&s, .Wait, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // repeated terminal wait
		st, _ = step(&s, .Interval, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		st, fx = step(&s, .Take, 0, gen = gen, parent = fixture, outcome = .Allocation)
		testing.expect_value(t, st, Status.Allocation)
		testing.expect_value(t, fx, Effects{})
		st, fx = step(&s, .Take, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok) // retry succeeds
		testing.expect_value(t, fx.copy, u64(1))
		st, _ = step(&s, .Take, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Phase) // second take
		st, fx = step(&s, .Close, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, fx.unpin, u64(1))
		testing.expect_value(t, fx.release, u64(1))
		testing.expect_value(t, s.k[0].gen, gen) // generation history is preserved
		testing.expect_value(t, s.c[0].pin_cmd_gen, u64(0))
		expect_inv(t, &s)
		_ = round
	}
	// Repeated cleanup on an empty command is a harmless no-op.
	st, fx := step(&s, .Close, 0)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	st, _ = step(&s, .Release_Color, 0, gen = s.c[0].gen, parent = s.f.gen)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Destroy, gen = s.f.gen)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Destroy, gen = s.f.gen)
	testing.expect_value(t, st, Status.Ok)
	expect_inv(t, &s)
}

@(test)
private_requires_staging :: proc(t: ^testing.T) {
	s := ready_state(t, .Private)
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	gen, fixture := s.k[0].gen, s.f.gen
	step(&s, .Commit, 0, gen = gen, parent = fixture)
	step(&s, .Wait, 0, gen = gen, parent = fixture)
	st, fx := step(&s, .Take, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Not_Staged)
	testing.expect_value(t, fx, Effects{})
	testing.expect(t, !s.k[0].consumed)
	// A shared color reads without staging.
	step(&s, .Close, 0, gen = gen, parent = fixture)
	s2 := ready_state(t, .Shared)
	step(&s2, .Begin, 0, 0, parent = s2.c[0].gen)
	g2, f2 := s2.k[0].gen, s2.f.gen
	step(&s2, .Commit, 0, gen = g2, parent = f2)
	step(&s2, .Wait, 0, gen = g2, parent = f2)
	st, _ = step(&s2, .Take, 0, gen = g2, parent = f2)
	testing.expect_value(t, st, Status.Ok)
}

@(test)
rejections_do_not_mutate :: proc(t: ^testing.T) {
	s := ready_state(t, .Shared)
	before := s
	// Stale and wrong bindings, wrong pointer identity.
	st, fx := step(&s, .Begin, 0, 0, parent = s.c[0].gen + 7)
	testing.expect_value(t, st, Status.Owner)
	testing.expect_value(t, fx, Effects{})
	st, _ = apply(&s, Step{slot = 0, inp = Input{op = .Begin, expected_parent_gen = s.c[0].gen, identity_mismatch = true}})
	testing.expect_value(t, st, Status.Owner)
	st, _ = step(&s, .Begin, 0, 1, parent = s.c[1].gen) // color 1 is not live
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Begin, 0, 5, parent = 0)
	testing.expect_value(t, st, Status.Bad_Input)
	st, _ = step(&s, .Open, 0, gen = 1, parent = s.f.gen)
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Begin, 0, 0, parent = s.c[0].gen, outcome = .Unavailable)
	testing.expect_value(t, st, Status.Unavailable)
	testing.expect_value(t, s, before)

	// Pinned colors and live children block release and destroy.
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	st, _ = step(&s, .Release_Color, 0, gen = s.c[0].gen, parent = s.f.gen)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Begin, 1, 0, parent = s.c[0].gen)
	testing.expect_value(t, st, Status.Busy) // exclusive pin
	st, _ = step(&s, .Destroy, gen = s.f.gen)
	testing.expect_value(t, st, Status.Busy)
	// Stale command binding after the owner moves on.
	stale := s.k[0].gen
	step(&s, .Discard, 0, gen = stale, parent = s.f.gen)
	st, _ = step(&s, .Commit, 0, gen = stale, parent = s.f.gen)
	testing.expect_value(t, st, Status.Phase)
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	testing.expect(t, s.k[0].gen != stale)
	before = s
	st, fx = step(&s, .Commit, 0, gen = stale, parent = s.f.gen)
	testing.expect_value(t, st, Status.Owner)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
	expect_inv(t, &s)
}

@(test)
failed_open_stage_and_discard :: proc(t: ^testing.T) {
	s := ready_state(t, .Private)
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	gen, fixture := s.k[0].gen, s.f.gen
	st, fx := step(&s, .Open, 0, gen = gen, parent = fixture, outcome = .Unavailable)
	testing.expect_value(t, st, Status.Unavailable)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s.k[0].phase, Phase.Recording)
	st, _ = step(&s, .Stage, 0, gen = gen, parent = fixture, outcome = .Unavailable)
	testing.expect_value(t, st, Status.Unavailable)
	testing.expect_value(t, s.k[0].phase, Phase.Recording)
	// The valid render work still submits after a staging failure.
	st, _ = step(&s, .Commit, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Wait, 0, gen = gen, parent = fixture, outcome = .GPU_Error)
	testing.expect_value(t, st, Status.GPU_Error)
	testing.expect_value(t, s.k[0].phase, Phase.Failed)
	st, _ = step(&s, .Interval, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Take, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Close, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)

	// Discard while encoding ends the encoder exactly once.
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	gen = s.k[0].gen
	step(&s, .Open, 0, gen = gen, parent = fixture)
	st, fx = step(&s, .Discard, 0, gen = gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx.end, u64(1))
	testing.expect_value(t, fx.unpin, u64(1))
	expect_inv(t, &s)
}

@(test)
observation_exit_rules :: proc(t: ^testing.T) {
	s := ready_state(t, .Shared)
	fixture := s.f.gen
	Case :: struct {
		opens:       u64,
		callback_ok: bool,
		fault:       bool,
		imbalance:   bool,
		want_status: Status,
		want_phase:  Phase,
	}
	cases := [?]Case {
		{0, true, false, false, .Ok, .Recording},
		{2, true, false, false, .Ok, .Recording},
		{0, false, false, false, .Ok, .Recording}, // read-only callback failure
		{1, false, false, false, .Ok, .Discard_Required}, // failure after a real open
		{0, true, true, false, .Observation, .Discard_Required}, // fault with zero opens
		{1, true, false, true, .Observation, .Discard_Required},
	}
	for c, i in cases {
		step(&s, .Begin, 0, 0, parent = s.c[0].gen)
		gen := s.k[0].gen
		st, _ := step(&s, .Observe_Enter, 0, gen = gen, parent = fixture)
		testing.expect_value(t, st, Status.Ok)
		// Only exit is allowed while observing.
		for op in ([?]Op{.Open, .Commit, .Discard, .Stage, .Close, .Handle, .Pass, .Observe_Enter}) {
			st, _ = step(&s, op, 0, gen = gen, parent = fixture)
			testing.expectf(t, st == .Phase, "case %d: %v during observation gave %v", i, op, st)
		}
		inp := Input {
			op                  = .Observe_Exit,
			expected_gen        = gen,
			expected_parent_gen = fixture,
			opens               = c.opens,
			callback_ok         = c.callback_ok,
			fault               = c.fault,
			imbalance           = c.imbalance,
		}
		exit_status, fx := apply(&s, Step{slot = 0, inp = inp})
		testing.expectf(t, exit_status == c.want_status, "case %d status %v want %v", i, exit_status, c.want_status)
		testing.expectf(t, s.k[0].phase == c.want_phase, "case %d phase %v want %v", i, s.k[0].phase, c.want_phase)
		testing.expect_value(t, fx.open, c.opens)
		testing.expect_value(t, fx.end, c.opens)
		step(&s, .Discard, 0, gen = gen, parent = fixture)
		testing.expect_value(t, s.k[0].phase, Phase.Empty)
	}
	expect_inv(t, &s)
}

@(test)
non_lifo_commands_and_diagnostics :: proc(t: ^testing.T) {
	s := ready_state(t, .Private)
	fixture := s.f.gen
	st, _ := step(&s, .Make_Color, 1, parent = fixture, storage = .Shared)
	testing.expect_value(t, st, Status.Ok)
	step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	step(&s, .Begin, 1, 1, parent = s.c[1].gen)
	g0, g1 := s.k[0].gen, s.k[1].gen
	testing.expect(t, g0 != g1)
	for g, i in ([2]u64{g0, g1}) {
		step(&s, .Commit, i, gen = g, parent = fixture)
	}
	// Close the first while the second is still pending.
	step(&s, .Wait, 0, gen = g0, parent = fixture)
	st, _ = step(&s, .Close, 0, gen = g0, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Close, 1, gen = g1, parent = fixture)
	testing.expect_value(t, st, Status.Phase) // still Submitted
	step(&s, .Wait, 1, gen = g1, parent = fixture)
	st, _ = step(&s, .Close, 1, gen = g1, parent = fixture)
	testing.expect_value(t, st, Status.Ok)

	// A live empty diagnostic blocks destroy.
	st, _ = step(&s, .Make_Diag, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Destroy, gen = fixture)
	testing.expect_value(t, st, Status.Busy)
	step(&s, .Release_Color, 0, gen = s.c[0].gen, parent = fixture)
	step(&s, .Release_Color, 1, gen = s.c[1].gen, parent = fixture)
	st, _ = step(&s, .Destroy, gen = fixture)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Release_Diag, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Release_Diag, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok) // empty release
	st, _ = step(&s, .Destroy, gen = fixture)
	testing.expect_value(t, st, Status.Ok)
	expect_inv(t, &s)

	// Re-init preserves the monotonic generation counter: nothing is ever reused.
	old := fixture
	st, _ = step(&s, .Init)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, s.f.gen > old)
	st, _ = step(&s, .Make_Color, 0, parent = old, storage = .Shared)
	testing.expect_value(t, st, Status.Owner) // stale fixture binding
}

@(test)
generation_exhaustion :: proc(t: ^testing.T) {
	s := initial()
	s.f.next_gen = max(u64)
	before := s
	st, fx := step(&s, .Init)
	testing.expect_value(t, st, Status.Overflow)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
	// The last assignable generation still works, then every acquisition refuses.
	s.f.next_gen = max(u64) - 1
	st, _ = step(&s, .Init)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.f.gen, max(u64) - 1)
	before = s
	st, fx = step(&s, .Make_Color, 0, parent = s.f.gen, storage = .Shared)
	testing.expect_value(t, st, Status.Overflow)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
}

@(test)
op_names_round_trip :: proc(t: ^testing.T) {
	names := OP_NAMES
	for n, op in names {
		got, ok := op_from_name(n)
		testing.expect(t, ok && got == op)
	}
	_, ok := op_from_name("nope")
	testing.expect(t, !ok)
}
