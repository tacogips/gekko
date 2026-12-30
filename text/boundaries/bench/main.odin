#+build darwin
package main

// Paired native benchmark comparing gekko_text.line_init + line_stops (uniform
// shaping baseline) against gekko_text.caret_boundaries on fixed corpora:
//   - ascii_4096:     exact 4096 ASCII bytes
//   - long_japanese:  long Japanese kana/kanji + combining dakuten line
//   - mixed_grapheme: mixed RTL, Latin, emoji, ZWJ, flags, modifiers, ligatures
//
// Build and run (optimized native binary on one machine):
//   odin build text/boundaries/bench -vet -o:speed -out:"$(bin/raven home)/boundaries-bench"
//   "$(bin/raven home)/boundaries-bench" [--pairs N] [--warmup N]

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import text "../.."

Corpus :: struct {
	name:  string,
	text:  string,
	batch: int,
}

build_ascii_4096 :: proc() -> string {
	seed := "The quick brown fox jumps over the lazy dog 0123456789! "
	b := strings.builder_make()
	for strings.builder_len(b) < 4096 {
		rem := 4096 - strings.builder_len(b)
		if rem >= len(seed) {
			strings.write_string(&b, seed)
		} else {
			strings.write_string(&b, seed[:rem])
		}
	}
	return strings.to_string(b)
}

build_long_japanese :: proc() -> string {
	unit := "日本語のテキスト表示とカーソル境界計算を高速に検証する。か\u3099き\u3099く\u3099け\u3099こ\u3099漢字とかな混じり文。"
	b := strings.builder_make()
	for _ in 0 ..< 24 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

build_mixed_grapheme :: proc() -> string {
	unit := "abc שלום مرحبا a😀b e\u0301x 🇯🇵🇺🇸 👍🏽 👨‍👩‍👧 1️⃣ 𠮷野 office ffi fl "
	b := strings.builder_make()
	for _ in 0 ..< 16 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

FNV_OFFSET :: u64(14695981039346656037)
FNV_PRIME :: u64(1099511628211)

hash_units :: proc(units: []int) -> u64 {
	h := FNV_OFFSET
	for u in units {
		h = (h ~ u64(u)) * FNV_PRIME
	}
	return h
}

hash_stops :: proc(stops: []text.Stop) -> u64 {
	h := FNV_OFFSET
	for s in stops {
		h = (h ~ u64(s.utf16_offset)) * FNV_PRIME
	}
	return h
}

run_baseline_batch :: proc(
	s: string,
	family: string,
	size_pt: f64,
	batch: int,
) -> (
	per_call_us: f64,
	checksum: u64,
	err: text.Error,
) {
	alloc := context.allocator
	sink := u64(0)
	start := time.tick_now()
	for _ in 0 ..< batch {
		line: text.Line
		if lerr := text.line_init(&line, s, family, size_pt, alloc); lerr != .None {
			return 0, 0, lerr
		}
		h := hash_stops(text.line_stops(&line))
		sink = sink * 31 + h
		text.line_destroy(&line)
	}
	elapsed := time.tick_since(start)
	return time.duration_microseconds(elapsed) / f64(batch), sink, .None
}

run_new_batch :: proc(s: string, batch: int) -> (per_call_us: f64, checksum: u64, err: text.Error) {
	alloc := context.allocator
	sink := u64(0)
	start := time.tick_now()
	for _ in 0 ..< batch {
		units, uerr := text.caret_boundaries(s, alloc)
		if uerr != .None {
			return 0, 0, uerr
		}
		h := hash_units(units)
		sink = sink * 31 + h
		delete(units, alloc)
	}
	elapsed := time.tick_since(start)
	return time.duration_microseconds(elapsed) / f64(batch), sink, .None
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
	// Nearest-rank percentile: ceil(0.95 * N), converted to 0-based index.
	idx := (95 * n + 99) / 100 - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= n {
		idx = n - 1
	}
	return sorted[idx]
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

	family := ""
	size_pt := 16.0

	corpora := [3]Corpus {
		{name = "ascii_4096", text = build_ascii_4096(), batch = 4},
		{name = "long_japanese", text = build_long_japanese(), batch = 4},
		{name = "mixed_grapheme", text = build_mixed_grapheme(), batch = 8},
	}
	defer {
		for c in corpora {
			delete(c.text)
		}
	}

	fmt.printfln("CONFIG family=system_ui size_pt=%.1f pairs=%d warmup=%d", size_pt, pairs, warmup)

	for c in corpora {
		// 1. Preflight complete offset equality and memory hygiene outside timed loops.
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		talloc := mem.tracking_allocator(&track)

		line: text.Line
		if lerr := text.line_init(&line, c.text, family, size_pt, talloc); lerr != .None {
			fmt.eprintfln("preflight line_init(%s): %v", c.name, lerr)
			os.exit(1)
		}
		units, uerr := text.caret_boundaries(c.text, talloc)
		if uerr != .None {
			text.line_destroy(&line)
			fmt.eprintfln("preflight caret_boundaries(%s): %v", c.name, uerr)
			os.exit(1)
		}
		stops := text.line_stops(&line)
		if len(units) != len(stops) {
			fmt.eprintfln("preflight %s stop count mismatch: new=%d base=%d", c.name, len(units), len(stops))
			os.exit(1)
		}
		for i in 0 ..< len(units) {
			if units[i] != stops[i].utf16_offset {
				fmt.eprintfln("preflight %s mismatch at %d: new=%d base=%d", c.name, i, units[i], stops[i].utf16_offset)
				os.exit(1)
			}
		}
		utf16_len := units[len(units) - 1]
		stop_count := len(units)
		expected_one := hash_units(units)
		if expected_one != hash_stops(stops) {
			fmt.eprintfln("preflight %s checksum mismatch", c.name)
			os.exit(1)
		}
		delete(units, talloc)
		text.line_destroy(&line)
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
			fmt.eprintfln("preflight %s memory error: leaks=%d bad_frees=%d", c.name, len(track.allocation_map), len(track.bad_free_array))
			os.exit(3)
		}
		mem.tracking_allocator_destroy(&track)

		expected_batch := u64(0)
		for _ in 0 ..< c.batch {
			expected_batch = expected_batch * 31 + expected_one
		}

		fmt.printfln(
			"PREFLIGHT corpus=%s bytes=%d utf16=%d stops=%d checksum=0x%016x ok=true",
			c.name,
			len(c.text),
			utf16_len,
			stop_count,
			expected_one,
		)

		// 2. Separate warmups for each path.
		for _ in 0 ..< warmup {
			_, sum_b, err_b := run_baseline_batch(c.text, family, size_pt, c.batch)
			if err_b != .None || sum_b != expected_batch {
				fmt.eprintfln("warmup baseline %s failed: err=%v sum=0x%016x want=0x%016x", c.name, err_b, sum_b, expected_batch)
				os.exit(1)
			}
		}
		for _ in 0 ..< warmup {
			_, sum_n, err_n := run_new_batch(c.text, c.batch)
			if err_n != .None || sum_n != expected_batch {
				fmt.eprintfln("warmup new %s failed: err=%v sum=0x%016x want=0x%016x", c.name, err_n, sum_n, expected_batch)
				os.exit(1)
			}
		}

		// 3. Alternating paired measurements.
		base_samples := make([]f64, pairs)
		new_samples := make([]f64, pairs)
		defer delete(base_samples)
		defer delete(new_samples)

		for p in 0 ..< pairs {
			base_us, new_us: f64
			sum_b, sum_n: u64
			err_b, err_n: text.Error
			order := "base_first" if p % 2 == 0 else "new_first"
			if p % 2 == 0 {
				base_us, sum_b, err_b = run_baseline_batch(c.text, family, size_pt, c.batch)
				new_us, sum_n, err_n = run_new_batch(c.text, c.batch)
			} else {
				new_us, sum_n, err_n = run_new_batch(c.text, c.batch)
				base_us, sum_b, err_b = run_baseline_batch(c.text, family, size_pt, c.batch)
			}
			if err_b != .None || err_n != .None || sum_b != expected_batch || sum_n != expected_batch {
				fmt.eprintfln(
					"pair %s #%d failed: err_b=%v err_n=%v sum_b=0x%016x sum_n=0x%016x want=0x%016x",
					c.name,
					p,
					err_b,
					err_n,
					sum_b,
					sum_n,
					expected_batch,
				)
				os.exit(1)
			}
			base_samples[p] = base_us
			new_samples[p] = new_us
			fmt.printfln(
				"PAIR corpus=%s pair=%d order=%s batch=%d base_us=%.3f new_us=%.3f ratio=%.3f checksum=0x%016x",
				c.name,
				p,
				order,
				c.batch,
				base_us,
				new_us,
				base_us / new_us if new_us > 0 else 0,
				sum_n,
			)
		}

		slice.sort(base_samples)
		slice.sort(new_samples)
		base_med := median_sorted(base_samples)
		base_p95 := nearest_rank_p95(base_samples)
		new_med := median_sorted(new_samples)
		new_p95 := nearest_rank_p95(new_samples)
		ratio := base_med / new_med if new_med > 0 else 0

		fmt.printfln(
			"SUMMARY corpus=%s bytes=%d utf16=%d stops=%d pairs=%d batch=%d warmup=%d base_median_us=%.3f base_p95_us=%.3f new_median_us=%.3f new_p95_us=%.3f median_ratio=%.3f checksum=0x%016x",
			c.name,
			len(c.text),
			utf16_len,
			stop_count,
			pairs,
			c.batch,
			warmup,
			base_med,
			base_p95,
			new_med,
			new_p95,
			ratio,
			expected_batch,
		)

		if c.name == "ascii_4096" || c.name == "long_japanese" {
			if !(new_med < base_med) {
				fmt.eprintfln("FAIL %s: expected new_median_us (%.3f) < base_median_us (%.3f)", c.name, new_med, base_med)
				os.exit(1)
			}
		}
	}
}
