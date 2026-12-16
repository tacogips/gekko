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
	into.input_retained += after.input_retained - before.input_retained
	into.input_released += after.input_released - before.input_released
	into.wrapper_released += after.wrapper_released - before.wrapper_released
	into.upload_released += after.upload_released - before.upload_released
	into.command_retained += after.command_retained - before.command_retained
	into.command_released += after.command_released - before.command_released
	into.base_reads += after.base_reads - before.base_reads
	into.draw_calls += after.draw_calls - before.draw_calls
	into.encoder_begins += after.encoder_begins - before.encoder_begins
	into.encoder_ends += after.encoder_ends - before.encoder_ends
	into.submits_observed += after.submits_observed - before.submits_observed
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

// Count attempts, including in-place resizes and allocations freed before return.
@(private = "file")
Bench_Probe :: struct {
	backing: mem.Allocator,
	allocations, resizes: u64,
}

@(private = "file")
bench_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^Bench_Probe)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {probe.allocations += 1}
	if mode == .Resize || mode == .Resize_Non_Zeroed {probe.resizes += 1}
	a := probe.backing
	return a.procedure(a.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
bench_allocators :: proc(probes: ^[2]Bench_Probe) -> (mem.Allocator, mem.Allocator) {
	if probes == nil {return context.allocator, context.temp_allocator}
	probes[0].backing = context.allocator
	probes[1].backing = context.temp_allocator
	return {bench_allocator, &probes[0]}, {bench_allocator, &probes[1]}
}

// Draw one frame of `src` into a freshly cleared target and retire it. Returns timings and
// optionally the readback bytes. The same function serves both paths.
@(private = "file")
bench_frame :: proc(pool: ^Pool, rig: ^Rig_Bench, src: rawptr, policy: Policy, readback: bool, region: ^Region = nil, expected: Path = .None, probes: ^[2]Bench_Probe = nil) -> (s: Sample, bytes: []u8, ok: bool) {
	r := gt.renderer(&rig.f)
	t0 := time.tick_now()
	img: Image
	st: Status
	{
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		img, st = acquire(pool, Buffer(src), policy)
	}
	t1 := time.tick_now()
	if st != .Ok {return {}, nil, false}
	if gt.begin(&rig.f, &rig.k, &rig.c, rig.size) != .Ok {return {}, nil, false}
	if _, ost := gt.open(&rig.k, .Clear, gpu.Clear_Color{0, 0, 0, 1}); ost != .Ok {return {}, nil, false}
	gt.end(&rig.k)
	t2 := time.tick_now()
	{
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		before: Counters
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {before = counters()}
		if region != nil {
			status, encoded := draw_region(pool, img.ticket, r, gt.handle(&rig.k), gt.target(&rig.c), .Straight, region^)
			if status != .Ok || !encoded {return {}, nil, false}
		} else if draw(pool, img.ticket, r, gt.handle(&rig.k), gt.target(&rig.c), .Straight) != .Ok {
			return {}, nil, false
		}
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {
			after := counters()
			if before.wrapper_made != after.wrapper_made || before.upload_made != after.upload_made ||
			   before.pipelines_made != after.pipelines_made {return {}, nil, false}
		} else {
			_ = before
		}
	}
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
	{
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		if poll(pool, img.ticket) != .Ok {return {}, bytes, false}
	}
	t4 := time.tick_now()
	if expected != .None && img.path != expected {return {}, bytes, false}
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

PIXEL_BUFFER_REGION_BENCH :: #config(PIXEL_BUFFER_REGION_BENCH, false)

// All four arms share the same IOSurface, target, renderer and depth-one schedule.
@(test)
test_benchmark_region :: proc(t: ^testing.T) {
	when PIXEL_BUFFER_REGION_BENCH {
		size := [2]int{1920, 1080}
		rig := Rig_Bench{size = size}
		if !testing.expect_value(t, gt.init(&rig.f), gt.Status.Ok) {return}
		defer gt.destroy(&rig.f)
		if !testing.expect_value(t, gt.make_color(&rig.f, &rig.c, size, .Shared), gt.Status.Ok) {return}
		defer gt.release_color(&rig.c)
		pool: Pool
		if !testing.expect_value(t, init(&pool, gt.renderer(&rig.f), 1), Status.Ok) {return}
		defer testing.expect_value(t, destroy(&pool), Status.Ok)
		src := make_surface_buffer(size.x, size.y)
		if !testing.expect(t, src != nil) {return}
		defer CFRelease(src)
		defer faults.no_surface = false
		pitch := int(CVPixelBufferGetBytesPerRow(src))
		clip := Region{{-160, 40, 1920, 1080}, {80, 80, 1600, 900}, .Identity}
		full := Region{{0, 0, 1920, 1080}, {0, 0, 1920, 1080}, .Identity}
		regions := [4]^Region{&clip, &clip, &full, nil}
		paths := [4]Path{.Direct, .Copy, .Direct, .Direct}
		labels := [4]string{"clipped_direct", "clipped_copy", "full_region", "legacy"}
		for region, arm in regions {
			faults.no_surface = paths[arm] == .Copy
			_, bytes, ok := bench_frame(&pool, &rig, src, .Allow_Copy, true, region, paths[arm])
			defer delete(bytes)
			if !testing.expect(t, ok && len(bytes) == size.x * size.y * 4) {return}
			for y in 0 ..< size.y {
				for x in 0 ..< size.x {
					want := [4]u8{0, 0, 0, 255}
					if arm >= 2 {
						want = pattern(x, y, size.x, size.y, 255)
					} else if x >= 80 && x < 1680 && y >= 80 && y < 980 {
						want = pattern(x + 160, y - 40, size.x, size.y, 255)
					}
					got := bytes[(y * size.x + x) * 4:][:4]
					for value, i in want {
						if got[i] != value {
							testing.expectf(t, false, "%s pixel %d,%d channel %d expected %d got %d", labels[arm], x, y, i, value, got[i])
							return
						}
					}
				}
			}
			fmt.printfln("PARITY arm=%s pixels=2073600 path=%v", labels[arm], paths[arm])
		}
		name, _ := gt.device_name(&rig.f, context.temp_allocator)
		fmt.printfln("REGION device=%s os=%s sdk=%s compiler=%s flags=%s pitch=%d validation=%s counters=%v depth=1 warmup=%d",
			name, BENCH_OS_VERSION, BENCH_SDK, ODIN_VERSION, BENCH_FLAGS, pitch, BENCH_VALIDATION, COUNTERS, BENCH_WARMUP)
		for round in 0 ..< 2 {
			samples: [4][BENCH_FRAMES]Sample
			counts: [4]Counters
			probes: [4][2]Bench_Probe
			{
				saved := context.allocator
				track: mem.Tracking_Allocator
				track_begin(&track)
				when COUNTERS {context.allocator = mem.tracking_allocator(&track)}
				defer {
					context.allocator = saved
					when COUNTERS {
						testing.expect(t, len(track.allocation_map) == 0 && track.total_memory_allocated == track.total_memory_freed)
					}
					track_end(&track, saved)
				}
				for i in 0 ..< BENCH_WARMUP + BENCH_FRAMES {
					for order in 0 ..< 4 {
						arm := order if (i + round) % 2 == 0 else 3 - order
						faults.no_surface = paths[arm] == .Copy
						before := counters()
						s, _, ok := bench_frame(&pool, &rig, src, .Allow_Copy, false, regions[arm], paths[arm], &probes[arm])
						after := counters()
						if !ok {
							testing.expectf(t, false, "%s failed at frame %d", labels[arm], i)
							return
						}
						if i >= BENCH_WARMUP {
							samples[arm][i - BENCH_WARMUP] = s
							accumulate(&counts[arm], before, after)
						}
					}
				}
			}
			for c, arm in counts {
				when COUNTERS {
					n := u64(BENCH_FRAMES)
					for probe in probes[arm] {
						testing.expect(t, probe.allocations == 0 && probe.resizes == 0)
					}
					testing.expect(t, c.input_retained == n && c.input_released == n)
					testing.expect(t, c.command_retained == n && c.command_released == n && c.submits_observed == n)
					testing.expect(t, c.draw_calls == n && c.encoder_begins == n && c.encoder_ends == n)
					copies := u64(BENCH_FRAMES) if paths[arm] == .Copy else 0
					testing.expect(t, c.wrapper_made == n - copies && c.wrapper_released == n - copies)
					testing.expect(t, c.upload_made == copies && c.upload_released == copies && c.base_reads == copies)
					fmt.printfln("AUDIT index=%d arm=%s inputs=%d wrappers=%d textures=%d reads=%d draws=%d encoders=%d commands=%d submits=%d heap=%d temp=%d resizes=%d",
						round, labels[arm], c.input_retained, c.wrapper_made, c.upload_made, c.base_reads, c.draw_calls,
						c.encoder_ends, c.command_released, c.submits_observed, probes[arm][0].allocations, probes[arm][1].allocations,
						probes[arm][0].resizes + probes[arm][1].resizes)
					testing.expect(t, c.locks == copies && c.unlocks == copies && c.upload_calls == copies)
					testing.expect(t, c.upload_bytes == copies * 1920 * 1080 * 4)
				}
				fmt.printfln("ROUND index=%d arm=%s frames=%d locks=%d unlocks=%d uploads=%d bytes=%d", round, labels[arm], BENCH_FRAMES, c.locks, c.unlocks, c.upload_calls, c.upload_bytes)
				report(labels[arm], size, pitch, samples[arm][:])
			}
		}
	}
}
