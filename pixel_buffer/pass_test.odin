#+test
#+build darwin
package gekko_pixel_buffer

import "core:testing"
import "core:fmt"
import gt "../gputest"
import gpu "../gpu"
import dec "decisions"

@(private = "file")
PASS_SEAMS :: #config(PIXEL_BUFFER_PASS_SEAMS, false)

@(private = "file")
worker_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	(^bool)(user)^ = true
	return .Ok
}

@(private = "file")
worker_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	(^bool)(user)^ = true
	return .Ok
}

@(test)
test_pass_clear_components :: proc(t: ^testing.T) {
	for component in 0..<4 {
		for value in ([4]f64{-0.01, 0, 1, 1.01}) {
			o := Pass_Options{pixels = {4, 3}, parent = {0, 0, 4, 3}, load = .Clear}
			switch component {
			case 0: o.clear.red = value
			case 1: o.clear.green = value
			case 2: o.clear.blue = value
			case 3: o.clear.alpha = value
			}
			want := Status.Input
			if value >= 0 && value <= 1 {want = .Ok}
			testing.expect_value(t, pass_options_status(o), want)
			o.load = .Load
			testing.expect_value(t, pass_options_status(o), Status.Ok)
		}
	}
}

@(test)
test_pass_option_geometry :: proc(t: ^testing.T) {
	valid := Pass_Options{pixels = {4, 3}, parent = {0, 0, 4, 3}, load = .Load}
	// Empty half-open clips, including those on the far edge, are valid.
	for box in ([4]gpu.Pixel_Box{{0, 0, 0, 0}, {4, 3, 4, 3}, {0, 1, 4, 1}, {2, 0, 2, 3}}) {
		o := valid
		o.parent = box
		testing.expect_value(t, pass_options_status(o), Status.Ok)
	}
	for box in ([6]gpu.Pixel_Box{{-1, 0, 4, 3}, {0, -1, 4, 3}, {2, 0, 1, 3}, {0, 2, 4, 1}, {0, 0, 5, 3}, {0, 0, 4, 4}}) {
		o := valid
		o.parent = box
		testing.expect_value(t, pass_options_status(o), Status.Target)
	}
	for pixels in ([4][2]int{{0, 3}, {4, 0}, {int(dec.MAX_AXIS) + 1, 3}, {4, int(dec.MAX_AXIS) + 1}}) {
		o := valid
		o.pixels = pixels
		testing.expect_value(t, pass_options_status(o), Status.Target)
	}
}

@(test)
test_pass_worker_rejection :: proc(t: ^testing.T) {
	testing.expect_value(t, pthread_main_np(), i32(0))
	called := false
	testing.expect_value(t, with_pass(nil, nil, nil, {}, worker_body, &called), Status.Owner)
	testing.expect_value(t, paint_in_pass(nil, 0, nil, worker_paint, &called), Status.Owner)
	st, issued := draw_region_in_pass(nil, 0, nil, nil, {}, .Straight, {})
	testing.expect_value(t, st, Status.Owner)
	testing.expect(t, !issued && !called)
}

// The default worker run exercises the scalar gate. The inline run additionally
// checks that the actual adapter rejects bad identities before following them.
@(test)
test_pass_private :: proc(t: ^testing.T) {
	// Opening validates the load tag before geometry, and geometry before
	// clear components. Load ignores the clear color entirely.
	options := Pass_Options{pixels = {4, 3}, parent = {0, 0, 4, 3}, load = .Clear}
	options.clear.red = -1
	testing.expect_value(t, pass_options_status(options), Status.Input)
	options.parent.right = 5
	testing.expect_value(t, pass_options_status(options), Status.Target)
	options.load = Pass_Load(255)
	testing.expect_value(t, pass_options_status(options), Status.Input)
	options.load = .Load
	options.parent.right = 4
	testing.expect_value(t, pass_options_status(options), Status.Ok)
	state := dec.Pass_State{phase = .Body, active_serial = 7}
	observation := dec.Pass_Admission{main_thread = true}
	testing.expect_value(t, dec.pass_admit(&state, observation), dec.Status.Owner)
	testing.expect_value(t, state.first_error, dec.Status.Ok)
	when PASS_SEAMS {
		testing.expect_value(t, pthread_main_np(), i32(1))
		pass_issue_failure_case(t)
		saved := pass_state
		pass_state = {phase = .Body, active_serial = 7}
		pass_cell = 7
		defer {
			pass_state = saved
			pass_cell = 0
			scope = {}
		}
		// Phase checks precede all capability pointers, including stale or nil
		// pointers. Recursive child calls cannot mutate the enclosing scope.
		for phase in ([5]dec.Pass_Phase{.Idle, .Opening, .Painting, .Drawing, .Closing}) {
			pass_state.phase = phase
			before := pass_state
			want := Status.Busy
			if phase == .Idle {want = .Closed}
			testing.expect_value(t, pass_enter(nil, 0, nil, .Painting), want)
			testing.expect(t, pass_state == before)
		}
		pass_state.phase = .Body
		// Even an uninitialized scope must reject nil without dereferencing it.
		testing.expect_value(t, pass_enter(&pass_cell, 7, nil, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		copied := Pass_Cell(7)
		testing.expect_value(t, pass_enter(&copied, 7, nil, .Painting), Status.Owner)
		testing.expect_value(t, pass_enter(&pass_cell, 8, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		pass_cell = 0
		// A wrong ID masks cell damage and must not poison the live scope.
		testing.expect_value(t, pass_enter(&pass_cell, 8, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		testing.expect_value(t, pass_enter(&pass_cell, 7, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Stale)
		// Integrity errors report their own status without replacing an earlier
		// latched failure; a wrong cell address still wins before either.
		pass_state.first_error = .Input
		testing.expect_value(t, pass_enter(&copied, 7, nil, .Painting), Status.Owner)
		testing.expect_value(t, pass_enter(&pass_cell, 7, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Input)

		// A foreign renderer masks damage to the registered renderer. Once the
		// registered identity is supplied, the damage is sticky even if repaired.
		pass_state = {phase = .Body, active_serial = 9}
		pass_cell = 9
		registered, other: gpu.Renderer
		scope.renderer = &registered
		scope.snapshot = registered
		registered.state = .Ready
		testing.expect_value(t, pass_enter(&pass_cell, 9, &other, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		testing.expect_value(t, pass_enter(&pass_cell, 9, &registered, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Owner)
		registered = scope.snapshot
		testing.expect_value(t, pass_enter(&pass_cell, 9, &registered, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.phase, dec.Pass_Phase.Body)

		// An empty parent must not hide an invalid painter. In particular, a
		// nil painter is rejected before observing the (here nil) command.
		pass_state = {phase = .Body, active_serial = 10}
		pass_cell = 10
		scope = {renderer = &registered, snapshot = registered}
		testing.expect_value(t, paint_in_pass(&pass_cell, 10, &registered, nil, nil), Status.Input)
		testing.expect_value(t, pass_state.first_error, dec.Status.Input)
		testing.expect_value(t, pass_state.phase, dec.Pass_Phase.Body)
	}
}

when PASS_SEAMS {
	@(private = "file")
	Issue_Case :: struct {
		r: ^gpu.Renderer,
		p: ^Pool,
		first, second: Ticket,
		called, rejected: bool,
	}

	@(private = "file")
	issue_failure_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
		c := (^Issue_Case)(user)
		c.called = true
		rect := Pixel_Rect{0, 0, 4, 3}
		region := Region{destination = rect, clip = rect}
		status, issued := draw_region_in_pass(cell, id, c.r, c.p, c.first, .Straight, region)
		if status != .Ok || !issued {return .Input}
		pass_fail_before_issue = true
		defer pass_fail_before_issue = false
		status, issued = draw_region_in_pass(cell, id, c.r, c.p, c.second, .Straight, region)
		c.rejected = status == .Encoding && !issued
		if !c.rejected {return .Input}
		return .Ok
	}

	@(private = "file")
	pass_issue_failure_case :: proc(t: ^testing.T) {
		if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
		f: gt.Fixture
		if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
		defer gt.destroy(&f)
		r := gt.renderer(&f)
		size := [2]int{7, 5}
		color: gt.Color
		if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
		defer gt.release_color(&color)
		p: Pool
		if !testing.expect_value(t, init(&p, r, 2), Status.Ok) {return}
		defer testing.expect_value(t, destroy(&p), Status.Ok)
		src := make_surface_buffer(4, 3)
		if !testing.expect(t, src != nil) {return}
		defer CFRelease(src)
		a, sa := acquire(&p, Buffer(src))
		if !testing.expect_value(t, sa, Status.Ok) {return}
		defer testing.expect_value(t, cancel(&p, a.ticket), Status.Ok)
		b, sb := acquire(&p, Buffer(src))
		if !testing.expect_value(t, sb, Status.Ok) {return}
		defer testing.expect_value(t, cancel(&p, b.ticket), Status.Ok)
		k: gt.Command
		if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {return}
		defer testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
		cmd := gt.handle(&k)
		c := Issue_Case{r = r, p = &p, first = a.ticket, second = b.ticket}
		before := counters()
		opts := Pass_Options{pixels = size, parent = {1, 1, 6, 4}, load = .Clear}
		status := with_pass(r, cmd, gt.target(&color), opts, issue_failure_body, &c)
		after := counters()
		n := native_of(&p)
		if !testing.expect(t, c.called && c.rejected && status == .Encoding) {return}
		if !testing.expect(t, n.ledger.slots[a.ticket.slot].phase == .Bound &&
		                     n.leases[a.ticket.slot].command == cmd &&
		                     n.ledger.slots[b.ticket.slot].phase == .Ready &&
		                     n.leases[b.ticket.slot].command == nil) {return}
		if !testing.expect(t, after.encoder_begins == before.encoder_begins + 1 &&
		                     after.encoder_ends == before.encoder_ends + 1 &&
		                     after.draw_requests == before.draw_requests + 2 &&
		                     after.draw_calls == before.draw_calls + 1 &&
		                     after.command_retained == before.command_retained + 1) {return}
		if !testing.expect(t, !tls_in_pass && scope.enc == nil && pass_state.phase == .Idle) {return}
		fmt.println("PASS_CASE pre_issue_sibling")
	}
}
