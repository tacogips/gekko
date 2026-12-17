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
		// Restore the Idle state left by the real pass above before the
		// remaining cases call with_pass (pass_reserve requires .Idle).
		pass_state = saved
		pass_cell = 0
		scope = {}
		pass_opening_failure_cases(t)
		pass_capability_zero_case(t)
		pass_exit_damage_cases(t)
		pass_empty_parent_case(t)
		pass_simultaneous_case(t)
		pass_serial_exhaustion_case(t)
	}
}

@(private = "file")
Issue_Case :: struct {
	r: ^gpu.Renderer,
	p: ^Pool,
	first, second: Ticket,
	called, rejected: bool,
}

@(private = "file")
restore_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	// No viewport or scissor setup: only the adapter's restore after the
	// preceding draw can make this full-target quad cover the parent box.
	q := [1]gpu.Quad{{{0, 0, 7, 5}, {0, 0, 7, 5}, {0, 1, 0, 1}}}
	gpu.emit_quads(r, enc, {7, 5}, pixels, q[:], nil)
	return .Ok
}

@(private = "file")
issue_failure_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	c := (^Issue_Case)(user)
	c.called = true
	rect := Pixel_Rect{0, 0, 4, 3}
	region := Region{destination = rect, clip = rect}
	status, issued := draw_region_in_pass(cell, id, c.r, c.p, c.first, .Straight, region)
	if status != .Ok || !issued {return .Input}
	if paint_in_pass(cell, id, c.r, restore_paint, nil) != .Ok {return .Input}
	when PASS_SEAMS {
		pass_fail_before_issue = true
		defer pass_fail_before_issue = false
		status, issued = draw_region_in_pass(cell, id, c.r, c.p, c.second, .Straight, region)
	}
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
	b, sb := acquire(&p, Buffer(src))
	if !testing.expect_value(t, sb, Status.Ok) {return}
	k: gt.Command
	if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {return}
	committed := false
	defer if !committed {testing.expect_value(t, gt.discard(&k), gt.Status.Ok)}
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
	// Commit and read back: the inter-draw painter (no setup of its own) must
	// have painted exactly the parent box, proving viewport/scissor restore
	// after the first draw; the failed sibling drew nothing.
	if !testing.expect_value(t, gt.stage_bgra(&k, size), gt.Status.Ok) {return}
	if !testing.expect_value(t, gt.commit(&k), gt.Status.Ok) {return}
	committed = true
	if !testing.expect_value(t, gt.wait(&k), gt.Status.Ok) {return}
	if !testing.expect_value(t, poll(&p, a.ticket), Status.Ok) {return}
	if !testing.expect_value(t, cancel(&p, b.ticket), Status.Ok) {return}
	data, read_status := gt.take_bgra(&k)
	if !testing.expect_value(t, read_status, gt.Status.Ok) {return}
	defer delete(data)
	if !testing.expect_value(t, gt.close(&k), gt.Status.Ok) {return}
	for y in 0 ..< 5 {
		for x in 0 ..< 7 {
			i := (y*7+x)*4
			inside := x >= 1 && x < 6 && y >= 1 && y < 4
			green := inside
			if !testing.expect_value(t, data[i+1], u8(green ? 255 : 0)) {return}
			if !testing.expect_value(t, data[i+3], u8(green ? 255 : 0)) {return}
		}
	}
	fmt.println("PASS_CASE pre_issue_sibling")
}

@(private = "file")
seam_reset :: proc() {
	when PASS_SEAMS {
		pass_fail_before_issue = false
		pass_open_nil_descriptor = false
		pass_open_attachment_mismatch = false
		pass_open_nil_encoder = false
		pass_open_foreign_encoder = false
		pass_paint_command_not_ready = false
		pass_force_observe_device = false
	}
}

@(private = "file")
seam_open :: proc(kind: int) {
	seam_reset()
	when PASS_SEAMS {
		switch kind {
		case 0: pass_open_nil_descriptor = true
		case 1: pass_open_attachment_mismatch = true
		case 2: pass_open_nil_encoder = true
		case 3: pass_open_foreign_encoder = true
		}
	}
}

@(private = "file")
Flag_Body :: struct {
	called: bool,
	id:      Pass_ID,
}

@(private = "file")
flag_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	u := (^Flag_Body)(user)
	u.called = true
	u.id = id
	return .Ok
}

@(private = "file")
pass_opening_failure_cases :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	size := [2]int{8, 6}
	opts := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
	names := [4]string{"open_nil_descriptor", "open_attachment_mismatch", "open_nil_encoder", "open_foreign_encoder"}
	wants := [4]Status{.Encoding, .Target, .Encoding, .Device}
	for kind in 0 ..< 4 {
		color: gt.Color
		if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
		k: gt.Command
		if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {
			gt.release_color(&color)
			return
		}
		u: Flag_Body
		before := counters()
		serial_before := pass_state.last_serial
		seam_open(kind)
		st := with_pass(r, gt.handle(&k), gt.target(&color), opts, flag_body, &u)
		seam_reset()
		after := counters()
		ok := !u.called && st == wants[kind] && pass_state.last_serial == serial_before + 1 &&
			pass_state.phase == .Idle && scope.enc == nil && !tls_in_pass &&
			after.encoder_ends-after.encoder_begins == before.encoder_ends-before.encoder_begins
		if kind == 3 {
			ok = ok && after.encoder_begins == before.encoder_begins + 1 && after.encoder_ends == before.encoder_ends + 1
		} else {
			ok = ok && after.encoder_begins == before.encoder_begins && after.encoder_ends == before.encoder_ends
		}
		if !testing.expect(t, ok) {
			gt.discard(&k)
			gt.release_color(&color)
			return
		}
		// The burned serial is never reused; a fresh higher serial succeeds.
		u.called = false
		st = with_pass(r, gt.handle(&k), gt.target(&color), opts, flag_body, &u)
		if !testing.expect(t, st == .Ok && u.called && u64(u.id) == serial_before + 2) {
			gt.discard(&k)
			gt.release_color(&color)
			return
		}
		testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
		testing.expect_value(t, gt.release_color(&color), gt.Status.Ok)
		fmt.println("PASS_CASE", names[kind])
	}
}

@(private = "file")
ok_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	return .Ok
}

@(private = "file")
Capability_Case :: struct {
	r: ^gpu.Renderer,
	ok: bool,
}

@(private = "file")
capability_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	c := (^Capability_Case)(user)
	start := pass_native_observations
	copied := cell^
	ok := true
	ok = ok && paint_in_pass(&copied, id, c.r, ok_paint, nil) == .Owner
	ok = ok && paint_in_pass(cell, Pass_ID(u64(id) + 99), c.r, ok_paint, nil) == .Stale
	ok = ok && paint_in_pass(cell, id, nil, ok_paint, nil) == .Owner
	st, issued := draw_region_in_pass(&copied, id, c.r, nil, {}, .Straight, {})
	ok = ok && st == .Owner && !issued
	ok = ok && pass_native_observations == start
	ok = ok && paint_in_pass(cell, id, c.r, ok_paint, nil) == .Ok
	ok = ok && pass_native_observations > start
	c.ok = ok
	return .Ok
}

@(private = "file")
pass_capability_zero_case :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	size := [2]int{8, 6}
	color: gt.Color
	if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
	defer gt.release_color(&color)
	k: gt.Command
	if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
	c := Capability_Case{r = r}
	opts := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
	st := with_pass(r, gt.handle(&k), gt.target(&color), opts, capability_body, &c)
	if !testing.expect(t, st == .Ok && c.ok) {return}
	fmt.println("PASS_CASE capability_zero_observation")
}

@(private = "file")
Damage_Case :: struct {
	r:      ^gpu.Renderer,
	cell:   ^Pass_Cell,
	mode:   int,
	raw:    u8,
	called: bool,
}

@(private = "file")
damage_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	d := (^Damage_Case)(user)
	d.called = true
	switch d.mode {
	case 0: d.cell^ = 0
	case 1: r.queue = nil
	}
	return cast(Status)d.raw
}

@(private = "file")
damage_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	d := (^Damage_Case)(user)
	d.cell = cell
	switch d.mode {
	case 0:
		if paint_in_pass(cell, id, d.r, damage_paint, user) != .Ok {return .Input}
		return paint_in_pass(cell, id, d.r, ok_paint, nil)
	case 1:
		if paint_in_pass(cell, id, d.r, damage_paint, user) != .Ok {return .Input}
		return .Ok
	case 2:
		_ = paint_in_pass(cell, id, d.r, damage_paint, user)
		return .Ok
	case:
		if paint_in_pass(cell, id, d.r, damage_paint, user) != .Ok {return .Input}
		return cast(Status)d.raw
	}
}

@(private = "file")
pass_exit_damage_cases :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	saved_queue := r.queue
	size := [2]int{8, 6}
	// mode, raw paint byte, want with_pass status
	modes := [4][3]u8{{0, 0, u8(Status.Stale)}, {1, 0, u8(Status.Owner)}, {2, 23, u8(Status.Input)}, {3, 255, u8(Status.Input)}}
	for entry in modes {
		color: gt.Color
		if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
		k: gt.Command
		if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {
			gt.release_color(&color)
			return
		}
		// u8(Status.Stale) above is the raw byte 16; body mode 3 returns its raw paint byte (255).
		d := Damage_Case{r = r, mode = int(entry[0]), raw = entry[1]}
		opts := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
		st := with_pass(r, gt.handle(&k), gt.target(&color), opts, damage_body, &d)
		r.queue = saved_queue
		want := cast(Status)entry[2]
		if entry[0] == 3 {want = .Input}
		ok := st == want && d.called
		testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
		testing.expect_value(t, gt.release_color(&color), gt.Status.Ok)
		if !testing.expect(t, ok) {return}
	}
	fmt.println("PASS_CASE exit_damage_callbacks")
}

@(private = "file")
Empty_Case :: struct {
	r:      ^gpu.Renderer,
	pool:   ^Pool,
	ticket: Ticket,
	mode:   int,
	called: bool,
	ok:     bool,
}

@(private = "file")
empty_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	(^Empty_Case)(user).called = true
	return .Ok
}

@(private = "file")
empty_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	e := (^Empty_Case)(user)
	ok := true
	switch e.mode {
	case 0:
		ok = ok && paint_in_pass(cell, id, e.r, empty_paint, e) == .Ok && !e.called
		ok = ok && paint_in_pass(cell, id, e.r, nil, nil) == .Input
	case 1:
		when PASS_SEAMS {
			pass_paint_command_not_ready = true
			ok = ok && paint_in_pass(cell, id, e.r, ok_paint, nil) == .Phase
			pass_paint_command_not_ready = false
		}
	case:
		rect := Pixel_Rect{0, 0, 0, 6}
		region := Region{destination = {0, 0, 8, 6}, clip = rect}
		st, issued := draw_region_in_pass(cell, id, e.r, e.pool, e.ticket, .Straight, region)
		ok = ok && st == .Ok && !issued
		bad := e.ticket
		bad.owner = 99
		st, issued = draw_region_in_pass(cell, id, e.r, e.pool, bad, .Straight, region)
		ok = ok && st == .Owner && !issued
	}
	e.ok = ok
	return .Ok
}

@(private = "file")
pass_empty_parent_case :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	size := [2]int{8, 6}
	p: Pool
	if !testing.expect_value(t, init(&p, r, 1), Status.Ok) {return}
	defer testing.expect_value(t, destroy(&p), Status.Ok)
	src := make_surface_buffer(4, 3)
	if !testing.expect(t, src != nil) {return}
	defer CFRelease(src)
	img, sa := acquire(&p, Buffer(src))
	if !testing.expect_value(t, sa, Status.Ok) {return}
	defer testing.expect_value(t, cancel(&p, img.ticket), Status.Ok)
	wants := [3]Status{.Input, .Phase, .Owner}
	for mode in 0 ..< 3 {
		color: gt.Color
		if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
		k: gt.Command
		if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {
			gt.release_color(&color)
			return
		}
		e := Empty_Case{r = r, pool = &p, ticket = img.ticket, mode = mode}
		opts := Pass_Options{pixels = size, parent = {}, load = .Clear}
		st := with_pass(r, gt.handle(&k), gt.target(&color), opts, empty_body, &e)
		seam_reset()
		testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
		testing.expect_value(t, gt.release_color(&color), gt.Status.Ok)
		if !testing.expect(t, st == wants[mode] && e.ok) {return}
	}
	fmt.println("PASS_CASE empty_parent_precedence")
}

@(private = "file")
Simul_Case :: struct {
	r:      ^gpu.Renderer,
	pool:   ^Pool,
	first:  Ticket,
	second: Ticket,
	ok:     bool,
}

@(private = "file")
alias_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	s := (^Simul_Case)(user)
	n := native_of(s.pool)
	saved := scope.target
	scope.target = n.leases[s.first.slot].texture
	rect := Pixel_Rect{0, 0, 8, 6}
	st, issued := draw_region_in_pass(cell, id, s.r, s.pool, s.first, .Straight, {destination = rect, clip = rect})
	scope.target = saved
	s.ok = st == .Target && !issued
	return .Ok
}

@(private = "file")
simul_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	s := (^Simul_Case)(user)
	rect := Pixel_Rect{0, 0, 4, 3}
	region := Region{destination = rect, clip = rect}
	st, issued := draw_region_in_pass(cell, id, s.r, s.pool, s.first, .Straight, region)
	ok := st == .Ok && issued
	before := counters()
	when PASS_SEAMS {
		pass_force_observe_device = true
		empty := Region{destination = rect, clip = {0, 0, 0, 3}}
		st, issued = draw_region_in_pass(cell, id, s.r, s.pool, s.second, .Straight, empty)
		pass_force_observe_device = false
	}
	after := counters()
	ok = ok && st == .Device && !issued
	ok = ok && after.draw_requests == before.draw_requests && after.draw_calls == before.draw_calls &&
		after.command_retained == before.command_retained
	s.ok = ok
	return .Ok
}

@(private = "file")
pass_simultaneous_case :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	size := [2]int{8, 6}
	color: gt.Color
	if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
	defer gt.release_color(&color)
	p: Pool
	if !testing.expect_value(t, init(&p, r, 2), Status.Ok) {return}
	defer testing.expect_value(t, destroy(&p), Status.Ok)
	// End the failed command's lifetime before the alias probe reuses
	// the pool. LIFO cleanup discards the command before either ticket.
	{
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
		s := Simul_Case{r = r, pool = &p, first = a.ticket, second = b.ticket}
		opts := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
		st := with_pass(r, gt.handle(&k), gt.target(&color), opts, simul_body, &s)
		seam_reset()
		// First sibling is Bound intact; second is still Ready (cancel defer above).
		n := native_of(&p)
		ok := st == .Device && s.ok && n.ledger.slots[a.ticket.slot].phase == .Bound &&
			n.ledger.slots[b.ticket.slot].phase == .Ready
		if !testing.expect(t, ok) {return}
	}
	// Source/target aliasing: the lease texture itself as the pass target is
	// rejected .Target before any draw, leaving the ticket Ready.
	src2 := make_surface_buffer(8, 6)
	if !testing.expect(t, src2 != nil) {return}
	defer CFRelease(src2)
	img2, sa2 := acquire(&p, Buffer(src2))
	if !testing.expect_value(t, sa2, Status.Ok) {return}
	defer testing.expect_value(t, cancel(&p, img2.ticket), Status.Ok)
	s2 := Simul_Case{r = r, pool = &p, first = img2.ticket}
	k2: gt.Command
	if !testing.expect_value(t, gt.begin(&f, &k2, &color, size), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.discard(&k2), gt.Status.Ok)
	opts2 := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
	st2 := with_pass(r, gt.handle(&k2), gt.target(&color), opts2, alias_body, &s2)
	if !testing.expect(t, st2 == .Target && s2.ok) {return}
	fmt.println("PASS_CASE simultaneous_observe_faults")
}

@(private = "file")
pass_serial_exhaustion_case :: proc(t: ^testing.T) {
	if !testing.expect_value(t, pthread_main_np(), i32(1)) {return}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	size := [2]int{8, 6}
	color: gt.Color
	if !testing.expect_value(t, gt.make_color(&f, &color, size, .Shared), gt.Status.Ok) {return}
	defer gt.release_color(&color)
	opts := Pass_Options{pixels = size, parent = {0, 0, 8, 6}, load = .Clear}
	// Final reservation: max(u64) succeeds, the next must fail closed.
	pass_state.last_serial = max(u64) - 1
	k: gt.Command
	if !testing.expect_value(t, gt.begin(&f, &k, &color, size), gt.Status.Ok) {return}
	u: Flag_Body
	st := with_pass(r, gt.handle(&k), gt.target(&color), opts, flag_body, &u)
	if !testing.expect(t, st == .Ok && u.called && u64(u.id) == max(u64)) {
		gt.discard(&k)
		return
	}
	testing.expect_value(t, gt.discard(&k), gt.Status.Ok)
	k2: gt.Command
	if !testing.expect_value(t, gt.begin(&f, &k2, &color, size), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.discard(&k2), gt.Status.Ok)
	u.called = false
	obs := pass_native_observations
	st = with_pass(r, gt.handle(&k2), gt.target(&color), opts, flag_body, &u)
	ok := st == .Exhausted && !u.called && pass_state.last_serial == max(u64) &&
		pass_native_observations == obs && pass_state.phase == .Idle
	if !testing.expect(t, ok) {return}
	fmt.println("PASS_CASE serial_exhaustion")
}
