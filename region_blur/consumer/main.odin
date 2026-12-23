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

// Latch callbacks run on a Metal thread after completion.
await :: proc(l: ^gpu.Latch) -> bool {
	start := time.tick_now()
	for gpu.latch_state(l) == .Pending {
		if time.tick_since(start) > 2 * time.Second {
			return false
		}
		time.sleep(time.Millisecond)
	}
	return gpu.latch_state(l) == .Completed
}

pixel :: proc(bytes: []u8, width, x, y: int) -> [4]u8 {
	i := (y * width + x) * 4
	return {bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]}
}

Host :: struct {
	fixture:  gputest.Fixture,
	comp:     surface.Compositor,
	target:   surface.Target,
	blur:     rb.Blurrer,
	produced: gpu.Latch,
	shown:    gpu.Latch,
}

// One frame at the given scale. The logical window is 64 x 48 points.
frame :: proc(h: ^Host, scale: int) -> (ok: bool) {
	gpu.scoped_pool()
	size := [2]int{64 * scale, 48 * scale}
	renderer := gputest.renderer(&h.fixture)
	if surface.ensure(&h.comp, &h.target, size) != .None {return false}
	if !gpu.latch_init(&h.produced) || !gpu.latch_init(&h.shown) {return false}
	defer gpu.latch_destroy(&h.produced)
	defer gpu.latch_destroy(&h.shown)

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
	// The producer must finish even if a later step fails.
	defer {
		if !await(&h.produced) {ok = false}
	}

	color: gputest.Color
	command: gputest.Command
	if gputest.make_color(&h.fixture, &color, size, .Shared) != .Ok {return false}
	defer if gputest.release_color(&color) != .Ok {ok = false}
	if gputest.begin(&h.fixture, &command, &color, size) != .Ok {return false}
	defer {
		// Terminal either way: close finished work, discard unsubmitted work.
		if gputest.close(&command) != .Ok {gputest.discard(&command)}
	}
	cmd := gputest.handle(&command)
	pass, st := gputest.pass(&command, .Clear, {0, 0, 0, 1})
	if st != .Ok {return false}
	// Open and end a clear so later preserving passes start from defined content.
	clear := gpu.begin_overlay(cmd, pass)
	if clear == nil {return false}
	gpu.end_overlay(clear)
	pass, st = gputest.pass(&command, .Load)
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
	// 4. Later content on the same command and pass.
	card_enc := gpu.begin_preserving(cmd, pass, gpu.color_target(pass))
	if card_enc == nil {return false}
	card := [1]gpu.Quad{{bounds = {28, 20, 8, 8}, clip = {0, 0, 64, 48}, rgba = {0, 1, 0, 1}}}
	gpu.emit_quads(renderer, card_enc, {64, 48}, size, card[:], nil)
	gpu.end_overlay(card_enc)

	busy := rb.destroy(&h.blur) == .Busy
	if gputest.commit(&command) != .Ok {
		// Never submitted: abandoned, so the ticket may be retired.
		rb.retire(&h.blur, ticket)
		return false
	}
	waited := gputest.wait(&command)
	for waited == .Pending {waited = gputest.wait(&command)}
	// 5. The frame has completed or failed: retire it.
	retired := rb.retire(&h.blur, ticket) == .None
	if waited != .Ok || !await(&h.shown) {return false}
	bytes, taken := gputest.take_bgra(&command)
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

run :: proc() -> (ok: bool, outstanding: int) {
	h := new(Host)
	defer free(h)
	if gputest.init(&h.fixture) != .Ok {return false, 0}
	defer if gputest.destroy(&h.fixture) != .Ok {ok = false}
	renderer := gputest.renderer(&h.fixture)
	if surface.init(&h.comp, renderer) != .None {return false, 0}
	defer surface.destroy(&h.comp)
	defer surface.release(&h.target)
	if rb.init(&h.blur, renderer) != .None {return false, 0}
	ok = frame(h, 1) && frame(h, 2)
	outstanding = rb.outstanding(&h.blur)
	rb.retire_all(&h.blur)
	if rb.destroy(&h.blur) != .None {ok = false}
	return
}

main :: proc() {
	ok, outstanding := run()
	code := 0 if ok && outstanding == 0 else 1
	fmt.printfln("CONSUMER ok=%d outstanding=%d code=%d", int(ok), outstanding, code)
	os.exit(code)
}
