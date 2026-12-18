#+test
package retirement

import "core:testing"

// Independent reference written directly from proofs/Retirement.lean `step`.
// It deliberately does not call the production `step`.
ref_step :: proc(p: u32, d: u32, t: bool, op: u32, n: u32, late: bool, ready: bool) -> (ph: u32, debt: u32, timed: bool, fx: u32) {
	// phase 0 waiting, 1 releasing, 2 done; op 0 sample, 1 returned.
	if p == 0 && op == 0 {
		if n > d {
			return p, d, t, 0
		}
		if n == 0 {
			if ready {
				return 1, 0, t, 1
			}
			return 0, 0, t, 0
		}
		return 0, n, t || late, 0
	}
	if p == 1 && op == 1 {
		return 2, d, t, 2
	}
	return p, d, t, 0
}

@(test)
retirement_vectors_match_lean_reference :: proc(t: ^testing.T) {
	vals := [5]u32{0, 1, 2, 4294967294, 4294967295}
	count := 0
	seen := make(map[[7]u32]bool, context.temp_allocator)
	defer delete(seen)
	for p in ([3]u32{0, 1, 2}) {
		for d in vals {
			for n in vals {
				for tt in ([2]u32{0, 1}) {
					for op in ([2]u32{0, 1}) {
						for late in ([2]u32{0, 1}) {
							for ready in ([2]u32{0, 1}) {
								count += 1
								seen[[7]u32{p, d, tt, op, n, late, ready}] = true
								eph, ed, et, efx := ref_step(p, d, tt == 1, op, n, late == 1, ready == 1)
								ph, debt, timed, fx := vector(p, d, tt, op, n, late, ready)
								if !testing.expectf(t, ph == eph && debt == ed && timed == et && vector_effect(fx) == efx,
									"vector p=%d d=%d t=%d op=%d n=%d late=%d ready=%d: got (%d,%d,%v,%d) want (%d,%d,%v,%d)",
									p, d, tt, op, n, late, ready, ph, debt, timed, vector_effect(fx), eph, ed, et, efx) {
									return
								}
							}
						}
					}
				}
			}
		}
	}
	testing.expect_value(t, count, 1200)
	testing.expect_value(t, len(seen), 1200)
}

@(test)
retirement_delay_boundaries :: proc(t: ^testing.T) {
	// Zero budget, zero elapsed.
	testing.expect_value(t, delay(0, 0, 5000), i64(0))
	// One nanosecond of budget left.
	testing.expect_value(t, delay(1, 0, 5000), i64(1))
	// Equality: elapsed == budget expires.
	testing.expect_value(t, delay(1000, 1000, 5000), i64(0))
	testing.expect_value(t, delay(1000, 999, 5000), i64(1))
	testing.expect_value(t, delay(1000, 1001, 5000), i64(0))
	// The 1ms cap.
	testing.expect_value(t, delay(5_000_000_000, 0, 5000), i64(1_000_000))
	testing.expect_value(t, delay(5_000_000_000, 4_999_999_999, 5000), i64(1))
	// Slot exhaustion, and negative elapsed (clock anomaly saturates like Nat).
	testing.expect_value(t, delay(5_000_000_000, 0, 0), i64(0))
	testing.expect_value(t, delay(100, -50, 3), i64(150))
	testing.expect_value(t, delay(100, -1_000_000, 3), i64(1_000_000))
}

@(test)
retirement_sticky_stale_and_deferral :: proc(t: ^testing.T) {
	// Stale sample larger than stored debt is ignored entirely.
	s := State{phase = .Waiting, debt = 2, timed = true}
	ns, fx := step(s, sample(5, true, true))
	testing.expect_value(t, ns, s)
	testing.expect_value(t, fx, Effect.Hold)
	// Deferral at zero: waiting stays, timed preserved, no release.
	ns, fx = step(State{phase = .Waiting, debt = 0, timed = true}, sample(0, true, false))
	testing.expect_value(t, ns, State{phase = .Waiting, debt = 0, timed = true})
	testing.expect_value(t, fx, Effect.Hold)
	// Expiry at positive debt is sticky through later samples and release.
	s2, _ := step(State{phase = .Waiting, debt = 3, timed = false}, sample(2, true, false))
	testing.expect(t, s2.timed && s2.debt == 2)
	s3, fx3 := step(s2, sample(0, false, true))
	testing.expect(t, s3.timed && s3.phase == .Releasing)
	testing.expect_value(t, fx3, Effect.Release)
	s4, fx4 := step(s3, returned())
	testing.expect(t, s4.timed && s4.phase == .Done)
	testing.expect_value(t, fx4, Effect.Destroy)
	// Terminal: nothing applies after Done.
	s5, fx5 := step(s4, sample(0, false, true))
	testing.expect_value(t, s5, s4)
	testing.expect_value(t, fx5, Effect.Hold)
	s6, fx6 := step(s4, returned())
	testing.expect_value(t, s6, s4)
	testing.expect_value(t, fx6, Effect.Hold)
	// Returned is inapplicable while waiting; samples while releasing hold.
	s7, fx7 := step(start(1), returned())
	testing.expect_value(t, fx7, Effect.Hold)
	testing.expect_value(t, s7, start(1))
	s8, fx8 := step(State{phase = .Releasing, debt = 0, timed = false}, sample(0, false, true))
	testing.expect_value(t, fx8, Effect.Hold)
	testing.expect_value(t, s8.phase, Phase.Releasing)
}

@(test)
retirement_at_most_once_over_sequences :: proc(t: ^testing.T) {
	// Deterministic pseudo-random event streams: releases at most one,
	// destroys at most one, destroy never precedes release, and neither
	// effect ever fires with a positive sample.
	state: u32 = 0x12345678
	next :: proc(s: ^u32) -> u32 {
		s^ = s^ * 1664525 + 1013904223
		return s^ >> 24
	}
	for trial in 0 ..< 200 {
		s := start(u32(trial % 4))
		releases, destroys := 0, 0
		for _ in 0 ..< 40 {
			r := next(&state)
			e: Event
			switch r % 4 {
			case 0:
				e = sample(u32(next(&state) % 5), (r & 4) != 0, (r & 8) != 0)
			case 1:
				e = returned()
			case 2:
				e = sample(0, (r & 4) != 0, (r & 8) != 0)
			case:
				e = sample(1, (r & 4) != 0, false)
			}
			ns, fx := step(s, e)
			if e.kind == .Sample && e.remaining > 0 && fx != .Hold {
				testing.expectf(t, false, "effect %v fired at positive debt (trial %d)", fx, trial)
				return
			}
			if fx == .Release {
				releases += 1
			}
			if fx == .Destroy {
				destroys += 1
			}
			s = ns
			if releases > 1 || destroys > 1 || destroys > releases {
				testing.expectf(t, false, "at-most-once violated: releases=%d destroys=%d (trial %d)", releases, destroys, trial)
				return
			}
			if s.phase == .Releasing && !(e.kind == .Sample && e.remaining == 0) {
				// Still fine: releasing is only entered through a zero sample.
			}
		}
		// Conditional discharge: a zero consent sample plus returned always
		// reaches Done from any reachable state.
		s2, _ := step(s, sample(0, false, true))
		s3, _ := step(s2, returned())
		testing.expect_value(t, s3.phase, Phase.Done)
	}
}

@(test)
retirement_discharge_paths :: proc(t: ^testing.T) {
	// Positive-debt consent is masked; discharge needs a fresh zero sample.
	s := start(2)
	fx: Effect
	s, fx = step(s, sample(2, false, true))
	testing.expect_value(t, fx, Effect.Hold)
	testing.expect_value(t, s.debt, u32(2))
	s, fx = step(s, sample(1, false, true))
	testing.expect_value(t, fx, Effect.Hold)
	testing.expect_value(t, s.debt, u32(1))
	s, fx = step(s, sample(0, false, false))
	testing.expect_value(t, fx, Effect.Hold)
	testing.expect_value(t, s.debt, u32(0))
	s, fx = step(s, sample(0, false, true))
	testing.expect_value(t, fx, Effect.Release)
	s, fx = step(s, returned())
	testing.expect_value(t, fx, Effect.Destroy)
	testing.expect_value(t, s.phase, Phase.Done)
}
