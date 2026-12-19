#+build darwin
package main

// Paired alternating native speed benchmark comparing direct scalar CoreText lookup
// (CTLineGetOffsetForStringIndex per stop) against batched gekko_text.caret_positions
// on identical pre-shaped CTLine instances across 32, 256, 1024, and 4096 UTF-16 units
// for ASCII, Japanese, and mixed-direction corpora.
//
// Both paths allocate and populate an identical []Stop slice, consume every stop
// through the same FNV-1a checksum, and free the slice. Shaping is excluded.
// No production benchmark counters exist in gekko_text; scratch allocations are
// measured externally via a counting allocator wrapper.
//
// Build and run:
//   odin build text/positions/bench -vet -o:speed -out:.raven/positions-bench
//   .raven/positions-bench [--pairs N] [--warmup N]

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"
import text "../.."

Count_Alloc :: struct {
	backing: runtime.Allocator,
	allocs:  int,
}

count_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	c := (^Count_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		c.allocs += 1
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

cf_release :: proc(ref: rawptr) {
	if ref != nil {
		CF.Release(ref)
	}
}

make_cf_str :: proc(s: string) -> CF.StringRef {
	dummy: [1]u8
	ptr: ^CF.UInt8 = (^CF.UInt8)(&dummy[0])
	if len(s) > 0 {
		ptr = (^CF.UInt8)(raw_data(s))
	}
	return CF.StringCreateWithBytes(nil, ptr, CF.Index(len(s)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
}

make_ct_line :: proc(s: string, size_pt: f64) -> (CT.LineRef, CT.FontRef) {
	font := CT.FontCreateUIFontForLanguage(.System, CG.Float(size_pt), nil)
	if font == nil {
		return nil, nil
	}
	cf := make_cf_str(s)
	if cf == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	defer cf_release(rawptr(cf))
	m := CF.AttributedStringCreateMutable(nil, 0)
	if m == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	defer cf_release(rawptr(m))
	CF.AttributedStringReplaceString(m, CF.Range{0, 0}, cf)
	n := CF.AttributedStringGetLength(m)
	if n > 0 {
		CF.AttributedStringSetAttribute(m, CF.Range{0, n}, CT.kFontAttributeName, rawptr(font))
	}
	frozen := CF.AttributedStringCreateCopy(nil, m)
	if frozen == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	defer cf_release(rawptr(frozen))
	line := CT.LineCreateWithAttributedString(frozen)
	if line == nil {
		cf_release(rawptr(font))
		return nil, nil
	}
	return line, font
}

build_corpus_utf16_target :: proc(seed: string, target_units: int) -> string {
	b := strings.builder_make(0, target_units * 3)
	u := 0
	for u < target_units {
		rem := target_units - u
		i := 0
		added := false
		for i < len(seed) && rem > 0 {
			r, w := runtime.string_decode_rune(seed[i:])
			ru := 2 if r >= 0x10000 else 1
			if ru > rem {
				break
			}
			strings.write_string(&b, seed[i:i + w])
			i += w
			u += ru
			rem -= ru
			added = true
		}
		if !added {
			strings.write_byte(&b, 'a')
			u += 1
		}
	}
	return strings.to_string(b)
}

FNV_OFFSET :: u64(14695981039346656037)
FNV_PRIME :: u64(1099511628211)

hash_stops :: proc(stops: []text.Stop) -> u64 {
	h := FNV_OFFSET
	for st in stops {
		h = (h ~ u64(st.byte_offset)) * FNV_PRIME
		h = (h ~ u64(st.utf16_offset)) * FNV_PRIME
		h = (h ~ transmute(u64)st.primary) * FNV_PRIME
		h = (h ~ transmute(u64)st.secondary) * FNV_PRIME
		h = (h ~ u64(1 if st.has_secondary else 0)) * FNV_PRIME
	}
	return h
}

// Comparable direct scalar lookup: allocates []Stop, calls CTLineGetOffsetForStringIndex
// for every stop with identical finite/has_secondary semantics, returns slice.
direct_positions :: proc(
	ct_line: CT.LineRef,
	units: []int,
	allocator := context.allocator,
) -> (
	[]text.Stop,
	text.Error,
) {
	rng := CT.LineGetStringRange(ct_line)
	stops, aerr := make([]text.Stop, len(units), allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	for u, i in units {
		sec: CG.Float = 0
		pri := CT.LineGetOffsetForStringIndex(ct_line, rng.location + CF.Index(u), &sec)
		p, s := f64(pri), f64(sec)
		if !text.finite(p) || !text.finite(s) {
			delete(stops, allocator)
			return nil, .Native
		}
		stops[i] = text.Stop {
			byte_offset   = 0,
			utf16_offset  = u,
			primary       = p,
			secondary     = s,
			has_secondary = abs(s - p) > 1e-6,
		}
	}
	return stops, .None
}

run_direct_batch :: proc(
	ct_line: CT.LineRef,
	units: []int,
	iters: int,
) -> (
	per_call_us: f64,
	checksum: u64,
	err: text.Error,
) {
	alloc := context.allocator
	sink := u64(0)
	start := time.tick_now()
	for _ in 0 ..< iters {
		stops, serr := direct_positions(ct_line, units, alloc)
		if serr != .None {
			return 0, 0, serr
		}
		sink = sink * 31 + hash_stops(stops)
		delete(stops, alloc)
	}
	elapsed := time.tick_since(start)
	return time.duration_microseconds(elapsed) / f64(iters), sink, .None
}

run_batched_batch :: proc(
	ct_line: CT.LineRef,
	units: []int,
	iters: int,
) -> (
	per_call_us: f64,
	checksum: u64,
	err: text.Error,
) {
	alloc := context.allocator
	sink := u64(0)
	start := time.tick_now()
	for _ in 0 ..< iters {
		stops, serr := text.caret_positions(ct_line, units, alloc, .Source)
		if serr != .None {
			return 0, 0, serr
		}
		sink = sink * 31 + hash_stops(stops)
		delete(stops, alloc)
	}
	elapsed := time.tick_since(start)
	return time.duration_microseconds(elapsed) / f64(iters), sink, .None
}

median_sorted :: proc(sorted: []f64) -> f64 {
	n := len(sorted)
	if n % 2 == 1 {
		return sorted[n / 2]
	}
	return (sorted[n / 2 - 1] + sorted[n / 2]) * 0.5
}

nearest_rank_p95 :: proc(sorted: []f64) -> f64 {
	n := len(sorted)
	idx := (95 * n + 99) / 100 - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= n {
		idx = n - 1
	}
	return sorted[idx]
}

iters_for_size :: proc(sz: int) -> int {
	switch sz {
	case 32:
		return 64
	case 256:
		return 16
	case 1024:
		return 4
	case:
		return 1
	}
}

main :: proc() {
	pairs := 15
	warmup := 3
	args := os.args
	for i := 1; i + 1 < len(args); i += 2 {
		switch args[i] {
		case "--pairs":
			pairs, _ = strconv.parse_int(args[i + 1], 10)
		case "--warmup":
			warmup, _ = strconv.parse_int(args[i + 1], 10)
		}
	}
	if pairs < 11 || warmup < 1 {
		fmt.eprintln("require --pairs >= 11 and --warmup >= 1")
		os.exit(2)
	}

	size_pt := 16.0
	seeds := [?]struct {
		name: string,
		seed: string,
	}{
		{"ascii", "The quick brown fox jumps over the lazy dog 0123456789! "},
		{"japanese", "日本語のテキスト表示とカーソル位置計算を高速に検証する。漢字とかな混じり文。"},
		{"mixed_bidi", "abc 123 שלום 456 مرحبا 789 def "},
	}
	sizes := [?]int{32, 256, 1024, 4096}

	fmt.printfln("CONFIG family=system_ui size_pt=%.1f pairs=%d warmup=%d", size_pt, pairs, warmup)

	for sc in seeds {
		for sz in sizes {
			txt := build_corpus_utf16_target(sc.seed, sz)
			units, berr := text.caret_boundaries(txt)
			if berr != .None {
				fmt.eprintfln("preflight caret_boundaries(%s,%d): %v", sc.name, sz, berr)
				os.exit(1)
			}
			ct_line, font := make_ct_line(txt, size_pt)
			if ct_line == nil {
				fmt.eprintfln("preflight make_ct_line(%s,%d) failed", sc.name, sz)
				os.exit(1)
			}

			// Preflight exact equality, zero leaks, and scratch allocation count.
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			ca := Count_Alloc{backing = mem.tracking_allocator(&track), allocs = 0}
			calloc := runtime.Allocator{procedure = count_alloc_proc, data = &ca}

			batched, b_err := text.caret_positions(ct_line, units, calloc, .Source)
			if b_err != .None {
				fmt.eprintfln("preflight caret_positions(%s,%d): %v", sc.name, sz, b_err)
				os.exit(1)
			}
			batch_total_allocs := ca.allocs
			scratch_allocs := batch_total_allocs - 1

			direct, d_err := direct_positions(ct_line, units, context.allocator)
			if d_err != .None {
				fmt.eprintfln("preflight direct_positions(%s,%d): %v", sc.name, sz, d_err)
				os.exit(1)
			}
			if len(batched) != len(direct) {
				fmt.eprintfln("preflight len mismatch %s/%d: %d vs %d", sc.name, sz, len(batched), len(direct))
				os.exit(1)
			}
			for i in 0 ..< len(direct) {
				if batched[i].byte_offset != 0 || direct[i].byte_offset != 0 ||
				   batched[i].utf16_offset != direct[i].utf16_offset ||
				   transmute(u64)batched[i].primary != transmute(u64)direct[i].primary ||
				   transmute(u64)batched[i].secondary != transmute(u64)direct[i].secondary ||
				   batched[i].has_secondary != direct[i].has_secondary {
					fmt.eprintfln("preflight mismatch %s/%d at %d", sc.name, sz, i)
					os.exit(1)
				}
			}
			expected_one := hash_stops(direct)
			delete(batched, calloc)
			delete(direct, context.allocator)
			if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
				fmt.eprintfln("preflight mem err %s/%d: leaks=%d bad_frees=%d", sc.name, sz, len(track.allocation_map), len(track.bad_free_array))
				os.exit(3)
			}
			mem.tracking_allocator_destroy(&track)

			iters := iters_for_size(sz)
			expected_batch := u64(0)
			for _ in 0 ..< iters {
				expected_batch = expected_batch * 31 + expected_one
			}
			fmt.printfln(
				"PREFLIGHT corpus=%s units=%d stops=%d iters=%d scratch_allocs=%d checksum=0x%016x ok=true",
				sc.name, sz, len(units), iters, scratch_allocs, expected_one,
			)

			// Separate warmups.
			for _ in 0 ..< warmup {
				_, sb, eb := run_direct_batch(ct_line, units, iters)
				if eb != .None || sb != expected_batch {
					fmt.eprintfln("warmup direct %s/%d failed", sc.name, sz)
					os.exit(1)
				}
			}
			for _ in 0 ..< warmup {
				_, sn, en := run_batched_batch(ct_line, units, iters)
				if en != .None || sn != expected_batch {
					fmt.eprintfln("warmup batched %s/%d failed", sc.name, sz)
					os.exit(1)
				}
			}

			// Paired alternating timed runs.
			direct_samples := make([]f64, pairs)
			batch_samples := make([]f64, pairs)
			for p in 0 ..< pairs {
				d_us, b_us: f64
				d_sum, b_sum: u64
				de, be: text.Error
				order := "DB"
				if p % 2 == 0 {
					d_us, d_sum, de = run_direct_batch(ct_line, units, iters)
					b_us, b_sum, be = run_batched_batch(ct_line, units, iters)
				} else {
					order = "BD"
					b_us, b_sum, be = run_batched_batch(ct_line, units, iters)
					d_us, d_sum, de = run_direct_batch(ct_line, units, iters)
				}
				if de != .None || be != .None || d_sum != expected_batch || b_sum != expected_batch {
					fmt.eprintfln("pair %d failed on %s/%d", p, sc.name, sz)
					os.exit(1)
				}
				direct_samples[p] = d_us
				batch_samples[p] = b_us
				fmt.printfln(
					"PAIR corpus=%s units=%d pair=%d order=%s direct_us=%.3f batch_us=%.3f",
					sc.name, sz, p, order, d_us, b_us,
				)
			}

			d_sorted := make([]f64, pairs)
			b_sorted := make([]f64, pairs)
			copy(d_sorted, direct_samples)
			copy(b_sorted, batch_samples)
			slice.sort(d_sorted)
			slice.sort(b_sorted)

			d_med := median_sorted(d_sorted)
			d_p95 := nearest_rank_p95(d_sorted)
			b_med := median_sorted(b_sorted)
			b_p95 := nearest_rank_p95(b_sorted)
			speedup := d_med / b_med if b_med > 0 else 0

			fmt.printfln(
				"SUMMARY corpus=%s units=%d stops=%d pairs=%d scratch_allocs=%d direct_median_us=%.3f direct_p95_us=%.3f batch_median_us=%.3f batch_p95_us=%.3f speedup=%.3f",
				sc.name, sz, len(units), pairs, scratch_allocs, d_med, d_p95, b_med, b_p95, speedup,
			)

			delete(direct_samples)
			delete(batch_samples)
			delete(d_sorted)
			delete(b_sorted)
			cf_release(rawptr(ct_line))
			cf_release(rawptr(font))
			delete(units)
			delete(txt)
		}
	}
}
