#+build darwin
#+test
package main

// The consumer's failure paths: nothing is dropped while a callback or command may still use it,
// every owner is released exactly once, and a failure always gives a nonzero exit.

import "core:os"
import "core:testing"
import "core:time"

// Every owner made was released once and nothing was dropped early.
balanced :: proc(t: ^testing.T, c: Counts, loc := #caller_location) {
	testing.expect_value(t, c.latches_released, c.latches_made, loc = loc)
	testing.expect_value(t, c.colors_released, c.colors_made, loc = loc)
	testing.expect_value(t, c.commands_ended, c.commands_begun, loc = loc)
	testing.expect_value(t, c.tickets_retired, c.tickets_drawn, loc = loc)
	testing.expect_value(t, c.fixtures_released, c.fixtures_made, loc = loc)
	testing.expect_value(t, c.early_drops, 0, loc = loc)
}

// The one retry path. Frees h only after everything was released; on false h is untouched and
// still the caller's.
// lifetime: h is the host `run` retained. A Metal callback may still store into its latches until
// recover_host succeeds, so it must not be freed before that.
recover_and_free :: proc(t: ^testing.T, h: ^Host, loc := #caller_location) -> bool {
	if !recover_host(h) {return false}
	balanced(t, h.counts, loc)
	free(h)
	return true
}

// With the faults cleared the retry must succeed. If it does not, the test cannot return: the
// runner would reclaim the memory of a live host, so the process fails with it.
recover_or_exit :: proc(t: ^testing.T, h: ^Host, loc := #caller_location) {
	h.faults = {}
	if !recover_and_free(t, h, loc) {
		testing.expect(t, false, "the retained host could not be released", loc = loc)
		os.exit(1)
	}
}

// Retention where the caller expects release: the failed expectation stands, and the host is
// recovered or the process ends with it, so no report ever names a freed host.
expect_released :: proc(t: ^testing.T, r: Report, loc := #caller_location) -> (released: bool) {
	if !testing.expect(t, r.retained == nil, loc = loc) {
		recover_or_exit(t, r.retained, loc)
		return false
	}
	return true
}

// A failure that was released completely. Returns only the run's counts.
failed_clean :: proc(t: ^testing.T, faults: Faults, loc := #caller_location) -> (counts: Counts) {
	r := run(faults)
	testing.expect(t, !r.ok, loc = loc)
	testing.expect(t, exit_code(r) != 0, loc = loc)
	counts = r.counts
	if !expect_released(t, r, loc) {
		return
	}
	testing.expect_value(t, r.outstanding, 0, loc = loc)
	balanced(t, counts, loc)
	return
}

// A persistent failure keeps the owners live, also across a refused retry; once it clears, the
// retry releases them once.
retained_then_recovered :: proc(t: ^testing.T, faults: Faults, loc := #caller_location) -> (held: Counts) {
	r := run(faults)
	testing.expect(t, !r.ok, loc = loc)
	testing.expect(t, exit_code(r) != 0, loc = loc)
	h := r.retained
	if !testing.expect(t, h != nil, "owners must be retained", loc = loc) {
		return r.counts
	}
	held = h.counts
	testing.expect_value(t, held.early_drops, 0, loc = loc)
	// Retry with the fault still armed: refused, and nothing changes hands.
	refused := !recover_and_free(t, h, loc)
	if !testing.expect(t, refused, "a retry under the fault must be refused", loc = loc) {
		return
	}
	testing.expect_value(t, h.counts, held, loc = loc)
	recover_or_exit(t, h, loc)
	return
}

@(test)
success_releases_everything_once :: proc(t: ^testing.T) {
	r := run({})
	testing.expect(t, r.ok)
	testing.expect_value(t, exit_code(r), 0)
	if !expect_released(t, r) {
		return
	}
	testing.expect_value(t, r.outstanding, 0)
	testing.expect_value(t, r.counts.latches_made, 4)
	testing.expect_value(t, r.counts.colors_made, 2)
	testing.expect_value(t, r.counts.commands_begun, 2)
	testing.expect_value(t, r.counts.tickets_drawn, 2)
	balanced(t, r.counts)
}

@(test)
second_latch_refusal_releases_the_first :: proc(t: ^testing.T) {
	c := failed_clean(t, {second_latch = true})
	testing.expect_value(t, c.latches_made, 1)
}

@(test)
destination_failure_settles_a_delayed_producer :: proc(t: ^testing.T) {
	start := time.tick_now()
	c := failed_clean(t, {producer_delay = 200 * time.Millisecond, destination = true})
	testing.expect(t, time.tick_since(start) >= 200 * time.Millisecond)
	testing.expect_value(t, c.latches_made, 2)
}

@(test)
failed_presentation_completion_fails_the_run :: proc(t: ^testing.T) {
	failed_clean(t, {presentation_failed = true})
}

@(test)
color_failure_settles_the_producer :: proc(t: ^testing.T) {
	c := failed_clean(t, {color = true})
	testing.expect_value(t, c.colors_made, 0)
}

@(test)
failed_command_completion_releases_once :: proc(t: ^testing.T) {
	failed_clean(t, {wait_error = true})
}

@(test)
stuck_callback_keeps_its_storage :: proc(t: ^testing.T) {
	held := retained_then_recovered(t, {latch_stuck = true, deadline = 50 * time.Millisecond})
	testing.expect_value(t, held.latches_released, 0)
	testing.expect_value(t, held.fixtures_released, 0)
}

@(test)
stuck_command_fence_keeps_its_owners :: proc(t: ^testing.T) {
	held := retained_then_recovered(t, {wait_stuck = true, deadline = 50 * time.Millisecond})
	testing.expect_value(t, held.commands_ended, 0)
	testing.expect_value(t, held.colors_released, 0)
	testing.expect_value(t, held.tickets_retired, 0)
	testing.expect_value(t, held.fixtures_released, 0)
}

@(test)
stuck_renderer_fence_keeps_the_fixture :: proc(t: ^testing.T) {
	held := retained_then_recovered(t, {destroy_stuck = true, deadline = 50 * time.Millisecond})
	testing.expect_value(t, held.fixtures_released, 0)
}
