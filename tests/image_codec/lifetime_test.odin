#+build darwin
#+test
package image_codec_tests

// Cancellation, fault injection, allocator refusal and worker threads.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import codec "../../image_codec"
import fx "fixtures"

// Counts allocations and refuses from the `fail_at`th on (0: never).
Refusing :: struct {
	parent:  runtime.Allocator,
	calls:   int,
	fail_at: int,
	refused: bool,
	live:    int,
}

refusing_allocator :: proc(r: ^Refusing) -> runtime.Allocator {
	return {refusing_proc, r}
}

refusing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.fail_at > 0 && r.calls >= r.fail_at {
			r.refused = true
			return nil, .Out_Of_Memory
		}
	}
	out, err := r.parent.procedure(r.parent.data, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			r.live += 1
		case .Free:
			if old_memory != nil {
				r.live -= 1
			}
		}
	}
	return out, err
}

@(private = "file")
Canceller :: struct {
	armed:     codec.Stage,
	triggered: bool,
}

@(private = "file", thread_local)
canceller: Canceller

@(private = "file")
cancel_at :: proc(stage: codec.Stage) {
	if stage == canceller.armed {
		canceller.triggered = true
	}
}

@(private = "file")
cancel_poll :: proc(_: rawptr) -> bool {
	return canceller.triggered
}

@(private = "file")
Operation :: enum {
	Probe,
	Decode,
	Encode,
}

@(private = "file")
Sample :: struct {
	png:  []u8,
	view: codec.View,
}

// Runs one operation; reports its error and whether it published a result.
@(private = "file")
run :: proc(op: Operation, sample: Sample, cancel: codec.Cancel) -> (codec.Error, bool) {
	switch op {
	case .Probe:
		info, err := codec.probe(sample.png, {cancel = cancel})
		return err, info != {}
	case .Decode:
		// Reduced, straight and more than 64 rows, so every stage is reached.
		image, err := codec.decode(sample.png, {size = codec.Exact{40, 70}, layout = {alpha = .Straight}, cancel = cancel})
		published := image.data != nil
		codec.destroy(&image)
		return err, published
	case .Encode:
		options := codec.Encode_Options{format = .JPEG, quality = 0.8, max_bytes = 1 << 20, cancel = cancel}
		out, err := codec.encode(sample.view, options)
		published := out != nil
		delete(out)
		return err, published
	}
	return .None, false
}

@(private = "file")
make_sample :: proc() -> Sample {
	pixels := fx.noise(100 * 180 * 4, context.temp_allocator)
	return {fx.rgba_png(100, 180, pixels, context.temp_allocator), {pixels, 100, 180, 400, {alpha = .Opaque}}}
}

@(test)
cancel_everywhere :: proc(t: ^testing.T) {
	begin()
	sample := make_sample()
	stages := [Operation]bit_set[codec.Stage] {
		.Probe  = {.Entry, .After_Source},
		.Decode = {.Entry, .After_Source, .After_Decode, .After_Draw, .Row, .Publish},
		.Encode = {.Entry, .Before_Finalize, .Publish},
	}
	for op in Operation {
		for stage in stages[op] {
			begin()
			codec.hooks_barrier(cancel_at)
			canceller = {armed = stage}
			err, published := run(op, sample, {poll = cancel_poll})
			testing.expectf(t, canceller.triggered, "%v never reached %v", op, stage)
			testing.expectf(t, err == .Cancelled && !published, "%v at %v: %v", op, stage, err)
			expect_no_live(t)
		}
	}
	// A cancel that first becomes true while a failure is being reported still wins.
	after_fault :: proc(_: rawptr) -> bool {
		return codec.hooks_state().fired
	}
	for site in codec.Site {
		for op in Operation {
			begin()
			codec.hooks_arm(site)
			err, published := run(op, sample, {poll = after_fault})
			if codec.hooks_state().fired {
				testing.expectf(t, err == .Cancelled && !published, "%v fault %v with cancel: %v", op, site, err)
			}
			expect_no_live(t)
		}
	}
	// A nil poll never cancels.
	for op in Operation {
		err, published := run(op, sample, {})
		testing.expect_value(t, err, codec.Error.None)
		testing.expect(t, published)
	}
}

@(test)
faults_everywhere :: proc(t: ^testing.T) {
	begin()
	sample := make_sample()
	for site in codec.Site {
		reached := false
		for op in Operation {
			begin()
			codec.hooks_arm(site)
			err, published := run(op, sample, {})
			state := codec.hooks_state()
			if state.fired {
				reached = true
				want := codec.Error.Native
				#partial switch site {
				case .Source, .Properties, .Frame:
					want = .Malformed
				}
				testing.expectf(t, err == want && !published, "%v fault %v: %v want %v", op, site, err, want)
			} else {
				testing.expectf(t, err == .None, "%v without %v: %v", op, site, err)
			}
			testing.expectf(t, state.live == 0, "live objects: %d after %v fault %v", state.live, op, site)
			err, published = run(op, sample, {})
			testing.expectf(t, err == .None && published, "%v after fault %v: %v", op, site, err)
			testing.expectf(t, codec.hooks_state().live == 0, "live objects: %d after the retry of %v %v", codec.hooks_state().live, op, site)
		}
		testing.expectf(t, reached, "fault site %v was never reached", site)
	}
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	begin()
	pixels := fx.noise(64 * 48 * 4, context.temp_allocator)
	split := fx.png(64, 48, pixels, {ctype = 6, split = true}, context.temp_allocator)
	refusals: [2]int
	for op in 0 ..< 2 {
		for n := 1; n < 64; n += 1 {
			r := Refusing{parent = context.allocator, fail_at = n}
			err: codec.Error
			if op == 0 {
				image, e := codec.decode(split, {verify = .Stream}, refusing_allocator(&r))
				err = e
				testing.expect(t, (image.data != nil) == (e == .None))
				codec.destroy(&image)
			} else {
				out, e := codec.encode({pixels, 64, 48, 256, {alpha = .Straight}}, {format = .PNG, max_bytes = 1 << 20}, refusing_allocator(&r))
				err = e
				testing.expect(t, (out != nil) == (e == .None))
				delete(out, refusing_allocator(&r))
			}
			testing.expectf(t, r.live == 0, "op %d refusal %d: %d allocations live", op, n, r.live)
			testing.expectf(t, codec.hooks_state().live == 0, "live objects after refusal %d", n)
			if !r.refused {
				testing.expect_value(t, err, codec.Error.None)
				break
			}
			testing.expectf(t, err == .Out_Of_Memory, "op %d refusal %d: %v", op, n, err)
			refusals[op] += 1
		}
	}
	// Joined IDAT, inflate window and output; bounded buffer and exact copy.
	testing.expectf(t, refusals[0] >= 3, "decode refusals: %d", refusals[0])
	testing.expectf(t, refusals[1] == 2, "encode refusals: %d", refusals[1])
}

@(private = "file")
Worker :: struct {
	inputs:   [8][]u8,
	expected: [8][]u8,
	start:    ^sync.Barrier,
	failures: int,
	live:     int,
}

@(private = "file")
work :: proc(th: ^thread.Thread) {
	w := (^Worker)(th.data)
	codec.hooks_reset()
	sync.barrier_wait(w.start)
	for i in 0 ..< 20 {
		k := (i + th.user_index) % 8
		image, err := codec.decode(w.inputs[k], {size = codec.Fit{48, 48}})
		if err != .None || string(image.data) != string(w.expected[k]) {
			w.failures += 1
		}
		codec.destroy(&image)
	}
	w.live = codec.hooks_state().live
}

@(test)
threads :: proc(t: ^testing.T) {
	begin()
	rgb := fx.noise(160 * 120 * 3, context.temp_allocator)
	start: sync.Barrier
	sync.barrier_init(&start, 8)
	workers: [8]Worker
	handles: [8]^thread.Thread
	inputs, expected: [8][]u8
	for k in 0 ..< 8 {
		inputs[k] = fx.tiff(160, 120, rgb, u32(k + 1), context.temp_allocator)
		image, err := codec.decode(inputs[k], {size = codec.Fit{48, 48}}, context.temp_allocator)
		testing.expect_value(t, err, codec.Error.None)
		expected[k] = image.data
	}
	for i in 0 ..< 8 {
		workers[i] = {inputs = inputs, expected = expected, start = &start}
		handles[i] = thread.create(work)
		handles[i].data = &workers[i]
		handles[i].user_index = i
		thread.start(handles[i])
	}
	for i in 0 ..< 8 {
		thread.join(handles[i])
		thread.destroy(handles[i])
		testing.expectf(t, workers[i].failures == 0 && workers[i].live == 0, "thread %d: %d failures, %d live", i, workers[i].failures, workers[i].live)
	}
}
