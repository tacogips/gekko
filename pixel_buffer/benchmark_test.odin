#+test
#+build darwin
package gekko_pixel_buffer

// Same-source comparison of the direct import and the checked copy reference. Excluded from
// default test runs: the body runs only with -define:PIXEL_BUFFER_BENCH=true, and check.py
// selects it by name in two builds. `bench-speed` compiles counters out and records timings.
// `bench-counts` keeps counters and a tracking allocator and records counts. No speedup is
// asserted: results are reported with their hardware context.

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "../gpu"
import gt "../gputest"

PIXEL_BUFFER_BENCH :: #config(PIXEL_BUFFER_BENCH, false)
BENCH_FRAMES :: #config(PIXEL_BUFFER_BENCH_FRAMES, 120)
BENCH_WARMUP :: 12
// Hardware and build context supplied by check.py (the process cannot probe these portably).
BENCH_HOST_MODEL :: #config(PIXEL_BUFFER_HOST_MODEL, "unknown")
BENCH_OS_VERSION :: #config(PIXEL_BUFFER_OS_VERSION, "unknown")
BENCH_SDK :: #config(PIXEL_BUFFER_SDK, "unknown")
BENCH_FLAGS :: #config(PIXEL_BUFFER_FLAGS, "unknown")
BENCH_VALIDATION :: #config(PIXEL_BUFFER_VALIDATION, "unknown")

// Adds the counter movement between two snapshots to `into`.
@(private = "file")
accumulate :: proc(into: ^Counters, before, after: Counters) {
	into.locks += after.locks - before.locks
	into.unlocks += after.unlocks - before.unlocks
	into.upload_calls += after.upload_calls - before.upload_calls
	into.upload_bytes += after.upload_bytes - before.upload_bytes
	into.flushes += after.flushes - before.flushes
	into.mapping_attempts += after.mapping_attempts - before.mapping_attempts
	into.wrapper_made += after.wrapper_made - before.wrapper_made
	into.upload_made += after.upload_made - before.upload_made
}

@(private = "file")
Sample :: struct {
	import_ns:  f64,
	encode_ns:  f64,
	total_ns:   f64,
	gpu_ns:     f64,
	gpu_valid:  bool,
}

// Draw one frame of `src` into a freshly cleared target and retire it. Returns timings and
// optionally the readback bytes. The same function serves both paths.
@(private = "file")
bench_frame :: proc(pool: ^Pool, rig: ^Rig_Bench, src: rawptr, policy: Policy, readback: bool) -> (s: Sample, bytes: []u8, ok: bool) {
	r := gt.renderer(&rig.f)
	t0 := time.tick_now()
	img, st := acquire(pool, Buffer(src), policy)
	t1 := time.tick_now()
	if st != .Ok {return {}, nil, false}
	if gt.begin(&rig.f, &rig.k, &rig.c, rig.size) != .Ok {return {}, nil, false}
	if _, ost := gt.open(&rig.k, .Clear, gpu.Clear_Color{0, 0, 0, 1}); ost != .Ok {return {}, nil, false}
	gt.end(&rig.k)
	t2 := time.tick_now()
	if draw(pool, img.ticket, r, gt.handle(&rig.k), gt.target(&rig.c), .Straight) != .Ok {return {}, nil, false}
	t3 := time.tick_now()
	if readback {gt.stage_bgra(&rig.k, rig.size)}
	if gt.commit(&rig.k) != .Ok || gt.wait(&rig.k) != .Ok {return {}, nil, false}
	if readback {
		b, tst := gt.take_bgra(&rig.k)
		if tst != .Ok {return {}, nil, false}
		bytes = b
	}
	g0, g1, gvalid := gt.gpu_interval(&rig.k)
	gt.close(&rig.k)
	if poll(pool, img.ticket) != .Ok {return {}, bytes, false}
	t4 := time.tick_now()
	s.import_ns = f64(time.tick_diff(t0, t1))
	s.encode_ns = f64(time.tick_diff(t2, t3))
	s.total_ns = f64(time.tick_diff(t0, t4))
	if gvalid {
		s.gpu_ns = (g1 - g0) * 1e9
		s.gpu_valid = true
	}
	return s, bytes, true
}

@(private = "file")
Rig_Bench :: struct {
	f:    gt.Fixture,
	c:    gt.Color,
	k:    gt.Command,
	size: [2]int,
}

// Allocator churn is recorded only in builds that keep counters.
@(private = "file")
track_begin :: proc(track: ^mem.Tracking_Allocator) {
	when COUNTERS {
		mem.tracking_allocator_init(track, context.allocator)
	}
}

@(private = "file")
track_end :: proc(track: ^mem.Tracking_Allocator, saved: mem.Allocator) {
	when COUNTERS {
		_ = saved
		fmt.printfln("ALLOC allocations=%d frees=%d bytes_allocated=%d bytes_freed=%d peak=%d outstanding=%d",
			track.total_allocation_count, track.total_free_count, track.total_memory_allocated, track.total_memory_freed,
			track.peak_memory_allocated, len(track.allocation_map))
		mem.tracking_allocator_destroy(track)
	}
}

@(private = "file")
percentile :: proc(v: []f64, p: f64) -> f64 {
	if len(v) == 0 {return 0}
	sorted := slice.clone(v, context.temp_allocator)
	slice.sort(sorted)
	i := min(len(sorted) - 1, int(f64(len(sorted)) * p))
	return sorted[i]
}

@(private = "file")
report :: proc(label: string, size: [2]int, pitch: int, samples: []Sample) {
	imp := make([]f64, len(samples), context.temp_allocator)
	enc := make([]f64, len(samples), context.temp_allocator)
	tot := make([]f64, len(samples), context.temp_allocator)
	gpu_t := make([dynamic]f64, 0, len(samples), context.temp_allocator)
	for s, i in samples {
		imp[i], enc[i], tot[i] = s.import_ns, s.encode_ns, s.total_ns
		if s.gpu_valid {append(&gpu_t, s.gpu_ns)}
	}
	fmt.printfln("BENCH path=%s size=%dx%d pitch=%d frames=%d import_ns_median=%.0f import_ns_p95=%.0f encode_ns_median=%.0f encode_ns_p95=%.0f total_ns_median=%.0f total_ns_p95=%.0f gpu_ns_median=%.0f gpu_samples=%d",
		label, size.x, size.y, pitch, len(samples), percentile(imp, 0.5), percentile(imp, 0.95), percentile(enc, 0.5), percentile(enc, 0.95),
		percentile(tot, 0.5), percentile(tot, 0.95), percentile(gpu_t[:], 0.5), len(gpu_t))
	fmt.printf("SAMPLES path=%s size=%dx%d total_ns=", label, size.x, size.y)
	for v, i in tot {
		if i > 0 {fmt.print(",")}
		fmt.printf("%.0f", v)
	}
	fmt.println()
}

@(test)
test_benchmark_direct_vs_copy :: proc(t: ^testing.T) {
	when !PIXEL_BUFFER_BENCH {
		return
	} else {
		sizes := [2][2]int{{1024, 1024}, {1920, 1080}}
		for size in sizes {
			rig: Rig_Bench
			if !testing.expect_value(t, gt.init(&rig.f), gt.Status.Ok) {return}
			defer gt.destroy(&rig.f)
			if !testing.expect_value(t, gt.make_color(&rig.f, &rig.c, size, .Shared), gt.Status.Ok) {return}
			defer gt.release_color(&rig.c)
			rig.size = size
			r := gt.renderer(&rig.f)

			pool: Pool
			if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
			defer destroy(&pool)
			src := make_surface_buffer(size.x, size.y)
			if !testing.expect(t, src != nil) {return}
			defer CFRelease(src)
			pitch := int(CVPixelBufferGetBytesPerRow(src))

			// Verify both paths against the independent pattern before timing anything.
			for path in ([2]bool{false, true}) {
				faults.no_surface = path
				_, bytes, ok := bench_frame(&pool, &rig, src, .Allow_Copy, true)
				faults.no_surface = false
				if !testing.expect(t, ok) {return}
				good := true
				for y in 0 ..< size.y {
					for x in 0 ..< size.x {
						want := pattern(x, y, size.x, size.y, 255)
						got := bytes[(y * size.x + x) * 4:][:4]
						if got[0] != want[0] || got[1] != want[1] || got[2] != want[2] || got[3] != want[3] {good = false}
					}
				}
				testing.expectf(t, good, "readback differs from the oracle (copy=%v)", path)
				delete(bytes)
			}

			direct := make([dynamic]Sample, 0, BENCH_FRAMES)
			copied := make([dynamic]Sample, 0, BENCH_FRAMES)
			defer delete(direct)
			defer delete(copied)

			track: mem.Tracking_Allocator
			saved := context.allocator
			track_begin(&track)
			when COUNTERS {
				context.allocator = mem.tracking_allocator(&track)
			}
			// Counters are sampled around every frame and attributed to the path that ran it.
			// Warmup frames are excluded. The two paths are reported separately.
			path_counts: [2]Counters
			for i in 0 ..< BENCH_WARMUP + BENCH_FRAMES {
				for order in 0 ..< 2 {
					use_copy := (order == 1) != (i % 2 == 1)
					faults.no_surface = use_copy
					before := counters()
					s, _, ok := bench_frame(&pool, &rig, src, .Allow_Copy, false)
					after := counters()
					faults.no_surface = false
					if !testing.expect(t, ok) {return}
					if i >= BENCH_WARMUP {
						append(use_copy ? &copied : &direct, s)
						accumulate(&path_counts[int(use_copy)], before, after)
					}
				}
			}
			context.allocator = saved
			track_end(&track, saved)
			report("direct", size, pitch, direct[:])
			report("copy", size, pitch, copied[:])
			row := size.x * 4
			span := (size.y - 1) * pitch + row
			for pc, k in path_counts {
				fmt.printfln(
					"COUNTS path=%s size=%dx%d frames=%d warmup_excluded=true pitch=%d span=%d logical_bytes_per_frame=%d locks=%d unlocks=%d upload_calls=%d upload_bytes=%d flushes=%d mapping_attempts=%d wrappers=%d uploads=%d",
					"copy" if k == 1 else "direct", size.x, size.y, BENCH_FRAMES, pitch, span, row * size.y, pc.locks, pc.unlocks,
					pc.upload_calls, pc.upload_bytes, pc.flushes, pc.mapping_attempts, pc.wrapper_made, pc.upload_made,
				)
			}
			name, _ := gt.device_name(&rig.f, context.temp_allocator)
			fmt.printfln(
				"HARDWARE device=%s unified=%v os=%v arch=%v odin=%s counters=%v frames=%d warmup=%d depth=1 size=%dx%d pitch=%d span=%d host_model=%s os_version=%s sdk=%s flags=%s validation=%s",
				name, gpu.unified_memory(r), ODIN_OS, ODIN_ARCH, ODIN_VERSION, COUNTERS, BENCH_FRAMES, BENCH_WARMUP, size.x, size.y,
				pitch, span, BENCH_HOST_MODEL, BENCH_OS_VERSION, BENCH_SDK, BENCH_FLAGS, BENCH_VALIDATION,
			)
		}
	}
}
