#+test
package retirement

import "core:testing"

// Independent tests added by the test step. Expected values below are
// hand-derived from proofs/Retirement.lean and design.md, not from the
// production `step` (the differential test in retirement_test.odin already
// covers the transcribed reference; these pin boundary, counterexample and
// reachable-state properties that the vector table does not name).

ind_expect_step :: proc(t: ^testing.T, s: ^State, e: Event, want: State, want_fx: Effect, label: string) -> bool {
	ns, fx := step(s^, e)
	ok := testing.expectf(t, ns == want && fx == want_fx,
		"%s: got (%v,%d,%v)/%v want (%v,%d,%v)/%v", label, ns.phase, ns.debt, ns.timed, fx, want.phase, want.debt, want.timed, want_fx)
	s^ = ns
	return ok
}

@(test)
retirement_independent_start_and_defensive_vectors :: proc(t: ^testing.T) {
	testing.expect_value(t, start(0), State{phase = .Waiting, debt = 0, timed = false})
	testing.expect_value(t, start(1), State{phase = .Waiting, debt = 1, timed = false})
	testing.expect_value(t, start(max(u32)), State{phase = .Waiting, debt = max(u32), timed = false})
	// Numeric mappings used by the differential vectors.
	testing.expect_value(t, vector_phase(.Waiting), u32(0))
	testing.expect_value(t, vector_phase(.Releasing), u32(1))
	testing.expect_value(t, vector_phase(.Done), u32(2))
	testing.expect_value(t, vector_effect(.Hold), u32(0))
	testing.expect_value(t, vector_effect(.Release), u32(1))
	testing.expect_value(t, vector_effect(.Destroy), u32(2))
	// Defensive, unreachable-from-the-model inputs: phase codes other than
	// 0/1 map to Done, op other than 0 is Returned, and flag codes other
	// than exactly 1 are false. Pin the production coercion explicitly.
	ph, debt, timed, fx := vector(3, 7, 1, 0, 0, 1, 1)
	testing.expect_value(t, ph, u32(2))
	testing.expect_value(t, debt, u32(7))
	testing.expect_value(t, timed, true)
	testing.expect_value(t, fx, Effect.Hold)
	ph, debt, timed, fx = vector(max(u32), 0, 2, 2, 9, 2, 2)
	testing.expect_value(t, ph, u32(2))
	testing.expect_value(t, debt, u32(0))
	testing.expect_value(t, timed, false) // t=2 is not == 1
	testing.expect_value(t, fx, Effect.Hold)
	// op=2 is Returned, inapplicable while Waiting even at zero debt.
	ph, debt, timed, fx = vector(0, 0, 0, 2, 0, 1, 1)
	testing.expect_value(t, ph, u32(0))
	testing.expect_value(t, debt, u32(0))
	testing.expect_value(t, timed, false)
	testing.expect_value(t, fx, Effect.Hold)
	// late/ready codes other than 1 are false, so a zero sample cannot release.
	_, _, _, fx = vector(0, 5, 0, 0, 0, 1, 2)
	testing.expect_value(t, fx, Effect.Hold)
}

@(test)
retirement_independent_zero_sample_expiry_and_stale_counterexamples :: proc(t: ^testing.T) {
	// Lean `deferral`: a zero sample preserves timed exactly; the expired
	// bit is latched only by a positive-debt sample (`expiry`). So expiry
	// reported together with the zero-debt sample must NOT set timed.
	s := State{phase = .Waiting, debt = 0, timed = false}
	if !ind_expect_step(t, &s, sample(0, true, false), State{phase = .Waiting, debt = 0, timed = false}, .Hold, "zero expired defer") { return }
	if !ind_expect_step(t, &s, sample(0, true, true), State{phase = .Releasing, debt = 0, timed = false}, .Release, "zero expired consent") { return }
	// Same when the stored debt was positive and this sample first hits zero.
	s = State{phase = .Waiting, debt = 5, timed = false}
	if !ind_expect_step(t, &s, sample(0, true, false), State{phase = .Waiting, debt = 0, timed = false}, .Hold, "drop to zero expired defer") { return }
	// Stale (regressing) samples are ignored entirely: an expired stale
	// sample must not latch timed, consume debt, or release.
	s = State{phase = .Waiting, debt = 2, timed = false}
	if !ind_expect_step(t, &s, sample(3, true, true), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "stale expired one above") { return }
	if !ind_expect_step(t, &s, sample(max(u32), true, true), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "stale expired at max") { return }
	// Equality is not stale: remaining == debt is a real observation.
	s = State{phase = .Waiting, debt = max(u32), timed = false}
	if !ind_expect_step(t, &s, sample(max(u32), true, true), State{phase = .Waiting, debt = max(u32), timed = true}, .Hold, "equal at max expired consent masked") { return }
	if !ind_expect_step(t, &s, sample(max(u32) - 1, false, true), State{phase = .Waiting, debt = max(u32) - 1, timed = true}, .Hold, "max minus one") { return }
	// Consent at positive debt (even debt == stored debt) never releases.
	s = State{phase = .Waiting, debt = 1, timed = false}
	if !ind_expect_step(t, &s, sample(1, false, true), State{phase = .Waiting, debt = 1, timed = false}, .Hold, "consent at debt one") { return }
}

@(test)
retirement_independent_delay_grid_properties :: proc(t: ^testing.T) {
	budgets := [6]i64{0, 1, 999_999, 1_000_000, 1_000_001, 5_000_000_000}
	elapseds := [7]i64{0, 1, 999_999, 1_000_000, 1_000_001, 5_000_000_000, 5_000_000_001}
	for budget in budgets {
		for elapsed in elapseds {
			for slots in ([3]u32{0, 1, 5000}) {
				d := delay(budget, elapsed, slots)
				if !testing.expectf(t, d >= 0 && d <= 1_000_000, "delay(%d,%d,%d)=%d out of cap", budget, elapsed, slots, d) { return }
				if slots == 0 || elapsed >= budget {
					if !testing.expect_value(t, d, i64(0)) { return }
				} else {
					// Positive exactly when budget remains, and never more
					// than remains; at the cap only at/above 1ms remaining.
					rem := budget - elapsed
					if !testing.expectf(t, d > 0 && d <= rem && (d == 1_000_000 || d == rem),
						"delay(%d,%d,%d)=%d rem=%d", budget, elapsed, slots, d, rem) { return }
				}
			}
		}
	}
	// Negative elapsed saturates like Nat subtraction (clock anomaly).
	testing.expect_value(t, delay(0, -1, 3), i64(1))
	testing.expect_value(t, delay(5_000_000_000, -5_000_000_000, 3), i64(1_000_000))
	// Negative budgets have no remaining time at any non-negative elapsed,
	// and a still-more-negative elapsed cannot manufacture budget.
	testing.expect_value(t, delay(-1, 0, 3), i64(0))
	testing.expect_value(t, delay(-100, -50, 3), i64(0))
	testing.expect_value(t, delay(100, -50, max(u32)), i64(150))
}

@(test)
retirement_independent_exhaustive_reachable_invariants :: proc(t: ^testing.T) {
	// Breadth-first exploration of every reachable (state, releases,
	// destroys) ledger node from start(n) over the full event alphabet
	// (remaining in {0,1,2,3,max} x expired x ready, plus Returned).
	// Invariants are the Lean Ledger/gates restated as test oracles:
	// Waiting=(0,0), Releasing=(1,0), Done=(1,1); timed and phase rank
	// never decrease; debt never increases; Release only on a Waiting
	// zero+ready sample; Destroy only on Releasing+Returned; a zero or
	// stale sample never changes timed; and sample(0,*,true)+Returned
	// discharges Done from every reachable state (both expired values).
	visited := make(map[[5]u32]bool, context.temp_allocator)
	defer delete(visited)
	key_of :: proc(s: State, rel: u32, des: u32) -> [5]u32 {
		return [5]u32{vector_phase(s.phase), s.debt, (1 if s.timed else 0), rel, des}
	}
	// Fixed queue: reachable nodes are far below this bound (3 phases x
	// 6 debts x 2 timed x 4 ledgers); overflow fails the test loudly.
	queue: [512]Ind_Node
	heads := 0
	tails := 0
	rems := [5]u32{0, 1, 2, 3, max(u32)}
	for n in ([5]u32{0, 1, 2, 3, max(u32)}) {
		s0 := start(n)
		visited[key_of(s0, 0, 0)] = true
		if !testing.expect(t, ind_enqueue(&queue, &tails, Ind_Node{s0, 0, 0})) { return }
		for heads < tails {
			nd := queue[heads]
			heads += 1
			s := nd.s
			// Ledger oracle for this node.
			want_rel: u32 = 0
			want_des: u32 = 0
			if s.phase == .Releasing { want_rel = 1 }
			if s.phase == .Done { want_rel = 1; want_des = 1 }
			if !testing.expectf(t, nd.rel == want_rel && nd.des == want_des,
				"ledger mismatch phase=%v rel=%d des=%d", s.phase, nd.rel, nd.des) { return }
			// Conditional liveness from this exact state, both expired bits.
			for late in ([2]bool{false, true}) {
				mid, _ := step(s, sample(0, late, true))
				end, _ := step(mid, returned())
				if !testing.expectf(t, end.phase == .Done, "no discharge from %v late=%v", s, late) { return }
			}
			// Expand every event.
			for ri in 0 ..< len(rems) {
				for late in ([2]bool{false, true}) {
					for ready in ([2]bool{false, true}) {
						e := sample(rems[ri], late, ready)
						ns, fx := step(s, e)
						// Gate oracles.
						if fx == .Release && !(s.phase == .Waiting && e.remaining == 0 && e.ready) {
							testing.expectf(t, false, "bad Release from %v on %v", s, e); return
						}
						if fx == .Destroy {
							testing.expectf(t, false, "Destroy on a Sample from %v", s); return
						}
						if e.remaining == 0 && ns.timed != s.timed {
							testing.expectf(t, false, "zero sample changed timed %v -> %v", s, ns); return
						}
						if e.remaining > s.debt && s.phase == .Waiting && ns != s {
							testing.expectf(t, false, "stale sample mutated %v -> %v", s, ns); return
						}
						if !ind_check_edge(t, s, ns) { return }
						nrel := nd.rel + (1 if fx == .Release else 0)
						nodes := Ind_Node{ns, nrel, nd.des}
						k := key_of(ns, nrel, nd.des)
						if !visited[k] {
							visited[k] = true
							if !testing.expect(t, ind_enqueue(&queue, &tails, nodes)) { return }
						}
					}
				}
			}
			ns, fx := step(s, returned())
			if fx == .Destroy && !(s.phase == .Releasing) {
				testing.expectf(t, false, "bad Destroy from %v", s); return
			}
			if fx == .Release {
				testing.expectf(t, false, "Returned released from %v", s); return
			}
			if !ind_check_edge(t, s, ns) { return }
			k := key_of(ns, nd.rel, nd.des + (1 if fx == .Destroy else 0))
			if !visited[k] {
				visited[k] = true
				if !testing.expect(t, ind_enqueue(&queue, &tails, Ind_Node{ns, nd.rel, nd.des + (1 if fx == .Destroy else 0)})) { return }
			}
		}
		heads = 0
		tails = 0
	}
	testing.expect(t, len(visited) > 10) // 14 reachable (state, ledger) nodes in total
}

Ind_Node :: struct {
	s:   State,
	rel: u32,
	des: u32,
}

ind_enqueue :: proc(queue: ^[512]Ind_Node, tails: ^int, nd: Ind_Node) -> bool {
	if tails^ >= len(queue^) { return false }
	queue^[tails^] = nd
	tails^ += 1
	return true
}

ind_check_edge :: proc(t: ^testing.T, s: State, ns: State) -> bool {
	// timed may latch false->true (positive non-stale Waiting samples,
	// gated by callers); it must never clear, and phase/debt never regress.
	if s.timed && !ns.timed {
		return testing.expectf(t, false, "timed went true->false %v -> %v", s, ns)
	}
	if vector_phase(ns.phase) < vector_phase(s.phase) {
		return testing.expectf(t, false, "phase regressed %v -> %v", s, ns)
	}
	if ns.debt > s.debt {
		return testing.expectf(t, false, "debt increased %v -> %v", s, ns)
	}
	return true
}

@(test)
retirement_independent_directed_replay_traces :: proc(t: ^testing.T) {
	// Hand-computed Quint-style traces. The environment maintains
	// remaining = submitted - finished itself (enter/finish split from
	// lifetime.qnt); only remaining/expired/ready cross into `step`.
	// Every expected state/effect below was derived from the Lean gates,
	// independently of the production code path under test.

	// A: two commands, expiry racing completion, consent offered early.
	// A stray Returned while Waiting must hold.
	a := start(2)
	if !ind_expect_step(t, &a, returned(), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "A stray returned") { return }
	if !ind_expect_step(t, &a, sample(2, true, true), State{phase = .Waiting, debt = 2, timed = true}, .Hold, "A expired consent masked") { return }
	if !ind_expect_step(t, &a, sample(2, false, true), State{phase = .Waiting, debt = 2, timed = true}, .Hold, "A still two outstanding") { return }
	if !ind_expect_step(t, &a, sample(1, false, true), State{phase = .Waiting, debt = 1, timed = true}, .Hold, "A one finishes ok") { return }
	if !ind_expect_step(t, &a, sample(1, true, false), State{phase = .Waiting, debt = 1, timed = true}, .Hold, "A repeats expiry") { return }
	if !ind_expect_step(t, &a, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = true}, .Release, "A zero consent releases") { return }
	if !ind_expect_step(t, &a, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = true}, .Hold, "A no double release") { return }
	if !ind_expect_step(t, &a, returned(), State{phase = .Done, debt = 0, timed = true}, .Destroy, "A returned destroys") { return }
	if !ind_expect_step(t, &a, returned(), State{phase = .Done, debt = 0, timed = true}, .Hold, "A no double destroy") { return }
	if !ind_expect_step(t, &a, sample(0, true, true), State{phase = .Done, debt = 0, timed = true}, .Hold, "A done is terminal") { return }

	// B: no submissions, host deferral first; expiry at zero never latches.
	b := start(0)
	if !ind_expect_step(t, &b, sample(0, false, false), State{phase = .Waiting, debt = 0, timed = false}, .Hold, "B defer") { return }
	if !ind_expect_step(t, &b, sample(0, true, false), State{phase = .Waiting, debt = 0, timed = false}, .Hold, "B defer expired") { return }
	if !ind_expect_step(t, &b, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = false}, .Release, "B consent releases") { return }
	if !ind_expect_step(t, &b, returned(), State{phase = .Done, debt = 0, timed = false}, .Destroy, "B destroy untimed") { return }

	// C: corrupted/regressing observations replayed against honest debt.
	// remaining can never exceed stored debt from honest counters, so a
	// larger sample is stale: ignored, and its expired bit must not latch.
	c := start(2)
	if !ind_expect_step(t, &c, sample(1, false, false), State{phase = .Waiting, debt = 1, timed = false}, .Hold, "C one finishes") { return }
	if !ind_expect_step(t, &c, sample(2, true, true), State{phase = .Waiting, debt = 1, timed = false}, .Hold, "C regressing sample stale") { return }
	if !ind_expect_step(t, &c, sample(3, true, true), State{phase = .Waiting, debt = 1, timed = false}, .Hold, "C further regress stale") { return }
	if !ind_expect_step(t, &c, sample(1, true, false), State{phase = .Waiting, debt = 1, timed = true}, .Hold, "C honest expiry latches") { return }
	if !ind_expect_step(t, &c, sample(0, false, false), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "C zero defer keeps timed") { return }
	if !ind_expect_step(t, &c, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = true}, .Release, "C releases timed") { return }
	if !ind_expect_step(t, &c, returned(), State{phase = .Done, debt = 0, timed = true}, .Destroy, "C destroys timed") { return }

	// D: expiry bit set on the very sample that reaches zero with consent:
	// release fires and the pre-existing timed=false is preserved (the
	// zero branch never ORs expired), matching Lean `deferral`/`expiry`.
	d := start(1)
	if !ind_expect_step(t, &d, sample(1, true, true), State{phase = .Waiting, debt = 1, timed = true}, .Hold, "D expiry at one") { return }
	e := start(1)
	if !ind_expect_step(t, &e, sample(0, true, true), State{phase = .Releasing, debt = 0, timed = false}, .Release, "D expiry on zero sample") { return }
	if !ind_expect_step(t, &e, returned(), State{phase = .Done, debt = 0, timed = false}, .Destroy, "D destroy untimed") { return }
}

@(test)
retirement_independent_replay_jump_to_zero_and_regress_after_zero :: proc(t: ^testing.T) {
	// Trace E: all remaining work finishes between two samples (3 -> 0
	// directly), then a regressing sample arrives after debt reached
	// zero. Hand-derived from the Lean gates: the stale sample is ignored
	// outright, and the zero samples preserve the latched timed bit.
	e := start(3)
	if !ind_expect_step(t, &e, sample(3, true, true), State{phase = .Waiting, debt = 3, timed = true}, .Hold, "E expiry at full debt") { return }
	if !ind_expect_step(t, &e, sample(0, false, false), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "E jump straight to zero keeps timed") { return }
	if !ind_expect_step(t, &e, sample(1, true, true), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "E regress after zero is stale") { return }
	if !ind_expect_step(t, &e, sample(max(u32), false, true), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "E max after zero is stale") { return }
	if !ind_expect_step(t, &e, sample(0, true, true), State{phase = .Releasing, debt = 0, timed = true}, .Release, "E zero consent releases timed") { return }
	if !ind_expect_step(t, &e, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = true}, .Hold, "E sample while releasing holds") { return }
	if !ind_expect_step(t, &e, returned(), State{phase = .Done, debt = 0, timed = true}, .Destroy, "E returned destroys") { return }
	if !ind_expect_step(t, &e, returned(), State{phase = .Done, debt = 0, timed = true}, .Hold, "E second returned holds") { return }
}

@(test)
retirement_independent_releasing_debt_preserved_and_done_terminal :: proc(t: ^testing.T) {
	// Defensive, unreachable-from-`start` states (the differential vectors
	// generate them as inputs): a Releasing state carrying nonzero debt
	// ignores every sample, and Returned destroys while preserving the
	// stored debt and timed bit exactly. Done is terminal at any debt.
	s := State{phase = .Releasing, debt = 3, timed = true}
	if !ind_expect_step(t, &s, sample(0, false, true), State{phase = .Releasing, debt = 3, timed = true}, .Hold, "releasing zero sample holds") { return }
	if !ind_expect_step(t, &s, sample(2, true, true), State{phase = .Releasing, debt = 3, timed = true}, .Hold, "releasing positive sample holds") { return }
	if !ind_expect_step(t, &s, returned(), State{phase = .Done, debt = 3, timed = true}, .Destroy, "releasing returned destroys preserving debt") { return }
	if !ind_expect_step(t, &s, sample(0, true, true), State{phase = .Done, debt = 3, timed = true}, .Hold, "done sample holds") { return }
	if !ind_expect_step(t, &s, returned(), State{phase = .Done, debt = 3, timed = true}, .Hold, "done returned holds") { return }
	d := State{phase = .Done, debt = max(u32), timed = false}
	if !ind_expect_step(t, &d, sample(0, true, true), State{phase = .Done, debt = max(u32), timed = false}, .Hold, "done at max debt sample holds") { return }
	if !ind_expect_step(t, &d, returned(), State{phase = .Done, debt = max(u32), timed = false}, .Hold, "done at max debt returned holds") { return }
}

@(test)
retirement_independent_delay_monotone_and_saturating :: proc(t: ^testing.T) {
	// Lean `delay` is min(1ms, budget - elapsed) with saturating Nat
	// subtraction, hence nonincreasing in elapsed and pinned at the cap
	// whenever at least 1ms remains. The elapsed list is ascending and
	// stays far from i64 overflow of budget - elapsed.
	elapseds := ([10]i64{-4_000_000_000_000, -1, 0, 1, 999_999, 1_000_000, 1_000_001, 2_000_000, 5_000_000_000, 5_000_000_001})
	for budget in ([3]i64{0, 2_000_000, 5_000_000_000}) {
		prev: i64 = max(i64)
		for elapsed in elapseds {
			d := delay(budget, elapsed, 5000)
			if !testing.expectf(t, d <= prev, "delay(%d,%d) = %d increased from %d", budget, elapsed, d, prev) { return }
			prev = d
			if elapsed <= budget - 1_000_000 {
				if !testing.expect_value(t, d, i64(1_000_000)) { return }
			}
			if elapsed >= budget {
				if !testing.expect_value(t, d, i64(0)) { return }
			}
		}
	}
	// Slot exhaustion dominates even a hugely negative elapsed.
	testing.expect_value(t, delay(5_000_000_000, -4_000_000_000_000, 0), i64(0))
}

@(test)
retirement_independent_delay_exact_sleep_sequences :: proc(t: ^testing.T) {
	// Exact sleep sequences, not just bounds: a 3ms budget is consumed as
	// 1ms + 1ms + 1ms and then delay is zero at elapsed == budget.
	elapsed: i64 = 0
	for want in ([3]i64{1_000_000, 1_000_000, 1_000_000}) {
		d := delay(3_000_000, elapsed, 5000)
		if !testing.expect_value(t, d, want) { return }
		elapsed += d
	}
	testing.expect_value(t, delay(3_000_000, elapsed, 5000), i64(0))
	// A sub-millisecond remainder is returned exactly, never rounded up.
	testing.expect_value(t, delay(2_500_000, 2_000_000, 5000), i64(500_000))
	testing.expect_value(t, delay(2_500_000, 2_499_999, 5000), i64(1))
	// Exactly 1ms remaining is the cap; 1ns less than that is exact.
	testing.expect_value(t, delay(5_000_000_000, 4_999_000_000, 1), i64(1_000_000))
	testing.expect_value(t, delay(5_000_000_000, 4_999_000_001, 1), i64(999_999))
	// After the caller has spent its slots, delay is zero however much
	// budget remains.
	testing.expect_value(t, delay(5_000_000_000, 3_000_000, 0), i64(0))
}

@(test)
retirement_independent_adversarial_stale_expiry_trace :: proc(t: ^testing.T) {
	// Adversarial interleaving: stale/regressing expired samples are
	// interleaved with honest ones. Only an honest (non-stale) positive
	// sample may latch timed; stale expiry bits must be dropped even
	// when they arrive before any honest expiry and after debt hits 0.
	s := start(2)
	if !ind_expect_step(t, &s, sample(3, true, true), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "stale expiry before honest") { return }
	if !ind_expect_step(t, &s, sample(2, false, true), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "honest equal unexpired") { return }
	if !ind_expect_step(t, &s, sample(max(u32), true, true), State{phase = .Waiting, debt = 2, timed = false}, .Hold, "stale max expiry ignored") { return }
	if !ind_expect_step(t, &s, sample(2, true, false), State{phase = .Waiting, debt = 2, timed = true}, .Hold, "honest expiry latches") { return }
	if !ind_expect_step(t, &s, sample(0, true, false), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "zero defer keeps timed") { return }
	if !ind_expect_step(t, &s, sample(1, true, true), State{phase = .Waiting, debt = 0, timed = true}, .Hold, "regress after zero ignored") { return }
	if !ind_expect_step(t, &s, sample(0, false, true), State{phase = .Releasing, debt = 0, timed = true}, .Release, "honest zero consent releases") { return }
	if !ind_expect_step(t, &s, returned(), State{phase = .Done, debt = 0, timed = true}, .Destroy, "destroy preserves timed") { return }
}
