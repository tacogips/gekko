#+build darwin
package main

// External consumer of region_blur using public Gekko API only: no Metal or
// Foundation import. A surface producer draws a sharp step, the step is shown
// 1:1, a rounded frosted region is blurred over it and a modal card is drawn on
// top. gputest stands in for the window because it needs no application.

import "core:fmt"
import "core:os"
import "core:time"
import "../../gpu"
import "../../gputest"
import rb "../../region_blur"
import "../../surface"

// Faults the tests inject around the public calls. The zero value is a normal run.
Faults :: struct {
	second_latch, color, destination, presentation_failed, wait_error: bool,
	wait_stuck, destroy_stuck, latch_stuck: bool,
	producer_delay, deadline: time.Duration, // deadline bounds each wait; zero is 2 seconds
}

// One entry per owner made and released. early_drops counts a latch released under a live callback.
Counts :: struct {
	latches_made, latches_released, colors_made, colors_released, commands_begun, commands_ended: int,
	tickets_drawn, tickets_retired, fixtures_made, fixtures_released, early_drops: int,
}

Report :: struct {
	ok:          bool,
	outstanding: int,
	// Not nil when a callback or a fence did not finish. Everything it may still use stays live:
	// call recover_host again, or exit the process without freeing.
	retained:    ^Host,
	counts:      Counts,
}

Outcome :: enum {
	Clean, // every owner of the frame was released
	Failed, // released, but a completion or a release failed
	Retained, // something may still be in use and was kept
}

// Latch callbacks run on a Metal thread after completion. This is the one place that reads them.
observe :: proc(h: ^Host, l: ^gpu.Latch) -> gpu.Latch_State {
	if h.faults.latch_stuck {return .Pending}
	if l == &h.produced && time.tick_since(h.produced_from) < h.faults.producer_delay {return .Pending}
	state := gpu.latch_state(l)
	if l == &h.shown && h.faults.presentation_failed && state != .Pending {return .Failed}
	return state
}

limit :: proc(h: ^Host) -> time.Duration {
	return h.faults.deadline if h.faults.deadline != 0 else 2 * time.Second
}

// Waits for a submitted latch through its final store. .Pending means the deadline passed.
await :: proc(h: ^Host, l: ^gpu.Latch) -> gpu.Latch_State {
	start := time.tick_now()
	for observe(h, l) == .Pending && time.tick_since(start) <= limit(h) {
		time.sleep(time.Millisecond)
	}
	return observe(h, l)
}

pixel :: proc(bytes: []u8, width, x, y: int) -> [4]u8 {
	i := (y * width + x) * 4
	return {bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]}
}

Host :: struct {
	fixture:       gputest.Fixture,
	comp:          surface.Compositor,
	target:        surface.Target,
	blur:          rb.Blurrer,
	produced:      gpu.Latch,
	shown:         gpu.Latch,
	// The owners of the current frame. settle_frame releases them, also across retries.
	color:         gputest.Color,
	command:       gputest.Command,
	ticket:        rb.Ticket,
	producing:     bool, // the producer was committed; cleared when its latch is released
	produced_from: time.Tick,
	committed:     bool, // the frame's command was committed, so shown will fire
	waited:        bool, // and it reached a terminal status
	showing:       bool, // the command was committed; cleared when shown is released
	frames_ok:     bool, // both scales passed; a retained host still tells a setup failure apart
	drain:         gputest.Status, // what the last renderer teardown answered
	faults:        Faults,
	counts:        Counts,
}

// One frame at the given scale. The logical window is 64 x 48 points. Only settle_frame releases
// what a frame acquired, so every return is safe.
frame :: proc(h: ^Host, scale: int) -> (ok: bool) {
	gpu.scoped_pool()
	size := [2]int{64 * scale, 48 * scale}
	renderer := gputest.renderer(&h.fixture)
	if surface.ensure(&h.comp, &h.target, size) != .None {return false}
	if !gpu.latch_init(&h.produced) {return false}
	h.counts.latches_made += 1
	if h.faults.second_latch || !gpu.latch_init(&h.shown) {return false}
	h.counts.latches_made += 1

	// 1. Render the canvas into the target and commit the producer.
	producer: surface.Producer
	encoder, _, err := surface.begin(&h.comp, &h.target, surface.Clear{0, 0, 0, 1}, &producer)
	if err != .None {return false}
	step := [1]gpu.Quad{{bounds = {32, 0, 32, 48}, clip = {0, 0, 64, 48}, rgba = {1, 1, 1, 1}}}
	gpu.emit_quads(renderer, encoder, {64, 48}, size, step[:], nil)
	if _, aerr := surface.end_attach(&producer, gpu.latch_block(&h.produced)); aerr != .None {
		surface.discard(&producer)
		return false
	}
	surface.commit(&producer)
	// From here the producer must finish before its latch or target goes, whatever fails later.
	h.producing = true
	h.produced_from = time.tick_now()

	if h.faults.color || gputest.make_color(&h.fixture, &h.color, size, .Shared) != .Ok {return false}
	h.counts.colors_made += 1
	if h.faults.destination || gputest.begin(&h.fixture, &h.command, &h.color, size) != .Ok {return false}
	h.counts.commands_begun += 1
	cmd := gputest.handle(&h.command)
	pass, st := gputest.pass(&h.command, .Clear, {0, 0, 0, 1})
	if st != .Ok {return false}
	// Open and end a clear so later preserving passes start from defined content.
	clear := gpu.begin_overlay(cmd, pass)
	if clear == nil {return false}
	gpu.end_overlay(clear)
	pass, st = gputest.pass(&h.command, .Load)
	if st != .Ok {return false}

	// 2. Show the sharp content.
	if surface.composite(&h.comp, &h.target, cmd, pass, size, gpu.latch_block(&h.shown)) != .None {
		return false
	}
	// 3. Frost a rounded pane.
	source, serr := surface.source(&h.comp, &h.target)
	if serr != .None {return false}
	region := rb.scaled(
		rb.Region {
			bounds = {20, 8, 24, 32},
			clip = {0, 0, 64, 48},
			corner_radius = 6,
			radius = 6,
			tint = {1, 1, 1, 0.1},
			opacity = 1,
		},
		f64(scale),
	)
	ticket, berr := rb.draw(&h.blur, source, cmd, pass, size, {region})
	if berr != .None {return false}
	h.ticket = ticket
	h.counts.tickets_drawn += 1
	// 4. Later content on the same command and pass.
	card_enc := gpu.begin_preserving(cmd, pass, gpu.color_target(pass))
	if card_enc == nil {return false}
	card := [1]gpu.Quad{{bounds = {28, 20, 8, 8}, clip = {0, 0, 64, 48}, rgba = {0, 1, 0, 1}}}
	gpu.emit_quads(renderer, card_enc, {64, 48}, size, card[:], nil)
	gpu.end_overlay(card_enc)

	busy := rb.destroy(&h.blur) == .Busy
	if gputest.commit(&h.command) != .Ok {return false}
	h.committed, h.showing = true, true
	// 5. The frame has completed or failed: retire it.
	waited := wait_command(h)
	if waited == .Pending {return false}
	retired := retire_ticket(h)
	if waited != .Ok || await(h, &h.shown) != .Completed {return false}
	bytes, taken := gputest.take_bgra(&h.command)
	if taken != .Ok {return false}
	defer delete(bytes)

	w := size.x
	sharp_left := pixel(bytes, w, 4 * scale, 4 * scale)
	sharp_right := pixel(bytes, w, 60 * scale, 4 * scale)
	// Just left of the step inside the pane: black in the source, gray once frosted.
	frosted := pixel(bytes, w, 30 * scale, 14 * scale)
	later := pixel(bytes, w, 32 * scale, 24 * scale)
	ok =
		busy &&
		retired &&
		sharp_left == {0, 0, 0, 255} &&
		sharp_right == {255, 255, 255, 255} &&
		frosted.x > 40 && frosted.x < 200 && frosted.x == frosted.y && frosted.y == frosted.z &&
		later == {0, 255, 0, 255}
	if !ok {
		fmt.eprintln("scale", scale, busy, retired, sharp_left, sharp_right, frosted, later)
	}
	return ok
}

// Waits for the committed command to reach a terminal status. .Pending: the deadline passed.
wait_command :: proc(h: ^Host) -> gputest.Status {
	start := time.tick_now()
	status := gputest.Status.Pending
	for {
		if !h.faults.wait_stuck {status = gputest.wait(&h.command)}
		if status != .Pending || time.tick_since(start) > limit(h) {break}
		time.sleep(time.Millisecond)
	}
	if status == .Ok || status == .GPU_Error {h.waited = true}
	if status == .Ok && h.faults.wait_error {return .GPU_Error}
	return status
}

// Only after the command completed, failed or was discarded unsubmitted.
retire_ticket :: proc(h: ^Host) -> bool {
	if h.ticket == (rb.Ticket{}) {return true}
	if rb.retire(&h.blur, h.ticket) != .None {return false}
	h.ticket = {}
	h.counts.tickets_retired += 1
	return true
}

// Releases what the current frame acquired, in dependency order. Stops with .Retained at the first
// owner that may still be in use; calling again continues from there.
settle_frame :: proc(h: ^Host) -> (result: Outcome) {
	if h.committed && !h.waited {
		if wait_command(h) != .Ok && !h.waited {return .Retained}
	}
	if h.command.self != nil {
		status := gputest.close(&h.command) if h.committed else gputest.discard(&h.command)
		if status != .Ok {return .Retained}
		h.command = {}
		h.counts.commands_ended += 1
	}
	// Terminal or never submitted: either way the ticket may go.
	if !retire_ticket(h) {return .Retained}
	if h.producing {
		state := await(h, &h.produced)
		if state == .Pending {return .Retained}
		if state == .Failed {result = .Failed}
	}
	if h.showing {
		state := await(h, &h.shown)
		if state == .Pending {return .Retained}
		if state == .Failed {result = .Failed}
	}
	h.committed, h.waited = false, false
	release_latch(h, &h.produced)
	release_latch(h, &h.shown)
	if h.color.self != nil {
		if gputest.release_color(&h.color) != .Ok {return .Retained}
		h.color = {}
		h.counts.colors_released += 1
	}
	return result
}

release_latch :: proc(h: ^Host, l: ^gpu.Latch) {
	if gpu.latch_block(l) == nil {return}
	// An unsubmitted latch never fires, so only a submitted one can be dropped too early.
	submitted := &h.producing if l == &h.produced else &h.showing
	if submitted^ && observe(h, l) == .Pending {h.counts.early_drops += 1}
	submitted^ = false
	gpu.latch_destroy(l)
	h.counts.latches_released += 1
}

// Releases the renderer and everything made from it. Only after the frame settled.
teardown :: proc(h: ^Host) -> Outcome {
	result := Outcome.Clean
	// Every command is terminal here, so the window has drained.
	rb.retire_all(&h.blur)
	if rb.destroy(&h.blur) != .None {return .Retained}
	surface.release(&h.target)
	surface.destroy(&h.comp)
	if h.fixture.self != nil {
		h.drain = gputest.Status.Pending if h.faults.destroy_stuck else gputest.destroy(&h.fixture)
		if h.drain != .Ok {return .Retained}
		h.fixture = {}
		h.counts.fixtures_released += 1
	}
	return result
}

// Retries a retained host. True once everything was released; the caller then frees it.
recover_host :: proc(h: ^Host) -> bool {
	return settle_frame(h) != .Retained && teardown(h) != .Retained
}

frames :: proc(h: ^Host) -> (ok: bool, settled: bool) {
	if gputest.init(&h.fixture) != .Ok {return false, true}
	h.counts.fixtures_made += 1
	renderer := gputest.renderer(&h.fixture)
	if surface.init(&h.comp, renderer) != .None || rb.init(&h.blur, renderer) != .None {return false, true}
	for scale in ([?]int{1, 2}) {
		ok = frame(h, scale)
		outcome := settle_frame(h)
		if outcome == .Retained {return false, false}
		if outcome == .Failed {ok = false}
		if !ok {break}
	}
	return ok, true
}

run :: proc(faults: Faults) -> (r: Report) {
	h, allocation := new(Host)
	if allocation != nil || h == nil {return}
	h.faults = faults
	ok, settled := frames(h)
	h.frames_ok = ok
	r.outstanding = rb.outstanding(&h.blur)
	if !settled || teardown(h) == .Retained {
		r.counts, r.retained = h.counts, h
		return
	}
	r.ok, r.counts = ok, h.counts
	free(h)
	return
}

exit_code :: proc(r: Report) -> int {
	return 0 if r.ok && r.outstanding == 0 else 1
}

// Reports a host that teardown kept, after one more retry under the same conditions.
// lifetime: h stays live until the process ends; nothing here frees it.
report_retained :: proc(fault: string, h: ^Host) {
	first := h.drain
	h.drain = .Ok // the retry has to answer again
	recovered := recover_host(h)
	fmt.printfln(
		"DRAIN fault=%s frames=%v first=%v retry=%v recovered=%v live=%v borrow_refused=%v made=%d released=%d early=%d",
		fault,
		h.frames_ok,
		first,
		h.drain,
		recovered,
		h.fixture.self != nil,
		gputest.renderer(&h.fixture) == nil,
		h.counts.fixtures_made,
		h.counts.fixtures_released,
		h.counts.early_drops,
	)
}

main :: proc() {
	// GEKKO_DRAIN_FAULT=no_fence or failed_fence makes the real renderer teardown fence of this
	// thread fail; anything else changes nothing.
	fault := os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator)
	gpu.drain_fault_arm_named(fault)
	r := run({})
	// A retained host is still live: the process ends with it, without freeing.
	if r.retained != nil {report_retained(fault, r.retained)}
	code := exit_code(r)
	fmt.printfln("CONSUMER ok=%d outstanding=%d code=%d", int(r.ok), r.outstanding, code)
	os.exit(code)
}
