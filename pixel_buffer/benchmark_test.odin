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
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../gpu"
import gt "../gputest"
import dec "decisions"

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
	return bench_frame_on(pool, &rig.f, &rig.c, &rig.k, rig.size, src, policy, readback, region, expected, probes)
}

@(private = "file")
bench_frame_on :: proc(pool: ^Pool, fixture: ^gt.Fixture, color: ^gt.Color, command: ^gt.Command, size: [2]int, src: rawptr, policy: Policy, readback: bool, region: ^Region, expected: Path, probes: ^[2]Bench_Probe) -> (s: Sample, bytes: []u8, ok: bool) {
	r := gt.renderer(fixture)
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
	if gt.begin(fixture, command, color, size) != .Ok {return {}, nil, false}
	if _, ost := gt.open(command, .Clear, gpu.Clear_Color{0, 0, 0, 1}); ost != .Ok {return {}, nil, false}
	gt.end(command)
	t2 := time.tick_now()
	{
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {
			context.allocator, context.temp_allocator = bench_allocators(probes)
		}
		before: Counters
		when COUNTERS && PIXEL_BUFFER_REGION_BENCH {before = counters()}
		if region != nil {
			status, encoded := draw_region(pool, img.ticket, r, gt.handle(command), gt.target(color), .Straight, region^)
			if status != .Ok || !encoded {return {}, nil, false}
		} else if draw(pool, img.ticket, r, gt.handle(command), gt.target(color), .Straight) != .Ok {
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
	if readback {gt.stage_bgra(command, size)}
	if gt.commit(command) != .Ok || gt.wait(command) != .Ok {return {}, nil, false}
	if readback {
		b, tst := gt.take_bgra(command)
		if tst != .Ok {return {}, nil, false}
		bytes = b
	}
	g0, g1, gvalid := gt.gpu_interval(command)
	gt.close(command)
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

// ---- Copy Staging Optimization Benchmark (PIXEL_BUFFER_OPT_BENCH=true) -----------------

OPT_BENCH_ROUNDS :: #config(PIXEL_BUFFER_OPT_BENCH_ROUNDS, 5)
OPT_BENCH_FRAMES :: #config(PIXEL_BUFFER_OPT_BENCH_FRAMES, 120)
OPT_BENCH_WARMUP :: #config(PIXEL_BUFFER_OPT_BENCH_WARMUP, 12)

@(private = "file")
opt_bench_epoch: time.Tick

@(private = "file")
opt_bench_now_ns :: proc() -> i64 {
	return i64(time.duration_nanoseconds(time.tick_since(opt_bench_epoch)))
}

@(private = "file")
Opt_Sample :: struct {
	import_ns: f64,
	alloc_ns:  f64,
	upload_ns: f64,
	encode_ns: f64,
	total_ns:  f64,
	gpu_ns:    f64,
	gpu_valid: bool,
}

@(private = "file")
Opt_Arm_Cfg :: struct {
	group:            string,
	label:            string,
	policy:           Policy,
	expected_path:    Path,
	no_surface:       bool,
	no_staging_reuse: bool,
	force_tiled:      bool,
	depth:            int,
	capacity:         int,
}

@(private = "file")
Opt_Load_Worker :: struct {
	stop: bool,
	sink: u64,
	seed: u64,
	thr:  ^thread.Thread,
}

// Pure stack-local integer xorshift64/FNV mix loop over [64]u64 (zero heap, IO, locks, Metal).
@(private = "file")
opt_load_worker_proc :: proc(t: ^thread.Thread) {
	w := (^Opt_Load_Worker)(t.data)
	buf: [64]u64
	state := w.seed | 1
	for i in 0 ..< len(buf) {
		state ~= state << 13
		state ~= state >> 7
		state ~= state << 17
		buf[i] = state
	}
	acc: u64 = 14695981039346656037
	for !sync.atomic_load_explicit(&w.stop, .Acquire) {
		for iter in 0 ..< 4096 {
			idx := iter & 63
			x := buf[idx]
			x ~= x << 13
			x ~= x >> 7
			x ~= x << 17
			buf[idx] = x
			acc = (acc ~ x) * 1099511628211
		}
	}
	sync.atomic_store_explicit(&w.sink, acc, .Relaxed)
}

@(private = "file")
opt_load_thread_count :: proc() -> int {
	return min(4, max(2, os.get_processor_core_count() / 2))
}

@(private = "file")
opt_load_start :: proc(workers: []Opt_Load_Worker) {
	for &w, i in workers {
		sync.atomic_store_explicit(&w.stop, false, .Relaxed)
		sync.atomic_store_explicit(&w.sink, 0, .Relaxed)
		w.seed = u64(0x9E3779B97F4A7C15) * u64(i + 1)
		w.thr = thread.create(opt_load_worker_proc)
		w.thr.data = &w
		thread.start(w.thr)
	}
}

@(private = "file")
opt_load_stop :: proc(workers: []Opt_Load_Worker) {
	for &w in workers {
		sync.atomic_store_explicit(&w.stop, true, .Release)
	}
	for &w in workers {
		if w.thr != nil {
			thread.join(w.thr)
			thread.destroy(w.thr)
			w.thr = nil
		}
	}
}

@(private = "file")
opt_accumulate :: proc(into: ^Counters, before, after: Counters) {
	accumulate(into, before, after)
	into.staging_alloc += after.staging_alloc - before.staging_alloc
	into.staging_release += after.staging_release - before.staging_release
	into.staging_reuse += after.staging_reuse - before.staging_reuse
	into.staging_evict += after.staging_evict - before.staging_evict
	into.staging_bytes_allocated += after.staging_bytes_allocated - before.staging_bytes_allocated
	into.staging_bytes_released += after.staging_bytes_released - before.staging_bytes_released
	into.staging_linear_uploads += after.staging_linear_uploads - before.staging_linear_uploads
	into.staging_tiled_uploads += after.staging_tiled_uploads - before.staging_tiled_uploads
}

@(private = "file")
opt_apply_arm_faults :: proc(cfg: Opt_Arm_Cfg) {
	faults.no_surface = cfg.no_surface
	faults.no_staging_reuse = cfg.no_staging_reuse
	faults.force_tiled = cfg.force_tiled
}

@(private = "file")
opt_clear_arm_faults :: proc() {
	faults.no_surface = false
	faults.no_staging_reuse = false
	faults.force_tiled = false
}

@(private = "file")
opt_verify_parity :: proc(t: ^testing.T, f: ^gt.Fixture, size: [2]int, src: rawptr, pitch: int, cfg: Opt_Arm_Cfg) -> bool {
	c: gt.Color
	if !testing.expect_value(t, gt.make_color(f, &c, size, .Shared), gt.Status.Ok) {return false}
	defer gt.release_color(&c)
	command: gt.Command
	// Scratch pool isolated from timed arms and destroyed before timing starts.
	scratch: Pool
	if !testing.expect_value(t, init(&scratch, gt.renderer(f), cfg.capacity), Status.Ok) {return false}
	defer {
		_ = destroy(&scratch)
		opt_clear_arm_faults()
	}
	opt_apply_arm_faults(cfg)
	_, bytes, ok := bench_frame_on(&scratch, f, &c, &command, size, src, cfg.policy, true, nil, cfg.expected_path, nil)
	opt_clear_arm_faults()
	defer delete(bytes)
	if !testing.expectf(t, ok && len(bytes) == size.x * size.y * 4, "parity frame failed for %s", cfg.label) {return false}
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			want := pattern(x, y, size.x, size.y, 255)
			got := bytes[(y * size.x + x) * 4:][:4]
			if got[0] != want[0] || got[1] != want[1] || got[2] != want[2] || got[3] != want[3] {
				testing.expectf(t, false, "parity mismatch %s at (%d,%d)", cfg.label, x, y)
				return false
			}
		}
	}
	fmt.printfln("OPT_PARITY arm=%s size=%dx%d pitch=%d pixels=%d ok=true", cfg.label, size.x, size.y, pitch, size.x * size.y)
	return true
}

@(private = "file")
opt_run_batch :: proc(
	pool: ^Pool,
	f: ^gt.Fixture,
	colors: []gt.Color,
	size: [2]int,
	src: rawptr,
	cfg: Opt_Arm_Cfg,
	n_frames: int,
	out: []Opt_Sample,
	probes: ^[2]Bench_Probe,
) -> (ok: bool) {
	depth := cfg.depth
	r := gt.renderer(f)
	opt_apply_arm_faults(cfg)
	defer opt_clear_arm_faults()

	In_Flight :: struct {
		cmd:       gt.Command,
		tk:        Ticket,
		t_start:   time.Tick,
		import_ns: f64,
		alloc_ns:  f64,
		upload_ns: f64,
		encode_ns: f64,
		frame_idx: int,
		active:    bool,
	}
	ring: [4]In_Flight
	defer {
		for i in 0 ..< depth {
			if ring[i].active {
				_ = gt.wait(&ring[i].cmd)
				gt.close(&ring[i].cmd)
				_ = poll(pool, ring[i].tk)
				ring[i].active = false
			}
		}
	}

	retire_one :: proc(
		pool: ^Pool,
		slot: ^In_Flight,
		out: []Opt_Sample,
		probes: ^[2]Bench_Probe,
	) -> bool {
		if !slot.active {return true}
		if gt.wait(&slot.cmd) != .Ok {return false}
		g0, g1, gvalid := gt.gpu_interval(&slot.cmd)
		gt.close(&slot.cmd)
		{
			when COUNTERS && OPT_BENCH {
				context.allocator, context.temp_allocator = bench_allocators(probes)
			}
			if poll(pool, slot.tk) != .Ok {return false}
		}
		t_end := time.tick_now()
		if slot.frame_idx >= 0 && slot.frame_idx < len(out) {
			s := Opt_Sample {
				import_ns = slot.import_ns,
				alloc_ns  = slot.alloc_ns,
				upload_ns = slot.upload_ns,
				encode_ns = slot.encode_ns,
				total_ns  = f64(time.tick_diff(slot.t_start, t_end)),
				gpu_ns    = (g1 - g0) * 1e9 if gvalid else 0,
				gpu_valid = gvalid,
			}
			out[slot.frame_idx] = s
		}
		slot.active = false
		return true
	}

	for i in 0 ..< n_frames {
		sidx := i % depth
		if ring[sidx].active {
			if !retire_one(pool, &ring[sidx], out, probes) {return false}
		}
		when OPT_BENCH {
			opt_bench.alloc_ns = 0
			opt_bench.upload_ns = 0
		}
		t0 := time.tick_now()
		img: Image
		st: Status
		{
			when COUNTERS && OPT_BENCH {
				context.allocator, context.temp_allocator = bench_allocators(probes)
			}
			img, st = acquire(pool, Buffer(src), cfg.policy)
		}
		t1 := time.tick_now()
		if st != .Ok || img.path != cfg.expected_path {return false}
		alloc_ns: f64
		upload_ns: f64
		when OPT_BENCH {
			alloc_ns = f64(opt_bench.alloc_ns)
			upload_ns = f64(opt_bench.upload_ns)
		}
		if gt.begin(f, &ring[sidx].cmd, &colors[sidx], size) != .Ok {
			_ = cancel(pool, img.ticket)
			return false
		}
		if _, ost := gt.open(&ring[sidx].cmd, .Clear, gpu.Clear_Color{0, 0, 0, 1}); ost != .Ok {
			gt.discard(&ring[sidx].cmd)
			_ = cancel(pool, img.ticket)
			return false
		}
		gt.end(&ring[sidx].cmd)
		t2 := time.tick_now()
		{
			when COUNTERS && OPT_BENCH {
				context.allocator, context.temp_allocator = bench_allocators(probes)
			}
			if draw(pool, img.ticket, r, gt.handle(&ring[sidx].cmd), gt.target(&colors[sidx]), .Straight) != .Ok {
				gt.discard(&ring[sidx].cmd)
				_ = cancel(pool, img.ticket)
				return false
			}
		}
		t3 := time.tick_now()
		if gt.commit(&ring[sidx].cmd) != .Ok {
			gt.discard(&ring[sidx].cmd)
			_ = cancel(pool, img.ticket)
			return false
		}
		ring[sidx].tk = img.ticket
		ring[sidx].t_start = t0
		ring[sidx].import_ns = f64(time.tick_diff(t0, t1))
		ring[sidx].alloc_ns = alloc_ns
		ring[sidx].upload_ns = upload_ns
		ring[sidx].encode_ns = f64(time.tick_diff(t2, t3))
		ring[sidx].frame_idx = i
		ring[sidx].active = true
		if depth == 1 {
			if !retire_one(pool, &ring[sidx], out, probes) {return false}
		}
	}

	// Drain any remaining pipelined commands in reverse order to exercise non-FIFO retirement too.
	for i := depth - 1; i >= 0; i -= 1 {
		if ring[i].active {
			if !retire_one(pool, &ring[i], out, probes) {return false}
		}
	}
	return true
}

@(private = "file")
opt_iqr :: proc(v: []f64) -> f64 {
	if len(v) == 0 {return 0}
	return percentile(v, 0.75) - percentile(v, 0.25)
}

@(private = "file")
opt_report_frames :: proc(group, phase: string, round: int, label: string, samples: []Opt_Sample) {
	for s, i in samples {
		fmt.printfln(
			"OPT_FRAME group=%s phase=%s round=%d arm=%s frame=%d acquire_ns=%.0f alloc_ns=%.0f upload_ns=%.0f encode_ns=%.0f gpu_ns=%.0f gpu_valid=%v total_ns=%.0f",
			group, phase, round, label, i,
			s.import_ns, s.alloc_ns, s.upload_ns, s.encode_ns, s.gpu_ns, s.gpu_valid, s.total_ns,
		)
	}
}

@(private = "file")
opt_report_round :: proc(group: string, round: int, label: string, samples: []Opt_Sample) {
	n := len(samples)
	imp := make([]f64, n, context.temp_allocator)
	alc := make([]f64, n, context.temp_allocator)
	upl := make([]f64, n, context.temp_allocator)
	enc := make([]f64, n, context.temp_allocator)
	tot := make([]f64, n, context.temp_allocator)
	gpu_t := make([dynamic]f64, 0, n, context.temp_allocator)
	for s, i in samples {
		imp[i], alc[i], upl[i], enc[i], tot[i] = s.import_ns, s.alloc_ns, s.upload_ns, s.encode_ns, s.total_ns
		if s.gpu_valid {append(&gpu_t, s.gpu_ns)}
	}
	fmt.printfln(
		"OPT_ROUND group=%s round=%d arm=%s frames=%d import_ns_median=%.0f import_ns_p95=%.0f import_ns_iqr=%.0f alloc_ns_median=%.0f upload_ns_median=%.0f encode_ns_median=%.0f total_ns_median=%.0f total_ns_p95=%.0f total_ns_iqr=%.0f gpu_ns_median=%.0f gpu_samples=%d",
		group, round, label, n,
		percentile(imp, 0.5), percentile(imp, 0.95), opt_iqr(imp),
		percentile(alc, 0.5), percentile(upl, 0.5), percentile(enc, 0.5),
		percentile(tot, 0.5), percentile(tot, 0.95), opt_iqr(tot),
		percentile(gpu_t[:], 0.5), len(gpu_t),
	)
}

@(private = "file")
opt_report_summary :: proc(group, label: string, size: [2]int, pitch, depth: int, samples: []Opt_Sample) {
	n := len(samples)
	imp := make([]f64, n, context.temp_allocator)
	alc := make([]f64, n, context.temp_allocator)
	upl := make([]f64, n, context.temp_allocator)
	enc := make([]f64, n, context.temp_allocator)
	tot := make([]f64, n, context.temp_allocator)
	gpu_t := make([dynamic]f64, 0, n, context.temp_allocator)
	for s, i in samples {
		imp[i], alc[i], upl[i], enc[i], tot[i] = s.import_ns, s.alloc_ns, s.upload_ns, s.encode_ns, s.total_ns
		if s.gpu_valid {append(&gpu_t, s.gpu_ns)}
	}
	fmt.printfln(
		"OPT_SUMMARY group=%s arm=%s size=%dx%d pitch=%d depth=%d frames=%d import_ns_median=%.0f import_ns_p95=%.0f import_ns_iqr=%.0f alloc_ns_median=%.0f upload_ns_median=%.0f encode_ns_median=%.0f total_ns_median=%.0f total_ns_p95=%.0f total_ns_iqr=%.0f gpu_ns_median=%.0f gpu_samples=%d",
		group, label, size.x, size.y, pitch, depth, n,
		percentile(imp, 0.5), percentile(imp, 0.95), opt_iqr(imp),
		percentile(alc, 0.5), percentile(upl, 0.5), percentile(enc, 0.5),
		percentile(tot, 0.5), percentile(tot, 0.95), opt_iqr(tot),
		percentile(gpu_t[:], 0.5), len(gpu_t),
	)
}

@(private = "file")
opt_run_group :: proc(t: ^testing.T, f: ^gt.Fixture, size: [2]int, src: rawptr, pitch: int, cfgs: []Opt_Arm_Cfg) {
	// Parity check on a scratch pool before creating any timed arm pool.
	for cfg in cfgs {
		if !opt_verify_parity(t, f, size, src, pitch, cfg) {return}
	}

	max_depth := 1
	for cfg in cfgs {max_depth = max(max_depth, cfg.depth)}
	colors := make([]gt.Color, max_depth)
	defer {
		for &c in colors {gt.release_color(&c)}
		delete(colors)
	}
	for i in 0 ..< max_depth {
		if !testing.expect_value(t, gt.make_color(f, &colors[i], size, .Shared), gt.Status.Ok) {return}
	}

	n_arms := len(cfgs)
	pools := make([]Pool, n_arms)
	defer {
		for &p in pools {
			if p.state != nil {
				_ = destroy(&p)
			}
		}
		delete(pools)
	}
	pooled := make([][dynamic]Opt_Sample, n_arms)
	defer {
		for a in 0 ..< n_arms {delete(pooled[a])}
		delete(pooled)
	}
	arm_totals := make([]Counters, n_arms)
	defer delete(arm_totals)

	// Initialize isolated per-arm pools, capture Window 1 (cold), and execute warmup.
	for cfg, a in cfgs {
		pooled[a] = make([dynamic]Opt_Sample, 0, OPT_BENCH_ROUNDS * OPT_BENCH_FRAMES)
		mem_before := gt.memory(f)
		before_init := counters()
		if !testing.expect_value(t, init(&pools[a], gt.renderer(f), cfg.capacity), Status.Ok) {return}

		cold_samples := make([]Opt_Sample, cfg.depth, context.temp_allocator)
		before_cold := counters()
		ok_cold := opt_run_batch(&pools[a], f, colors, size, src, cfg, cfg.depth, cold_samples, nil)
		after_cold := counters()
		if !testing.expectf(t, ok_cold, "cold batch failed for %s", cfg.label) {return}
		mem_cold := gt.memory(f)
		opt_accumulate(&arm_totals[a], before_init, after_cold)

		cold_c: Counters
		opt_accumulate(&cold_c, before_cold, after_cold)
		when COUNTERS {
			if cfg.expected_path == .Copy && !cfg.no_staging_reuse {
				testing.expect_value(t, cold_c.staging_alloc, u64(cfg.depth))
				testing.expect_value(t, cold_c.staging_reuse, u64(0))
			} else {
				testing.expect_value(t, cold_c.staging_alloc, u64(0))
			}
		}
		imp := make([]f64, len(cold_samples), context.temp_allocator)
		alc := make([]f64, len(cold_samples), context.temp_allocator)
		upl := make([]f64, len(cold_samples), context.temp_allocator)
		tot := make([]f64, len(cold_samples), context.temp_allocator)
		for s, i in cold_samples {imp[i], alc[i], upl[i], tot[i] = s.import_ns, s.alloc_ns, s.upload_ns, s.total_ns}
		opt_report_frames(cfg.group, "cold", 0, cfg.label, cold_samples)
		fmt.printfln(
			"OPT_COLD group=%s arm=%s frames=%d import_ns_median=%.0f alloc_ns_median=%.0f upload_ns_median=%.0f total_ns_median=%.0f staging_alloc=%d staging_reuse=%d mem_before=%d mem_cold=%d",
			cfg.group, cfg.label, cfg.depth,
			percentile(imp, 0.5), percentile(alc, 0.5), percentile(upl, 0.5), percentile(tot, 0.5),
			cold_c.staging_alloc, cold_c.staging_reuse, mem_before.device_allocated, mem_cold.device_allocated,
		)

		before_warm := counters()
		ok_warm := opt_run_batch(&pools[a], f, colors, size, src, cfg, OPT_BENCH_WARMUP, nil, nil)
		after_warm := counters()
		if !testing.expectf(t, ok_warm, "warmup failed for %s", cfg.label) {return}
		opt_accumulate(&arm_totals[a], before_warm, after_warm)
		free_all(context.temp_allocator)
	}

	// Window 2: Paired alternating steady rounds on each arm's isolated warm pool.
	round_buf := make([]Opt_Sample, OPT_BENCH_FRAMES)
	defer delete(round_buf)
	for round in 0 ..< OPT_BENCH_ROUNDS {
		for order in 0 ..< n_arms {
			a := order if round % 2 == 0 else (n_arms - 1 - order)
			cfg := cfgs[a]
			probes: [2]Bench_Probe
			before := counters()
			ok_steady := opt_run_batch(&pools[a], f, colors, size, src, cfg, OPT_BENCH_FRAMES, round_buf, &probes)
			after := counters()
			if !testing.expectf(t, ok_steady, "steady round %d failed for %s", round, cfg.label) {return}
			opt_accumulate(&arm_totals[a], before, after)
			for s in round_buf {append(&pooled[a], s)}
			opt_report_frames(cfg.group, "steady", round, cfg.label, round_buf)
			opt_report_round(cfg.group, round, cfg.label, round_buf)

			rc: Counters
			opt_accumulate(&rc, before, after)
			when COUNTERS {
				testing.expect_value(t, probes[0].allocations, u64(0))
				testing.expect_value(t, probes[1].allocations, u64(0))
				testing.expect_value(t, probes[0].resizes + probes[1].resizes, u64(0))
				if cfg.expected_path == .Direct {
					testing.expect_value(t, rc.locks, u64(0))
					testing.expect_value(t, rc.upload_calls, u64(0))
					testing.expect_value(t, rc.staging_alloc, u64(0))
					testing.expect_value(t, rc.staging_reuse, u64(0))
				} else if !cfg.no_staging_reuse {
					testing.expect_value(t, rc.staging_alloc, u64(0))
					testing.expect_value(t, rc.staging_release, u64(0))
					testing.expect_value(t, rc.staging_reuse, u64(OPT_BENCH_FRAMES))
					testing.expect_value(t, rc.staging_evict, u64(0))
				}
				fmt.printfln(
					"OPT_AUDIT group=%s round=%d arm=%s staging_alloc=%d staging_release=%d staging_reuse=%d staging_evict=%d staging_linear=%d staging_tiled=%d locks=%d uploads=%d upload_bytes=%d heap=%d temp=%d resizes=%d",
					cfg.group, round, cfg.label,
					rc.staging_alloc, rc.staging_release, rc.staging_reuse, rc.staging_evict,
					rc.staging_linear_uploads, rc.staging_tiled_uploads,
					rc.locks, rc.upload_calls, rc.upload_bytes,
					probes[0].allocations, probes[1].allocations, probes[0].resizes + probes[1].resizes,
				)
			}
			free_all(context.temp_allocator)
		}
	}

	// Window 3 (high water) + pooled summary + Window 4 (teardown & balance).
	for cfg, a in cfgs {
		opt_report_summary(cfg.group, cfg.label, size, pitch, cfg.depth, pooled[a][:])
		nat := (^Native)(pools[a].state)
		hw_entries := nat.staging.high_water_entries
		hw_bytes := nat.staging.high_water_bytes
		idle_bytes := nat.staging.idle_bytes
		mem_hw := gt.memory(f)
		when COUNTERS {
			testing.expect(t, hw_entries <= u64(cfg.capacity))
			testing.expect(t, idle_bytes <= dec.COPY_IDLE_MAX_BYTES)
		}
		fmt.printfln(
			"OPT_HIGHWATER group=%s arm=%s capacity=%d staging_hw_entries=%d staging_hw_bytes=%d idle_bytes=%d mem_high_water=%d",
			cfg.group, cfg.label, cfg.capacity, hw_entries, hw_bytes, idle_bytes, mem_hw.device_allocated,
		)

		before_td := counters()
		td0 := time.tick_now()
		td_st := destroy(&pools[a])
		td1 := time.tick_now()
		after_td := counters()
		testing.expect_value(t, td_st, Status.Ok)
		opt_accumulate(&arm_totals[a], before_td, after_td)
		mem_after := gt.memory(f)
		tot_c := arm_totals[a]
		when COUNTERS {
			testing.expect_value(t, tot_c.staging_alloc, tot_c.staging_release)
			testing.expect_value(t, tot_c.staging_bytes_allocated, tot_c.staging_bytes_released)
			testing.expect_value(t, tot_c.upload_made, tot_c.upload_released)
			testing.expect_value(t, tot_c.input_retained, tot_c.input_released)
			testing.expect_value(t, tot_c.command_retained, tot_c.command_released)
		}
		fmt.printfln(
			"OPT_TEARDOWN group=%s arm=%s teardown_ns=%.0f mem_after=%d staging_alloc=%d staging_release=%d staging_bytes_alloc=%d staging_bytes_rel=%d upload_made=%d upload_rel=%d input_ret=%d input_rel=%d cmd_ret=%d cmd_rel=%d",
			cfg.group, cfg.label, f64(time.tick_diff(td0, td1)), mem_after.device_allocated,
			tot_c.staging_alloc, tot_c.staging_release,
			tot_c.staging_bytes_allocated, tot_c.staging_bytes_released,
			tot_c.upload_made, tot_c.upload_released,
			tot_c.input_retained, tot_c.input_released,
			tot_c.command_retained, tot_c.command_released,
		)
		free_all(context.temp_allocator)
	}
}

@(test)
test_benchmark_optimization :: proc(t: ^testing.T) {
	when !OPT_BENCH {
		// Keep thread/atomic/os helpers referenced outside OPT_BENCH for -vet.
		_ = opt_load_thread_count
		_ = opt_load_start
		_ = opt_load_stop
		return
	} else {
		opt_bench_epoch = time.tick_now()
		opt_bench.now_ns = opt_bench_now_ns
		defer opt_bench = {}
		defer opt_clear_arm_faults()

		f: gt.Fixture
		if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
		defer gt.destroy(&f)
		r := gt.renderer(&f)

		load_k := opt_load_thread_count()
		name, _ := gt.device_name(&f, context.temp_allocator)
		fmt.printfln(
			"OPT_HARDWARE device=%s unified=%v os=%v arch=%v odin=%s counters=%v rounds=%d frames=%d warmup=%d load_threads=%d host_model=%s os_version=%s sdk=%s flags=%s validation=%s",
			name, gpu.unified_memory(r), ODIN_OS, ODIN_ARCH, ODIN_VERSION, COUNTERS,
			OPT_BENCH_ROUNDS, OPT_BENCH_FRAMES, OPT_BENCH_WARMUP, load_k,
			BENCH_HOST_MODEL, BENCH_OS_VERSION, BENCH_SDK, BENCH_FLAGS, BENCH_VALIDATION,
		)

		// 1 & 2. Real IOSurface 1080p: Direct pair + Forced Copy 3-way (baseline, tiled_reuse, candidate).
		size_1080 := [2]int{1920, 1080}
		surf_1080 := make_surface_buffer(size_1080.x, size_1080.y)
		if !testing.expect(t, surf_1080 != nil) {return}
		defer CFRelease(surf_1080)
		surf_pitch := int(CVPixelBufferGetBytesPerRow(surf_1080))

		direct_arms := [2]Opt_Arm_Cfg{
			{group = "direct_1080p", label = "direct_baseline_1080p", policy = .Direct_Only, expected_path = .Direct, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "direct_1080p", label = "direct_candidate_1080p", policy = .Direct_Only, expected_path = .Direct, no_staging_reuse = false, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1080, surf_1080, surf_pitch, direct_arms[:])

		forced_arms := [3]Opt_Arm_Cfg{
			{group = "forced_copy_1080p", label = "forced_copy_baseline_1080p", policy = .Allow_Copy, expected_path = .Copy, no_surface = true, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "forced_copy_1080p", label = "forced_copy_tiled_reuse_1080p", policy = .Allow_Copy, expected_path = .Copy, no_surface = true, force_tiled = true, depth = 1, capacity = 2},
			{group = "forced_copy_1080p", label = "forced_copy_candidate_1080p", policy = .Allow_Copy, expected_path = .Copy, no_surface = true, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1080, surf_1080, surf_pitch, forced_arms[:])

		// 3. Real non-IOSurface 1080p tight (pitch = 7680).
		tight_1080_backing := new(Bytes_Backing)
		tight_1080 := make_bytes_buffer(tight_1080_backing, 1920, 1080, 7680)
		if !testing.expect(t, tight_1080 != nil) {
			delete(tight_1080_backing.data)
			free(tight_1080_backing)
			return
		}
		defer free(tight_1080_backing)
		defer delete(tight_1080_backing.data)
		defer CFRelease(tight_1080)

		ns_tight_1080 := [2]Opt_Arm_Cfg{
			{group = "nonsurface_tight_1080p", label = "nonsurface_tight_baseline_1080p", policy = .Allow_Copy, expected_path = .Copy, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "nonsurface_tight_1080p", label = "nonsurface_tight_candidate_1080p", policy = .Allow_Copy, expected_path = .Copy, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1080, tight_1080, 7680, ns_tight_1080[:])

		// 4. Real non-IOSurface 1080p padded (pitch = 7744).
		pad_1080_backing := new(Bytes_Backing)
		pad_1080 := make_bytes_buffer(pad_1080_backing, 1920, 1080, 7744)
		if !testing.expect(t, pad_1080 != nil) {
			delete(pad_1080_backing.data)
			free(pad_1080_backing)
			return
		}
		defer free(pad_1080_backing)
		defer delete(pad_1080_backing.data)
		defer CFRelease(pad_1080)

		ns_pad_1080 := [2]Opt_Arm_Cfg{
			{group = "nonsurface_padded_1080p", label = "nonsurface_padded_baseline_1080p", policy = .Allow_Copy, expected_path = .Copy, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "nonsurface_padded_1080p", label = "nonsurface_padded_candidate_1080p", policy = .Allow_Copy, expected_path = .Copy, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1080, pad_1080, 7744, ns_pad_1080[:])

		// 5. Real non-IOSurface 1024x1024 tight (pitch = 4096).
		size_1024 := [2]int{1024, 1024}
		tight_1024_backing := new(Bytes_Backing)
		tight_1024 := make_bytes_buffer(tight_1024_backing, 1024, 1024, 4096)
		if !testing.expect(t, tight_1024 != nil) {
			delete(tight_1024_backing.data)
			free(tight_1024_backing)
			return
		}
		defer free(tight_1024_backing)
		defer delete(tight_1024_backing.data)
		defer CFRelease(tight_1024)

		ns_tight_1024 := [2]Opt_Arm_Cfg{
			{group = "nonsurface_tight_1024", label = "nonsurface_tight_baseline_1024", policy = .Allow_Copy, expected_path = .Copy, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "nonsurface_tight_1024", label = "nonsurface_tight_candidate_1024", policy = .Allow_Copy, expected_path = .Copy, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1024, tight_1024, 4096, ns_tight_1024[:])

		// 6. Real non-IOSurface 1080p at in-flight depth 3 (capacity = 4).
		depth3_arms := [2]Opt_Arm_Cfg{
			{group = "depth3_1080p", label = "depth3_baseline_1080p", policy = .Allow_Copy, expected_path = .Copy, no_staging_reuse = true, depth = 3, capacity = 4},
			{group = "depth3_1080p", label = "depth3_candidate_1080p", policy = .Allow_Copy, expected_path = .Copy, depth = 3, capacity = 4},
		}
		opt_run_group(t, &f, size_1080, tight_1080, 7680, depth3_arms[:])

		// 7. Real non-IOSurface 1080p under deterministic concurrent CPU load.
		workers := make([]Opt_Load_Worker, load_k)
		defer delete(workers)
		opt_load_start(workers)
		defer opt_load_stop(workers)
		load_arms := [2]Opt_Arm_Cfg{
			{group = "load_1080p", label = "load_baseline_1080p", policy = .Allow_Copy, expected_path = .Copy, no_staging_reuse = true, depth = 1, capacity = 2},
			{group = "load_1080p", label = "load_candidate_1080p", policy = .Allow_Copy, expected_path = .Copy, depth = 1, capacity = 2},
		}
		opt_run_group(t, &f, size_1080, tight_1080, 7680, load_arms[:])
	}
}
