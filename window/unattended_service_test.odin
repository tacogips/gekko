#+test
package window

// Windowless tests of the unattended service delivery decision and its model step. The
// native delivery is exercised by tests/unattended_window (scenario service).

import "core:testing"

service_ready :: proc() -> Service_Input {
	return {hook = true, enabled = true, init_ok = true, loop_active = true, live = true}
}

@(test)
unattended_service_eligibility_exclusions :: proc(t: ^testing.T) {
	testing.expect(t, unattended_service_eligible(service_ready()))
	// Each exclusion alone yields zero deliveries: nil hook, disabled mode, failed init,
	// no loop, not live, stop, failure, expiry, startup guard, draw, nested depth, an
	// active service and a GPU error.
	for i in 0 ..< 13 {
		s := service_ready()
		switch i {
		case 0:  s.hook = false
		case 1:  s.enabled = false
		case 2:  s.init_ok = false
		case 3:  s.loop_active = false
		case 4:  s.live = false
		case 5:  s.stopped = true
		case 6:  s.failed = true
		case 7:  s.expired = true
		case 8:  s.guarded = true
		case 9:  s.in_draw = true
		case 10: s.nested = true
		case 11: s.active = true
		case 12: s.gpu_error = true
		}
		testing.expectf(t, !unattended_service_eligible(s), "exclusion %d delivered", i)
	}
}

@(test)
unattended_service_model_polls_make_no_progress :: proc(t: ^testing.T) {
	m: Model
	step :: proc(m: ^Model, op: Model_Op, arg: int = 0) -> int {
		code, fx := model_step(m, op, arg)
		assert(fx == Turn_Effects{})
		return code
	}
	// An idle poll is delivered and changes nothing, even repeatedly, before any draw.
	before := m
	for _ in 0 ..< 5 {
		testing.expect_value(t, step(&m, .Service), 1)
		testing.expect(t, m.delivered)
	}
	testing.expect_value(t, m.services, 5)
	m.services = before.services
	m.delivered = false
	testing.expect(t, m == before)
	// Settled request: the client requests display and the next turn draws.
	testing.expect_value(t, step(&m, .Service, 1), 1)
	testing.expect(t, m.pending && m.dirty)
	testing.expect_value(t, step(&m, .Turn, TURN_DEFER), 1)
	testing.expect(t, m.waiting)
	testing.expect_value(t, step(&m, .Service), 1) // eligible while Waiting, no wake
	testing.expect(t, m.waiting && !m.pending)
	testing.expect_value(t, step(&m, .Turn), 0)
	testing.expect_value(t, step(&m, .Service, 1), 1) // explicit wake
	testing.expect(t, !m.waiting && m.pending)
	testing.expect_value(t, step(&m, .Turn, TURN_COMMIT), 1)
	// Request then close in one call: stop wins, the pending frame is never drawn.
	testing.expect_value(t, step(&m, .Service, 3), 1)
	testing.expect_value(t, m.phase, Model_Phase.Stopping)
	testing.expect(t, m.delivered)
	commits := m.commits
	testing.expect_value(t, step(&m, .Turn), 0)
	testing.expect_value(t, m.commits, commits)
	// Suppressed after stop.
	testing.expect_value(t, step(&m, .Service, 1), 0)
	testing.expect(t, !m.delivered)
	// Suppressed after a GPU failure; the first failure stays.
	g: Model
	testing.expect_value(t, step(&g, .Gpu_Fail), 1)
	testing.expect_value(t, g.failure, Failure.Gpu)
	testing.expect_value(t, step(&g, .Service), 0)
	testing.expect_value(t, step(&g, .Idle_Stall), 0)
	testing.expect_value(t, g.failure, Failure.Gpu)
}

@(test)
unattended_service_polling_then_stall :: proc(t: ^testing.T) {
	m: Model
	for _ in 0 ..< 4 {
		code, _ := model_step(&m, .Service, 0)
		testing.expect_value(t, code, 1)
	}
	code, _ := model_step(&m, .Idle_Stall, 0)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, m.failure, Failure.Stalled)
	code, _ = model_step(&m, .Service, 1)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, m.services, 4)
}
