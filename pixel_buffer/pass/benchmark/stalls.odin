#+build darwin
package main

// Opt-in speed benchmark driver for locating Copy acquisition stalls.
// Active only when PIXEL_BUFFER_STALL_DRIVER is true (default false).

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import gpu "../../../gpu"
import gt "../../../gputest"
import pb "../.."

STALL_DRIVER :: #config(PIXEL_BUFFER_STALL_DRIVER, false)
STALL_PROBE :: #config(PIXEL_BUFFER_STALL_PROBE, false)
STALL_OPT_BENCH :: #config(PIXEL_BUFFER_OPT_BENCH, false)

when STALL_DRIVER {
	#assert(!pb.COUNTERS)
	#assert(!STALL_OPT_BENCH)
}

STALL_SCHEMA :: "copy-stalls/v1"
STALL_WARMUP_START :: -10
STALL_MEASURED_END :: 100
STALL_TOTAL_FRAMES :: (STALL_MEASURED_END - STALL_WARMUP_START) * 2
STALL_EXPECTED_BYTES :: 1920 * 1080 * 4

when STALL_PROBE {
	Stall_Probe_Data :: pb.Stall_Probe_Record
} else {
	Stall_Probe_Data :: struct {}
}

Stall_Row :: struct {
	frame_id: u64,
	pair:     int,
	slot:     int,
	shared:   bool,
	sample:   Sample,
	probe:    Stall_Probe_Data,
}

stalls_valid_token :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
		      (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		if !ok {return false}
	}
	return true
}

stalls_has_debug_class :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	return strings.contains(lower, "mtldebug")
}

stalls_hex_sha256 :: proc(data: []u8, out: ^[64]u8) -> string {
	hex := "0123456789abcdef"
	digest := hash.hash_bytes(.SHA256, data)
	defer delete(digest)
	require(len(digest) == 32)
	for b, i in digest {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 0x0f]
	}
	return string(out[:])
}

stalls_format_f64 :: proc(buf: []u8, v: f64) -> string {
	return strings.trim_prefix(strconv.write_float(buf, v, 'g', -1, 64), "+")
}

when STALL_PROBE {
	stalls_prep_name :: proc(m: pb.Stall_Prep_Mode) -> string {
		switch m {
		case .Hit:
			return "hit"
		case .Alloc_Empty:
			return "alloc_empty"
		case .Alloc_Evict:
			return "alloc_evict"
		case .None:
			return "-"
		}
		return "-"
	}

	stalls_upload_path_name :: proc(p: pb.Stall_Upload_Path) -> string {
		switch p {
		case .Linear_Bulk:
			return "linear_bulk"
		case .Linear_Rows:
			return "linear_rows"
		case .Tiled:
			return "tiled"
		case .None:
			return "-"
		}
		return "-"
	}
}

stalls_scene_name :: proc(path: pb.Path) -> string {
	return "Direct-1" if path == .Direct else "Copy-1"
}

stalls_scene :: proc(
	s: ^Scene,
	path: pb.Path,
	run_id, build_id: string,
	rows: []Stall_Row,
	next_frame_id: ^u64,
	val_token_base: u64,
) {
	when STALL_PROBE {
		defer pb.stall_probe_disarm()
	} else {
		_ = val_token_base
	}
	require(len(rows) == STALL_TOTAL_FRAMES)
	s.n = 1
	require(pb.init(&s.pool, s.r, 1) == .Ok)
	s.src[0] = {}
	require(produce(&s.src[0], SIZE.x, SIZE.y, 0, path))
	has_surface := source_has_iosurface(&s.src[0])
	require(has_surface == (path == .Direct))
	src_pitch := s.src[0].pitch
	if path == .Copy {
		require(src_pitch == 4 * SIZE.x + 20)
	}
	s.regions[0] = {destination = {0, 0, i64(SIZE.x), i64(SIZE.y)}, clip = {0, 0, i64(SIZE.x), i64(SIZE.y)}}

	// Pre-warmup validation renders with full BGRA readback equality check.
	when STALL_PROBE {
		pb.stall_probe_arm(val_token_base)
	}
	_, ap := frame(s, false, true)
	when STALL_PROBE {
		val_sep := pb.stall_probe_consume()
		if path == .Copy {
			require(val_sep.present && !val_sep.unpooled && val_sep.writes == 1 && val_sep.frame_token == val_token_base)
		} else {
			require(!val_sep.present && !val_sep.unpooled && val_sep.writes == 0)
		}
	}

	when STALL_PROBE {
		pb.stall_probe_arm(val_token_base + 1)
	}
	_, bp := frame(s, true, true)
	when STALL_PROBE {
		val_shr := pb.stall_probe_consume()
		if path == .Copy {
			require(val_shr.present && !val_shr.unpooled && val_shr.writes == 1 && val_shr.frame_token == val_token_base + 1)
		} else {
			require(!val_shr.present && !val_shr.unpooled && val_shr.writes == 0)
		}
	}

	require(len(ap) == STALL_EXPECTED_BYTES && len(bp) == STALL_EXPECTED_BYTES)
	equal := mem.compare(ap, bp) == 0
	require(equal)
	digest_buf: [64]u8
	digest := stalls_hex_sha256(ap, &digest_buf)
	delete(ap)
	delete(bp)

	// Timed batch: zero formatting, I/O, hashing, readback or reporting allocations.
	idx := 0
	for pair in STALL_WARMUP_START ..< STALL_MEASURED_END {
		for slot in 0 ..< 2 {
			shared := (pair + slot) % 2 != 0
			fid := next_frame_id^
			next_frame_id^ += 1
			when STALL_PROBE {
				pb.stall_probe_arm(fid)
			}
			t, _ := frame(s, shared, false)
			when STALL_PROBE {
				rec := pb.stall_probe_consume()
				if path == .Copy {
					require(rec.present && !rec.unpooled && rec.writes == 1 && rec.frame_token == fid)
				} else {
					require(!rec.present && !rec.unpooled && rec.writes == 0)
				}
				rows[idx] = Stall_Row {
					frame_id = fid,
					pair     = pair,
					slot     = slot,
					shared   = shared,
					sample   = t,
					probe    = rec,
				}
			} else {
				rows[idx] = Stall_Row {
					frame_id = fid,
					pair     = pair,
					slot     = slot,
					shared   = shared,
					sample   = t,
				}
			}
			if !t.valid {
				require(t.g0 == 0 && t.g1 == 0)
			}
			idx += 1
		}
	}
	require(idx == STALL_TOTAL_FRAMES)

	// Teardown and producer integrity checks before emitting scene evidence.
	pool_ok := pb.destroy(&s.pool) == .Ok
	require(pool_ok)
	src_ok := release(&s.src[0])
	require(src_ok)

	scene_name := stalls_scene_name(path)
	sep_prep, sep_fresh, shr_prep, shr_fresh := "-", "-", "-", "-"
	when STALL_PROBE {
		if path == .Copy {
			sep_prep = stalls_prep_name(val_sep.prep_mode)
			sep_fresh = "true" if val_sep.allocated_fresh else "false"
			shr_prep = stalls_prep_name(val_shr.prep_mode)
			shr_fresh = "true" if val_shr.allocated_fresh else "false"
		}
	}
	fmt.printfln(
		"validation\t%s\t%s\t%s\t%v\t%d\t%d\t%d\t%v\t%d\t%v\t%s\t%s\t%s\t%s\t%s",
		run_id, build_id, scene_name, path, SIZE.x, SIZE.y, src_pitch, has_surface,
		STALL_EXPECTED_BYTES, equal, digest, sep_prep, sep_fresh, shr_prep, shr_fresh,
	)

	g0_buf, g1_buf: [64]u8
	for r in rows {
		phase := "warmup" if r.pair < 0 else "measured"
		mode := "shared" if r.shared else "separate"
		g0_str := "0"
		g1_str := "0"
		if r.sample.valid {
			g0_str = stalls_format_f64(g0_buf[:], r.sample.g0)
			g1_str = stalls_format_f64(g1_buf[:], r.sample.g1)
		}
		when STALL_PROBE {
			if path == .Copy {
				p := r.probe
				acq_ns := r.sample.ns[2] - r.sample.ns[1]
				charged_ns := (p.resource_t1 - p.resource_t0) +
				              (p.lock_t1 - p.lock_t0) +
				              (p.upload_t1 - p.upload_t0) +
				              (p.unlock_t1 - p.unlock_t0)
				residual_ns := acq_ns - charged_ns
				dst_buf: [32]u8
				dst_str := "-"
				if p.has_dst_pitch {
					dst_str = strconv.write_uint(dst_buf[:], p.dst_pitch, 10)
				}
				fmt.printfln(
					"row\t%s\t%s\t%s\t%s\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%v\t%s\t%s\t%d\ttrue\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%v\t%s\t%d\t%d\t%d\t%s\t%d",
					run_id, build_id, scene_name, phase, r.pair, r.slot, mode, r.frame_id,
					r.sample.ns[0], r.sample.ns[1], r.sample.ns[2], r.sample.ns[3],
					r.sample.ns[4], r.sample.ns[5], r.sample.ns[6],
					r.sample.valid, g0_str, g1_str, p.frame_token,
					p.resource_t0, p.resource_t1, p.lock_t0, p.lock_t1,
					p.upload_t0, p.upload_t1, p.unlock_t0, p.unlock_t1,
					residual_ns, stalls_prep_name(p.prep_mode), p.allocated_fresh,
					stalls_upload_path_name(p.upload_path), p.width, p.height,
					p.src_pitch, dst_str, p.payload_bytes,
				)
				continue
			}
		}
		fmt.printfln(
			"row\t%s\t%s\t%s\t%s\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%v\t%s\t%s\t-\tfalse\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-",
			run_id, build_id, scene_name, phase, r.pair, r.slot, mode, r.frame_id,
			r.sample.ns[0], r.sample.ns[1], r.sample.ns[2], r.sample.ns[3],
			r.sample.ns[4], r.sample.ns[5], r.sample.ns[6],
			r.sample.valid, g0_str, g1_str,
		)
	}

	fmt.printfln(
		"scene_summary\t%s\t%s\t%s\t%d\t%d\t%v\t%v\t%v",
		run_id, build_id, scene_name,
		(-STALL_WARMUP_START) * 2, STALL_MEASURED_END * 2,
		pool_ok, src_ok, src_ok,
	)
}

stalls_main :: proc() {
	require(len(os.args) == 5 && os.args[1] == "--run-id" && os.args[3] == "--build-id")
	run_id := os.args[2]
	build_id := os.args[4]
	require(stalls_valid_token(run_id) && stalls_valid_token(build_id))

	// Reject any inherited Metal validation override in the timed process.
	for name in ([3]string{"MTL_DEBUG_LAYER", "MTL_SHADER_VALIDATION", "METAL_DEVICE_WRAPPER_TYPE"}) {
		_, found := os.lookup_env(name, context.temp_allocator)
		require(!found)
	}

	epoch = time.tick_now()
	when STALL_PROBE {
		pb.stall_probe_bind_clock(stamp)
		defer pb.stall_probe_unbind()
	}

	s: Scene
	require(gt.init(&s.f) == .Ok)
	s.r = gt.renderer(&s.f)
	require(gt.make_color(&s.f, &s.c, SIZE, .Shared) == .Ok)

	dev := gpu.borrow_device(s.r)
	require(dev != nil)
	unified := bool(dev->hasUnifiedMemory())
	linear_align := u64(dev->minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm))
	max_buffer_len := u64(dev->maxBufferLength())
	device_class := objc_class_name(rawptr(dev))
	require(!stalls_has_debug_class(device_class))

	probe_cmd: gt.Command
	require(gt.begin(&s.f, &probe_cmd, &s.c, SIZE) == .Ok)
	command_class := objc_class_name(rawptr(gt.handle(&probe_cmd)))
	require(gt.discard(&probe_cmd) == .Ok)
	require(!stalls_has_debug_class(command_class))

	device_name, status := gt.device_name(&s.f)
	require(status == .Ok && len(device_name) > 0 && !strings.contains(device_name, "\t") && !strings.contains(device_name, "\n"))
	defer delete(device_name)

	// Preallocate fixed row storage before any scene timing begins.
	rows := make([]Stall_Row, STALL_TOTAL_FRAMES)
	defer delete(rows)

	fmt.printfln(
		"header\t%s\t%s\t%s\t%v\t%v\t%v\t%v\t%d\t%d\t%d\t%v\t%d\t%d\t%s\t%s\tclean\t%s",
		STALL_SCHEMA, run_id, build_id, STALL_DRIVER, STALL_PROBE, pb.COUNTERS, STALL_OPT_BENCH,
		SIZE.x, SIZE.y, 1, unified, linear_align, max_buffer_len,
		device_class, command_class, device_name,
	)

	next_frame_id := u64(1)
	stalls_scene(&s, .Direct, run_id, build_id, rows, &next_frame_id, 1_000_001)
	stalls_scene(&s, .Copy, run_id, build_id, rows, &next_frame_id, 1_000_003)

	gt.release_color(&s.c)
	require(gt.destroy(&s.f) == .Ok)
	fmt.printfln("done\t%s\t%s\t%s\t%d\t%d", STALL_SCHEMA, run_id, build_id, 2, next_frame_id - 1)
}
