#+test
#+build darwin
package gekko_images

// Vector driver: reads the rows printed by `lean --run images/Decisions.lean`, evaluates
// each with the production guards and planner of this package, and writes keyed result rows
// for images/check.py to compare line by line with the Lean decisions. No Python port of
// either endpoint exists.
//
// IMAGES_VECTORS_IN is the Lean output file and IMAGES_VECTORS_OUT the result file.

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

@(private = "file")
error_name :: proc(e: Error) -> string {
	switch e {
	case .None:
		return "None"
	case .Bad_Input:
		return "Bad_Input"
	case .Not_Ready:
		return "Not_Ready"
	case .Device_Mismatch:
		return "Device_Mismatch"
	case .Unsupported:
		return "Unsupported"
	case .Metal:
		return "Metal"
	}
	return "Unknown"
}

@(private = "file")
as_int :: proc(s: string) -> (v: int, ok: bool) {
	n, parsed := strconv.parse_i64_of_base(s, 10)
	return int(n), parsed
}

@(private = "file")
identity :: proc(v: int) -> rawptr {
	return rawptr(uintptr(v))
}

// One sampling value in units of 1/4096 pixel, or ok=false when it is not exactly integral
// and inside the signed 64-bit range.
@(private = "file")
exact_4096 :: proc(v: f32) -> (n: i64, ok: bool) {
	scaled := f64(v) * 4096
	if math.is_nan(scaled) || math.is_inf(scaled) || scaled != math.trunc(scaled) {
		return 0, false
	}
	if scaled >= 9.2e18 || scaled <= -9.2e18 {
		return 0, false
	}
	return i64(scaled), true
}

@(private = "file")
row_upload :: proc(f: []string, out: ^strings.Builder) -> bool {
	// IN U key w h stride len ptr
	if len(f) != 8 {return false}
	w, ok_w := as_int(f[3])
	h, ok_h := as_int(f[4])
	s, ok_s := as_int(f[5])
	n, ok_n := as_int(f[6])
	p, ok_p := as_int(f[7])
	if !(ok_w && ok_h && ok_s && ok_n && ok_p) {return false}
	required, e := upload_layout(w, h, s, n, p != 0)
	if e == .None {
		fmt.sbprintf(out, "OUT\t%s\t%s\t%d\n", f[2], error_name(e), required)
	} else {
		fmt.sbprintf(out, "OUT\t%s\t%s\n", f[2], error_name(e))
	}
	return true
}

@(private = "file")
row_identity :: proc(f: []string, out: ^strings.Builder) -> bool {
	// IN P key straight premultiplied straight_device premultiplied_device
	if len(f) != 7 {return false}
	v: [4]int
	for i in 0 ..< 4 {
		parsed: bool
		v[i], parsed = as_int(f[3 + i])
		if !parsed {return false}
	}
	e := identity_guard(identity(v[0]), identity(v[1]), identity(v[2]), identity(v[3]))
	fmt.sbprintf(out, "OUT\t%s\t%s\n", f[2], error_name(e))
	return true
}

@(private = "file")
row_device :: proc(f: []string, out: ^strings.Builder) -> bool {
	// IN D key check_encoder encoder target reference encoder_device target_device
	if len(f) != 9 {return false}
	v: [6]int
	for i in 0 ..< 6 {
		parsed: bool
		v[i], parsed = as_int(f[3 + i])
		if !parsed {return false}
	}
	e := device_guard(v[0] != 0, identity(v[1]), identity(v[2]), identity(v[3]), identity(v[4]), identity(v[5]))
	fmt.sbprintf(out, "OUT\t%s\t%s\n", f[2], error_name(e))
	return true
}

@(private = "file")
row_dims :: proc(f: []string, out: ^strings.Builder) -> bool {
	// IN T key width height (unsigned 64 bit)
	if len(f) != 5 {return false}
	w, ok_w := strconv.parse_u64_of_base(f[3], 10)
	h, ok_h := strconv.parse_u64_of_base(f[4], 10)
	if !(ok_w && ok_h) {return false}
	e := Error.None if dims_ok(NS.UInteger(w), NS.UInteger(h)) else Error.Unsupported
	fmt.sbprintf(out, "OUT\t%s\t%s\n", f[2], error_name(e))
	return true
}

@(private = "file")
row_geometry :: proc(f: []string, out: ^strings.Builder) -> bool {
	// IN G key flag kx nx bx bw cx cw ky ny by bh cy ch
	if len(f) != 16 {return false}
	v: [13]int
	for i in 0 ..< 13 {
		parsed: bool
		v[i], parsed = as_int(f[3 + i])
		if !parsed {return false}
	}
	// v after the key: 0 flag, 1 kx, 2 nx, 3 bx, 4 bw, 5 cx, 6 cw, 7 ky, 8 ny, 9 by,
	// 10 bh, 11 cy, 12 ch. Rectangle values are sixteenths of a logical point.
	flag, kx, nx := v[0], v[1], v[2]
	ky, ny := v[7], v[8]
	if kx < 0 || kx > 8 || ky < 0 || ky > 8 || nx < 1 || ny < 1 {return false}
	logical := [2]f64{f64(int(1) << uint(kx)), f64(int(1) << uint(ky))}
	pixels := [2]int{nx, ny}
	scale := [2]f64{f64(nx) / logical.x, f64(ny) / logical.y}
	d := Draw {
		bounds = {f64(v[3]) / 16, f64(v[9]) / 16, f64(v[4]) / 16, f64(v[10]) / 16},
		clip = {f64(v[5]) / 16, f64(v[11]) / 16, f64(v[6]) / 16, f64(v[12]) / 16},
	}
	switch flag {
	case 1:
		d.alpha = transmute(Alpha)u8(7)
	case 2:
		d.bounds.x = math.nan_f64()
	case 3:
		d.clip.y = math.nan_f64()
	case 4:
		d.bounds.width = 1e300
	case 5:
		d.bounds.width = 1e-300
	}
	plan, e := plan_draw(&d, logical, scale, pixels)
	if e != .None {
		fmt.sbprintf(out, "OUT\t%s\t%s\n", f[2], error_name(e))
		return true
	}
	hit := 1 if plan.hit else 0
	left, top, right, bottom := 0, 0, 0, 0
	if plan.hit {
		left, top, right, bottom = plan.box.left, plan.box.top, plan.box.right, plan.box.bottom
	}
	sampled: [4]i64
	for i in 0 ..< 4 {
		n, exact := exact_4096(plan.sample[i])
		if !exact {
			fmt.sbprintf(out, "OUT\t%s\tNON_INTEGRAL_SAMPLE\n", f[2])
			return true
		}
		sampled[i] = n
	}
	fmt.sbprintf(
		out,
		"OUT\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n",
		f[2],
		error_name(e),
		hit,
		left,
		top,
		right,
		bottom,
		sampled[0],
		sampled[1],
		sampled[2],
		sampled[3],
	)
	return true
}

@(private = "file")
builtin_vectors :: proc(t: ^testing.T) {
	// Upload: exact tail, padded stride beyond length product, and each guard in order.
	req, e := upload_layout(3, 1, 64, 12, true)
	testing.expect(t, e == .None && req == 12, "3x1 stride 64 len 12 accepted with 12 bytes")
	req, e = upload_layout(2, 2, 16, 24, true)
	testing.expect(t, e == .None && req == 24, "2x2 stride 16 len 24 needs 24")
	_, e = upload_layout(2, 2, 16, 23, true)
	testing.expect(t, e == .Bad_Input, "one byte short")
	_, e = upload_layout(0, 2, 8, 64, true)
	testing.expect(t, e == .Bad_Input, "zero width")
	_, e = upload_layout(2, 2, 6, 64, true)
	testing.expect(t, e == .Bad_Input, "stride not a multiple of four")
	_, e = upload_layout(2, 2, 4, 64, true)
	testing.expect(t, e == .Bad_Input, "stride below one row")
	_, e = upload_layout(MAX_DIM + 1, 1, 4 * (MAX_DIM + 1), 1 << 20, true)
	testing.expect(t, e == .Unsupported, "dimension above bound")
	_, e = upload_layout(2, 2, MAX_PITCH + 4, 1 << 20, true)
	testing.expect(t, e == .Unsupported, "pitch above bound")
	_, e = upload_layout(2, 2, 8, 64, false)
	testing.expect(t, e == .Bad_Input, "missing bytes")
	// Identity and device guards.
	a, b, d1, d2 := identity(1), identity(2), identity(3), identity(4)
	testing.expect(t, identity_guard(a, b, d1, d1) == .None, "distinct pipelines, one device")
	testing.expect(t, identity_guard(a, a, d1, d1) == .Not_Ready, "duplicate pipeline")
	testing.expect(t, identity_guard(a, b, d1, d2) == .Device_Mismatch, "pipeline devices differ")
	testing.expect(t, device_guard(true, a, b, d1, d1, d1) == .None, "matching devices")
	testing.expect(t, device_guard(true, a, b, d1, d2, d1) == .Device_Mismatch, "encoder device")
	testing.expect(t, device_guard(false, nil, b, d1, d2, d2) == .Device_Mismatch, "target device")
	testing.expect(t, device_guard(true, nil, b, d1, d1, d1) == .Bad_Input, "nil encoder")
	// Native dimension extremes.
	testing.expect(t, dims_ok(1, MAX_DIM) && !dims_ok(0, 1) && !dims_ok(1, MAX_DIM + 1), "dims bounds")
	testing.expect(t, !dims_ok(NS.UInteger(max(u64)), 1), "u64 max width rejected")
	// Geometry: zero clip is a successful miss; negative clip is rejected.
	d := Draw {
		bounds = {0, 0, 4, 4},
		clip   = {0, 0, 0, 4},
	}
	plan, pe := plan_draw(&d, {4, 4}, {1, 1}, {4, 4})
	testing.expect(t, pe == .None && !plan.hit, "zero clip extent misses")
	d.clip = {0, 0, -1, 4}
	_, pe = plan_draw(&d, {4, 4}, {1, 1}, {4, 4})
	testing.expect(t, pe == .Bad_Input, "negative clip rejected")
	d.clip = {0, 0, 4, 4}
	plan, pe = plan_draw(&d, {4, 4}, {1, 1}, {4, 4})
	testing.expect(t, pe == .None && plan.hit, "full clip hits")
	fmt.println("images vectors: built-in rows evaluated (no Lean vectors supplied)")
}

@(test)
test_vectors :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == .None, "arena") {
		return
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	in_path := os.get_env_alloc("IMAGES_VECTORS_IN", context.allocator)
	out_path := os.get_env_alloc("IMAGES_VECTORS_OUT", context.allocator)
	if in_path == "" && out_path == "" {
		// A bare `odin test images` has no Lean output. It still evaluates built-in rows
		// with known answers (derived from Decisions.lean) so the production guards are
		// exercised; images/check.py always sets both variables and compares every row
		// with Lean, so this path never replaces that gate.
		builtin_vectors(t)
		return
	}
	if !testing.expect(t, in_path != "" && out_path != "", "IMAGES_VECTORS_IN and IMAGES_VECTORS_OUT must be set together (run images/check.py)") {
		return
	}
	data, read_err := os.read_entire_file(in_path, context.allocator)
	if !testing.expectf(t, read_err == nil, "reading %s failed", in_path) {
		return
	}
	text := string(data)
	builder: strings.Builder
	strings.builder_init(&builder)
	rows := 0
	for line in strings.split_lines_iterator(&text) {
		if !strings.has_prefix(line, "IN\t") {
			continue
		}
		fields := strings.split(line, "\t")
		ok := false
		switch fields[1] {
		case "U":
			ok = row_upload(fields, &builder)
		case "P":
			ok = row_identity(fields, &builder)
		case "D":
			ok = row_device(fields, &builder)
		case "T":
			ok = row_dims(fields, &builder)
		case "G":
			ok = row_geometry(fields, &builder)
		}
		if !testing.expectf(t, ok, "malformed or unknown vector row: %s", line) {
			return
		}
		rows += 1
	}
	if !testing.expect(t, rows > 0, "no vector rows") {
		return
	}
	write_err := os.write_entire_file(out_path, transmute([]byte)strings.to_string(builder))
	testing.expectf(t, write_err == nil, "writing %s failed", out_path)
	fmt.printfln("images vectors: %d rows evaluated", rows)
}
