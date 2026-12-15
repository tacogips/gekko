#+test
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
	// The appended wire names keep their codes.
	testing.expect_value(t, int(Op.Diag_Target), 23)
	testing.expect_value(t, int(Op.Absent_Enter), 24)
	testing.expect_value(t, int(Op.Absent_Exit), 25)
	testing.expect_value(t, int(Op.Completed_Enter), 26)
	testing.expect_value(t, int(Op.Completed_Exit), 27)
	testing.expect_value(t, int(Status.Unsupported), 13)
	testing.expect_value(t, int(Outcome.Unsupported), 9)
}

// ---- scopes, diagnostic targets and the Unsupported outcome -----------------------------

@(private = "file")
op_step :: proc(s: ^State, op: Op, slot := 0, gen: u64 = 0, parent: u64 = 0, outcome := Outcome.Success) -> (Status, Effects) {
	inp := Input {
		op                  = op,
		expected_gen        = gen,
		expected_parent_gen = parent,
		outcome             = outcome,
		callback_ok         = true,
	}
	return apply(s, Step{slot = slot, inp = inp})
}

// A fixture with one shared color, one textured diagnostic and one Recording command.
@(private = "file")
recording_state :: proc(t: ^testing.T) -> State {
	s := ready_state(t, .Shared)
	inp := Input{op = .Make_Diag, expected_parent_gen = s.f.gen, has_target = true}
	st, _ := apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, s.d.has_target)
	st, _ = step(&s, .Begin, 0, 0, parent = s.c[0].gen)
	testing.expect_value(t, st, Status.Ok)
	return s
}

@(private = "file")
scope_input :: proc(s: ^State, op: Op, slot := 0) -> Input {
	return Input{op = op, expected_gen = s.k[slot].gen, expected_parent_gen = s.f.gen, callback_ok = true}
}

@(test)
unsupported_is_make_diag_only :: proc(t: ^testing.T) {
	s := ready_state(t, .Shared)
	before := s
	inp := Input{op = .Make_Diag, expected_parent_gen = s.f.gen, outcome = .Unsupported, has_target = true}
	st, fx := apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Unsupported)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
	// Overflow still wins at generation exhaustion, before the supplied outcome.
	s.f.next_gen = max(u64)
	before = s
	st, _ = apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Overflow)
	testing.expect_value(t, s, before)
	// Eligibility wins over the outcome.
	inp.expected_parent_gen += 5
	st, _ = apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Owner)
	// Every other operation rejects the combination before dispatch, with zero effects.
	s = recording_state(t)
	before = s
	for op in Op {
		if op == .Make_Diag {continue}
		slot_inp := Input {
			op                  = op,
			outcome             = .Unsupported,
			expected_gen        = s.k[0].gen,
			expected_parent_gen = s.f.gen,
			callback_ok         = true,
			color_index         = 0,
		}
		st, fx = apply(&s, Step{slot = 0, inp = slot_inp})
		testing.expectf(t, st == .Bad_Input && fx == Effects{}, "%v with Unsupported gave %v", op, st)
		testing.expect_value(t, s, before)
	}
	// An identity mismatch still wins over the malformed outcome.
	bad := Input{op = .Wait, outcome = .Unsupported, identity_mismatch = true}
	st, _ = apply(&s, Step{inp = bad})
	testing.expect_value(t, st, Status.Owner)
}

@(test)
diag_target_is_read_only_and_phase_independent :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, dgen := s.f.gen, s.d.gen
	before := s
	st, fx := op_step(&s, .Diag_Target, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
	// Stale generations, parent generations and a foreign fixture generation.
	st, _ = op_step(&s, .Diag_Target, gen = dgen + 3, parent = fixture)
	testing.expect_value(t, st, Status.Owner)
	st, _ = op_step(&s, .Diag_Target, gen = dgen, parent = fixture + 3)
	testing.expect_value(t, st, Status.Owner)
	s.d.fixture_gen = 5
	st, _ = op_step(&s, .Diag_Target, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Owner)
	s.d.fixture_gen = fixture
	// An allocated generation is nonzero and below next_gen.
	s.d.gen = s.f.next_gen
	st, _ = op_step(&s, .Diag_Target, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Owner)
	s.d.gen = dgen
	// The same read works in every command phase.
	st, _ = step(&s, .Commit, 0, gen = s.k[0].gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = op_step(&s, .Diag_Target, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	// An absent target and an inactive owner are phase errors.
	s.d.has_target = false
	st, _ = op_step(&s, .Diag_Target, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Phase)
	s.d.has_target = true
	s.f.live = false
	st, _ = op_step(&s, .Diag_Target, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Phase)
	s.f.live = true
	// An inactive diagnostic wins over stale generations.
	s.d.live = false
	s.d.has_target = false
	st, _ = op_step(&s, .Diag_Target, gen = dgen + 9, parent = fixture + 9)
	testing.expect_value(t, st, Status.Phase)
	// Missing records are owner errors.
	st, _ = transition(Records{f = &s.f}, Input{op = .Diag_Target})
	testing.expect_value(t, st, Status.Owner)
	st, _ = transition(Records{d = &s.d}, Input{op = .Diag_Target})
	testing.expect_value(t, st, Status.Owner)
}

@(test)
release_diag_clears_target_and_missing_has_none :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, dgen := s.f.gen, s.d.gen
	st, _ := op_step(&s, .Release_Diag, gen = dgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, !s.d.has_target && !s.d.live)
	// An inactive release succeeds even with stale generations.
	st, _ = op_step(&s, .Release_Diag, gen = dgen + 5, parent = fixture + 5)
	testing.expect_value(t, st, Status.Ok)
	// A missing kind keeps has_target false.
	st, _ = apply(&s, Step{inp = Input{op = .Make_Diag, expected_parent_gen = fixture}})
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, !s.d.has_target && s.d.live)
	expect_inv(t, &s)
}

@(test)
absent_scope_cycle_and_exclusion :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, kgen := s.f.gen, s.k[0].gen
	// Reject nil callback and an already absent pipeline without effects. Phase wins over nil.
	before := s
	inp := scope_input(&s, .Absent_Enter)
	inp.callback_nil = true
	st, fx := apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Bad_Input)
	testing.expect_value(t, s, before)
	inp.pipeline_absent = true
	st, _ = apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Phase)
	testing.expect_value(t, s, before)
	// Accepted: reserves, zero effects.
	inp = scope_input(&s, .Absent_Enter)
	st, fx = apply(&s, Step{inp = inp})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s.f.scope, Scope.Absent)
	testing.expect_value(t, s.f.scope_cmd_gen, kgen)
	expect_inv(t, &s)
	// Nested entry, with an absent pipeline and a nil callback, is Busy. A completed entry too.
	nested := scope_input(&s, .Absent_Enter)
	nested.callback_nil, nested.pipeline_absent = true, true
	st, _ = apply(&s, Step{inp = nested})
	testing.expect_value(t, st, Status.Busy)
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Busy)
	// Every conflicting owner operation is Busy and leaves every field unchanged.
	before = s
	for op in Op {
		#partial switch op {
		case .Observe_Enter, .Observe_Exit, .Absent_Exit, .Completed_Exit, .Renderer, .Target, .Diag_Target, .Absent_Enter, .Completed_Enter:
			continue
		}
		in2 := scope_input(&s, op)
		in2.color_index = 0
		in2.storage = .Shared
		slot := 0
		#partial switch op {
		case .Make_Color, .Release_Color:
			in2.expected_parent_gen, in2.expected_gen = fixture, s.c[0].gen
		case .Begin:
			in2.expected_parent_gen, in2.expected_gen = s.c[0].gen, 0
			slot = 1
		case .Make_Diag, .Release_Diag, .Diag_Pass:
			in2.expected_parent_gen, in2.expected_gen = fixture, s.d.gen
		case .Destroy:
			in2.expected_gen = fixture
		}
		st, fx = apply(&s, Step{slot = slot, inp = in2})
		testing.expectf(t, st == .Busy && fx == Effects{}, "%v under Absent gave %v", op, st)
		testing.expect_value(t, s, before)
	}
	// Reads stay allowed.
	st, _ = op_step(&s, .Renderer, gen = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = op_step(&s, .Target, gen = s.c[0].gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = op_step(&s, .Diag_Target, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	// A premature exit of the wrong kind is Busy.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Exit)})
	testing.expect_value(t, st, Status.Busy)
	// The designated observer pair runs with the normal rules. Nested enter gives Phase.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Observe_Enter)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.f.observing_count, u64(1))
	nil_cb := scope_input(&s, .Observe_Enter)
	nil_cb.callback_nil = true
	st, _ = apply(&s, Step{inp = nil_cb})
	testing.expect_value(t, st, Status.Phase)
	// An exit with an active observer is Busy. Observe_Exit decrements, even when it reports a fault.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Absent_Exit)})
	testing.expect_value(t, st, Status.Busy)
	expect_inv(t, &s)
	ex := scope_input(&s, .Observe_Exit)
	ex.opens, ex.fault = 1, true
	st, fx = apply(&s, Step{inp = ex})
	testing.expect_value(t, st, Status.Observation)
	testing.expect_value(t, fx.open, u64(1))
	testing.expect_value(t, s.f.observing_count, u64(0))
	testing.expect_value(t, s.k[0].phase, Phase.Discard_Required)
	expect_inv(t, &s)
	// Discard stays blocked until the scope exits, and the exit preserves the phase.
	st, _ = step(&s, .Discard, 0, gen = kgen, parent = fixture)
	testing.expect_value(t, st, Status.Busy)
	st, fx = apply(&s, Step{inp = scope_input(&s, .Absent_Exit)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s.f.scope, Scope.None)
	testing.expect_value(t, s.f.scope_cmd_gen, u64(0))
	testing.expect_value(t, s.k[0].phase, Phase.Discard_Required)
	// A duplicate exit has no reservation.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Absent_Exit)})
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Discard, 0, gen = kgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	expect_inv(t, &s)
}

@(test)
absent_scope_sibling_observation_and_entry_busy :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture := s.f.gen
	st, _ := step(&s, .Make_Color, 1, parent = fixture, storage = .Private)
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Begin, 1, 1, parent = s.c[1].gen)
	testing.expect_value(t, st, Status.Ok)
	// Entry is refused while a sibling observes.
	st, _ = apply(&s, Step{slot = 1, inp = scope_input(&s, .Observe_Enter, 1)})
	testing.expect_value(t, st, Status.Ok)
	before := s
	st, _ = apply(&s, Step{slot = 0, inp = scope_input(&s, .Absent_Enter, 0)})
	testing.expect_value(t, st, Status.Busy)
	testing.expect_value(t, s, before)
	st, _ = apply(&s, Step{slot = 1, inp = scope_input(&s, .Observe_Exit, 1)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.f.observing_count, u64(0))
	// Entered, a sibling cannot observe or exit the scope.
	st, _ = apply(&s, Step{slot = 0, inp = scope_input(&s, .Absent_Enter, 0)})
	testing.expect_value(t, st, Status.Ok)
	before = s
	fx: Effects
	st, fx = apply(&s, Step{slot = 1, inp = scope_input(&s, .Observe_Enter, 1)})
	testing.expect_value(t, st, Status.Busy)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s, before)
	st, _ = apply(&s, Step{slot = 1, inp = scope_input(&s, .Absent_Exit, 1)})
	testing.expect_value(t, st, Status.Busy)
	testing.expect_value(t, s, before)
	st, _ = apply(&s, Step{slot = 0, inp = scope_input(&s, .Absent_Exit, 0)})
	testing.expect_value(t, st, Status.Ok)
	expect_inv(t, &s)
}

@(test)
completed_borrow_blocks_close_and_nesting :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, kgen := s.f.gen, s.k[0].gen
	// Not Completed yet: Phase. Commit and wait, then it is admitted.
	st, _ := apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Phase)
	step(&s, .Commit, 0, gen = kgen, parent = fixture)
	step(&s, .Wait, 0, gen = kgen, parent = fixture)
	testing.expect_value(t, s.k[0].phase, Phase.Completed)
	nilcb := scope_input(&s, .Completed_Enter)
	nilcb.callback_nil = true
	before := s
	st, _ = apply(&s, Step{inp = nilcb})
	testing.expect_value(t, st, Status.Bad_Input)
	testing.expect_value(t, s, before)
	fx: Effects
	st, fx = apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s.f.scope, Scope.Completed_Borrow)
	expect_inv(t, &s)
	// Close, take, interval, handle, observe, nested entries and an exit of the wrong kind are Busy.
	before = s
	for op in ([?]Op{.Close, .Take, .Interval, .Handle, .Discard, .Observe_Enter, .Observe_Exit, .Absent_Enter, .Completed_Enter, .Absent_Exit}) {
		st, fx = apply(&s, Step{inp = scope_input(&s, op)})
		testing.expectf(t, st == .Busy && fx == Effects{}, "%v during the borrow gave %v", op, st)
		testing.expect_value(t, s, before)
	}
	st, fx = apply(&s, Step{inp = scope_input(&s, .Completed_Exit)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, fx, Effects{})
	testing.expect_value(t, s.f.scope, Scope.None)
	testing.expect_value(t, s.k[0].phase, Phase.Completed)
	testing.expect_value(t, s.c[0].pin_cmd_gen, kgen)
	expect_inv(t, &s)
	// Consumption survives the borrow.
	st, _ = step(&s, .Take, 0, gen = kgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, s.k[0].consumed)
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Exit)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, s.k[0].consumed)
	st, _ = step(&s, .Close, 0, gen = kgen, parent = fixture)
	testing.expect_value(t, st, Status.Ok)
	// A closed command has no scope entries or exits.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Phase)
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Exit)})
	testing.expect_value(t, st, Status.Phase)
	expect_inv(t, &s)
}

@(test)
scope_owner_checks_precede_reservation_and_phase :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, kgen := s.f.gen, s.k[0].gen
	ops := [?]Op{.Absent_Enter, .Absent_Exit, .Completed_Enter, .Completed_Exit}
	for op in ops {
		before := s
		// Wrong owner plus nil callback is .Owner. Stale child and parent generations too.
		in1 := scope_input(&s, op)
		in1.callback_nil = true
		in1.identity_mismatch = true
		st, _ := apply(&s, Step{inp = in1})
		testing.expect_value(t, st, Status.Owner)
		in2 := scope_input(&s, op)
		in2.expected_gen += 3
		st, _ = apply(&s, Step{inp = in2})
		testing.expect_value(t, st, Status.Owner)
		in3 := scope_input(&s, op)
		in3.expected_parent_gen += 3
		st, _ = apply(&s, Step{inp = in3})
		testing.expect_value(t, st, Status.Owner)
		testing.expect_value(t, s, before)
		// Broken pin.
		s.c[0].pin_cmd_gen = 0
		st, _ = apply(&s, Step{inp = scope_input(&s, op)})
		testing.expect_value(t, st, Status.Owner)
		s.c[0].pin_cmd_gen = kgen
		// Child fixture generation mismatch.
		s.k[0].fixture_gen = 5
		in4 := scope_input(&s, op)
		in4.expected_parent_gen = fixture
		st, _ = apply(&s, Step{inp = in4})
		testing.expect_value(t, st, Status.Owner)
		s.k[0].fixture_gen = fixture
		// An inactive fixture is a phase error after the binding checks.
		s.f.live = false
		st, _ = apply(&s, Step{inp = scope_input(&s, op)})
		testing.expect_value(t, st, Status.Phase)
		s.f.live = true
		testing.expect_value(t, s, before)
		// An empty command is a phase error, even with stale generations.
		e := State{}
		e.f = s.f
		e.k[0].color_index = -1
		e.k[1].color_index = -1
		stale := scope_input(&s, op)
		stale.expected_gen += 4
		st, _ = apply(&e, Step{inp = stale})
		testing.expect_value(t, st, Status.Phase)
		// An identity mismatch outranks the empty-slot short-circuit.
		stale.identity_mismatch = true
		st, _ = apply(&e, Step{inp = stale})
		testing.expect_value(t, st, Status.Owner)
	}
	// An out-of-range allocated generation is a malformed binding.
	s.k[0].gen = s.f.next_gen
	s.c[0].pin_cmd_gen = s.k[0].gen
	st, _ := apply(&s, Step{inp = scope_input(&s, .Absent_Enter)})
	testing.expect_value(t, st, Status.Owner)
	// Synthetic max-u64 generations outside the bounded generator are rejected without wrapping.
	s.k[0].gen = max(u64)
	s.c[0].pin_cmd_gen = max(u64)
	st, _ = apply(&s, Step{inp = scope_input(&s, .Completed_Enter)})
	testing.expect_value(t, st, Status.Owner)
}

@(test)
reservation_blocks_constructors_before_arguments :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture := s.f.gen
	st, _ := apply(&s, Step{inp = scope_input(&s, .Absent_Enter)})
	testing.expect_value(t, st, Status.Ok)
	before := s
	// Valid identity with bad arguments, occupied slots and exhaustion still gives Busy.
	st, _ = step(&s, .Make_Color, 0, parent = fixture, storage = .None)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Make_Color, 1, parent = fixture, storage = .Shared, outcome = .Allocation)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Begin, 1, 0, parent = s.c[0].gen + 3)
	testing.expect_value(t, st, Status.Owner) // the color binding is checked before the reservation
	st, _ = step(&s, .Begin, 1, 0, parent = s.c[0].gen)
	testing.expect_value(t, st, Status.Busy)
	st, _ = op_step(&s, .Make_Diag, parent = fixture)
	testing.expect_value(t, st, Status.Busy)
	st, _ = op_step(&s, .Release_Diag, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Busy)
	st, _ = op_step(&s, .Release_Diag, gen = s.d.gen + 3, parent = fixture)
	testing.expect_value(t, st, Status.Owner)
	st, _ = op_step(&s, .Diag_Pass, gen = s.d.gen, parent = fixture)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Init)
	testing.expect_value(t, st, Status.Busy)
	st, _ = step(&s, .Destroy, gen = fixture)
	testing.expect_value(t, st, Status.Busy)
	s.f.next_gen = max(u64)
	st, _ = step(&s, .Make_Color, 1, parent = fixture, storage = .Shared)
	testing.expect_value(t, st, Status.Busy)
	s.f.next_gen = before.f.next_gen
	testing.expect_value(t, s, before)
	// Without a reservation the old behavior stays: an occupied constructor and a live init are Phase.
	st, _ = apply(&s, Step{inp = scope_input(&s, .Absent_Exit)})
	testing.expect_value(t, st, Status.Ok)
	st, _ = step(&s, .Make_Color, 0, parent = fixture, storage = .Shared)
	testing.expect_value(t, st, Status.Phase)
	st, _ = step(&s, .Init)
	testing.expect_value(t, st, Status.Phase)
}

@(test)
observer_count_never_underflows_and_exits_balance :: proc(t: ^testing.T) {
	s := recording_state(t)
	fixture, kgen := s.f.gen, s.k[0].gen
	// A synthetic exit on an Observing command with a zero count does not wrap.
	s.k[0].phase = .Observing
	st, _ := apply(&s, Step{inp = scope_input(&s, .Observe_Exit)})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.f.observing_count, u64(0))
	testing.expect_value(t, s.k[0].phase, Phase.Recording)
	// Real cycles, including failed instrumentation, return the count to zero.
	for fault in ([?]bool{false, true}) {
		st, _ = apply(&s, Step{inp = scope_input(&s, .Observe_Enter)})
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, s.f.observing_count, u64(1))
		ex := scope_input(&s, .Observe_Exit)
		ex.fault = fault
		st, _ = apply(&s, Step{inp = ex})
		testing.expect_value(t, st, Status.Observation if fault else Status.Ok)
		testing.expect_value(t, s.f.observing_count, u64(0))
		if fault {
			st, _ = step(&s, .Discard, 0, gen = kgen, parent = fixture)
			testing.expect_value(t, st, Status.Ok)
			st, _ = step(&s, .Begin, 0, 0, parent = s.c[0].gen)
			testing.expect_value(t, st, Status.Ok)
			kgen = s.k[0].gen
		}
	}
	expect_inv(t, &s)
	// Observe_Enter ignores callback_nil: a nil callback is reported through outcome Bad_Input.
	cb := scope_input(&s, .Observe_Enter)
	cb.callback_nil = true
	st, _ = apply(&s, Step{inp = cb})
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, s.f.observing_count, u64(1))
}
