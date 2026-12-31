package state_test

import "core:testing"
import state "../../../dialogs/state"

@(test)
text_limits :: proc(t: ^testing.T) {
	buf: [state.MAX_MESSAGE + 1]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'a'
	}
	s := string(buf[:])
	testing.expect(t, !state.valid_text("", 1, state.MAX_TEXT))
	testing.expect(t, state.valid_text("", 0, state.MAX_MESSAGE))
	testing.expect(t, state.valid_text(s[:state.MAX_TEXT], 1, state.MAX_TEXT))
	testing.expect(t, !state.valid_text(s[:state.MAX_TEXT + 1], 1, state.MAX_TEXT))
	testing.expect(t, state.valid_text(s[:state.MAX_MESSAGE], 0, state.MAX_MESSAGE))
	testing.expect(t, !state.valid_text(s[:state.MAX_MESSAGE + 1], 0, state.MAX_MESSAGE))
	testing.expect(t, !state.valid_text("a\x00b", 1, state.MAX_TEXT))
	testing.expect(t, !state.valid_text("\xff\xfe", 1, state.MAX_TEXT))
	testing.expect(t, !state.valid_text("\xc3", 1, state.MAX_TEXT))
	testing.expect(t, state.valid_text("café 日本", 1, state.MAX_TEXT))
}

@(test)
label_counts :: proc(t: ^testing.T) {
	l := [?]string{"a", "b", "c", "d", "e"}
	for n in 0 ..= 5 {
		want := n >= 2 && n <= 4
		testing.expect_value(t, state.valid_choose("t", "m", l[:n]), want)
	}
	bad := [?]string{"a", ""}
	testing.expect(t, !state.valid_choose("t", "m", bad[:]))
	testing.expect(t, !state.valid_choose("", "m", l[:2]))
	testing.expect(t, state.valid_choose("t", "", l[:2]))
}

@(test)
choice_mapping :: proc(t: ^testing.T) {
	for count in 2 ..= 4 {
		for n in -2 ..= count + 1 {
			o, i := state.choice_outcome(count, n)
			switch {
			case n >= 0 && n < count - 1:
				testing.expect_value(t, o, state.Outcome.Accepted)
				testing.expect_value(t, i, n)
			case n == count - 1:
				testing.expect_value(t, o, state.Outcome.Cancelled)
				testing.expect_value(t, i, -1)
			case:
				testing.expect_value(t, o, state.Outcome.Unavailable)
				testing.expect_value(t, i, -1)
			}
		}
	}
	o, i := state.choice_outcome(5, 0)
	testing.expect_value(t, o, state.Outcome.Unavailable)
	testing.expect_value(t, i, -1)
}

@(test)
authority :: proc(t: ^testing.T) {
	testing.expect(t, state.valid_authority("", false))
	testing.expect(t, state.valid_authority("", true))
	testing.expect(t, state.valid_authority("localhost", true))
	testing.expect(t, !state.valid_authority("example.com", true))
}

@(test)
one_shot :: proc(t: ^testing.T) {
	m: state.Machine
	a, tok := state.admit(&m, false, true, .Choose, 3)
	testing.expect_value(t, a, state.Admit.Not_Main)
	testing.expect_value(t, m.admitted, 0)
	a, tok = state.admit(&m, true, false, .Choose, 3)
	testing.expect_value(t, a, state.Admit.Invalid)
	testing.expect_value(t, m.phase, state.Phase.Idle)
	a, tok = state.admit(&m, true, true, .Choose, 3)
	testing.expect_value(t, a, state.Admit.Admitted)
	// nested entry leaves the outer admission unchanged
	a2, tok2 := state.admit(&m, true, true, .Open, 0)
	testing.expect_value(t, a2, state.Admit.Busy)
	testing.expect_value(t, tok2, u64(0))
	testing.expect_value(t, m.token, tok)
	// take before completion is refused
	_, _, _, ok := state.take(&m, tok)
	testing.expect(t, !ok)
	testing.expect(t, state.finish(&m, tok, .Accepted, 1, false))
	// duplicate and later completions are ignored
	testing.expect(t, !state.finish(&m, tok, .Cancelled, -1, false))
	testing.expect_value(t, m.result, state.Outcome.Accepted)
	testing.expect_value(t, m.completed, 1)
	o2, i2, hp2, ok2 := state.take(&m, tok)
	testing.expect(t, ok2)
	testing.expect_value(t, o2, state.Outcome.Accepted)
	testing.expect_value(t, i2, 1)
	testing.expect(t, !hp2)
	testing.expect_value(t, m.phase, state.Phase.Idle)
	_, _, _, ok = state.take(&m, tok)
	testing.expect(t, !ok)
	// a stale token cannot complete the next admission
	a, tok2 = state.admit(&m, true, true, .Open, 0)
	testing.expect_value(t, a, state.Admit.Admitted)
	testing.expect(t, tok2 != tok)
	testing.expect(t, !state.finish(&m, tok, .Accepted, -1, true))
	testing.expect_value(t, m.phase, state.Phase.Pending)
}

@(test)
payload_contract :: proc(t: ^testing.T) {
	m: state.Machine
	_, tok := state.admit(&m, true, true, .Choose, 2)
	// count 2: only index 0 is acceptable
	testing.expect(t, state.finish(&m, tok, .Accepted, 1, false))
	testing.expect_value(t, m.result, state.Outcome.Unavailable)
	testing.expect_value(t, m.index, -1)
	o, _, _, _ := state.take(&m, tok)
	testing.expect_value(t, o, state.Outcome.Unavailable)
	_, tok = state.admit(&m, true, true, .Choose, 4)
	testing.expect(t, state.finish(&m, tok, .Cancelled, 2, true))
	testing.expect_value(t, m.index, -1)
	testing.expect(t, !m.has_path)
	state.release(&m, tok)
	testing.expect_value(t, m.phase, state.Phase.Idle)
	_, tok = state.admit(&m, true, true, .Open, 0)
	testing.expect(t, state.finish(&m, tok, .Accepted, -1, false))
	testing.expect_value(t, m.result, state.Outcome.Unavailable)
	_, _, _, _ = state.take(&m, tok)
	_, tok = state.admit(&m, true, true, .Open, 0)
	testing.expect(t, state.finish(&m, tok, .Accepted, -1, true))
	o3, _, hp, ok := state.take(&m, tok)
	testing.expect(t, ok && hp)
	testing.expect_value(t, o3, state.Outcome.Accepted)
	// reuse after an Allocation failure
	_, tok = state.admit(&m, true, true, .Open, 0)
	testing.expect(t, state.finish(&m, tok, .Allocation, -1, true))
	o3, _, hp, ok = state.take(&m, tok)
	testing.expect(t, ok && !hp)
	testing.expect_value(t, o3, state.Outcome.Allocation)
	a, _ := state.admit(&m, true, true, .Open, 0)
	testing.expect_value(t, a, state.Admit.Admitted)
}

@(test)
admission_order :: proc(t: ^testing.T) {
	// Off the main thread, invalid arguments still report the thread refusal.
	m: state.Machine
	a, _ := state.admit(&m, false, false, .Choose, 9)
	testing.expect_value(t, a, state.Admit.Not_Main)
	testing.expect_value(t, m.phase, state.Phase.Idle)
	// A nested call with invalid arguments reports Busy and leaves the outer call intact.
	_, tok := state.admit(&m, true, true, .Choose, 3)
	a, _ = state.admit(&m, true, false, .Open, 0)
	testing.expect_value(t, a, state.Admit.Busy)
	testing.expect_value(t, m.token, tok)
	testing.expect_value(t, m.phase, state.Phase.Pending)
	// An off-main refusal never disturbs a pending call.
	a, _ = state.admit(&m, false, true, .Open, 0)
	testing.expect_value(t, a, state.Admit.Not_Main)
	testing.expect_value(t, m.token, tok)
}

@(test)
activation_rule :: proc(t: ^testing.T) {
	testing.expect(t, !state.wants_activation(false, false))
	testing.expect(t, !state.wants_activation(false, true))
	testing.expect(t, state.wants_activation(true, false))
	testing.expect(t, !state.wants_activation(true, true))
}
