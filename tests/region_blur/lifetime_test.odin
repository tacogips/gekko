#+build darwin
#+test
package region_blur_tests

// Ownership: stale and foreign handles, in-flight frames, tickets, scratch reuse
// and fault rollback.

import "core:mem"
import "core:testing"
import gpu "../../gpu"
import "../../gputest"
import rb "../../region_blur"
import "../../surface"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
stale_and_foreign :: proc(t: ^testing.T) {
	rig, other: Rig
	size := [2]int{32, 24}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	if !rig_init(t, &other, size) {return}
	defer rig_destroy(t, &other)
	src := image(size, scene_pixel)
	defer delete(src)
	rig_fill_source(t, &rig, src)
	region := whole(size, 4)

	NS.scoped_autoreleasepool()
	f, g: Frame
	if !frame_begin(t, &rig, &f, size, src) {return}
	defer frame_discard(t, &f)
	if !frame_begin(t, &other, &g, size, src) {return}
	defer frame_discard(t, &g)
	cmd := gputest.handle(&f.cmd)
	pass := frame_pass(t, &f)
	expect :: proc(t: ^testing.T, b: ^rb.Blurrer, s: surface.Source, cmd: ^gpu.Command, pass: ^gpu.Pass, size: [2]int, region: rb.Region, want: rb.Error, name: string) {
		ticket, err := rb.draw(b, s, cmd, pass, size, {region})
		testing.expectf(t, err == want && (want == .None || ticket == {}), "%s: got %v want %v", name, err, want)
		rb.retire(b, ticket)
	}

	// A token from before a resize and back to the same size names a dead texture.
	before := rig.source
	rig_resize(t, &rig, {33, 24})
	rig_resize(t, &rig, size)
	_, berr := surface.borrow(before)
	testing.expect_value(t, berr, surface.Error.Incompatible)
	expect(t, &rig.blur, before, cmd, pass, size, region, .Incompatible, "resized")

	before = rig.source
	surface.release(&rig.target)
	expect(t, &rig.blur, before, cmd, pass, size, region, .Incompatible, "released")

	rig_resize(t, &rig, size)
	before = rig.source
	surface.destroy(&rig.comp)
	expect(t, &rig.blur, before, cmd, pass, size, region, .Invalid_Use, "compositor destroyed")
	testing.expect_value(t, surface.init(&rig.comp, gputest.renderer(&rig.fixture)), surface.Error.None)
	expect(t, &rig.blur, before, cmd, pass, size, region, .Incompatible, "compositor reinitialized")
	surface.release(&rig.target)
	rig_resize(t, &rig, size)

	expect(t, &rig.blur, other.source, cmd, pass, size, region, .Incompatible, "foreign source")
	expect(t, &rig.blur, rig.source, gputest.handle(&g.cmd), pass, size, region, .Incompatible, "foreign command")
	// A texture belongs to a device, not to a renderer: two renderers share the system device, so
	// a destination made through the other one is a legitimate target for this renderer's command.
	// (surface.composite has the same rule.) Ownership is enforced on the source and the command.
	testing.expect(t, gputest.renderer(&rig.fixture).device == gputest.renderer(&other.fixture).device)
	expect(t, &rig.blur, rig.source, cmd, frame_pass(t, &g), size, region, .None, "other renderer's destination")

	view, _ := surface.borrow(rig.source)
	alias := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := alias->colorAttachments()->object(0)
	att->setTexture(view.texture)
	att->setLoadAction(.Load)
	att->setStoreAction(.Store)
	expect(t, &rig.blur, rig.source, cmd, alias, size, region, .Incompatible, "destination equals source")

	queue := gputest.renderer(&rig.fixture).queue
	unretained := queue->commandBufferWithUnretainedReferences()
	expect(t, &rig.blur, rig.source, unretained, pass, size, region, .Incompatible, "unretained references")

	submitted := queue->commandBuffer()
	submitted->commit()
	submitted->waitUntilCompleted()
	expect(t, &rig.blur, rig.source, submitted, pass, size, region, .Incompatible, "submitted command")
	testing.expect_value(t, rb.outstanding(&rig.blur), 0)
}

@(test)
in_flight_growth :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{256, 192}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	small := rb.Region{bounds = {4, 4, 40, 32}, clip = {0, 0, 256, 192}, radius = 3, opacity = 1}
	large := rb.Region{bounds = {10, 10, 230, 170}, clip = {0, 0, 256, 192}, radius = 6, opacity = 1}

	NS.scoped_autoreleasepool()
	a, b: Frame
	if !frame_begin(t, &rig, &a, size, dst) {return}
	if !frame_begin(t, &rig, &b, size, dst) {
		frame_discard(t, &a)
		return
	}
	ta, ea := rb.draw(&rig.blur, rig.source, gputest.handle(&a.cmd), frame_pass(t, &a), size, {small})
	first := rig.blur.capacity
	tb, eb := rb.draw(&rig.blur, rig.source, gputest.handle(&b.cmd), frame_pass(t, &b), size, {large})
	testing.expect_value(t, ea, rb.Error.None)
	testing.expect_value(t, eb, rb.Error.None)
	testing.expect(t, rig.blur.capacity.x > first.x && rig.blur.capacity.y > first.y)
	testing.expect_value(t, rb.destroy(&rig.blur), rb.Error.Busy)
	testing.expect_value(t, rb.trim(&rig.blur), rb.Error.Busy)

	// Commit the second first: each command keeps the textures it encoded with.
	got_b := frame_finish(t, &b)
	got_a := frame_finish(t, &a)
	defer delete(got_a)
	defer delete(got_b)
	expect_oracle(t, "in flight A", src, dst, got_a, size, {small}, tolerances(3))
	expect_oracle(t, "in flight B", src, dst, got_b, size, {large}, tolerances(6))
	testing.expect_value(t, rb.retire(&rig.blur, ta), rb.Error.None)
	testing.expect_value(t, rb.destroy(&rig.blur), rb.Error.Busy)
	testing.expect_value(t, rb.retire(&rig.blur, tb), rb.Error.None)
	testing.expect_value(t, rb.trim(&rig.blur), rb.Error.None)
}

@(test)
ticket_limits :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{32, 24}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	defer delete(src)
	rig_fill_source(t, &rig, src)
	region := whole(size, 4)
	second: rb.Blurrer
	if !testing.expect_value(t, rb.init(&second, gputest.renderer(&rig.fixture)), rb.Error.None) {return}
	defer {
		rb.retire_all(&second)
		rb.destroy(&second)
	}

	NS.scoped_autoreleasepool()
	f: Frame
	if !frame_begin(t, &rig, &f, size, src) {return}
	cmd := gputest.handle(&f.cmd)
	pass := frame_pass(t, &f)
	tickets: [rb.MAX_FRAMES]rb.Ticket
	for &ticket in tickets {
		err: rb.Error
		ticket, err = rb.draw(&rig.blur, rig.source, cmd, pass, size, {region})
		testing.expect_value(t, err, rb.Error.None)
	}
	ninth, err := rb.draw(&rig.blur, rig.source, cmd, pass, size, {region})
	testing.expect_value(t, err, rb.Error.Busy)
	testing.expect_value(t, ninth, rb.Ticket{})
	other_ticket, ferr := rb.draw(&second, rig.source, cmd, pass, size, {region})
	testing.expect_value(t, ferr, rb.Error.None)
	testing.expect_value(t, rb.retire(&rig.blur, other_ticket), rb.Error.Incompatible)
	testing.expect_value(t, rb.retire(&rig.blur, {}), rb.Error.None)
	testing.expect_value(t, rb.outstanding(&rig.blur), rb.MAX_FRAMES)
	testing.expect_value(t, rb.retire(&rig.blur, tickets[3]), rb.Error.None)
	testing.expect_value(t, rb.retire(&rig.blur, tickets[3]), rb.Error.Incompatible)
	testing.expect_value(t, rb.outstanding(&rig.blur), rb.MAX_FRAMES - 1)

	// Abandon the command, then the owner is reusable.
	frame_discard(t, &f)
	rb.retire_all(&rig.blur)
	testing.expect_value(t, rb.outstanding(&rig.blur), 0)
	testing.expect_value(t, rb.retire(&rig.blur, tickets[0]), rb.Error.Incompatible)
	dst := image(size, backdrop_pixel)
	defer delete(dst)
	got := render(t, &rig, dst, {region})
	defer delete(got)
	expect_oracle(t, "after abandon", src, dst, got, size, {region}, tolerances(4))
}

when rb.REGION_BLUR_TEST_HOOKS {

	@(private = "file")
	balance :: proc(t: ^testing.T, name: string) {
		c := rb.hooks_counts()
		testing.expectf(t, c[.Retain] == c[.Release], "%s: retain %d release %d", name, c[.Retain], c[.Release])
		testing.expectf(t, c[.Pipeline_New] == c[.Pipeline_Free], "%s: pipelines unbalanced", name)
		testing.expectf(t, c[.Texture_New] == c[.Texture_Free], "%s: textures unbalanced", name)
		testing.expectf(t, c[.Encoder_Begin] == c[.Encoder_End], "%s: encoders unbalanced", name)
	}

	@(test)
	scratch_reuse :: proc(t: ^testing.T) {
		rig: Rig
		size := [2]int{320, 240}
		if !rig_init(t, &rig, size) {return}
		defer rig_destroy(t, &rig)
		src := image(size, scene_pixel)
		dst := image(size, backdrop_pixel)
		defer delete(src)
		defer delete(dst)
		rig_fill_source(t, &rig, src)
		region := rb.Region{bounds = {10, 10, 40, 40}, clip = {0, 0, 320, 240}, radius = 4, opacity = 1}

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		odin_allocations := 0

		rb.hooks_reset()
		for i in 0 ..< 20 {
			NS.scoped_autoreleasepool()
			f: Frame
			if !frame_begin(t, &rig, &f, size, dst) {return}
			cmd := gputest.handle(&f.cmd)
			pass := frame_pass(t, &f)
			ticket: rb.Ticket
			err: rb.Error
			{
				context.allocator = mem.tracking_allocator(&track)
				context.temp_allocator = mem.tracking_allocator(&track)
				ticket, err = rb.draw(&rig.blur, rig.source, cmd, pass, size, {region})
				odin_allocations = int(track.total_allocation_count)
			}
			testing.expect_value(t, err, rb.Error.None)
			got := frame_finish(t, &f)
			delete(got)
			rb.retire(&rig.blur, ticket)
			testing.expectf(t, rb.hooks_counts()[.Texture_New] == 2, "frame %d allocated a texture", i)
		}
		testing.expect_value(t, odin_allocations, 0)

		first := rig.blur.capacity
		wide := region
		wide.bounds.width = 200
		got := render(t, &rig, dst, {wide})
		delete(got)
		testing.expect(t, rig.blur.capacity.x > first.x)
		testing.expect_value(t, rig.blur.capacity.y, first.y)
		grown := rig.blur.capacity
		tall := region
		tall.bounds.height = 180
		got = render(t, &rig, dst, {tall})
		delete(got)
		testing.expect_value(t, rig.blur.capacity.x, grown.x)
		testing.expect(t, rig.blur.capacity.y > grown.y)

		testing.expect_value(t, rb.trim(&rig.blur), rb.Error.None)
		testing.expect_value(t, rig.blur.capacity, [2]int{})
		c := rb.hooks_counts()
		testing.expect_value(t, c[.Texture_New], c[.Texture_Free])
	}

	// A failure on the second region, after the first is fully encoded, issues nothing.
	@(test)
	partial_encode_issues_nothing :: proc(t: ^testing.T) {
		rig: Rig
		size := [2]int{96, 72}
		if !rig_init(t, &rig, size) {return}
		defer rig_destroy(t, &rig)
		src := image(size, scene_pixel)
		dst := image(size, backdrop_pixel)
		defer delete(src)
		defer delete(dst)
		rig_fill_source(t, &rig, src)
		sharp := rb.Region{bounds = {2, 2, 20, 20}, clip = {0, 0, 96, 72}, radius = 0, opacity = 1}
		blurred := rb.Region{bounds = {8, 8, 60, 50}, clip = {0, 0, 96, 72}, radius = 12, opacity = 1}
		regions := []rb.Region{sharp, blurred}

		// Grow the scratch textures first, so only the encoder fault remains.
		warm := render(t, &rig, dst, regions)
		delete(warm)
		before := rig.blur.ledger

		rb.hooks_reset()
		NS.scoped_autoreleasepool()
		f: Frame
		if !frame_begin(t, &rig, &f, size, dst) {return}
		rb.hooks_arm(.Scratch_Encoder)
		ticket, err := rb.draw(&rig.blur, rig.source, gputest.handle(&f.cmd), frame_pass(t, &f), size, regions)
		testing.expect_value(t, rb.hooks_armed(), rb.Hook.None)
		testing.expect_value(t, err, rb.Error.Encoding)
		testing.expect_value(t, ticket, rb.Ticket{})
		counts := rb.hooks_counts()
		testing.expect(t, counts[.Encoder_Begin] > 0, "the first region was not encoded")
		testing.expect_value(t, counts[.Encoder_End], counts[.Encoder_Begin])
		testing.expect_value(t, rig.blur.ledger, before)
		balance(t, "partial encode")
		frame_discard(t, &f)

		g: Frame
		if !frame_begin(t, &rig, &g, size, dst) {return}
		retry, retry_err := rb.draw(&rig.blur, rig.source, gputest.handle(&g.cmd), frame_pass(t, &g), size, regions)
		testing.expect_value(t, retry_err, rb.Error.None)
		testing.expect_value(t, retry, rb.Ticket{owner = before.owner, serial = before.next})
		got := frame_finish(t, &g)
		delete(got)
		testing.expect_value(t, rb.retire(&rig.blur, retry), rb.Error.None)
	}

	@(test)
	fault_rollback :: proc(t: ^testing.T) {
		rig: Rig
		size := [2]int{96, 72}
		if !rig_init(t, &rig, size) {return}
		defer rig_destroy(t, &rig)
		src := image(size, scene_pixel)
		dst := image(size, backdrop_pixel)
		defer delete(src)
		defer delete(dst)
		rig_fill_source(t, &rig, src)
		renderer := gputest.renderer(&rig.fixture)

		for site in ([?]rb.Hook {
				.Library,
				.Pipeline_Down,
				.Pipeline_Across_Source,
				.Pipeline_Across,
				.Pipeline_Down_Rows,
				.Pipeline_Resolve_Source,
				.Pipeline_Resolve,
			}) {
			rb.hooks_reset()
			b: rb.Blurrer
			rb.hooks_arm(site)
			testing.expectf(t, rb.init(&b, renderer) == .Compilation, "%v: init did not fail", site)
			testing.expect_value(t, rb.hooks_armed(), rb.Hook.None)
			testing.expect(t, b == {})
			balance(t, "init")
			testing.expect_value(t, rb.init(&b, renderer), rb.Error.None)
			testing.expect_value(t, rb.destroy(&b), rb.Error.None)
			balance(t, "init retry")
		}

		// Texture faults leave the owner as it was and the command untouched.
		region := rb.Region{bounds = {8, 8, 60, 50}, clip = {0, 0, 96, 72}, radius = 12, opacity = 1}
		for site in ([?]rb.Hook{.Texture_A, .Texture_B}) {
			testing.expect_value(t, rb.trim(&rig.blur), rb.Error.None)
			rb.hooks_reset()
			NS.scoped_autoreleasepool()
			f: Frame
			if !frame_begin(t, &rig, &f, size, dst) {return}
			rb.hooks_arm(site)
			ticket, err := rb.draw(&rig.blur, rig.source, gputest.handle(&f.cmd), frame_pass(t, &f), size, {region})
			testing.expectf(t, err == .Allocation && ticket == {}, "%v: got %v", site, err)
			testing.expect_value(t, rb.outstanding(&rig.blur), 0)
			testing.expect_value(t, rig.blur.capacity, [2]int{})
			testing.expect_value(t, rb.hooks_counts()[.Encoder_Begin], 0)
			balance(t, "texture")
			got := frame_finish(t, &f)
			delete(got)
		}

		// Encoder faults: every opened encoder is ended and no ticket is recorded.
		warm := render(t, &rig, dst, {region})
		delete(warm)
		for site in ([?]rb.Hook{.Scratch_Encoder, .Destination_Encoder}) {
			rb.hooks_reset()
			NS.scoped_autoreleasepool()
			f: Frame
			if !frame_begin(t, &rig, &f, size, dst) {return}
			rb.hooks_arm(site)
			ticket, err := rb.draw(&rig.blur, rig.source, gputest.handle(&f.cmd), frame_pass(t, &f), size, {region})
			testing.expectf(t, err == .Encoding && ticket == {}, "%v: got %v", site, err)
			testing.expect_value(t, rb.outstanding(&rig.blur), 0)
			balance(t, "encoder")
			frame_discard(t, &f)
			got := render(t, &rig, dst, {region})
			expect_oracle(t, "retry", src, dst, got, size, {region}, tolerances(12))
			delete(got)
		}
	}
}
