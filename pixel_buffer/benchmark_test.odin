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

PIXEL_BUFFER_BATCH_BENCH :: #config(PIXEL_BUFFER_BATCH_BENCH, false)
BATCH_BENCH_WARMUP :: 12
BATCH_BENCH_ROUNDS :: 6
BATCH_BENCH_PAIRS :: 60

@(private = "file")
Batch_Sample :: struct {
	encode_ns:      i64,
	commit_wait_ns: i64,
	total_ns:       i64,
	gpu_ns:         i64,
	gpu_valid:      bool,
}

@(private = "file")
Batch_Bench_Counts :: struct {
	encoders:         u64,
	pipeline_binds:   u64,
	draw_requests:    u64,
	draws:            u64,
	commands:         u64,
	submits_observed: u64,
	gpu_commits:      u64,
	upload_calls:     u64,
	upload_bytes:     u64,
}

@(private = "file")
batch_accum_counts :: proc(into: ^Batch_Bench_Counts, before, after: Counters) {
	into.encoders += after.encoder_ends - before.encoder_ends
	into.pipeline_binds += after.pipeline_binds - before.pipeline_binds
	into.draw_requests += after.draw_requests - before.draw_requests
	into.draws += after.draw_calls - before.draw_calls
	into.commands += after.command_released - before.command_released
	into.submits_observed += after.submits_observed - before.submits_observed
	into.gpu_commits += 1
	into.upload_calls += after.upload_calls - before.upload_calls
	into.upload_bytes += after.upload_bytes - before.upload_bytes
}

@(private = "file")
batch_emit_memory :: proc(path_label: string, n_layers: int, stage: string, m: gt.Memory_Sample) {
	fmt.printfln(
		"MEMORY path=%s layers=%d stage=%s device_valid=%v device_allocated=%d resident_valid=%v resident=%d resident_max_valid=%v resident_max=%d",
		path_label, n_layers, stage, m.device_valid, m.device_allocated,
		m.resident_valid, m.resident, m.resident_max_valid, m.resident_max,
	)
}

@(private = "file")
batch_emit_samples :: proc(path_label: string, n_layers: int, round: int, arm: string, samples: []Batch_Sample) {
	fmt.printf("BATCH_SAMPLES path=%s layers=%d round=%d arm=%s encode_ns=", path_label, n_layers, round, arm)
	for s, i in samples {
		if i > 0 {fmt.print(",")}
		fmt.printf("%d", s.encode_ns)
	}
	fmt.print(" commit_wait_ns=")
	for s, i in samples {
		if i > 0 {fmt.print(",")}
		fmt.printf("%d", s.commit_wait_ns)
	}
	fmt.print(" total_ns=")
	for s, i in samples {
		if i > 0 {fmt.print(",")}
		fmt.printf("%d", s.total_ns)
	}
	fmt.print(" gpu_ns=")
	for s, i in samples {
		if i > 0 {fmt.print(",")}
		fmt.printf("%d", s.gpu_ns)
	}
	fmt.print(" gpu_valid=")
	for s, i in samples {
		if i > 0 {fmt.print(",")}
		fmt.printf("%d", 1 if s.gpu_valid else 0)
	}
	fmt.println()
}

@(private = "file")
batch_bench_frame :: proc(
	pool: ^Pool,
	rig: ^Rig_Bench,
	sources: []rawptr,
	regions: []Region,
	use_batch: bool,
	expected: Path,
	readback: bool,
	probes: ^[2]Bench_Probe = nil,
) -> (s: Batch_Sample, bytes: []u8, ok: bool) {
	n := len(sources)
	r := gt.renderer(&rig.f)
	imgs: [8]Image
	when !(COUNTERS && PIXEL_BUFFER_BATCH_BENCH) {
		_ = probes
	}

	t0 := time.tick_now()
	{
		when COUNTERS && PIXEL_BUFFER_BATCH_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		for i in 0 ..< n {
			img, st := acquire(pool, Buffer(sources[i]), .Allow_Copy)
			if st != .Ok || img.path != expected {return {}, nil, false}
			imgs[i] = img
		}
	}

	if gt.begin(&rig.f, &rig.k, &rig.c, rig.size) != .Ok {return {}, nil, false}
	if _, ost := gt.open(&rig.k, .Clear, gpu.Clear_Color{0.05, 0.1, 0.15, 1}); ost != .Ok {return {}, nil, false}
	if gt.end(&rig.k) != .Ok {return {}, nil, false}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)

	t_enc0 := time.tick_now()
	{
		when COUNTERS && PIXEL_BUFFER_BATCH_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		if use_batch {
			layer_buf: [8]Layer = ---
			for i in 0 ..< n {
				layer_buf[i] = Layer {
					ticket = imgs[i].ticket,
					alpha  = .Straight,
					region = regions[i],
				}
			}
			st, res := draw_layers(pool, r, cmd, target, layer_buf[:n])
			if st != .Ok || res.encoded != n {return {}, nil, false}
		} else {
			for i in 0 ..< n {
				st, encoded := draw_region(pool, imgs[i].ticket, r, cmd, target, .Straight, regions[i])
				if st != .Ok || !encoded {return {}, nil, false}
			}
		}
	}
	t_enc1 := time.tick_now()

	if readback {
		if gt.stage_bgra(&rig.k, rig.size) != .Ok {return {}, nil, false}
	}
	t_sub0 := time.tick_now()
	if gt.commit(&rig.k) != .Ok || gt.wait(&rig.k) != .Ok {return {}, nil, false}
	t_sub1 := time.tick_now()

	if readback {
		b, tst := gt.take_bgra(&rig.k)
		if tst != .Ok {return {}, nil, false}
		bytes = b
	}
	g0, g1, gvalid := gt.gpu_interval(&rig.k)
	if gt.close(&rig.k) != .Ok {return {}, bytes, false}

	{
		when COUNTERS && PIXEL_BUFFER_BATCH_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		for i in 0 ..< n {
			if poll(pool, imgs[i].ticket) != .Ok {return {}, bytes, false}
		}
	}
	t1 := time.tick_now()

	s.encode_ns = i64(time.tick_diff(t_enc0, t_enc1))
	s.commit_wait_ns = i64(time.tick_diff(t_sub0, t_sub1))
	s.total_ns = i64(time.tick_diff(t0, t1))
	if gvalid && g1 >= g0 {
		s.gpu_ns = i64((g1 - g0) * 1e9)
		s.gpu_valid = true
	}
	return s, bytes, true
}

@(private = "file")
Batch_Round_Ctx :: struct {
	t:          ^testing.T,
	pool:       ^Pool,
	rig:        ^Rig_Bench,
	sources:    []rawptr,
	regions:    []Region,
	expected:   Path,
	round:      int,
	seq_out:    []Batch_Sample,
	batch_out:  []Batch_Sample,
	seq_cnt:    ^Batch_Bench_Counts,
	batch_cnt:  ^Batch_Bench_Counts,
	seq_probes: ^[2]Bench_Probe,
	bat_probes: ^[2]Bench_Probe,
	ok:         bool,
}

@(private = "file")
run_batch_bench_round :: proc(raw: rawptr) {
	ctx := (^Batch_Round_Ctx)(raw)
	ctx.ok = true
	for j in 0 ..< BATCH_BENCH_PAIRS {
		first_batch := ((j + ctx.round) % 2) == 1
		for step in 0 ..< 2 {
			use_batch := first_batch if step == 0 else !first_batch
			before: Counters
			when COUNTERS && PIXEL_BUFFER_BATCH_BENCH {
				before = counters()
			}
			probes := ctx.bat_probes if use_batch else ctx.seq_probes
			s, _, ok := batch_bench_frame(ctx.pool, ctx.rig, ctx.sources, ctx.regions, use_batch, ctx.expected, false, probes)
			if !ok {
				ctx.ok = false
				return
			}
			when COUNTERS && PIXEL_BUFFER_BATCH_BENCH {
				after := counters()
				if use_batch {
					ctx.batch_out[j] = s
					batch_accum_counts(ctx.batch_cnt, before, after)
				} else {
					ctx.seq_out[j] = s
					batch_accum_counts(ctx.seq_cnt, before, after)
				}
			} else {
				_ = before
				if use_batch {
					ctx.batch_out[j] = s
				} else {
					ctx.seq_out[j] = s
				}
			}
		}
	}
}

@(private = "file")
Batch_Parity_Ctx :: struct {
	t:           ^testing.T,
	pool:        ^Pool,
	rig:         ^Rig_Bench,
	sources:     []rawptr,
	regions:     []Region,
	expected:    Path,
	path_label:  string,
	n_layers:    int,
	target_size: [2]int,
	ok:          bool,
}

@(private = "file")
run_batch_parity :: proc(raw: rawptr) {
	ctx := (^Batch_Parity_Ctx)(raw)
	ctx.ok = true
	_, seq_bytes, seq_ok := batch_bench_frame(ctx.pool, ctx.rig, ctx.sources, ctx.regions, false, ctx.expected, true)
	defer delete(seq_bytes)
	_, bat_bytes, bat_ok := batch_bench_frame(ctx.pool, ctx.rig, ctx.sources, ctx.regions, true, ctx.expected, true)
	defer delete(bat_bytes)
	expected_len := ctx.target_size.x * ctx.target_size.y * 4
	if !testing.expect(ctx.t, seq_ok && bat_ok && len(seq_bytes) == expected_len && len(bat_bytes) == expected_len) {
		ctx.ok = false
		return
	}
	mismatches := 0
	for b, idx in seq_bytes {
		if bat_bytes[idx] != b {mismatches += 1}
	}
	testing.expectf(ctx.t, mismatches == 0, "batch parity mismatch path=%s layers=%d mismatches=%d", ctx.path_label, ctx.n_layers, mismatches)
	fmt.printfln("BATCH_PARITY path=%s layers=%d bytes=%d mismatches=%d", ctx.path_label, ctx.n_layers, expected_len, mismatches)
}

@(private = "file")
Batch_Warmup_Ctx :: struct {
	pool:     ^Pool,
	rig:      ^Rig_Bench,
	sources:  []rawptr,
	regions:  []Region,
	expected: Path,
	ok:       bool,
}

@(private = "file")
run_batch_warmup :: proc(raw: rawptr) {
	ctx := (^Batch_Warmup_Ctx)(raw)
	ctx.ok = true
	for w in 0 ..< BATCH_BENCH_WARMUP {
		first_batch := (w % 2) == 1
		_, _, ok1 := batch_bench_frame(ctx.pool, ctx.rig, ctx.sources, ctx.regions, first_batch, ctx.expected, false)
		_, _, ok2 := batch_bench_frame(ctx.pool, ctx.rig, ctx.sources, ctx.regions, !first_batch, ctx.expected, false)
		if !(ok1 && ok2) {
			ctx.ok = false
			return
		}
	}
}

@(private = "file")
run_batch_destroy :: proc(raw: rawptr) {
	p := (^Pool)(raw)
	_ = destroy(p)
}

@(test)
test_benchmark_batch :: proc(t: ^testing.T) {
	when !PIXEL_BUFFER_BATCH_BENCH {
		return
	} else {
		target_size := [2]int{1920, 1080}
		src_size := [2]int{1280, 720}
		rig := Rig_Bench{size = target_size}
		if !testing.expect_value(t, gt.init(&rig.f), gt.Status.Ok) {return}
		defer gt.destroy(&rig.f)
		if !testing.expect_value(t, gt.make_color(&rig.f, &rig.c, target_size, .Shared), gt.Status.Ok) {return}
		defer gt.release_color(&rig.c)
		r := gt.renderer(&rig.f)

		// Emit runtime Metal validation class evidence in accounting builds.
		when COUNTERS {
			if !testing.expect_value(t, gt.begin(&rig.f, &rig.k, &rig.c, target_size), gt.Status.Ok) {return}
			dev_cls := batch_objc_class_name(rawptr(gpu.borrow_device(r)))
			cmd_cls := batch_objc_class_name(rawptr(gt.handle(&rig.k)))
			fmt.printfln("VALIDATION device_class=%s command_class=%s", dev_cls, cmd_cls)
			testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
		}

		// Preallocate 8 immutable 1280x720 IOSurface sources and 8 overlapping clipped 960x540 regions.
		alphas := [8]u8{255, 220, 190, 160, 130, 100, 180, 140}
		sources: [8]rawptr
		for i in 0 ..< 8 {
			sources[i] = make_surface_buffer(src_size.x, src_size.y, alphas[i])
			if !testing.expect(t, sources[i] != nil) {
				for j in 0 ..< i {CFRelease(sources[j])}
				return
			}
		}
		defer {
			for s in sources {
				if s != nil {CFRelease(s)}
			}
		}
		pitch := int(CVPixelBufferGetBytesPerRow(sources[0]))

		regions: [8]Region
		for i in 0 ..< 8 {
			dx := i64(80 + i * 110)
			dy := i64(60 + i * 65)
			regions[i] = Region {
				destination = {dx, dy, 960, 540},
				clip        = {dx + 40, dy + 30, 880, 480},
				orientation = Orientation(i),
			}
		}

		dev_name, _ := gt.device_name(&rig.f, context.temp_allocator)
		fmt.printfln(
			"BATCH_HARDWARE device=%s unified=%v os=%v arch=%v odin=%s os_version=%s sdk=%s flags=%s validation=%s counters=%v pitch=%d warmup=%d rounds=%d pairs_per_round=%d",
			dev_name, gpu.unified_memory(r), ODIN_OS, ODIN_ARCH, ODIN_VERSION,
			BENCH_OS_VERSION, BENCH_SDK, BENCH_FLAGS, BENCH_VALIDATION,
			COUNTERS, pitch, BATCH_BENCH_WARMUP, BATCH_BENCH_ROUNDS, BATCH_BENCH_PAIRS,
		)

		defer faults.no_surface = false
		layer_counts := [4]int{1, 2, 4, 8}
		paths := [2]Path{.Direct, .Copy}

		for expected_path in paths {
			path_label := "Direct" if expected_path == .Direct else "Copy"
			faults.no_surface = expected_path == .Copy

			for n_layers in layer_counts {
				reset_counters()
				pool: Pool
				if !testing.expect_value(t, init(&pool, r, 8), Status.Ok) {return}

				mem_init := gt.memory(&rig.f)
				batch_emit_memory(path_label, n_layers, "init", mem_init)

				// Byte-exact parity outside timing: 1 seq frame vs 1 batch frame.
				// Free parity buffers and drain autoreleased Metal objects before warmup and memory-after-drain sampling.
				pctx := Batch_Parity_Ctx {
					t           = t,
					pool        = &pool,
					rig         = &rig,
					sources     = sources[:n_layers],
					regions     = regions[:n_layers],
					expected    = expected_path,
					path_label  = path_label,
					n_layers    = n_layers,
					target_size = target_size,
				}
				batch_with_autorelease(run_batch_parity, &pctx)
				if !pctx.ok {
					_ = destroy(&pool)
					return
				}

				// Warmup (12 pairs excluded from timing and accounting; drain autorelease pool before round 0).
				wctx := Batch_Warmup_Ctx {
					pool     = &pool,
					rig      = &rig,
					sources  = sources[:n_layers],
					regions  = regions[:n_layers],
					expected = expected_path,
				}
				batch_with_autorelease(run_batch_warmup, &wctx)
				if !testing.expect(t, wctx.ok) {
					_ = destroy(&pool)
					return
				}

				track: mem.Tracking_Allocator
				saved := context.allocator
				track_begin(&track)
				when COUNTERS {
					context.allocator = mem.tracking_allocator(&track)
				}

				seq_samples: [BATCH_BENCH_PAIRS]Batch_Sample
				bat_samples: [BATCH_BENCH_PAIRS]Batch_Sample
				round_stages := [BATCH_BENCH_ROUNDS]string{"round_0", "round_1", "round_2", "round_3", "round_4", "round_5"}

				for round in 0 ..< BATCH_BENCH_ROUNDS {
					seq_cnt, bat_cnt: Batch_Bench_Counts
					seq_probes, bat_probes: [2]Bench_Probe
					rctx := Batch_Round_Ctx {
						t          = t,
						pool       = &pool,
						rig        = &rig,
						sources    = sources[:n_layers],
						regions    = regions[:n_layers],
						expected   = expected_path,
						round      = round,
						seq_out    = seq_samples[:],
						batch_out  = bat_samples[:],
						seq_cnt    = &seq_cnt,
						batch_cnt  = &bat_cnt,
						seq_probes = &seq_probes,
						bat_probes = &bat_probes,
					}
					batch_with_autorelease(run_batch_bench_round, &rctx)
					if !testing.expect(t, rctx.ok) {
						context.allocator = saved
						track_end(&track, saved)
						_ = destroy(&pool)
						return
					}
					batch_emit_samples(path_label, n_layers, round, "seq", seq_samples[:])
					batch_emit_samples(path_label, n_layers, round, "batch", bat_samples[:])

					when COUNTERS {
						f := u64(BATCH_BENCH_PAIRS)
						nl := u64(n_layers)
						fn := f * nl
						copies := fn if expected_path == .Copy else u64(0)
						copy_bytes := copies * u64(src_size.x * src_size.y * 4)

						testing.expect_value(t, seq_cnt.encoders, fn)
						testing.expect_value(t, seq_cnt.pipeline_binds, fn)
						testing.expect_value(t, seq_cnt.draw_requests, fn)
						testing.expect_value(t, seq_cnt.draws, fn)
						testing.expect_value(t, seq_cnt.commands, fn)
						testing.expect_value(t, seq_cnt.submits_observed, fn)
						testing.expect_value(t, seq_cnt.gpu_commits, f)
						testing.expect_value(t, seq_cnt.upload_calls, copies)
						testing.expect_value(t, seq_cnt.upload_bytes, copy_bytes)
						testing.expect(t, seq_probes[0].allocations == 0 && seq_probes[1].allocations == 0 && seq_probes[0].resizes + seq_probes[1].resizes == 0)

						testing.expect_value(t, bat_cnt.encoders, f)
						testing.expect_value(t, bat_cnt.pipeline_binds, f)
						testing.expect_value(t, bat_cnt.draw_requests, fn)
						testing.expect_value(t, bat_cnt.draws, fn)
						testing.expect_value(t, bat_cnt.commands, fn)
						testing.expect_value(t, bat_cnt.submits_observed, fn)
						testing.expect_value(t, bat_cnt.gpu_commits, f)
						testing.expect_value(t, bat_cnt.upload_calls, copies)
						testing.expect_value(t, bat_cnt.upload_bytes, copy_bytes)
						testing.expect(t, bat_probes[0].allocations == 0 && bat_probes[1].allocations == 0 && bat_probes[0].resizes + bat_probes[1].resizes == 0)

						fmt.printfln(
							"BATCH_AUDIT path=%s layers=%d round=%d arm=seq frames=%d encoders=%d pipeline_binds=%d draw_requests=%d draws=%d commands=%d submits_observed=%d gpu_commits=%d upload_calls=%d upload_bytes=%d heap=%d temp=%d resizes=%d",
							path_label, n_layers, round, f, seq_cnt.encoders, seq_cnt.pipeline_binds, seq_cnt.draw_requests,
							seq_cnt.draws, seq_cnt.commands, seq_cnt.submits_observed, seq_cnt.gpu_commits,
							seq_cnt.upload_calls, seq_cnt.upload_bytes, seq_probes[0].allocations, seq_probes[1].allocations,
							seq_probes[0].resizes + seq_probes[1].resizes,
						)
						fmt.printfln(
							"BATCH_AUDIT path=%s layers=%d round=%d arm=batch frames=%d encoders=%d pipeline_binds=%d draw_requests=%d draws=%d commands=%d submits_observed=%d gpu_commits=%d upload_calls=%d upload_bytes=%d heap=%d temp=%d resizes=%d",
							path_label, n_layers, round, f, bat_cnt.encoders, bat_cnt.pipeline_binds, bat_cnt.draw_requests,
							bat_cnt.draws, bat_cnt.commands, bat_cnt.submits_observed, bat_cnt.gpu_commits,
							bat_cnt.upload_calls, bat_cnt.upload_bytes, bat_probes[0].allocations, bat_probes[1].allocations,
							bat_probes[0].resizes + bat_probes[1].resizes,
						)
					}

					mem_r := gt.memory(&rig.f)
					batch_emit_memory(path_label, n_layers, round_stages[round], mem_r)
				}

				context.allocator = saved
				outstanding_allocs := 0
				bad_free_count := 0
				when COUNTERS {
					outstanding_allocs = len(track.allocation_map)
					bad_free_count = len(track.bad_free_array)
					testing.expect(t, outstanding_allocs == 0 && bad_free_count == 0)
				} else {
					_ = outstanding_allocs
					_ = bad_free_count
				}
				track_end(&track, saved)

				// Destroy pool inside autorelease drain and sample post-destroy memory.
				batch_with_autorelease(run_batch_destroy, &pool)
				mem_post := gt.memory(&rig.f)
				batch_emit_memory(path_label, n_layers, "post_destroy", mem_post)

				when COUNTERS {
					c := counters()
					bal := c.input_retained == c.input_released &&
					       c.wrapper_made == c.wrapper_released &&
					       c.upload_made == c.upload_released &&
					       c.command_retained == c.command_released &&
					       c.cache_made == c.cache_released &&
					       c.device_retained == c.device_released &&
					       c.pipelines_made == c.pipelines_released &&
					       c.state_made == c.state_released &&
					       c.locks == c.unlocks &&
					       c.encoder_begins == c.encoder_ends &&
					       c.staging_alloc == c.staging_release &&
					       c.staging_bytes_allocated == c.staging_bytes_released
					testing.expect(t, bal)
					fmt.printfln("BATCH_BALANCE path=%s layers=%d balanced=%v outstanding=%d bad_frees=%d", path_label, n_layers, bal, outstanding_allocs, bad_free_count)
				}
			}
		}
	}
}
