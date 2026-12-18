#+test
package retirement

import "core:testing"

// Second independent test-step file for the decision package. The first
// independent file pins reachable-state invariants and hand traces; these
// two pin the exact numeric contract of `delay` against an i128 oracle
// (zero slots, saturating remainder, 1ms cap) and the iterated 5000-sleep
// exhaustion bound the driver relies on, simulated step by step.

@(test)
retirement_independent2_delay_exact_i128_oracle_grid :: proc(t: ^testing.T) {
	budgets := ([5]i64{0, 1, 1_000_000, 2, 5_000_000_000})
	elapseds := ([11]i64{-2_000_000_000, -1, 0, 1, 999_999, 1_000_000, 1_000_001, 4_999_999_999, 5_000_000_000, 5_000_000_001, 9_000_000_000_000})
	slotss := ([6]u32{0, 1, 2, 4999, 5000, max(u32)})
	for budget in budgets {
		for elapsed in elapseds {
			// Independent oracle in i128: saturating remainder, capped.
			rem := i128(budget) - i128(elapsed)
			positive_cap := i128(1_000_000)
			for slots in slotss {
				want: i64 = 0
				if slots != 0 && rem > 0 {
					want = 1_000_000 if rem > positive_cap else i64(rem)
				}
				got := delay(budget, elapsed, slots)
				if !testing.expectf(t, got == want,
					"delay(budget=%d, elapsed=%d, slots=%d) = %d, want %d", budget, elapsed, slots, got, want) {
					return
				}
			}
		}
	}
}

@(test)
retirement_independent2_delay_iterated_slot_exhaustion :: proc(t: ^testing.T) {
	// Simulate the driver's sleep loop with a sleeper that advances the
	// clock by only 1ns per sleep (heavily interrupted sleeps): delay must
	// stay at the 1ms cap while slots remain, and reach exactly zero after
	// precisely 5000 sleeps at elapsed == 5000ns -- slot exhaustion, not
	// the 5s budget, is what expires the wait.
	budget: i64 = 5_000_000_000
	elapsed: i64 = 0
	slots: u32 = 5000
	steps := 0
	for delay(budget, elapsed, slots) > 0 {
		if steps >= 5000 {
			testing.expectf(t, false, "delay still positive after 5000 sleeps (elapsed=%d slots=%d)", elapsed, slots)
			return
		}
		// Before the last slot is spent the returned delay is the cap.
		if slots > 1 {
			if !testing.expect_value(t, delay(budget, elapsed, slots), i64(1_000_000)) { return }
		}
		elapsed += 1
		slots -= 1
		steps += 1
	}
	testing.expect_value(t, steps, 5000)
	testing.expect_value(t, elapsed, i64(5000))
	testing.expect_value(t, slots, u32(0))
	testing.expect_value(t, delay(budget, elapsed, slots), i64(0))
	// One slot earlier the delay was still the full cap: exhaustion is
	// exact, with no off-by-one in either direction.
	testing.expect_value(t, delay(budget, 4999, 1), i64(1_000_000))
	testing.expect_value(t, delay(budget, 4999, 0), i64(0))
}
