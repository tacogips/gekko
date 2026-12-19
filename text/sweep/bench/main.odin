#+build darwin
package main

// Benchmark harness compiled identically against isolated original (9a6769ce...)
// and optimized candidate builds of `package gekko_text` with `-vet -o:speed`.
//
// Modes:
//   --preflight
//     Exercises every corpus and path (`intersect` and `public`) under a tracking
//     allocator, printing full stop lists and FNV-1a checksums so `check.py` can
//     verify exact element-by-element output equality before timing begins.
//   --sample --corpus <name> --path <intersect|public> --warmup <W> --batch <B>
//     Prepares the corpus, Index_Table, and native slice OUTSIDE the timer,
//     runs W warmup batches (verifying checksum), then times B iterations of the
//     requested path (consuming every offset into an observable checksum and
//     freeing each returned slice with the same allocator).

import CF "core:sys/darwin/CoreFoundation"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import text "../workspace/text"

Corpus_Spec :: struct {
	name:              string,
	text:              string,
	synthetic_stride:  int, // 0 => use all scalar prefixes or CF native stops
	supports_public:   bool,
	default_batch_int: int,
	default_batch_pub: int,
}

build_long_ascii :: proc() -> string {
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
	for _ in 0 ..< 42 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

build_emoji :: proc() -> string {
	unit := "😀😁😂👍🏽👨\u200D👩\u200D👧🇯🇵🇺🇸1\uFE0F\u20E3𠮷"
	b := strings.builder_make()
	for _ in 0 ..< 48 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

build_combining :: proc() -> string {
	unit := "e\u0301a\u0301\u0308o\u0302\u0323か\u3099き\u309A\u0915\u094D\u0937\u0E01\u0E33"
	b := strings.builder_make()
	for _ in 0 ..< 96 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

build_short :: proc() -> string {
	return strings.clone("a😀b e\u0301x 野球")
}

build_sparse_clusters :: proc() -> string {
	// 128 clusters of base 'a' + 15 combining acute accents => 2048 scalars, 129 composed stops.
	unit := "a\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301\u0301"
	b := strings.builder_make()
	for _ in 0 ..< 128 {
		strings.write_string(&b, unit)
	}
	return strings.to_string(b)
}

build_corpora :: proc() -> [7]Corpus_Spec {
	return [7]Corpus_Spec {
		{name = "long_ascii", text = build_long_ascii(), synthetic_stride = 0, supports_public = true, default_batch_int = 8, default_batch_pub = 6},
		{name = "long_japanese", text = build_long_japanese(), synthetic_stride = 0, supports_public = true, default_batch_int = 12, default_batch_pub = 6},
		{name = "emoji", text = build_emoji(), synthetic_stride = 0, supports_public = true, default_batch_int = 16, default_batch_pub = 8},
		{name = "combining", text = build_combining(), synthetic_stride = 0, supports_public = true, default_batch_int = 16, default_batch_pub = 8},
		{name = "short", text = build_short(), synthetic_stride = 0, supports_public = true, default_batch_int = 512, default_batch_pub = 128},
		{name = "sparse_clusters", text = build_sparse_clusters(), synthetic_stride = -1, supports_public = true, default_batch_int = 32, default_batch_pub = 8},
		{name = "sparse_synthetic", text = build_long_ascii(), synthetic_stride = 256, supports_public = false, default_batch_int = 12, default_batch_pub = 0},
	}
}

destroy_corpora :: proc(corpora: []Corpus_Spec) {
	for c in corpora {
		delete(c.text)
	}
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

// Prepares the native offset slice for `intersect` outside timed loops.
// For synthetic_stride > 0, selects every stride-th scalar start plus endpoints.
// For synthetic_stride == 0, uses all scalar starts (dense table.units copy) so
// both original and candidate receive identical prepared native slices without
// Core Foundation jitter inside the intersection benchmark.
prepare_native :: proc(tab: ^text.Index_Table, stride: int, alloc: mem.Allocator, input: string) -> []int {
	if stride == -1 {
		cf := CF.StringCreateWithBytes(nil, (^CF.UInt8)(raw_data(input)), CF.Index(len(input)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
		assert(cf != nil)
		defer CF.Release(cf)
		buf := make([dynamic]int, 0, 16, alloc)
		append(&buf, 0)
		idx := 0
		for idx < int(CF.StringGetLength(cf)) {
			r := CF.StringGetRangeOfComposedCharactersAtIndex(cf, CF.Index(idx))
			assert(int(r.location) == idx && r.length > 0)
			idx += int(r.length)
			append(&buf, idx)
		}
		out := make([]int, len(buf), alloc)
		copy(out, buf[:])
		delete(buf)
		return out
	}
	if stride <= 0 {
		out := make([]int, len(tab.units), alloc)
		copy(out, tab.units)
		return out
	}
	buf := make([dynamic]int, 0, len(tab.units) / stride + 2, alloc)
	append(&buf, 0)
	for i := stride; i < len(tab.units) - 1; i += stride {
		append(&buf, tab.units[i])
	}
	if len(tab.units) > 1 {
		append(&buf, tab.units[len(tab.units) - 1])
	}
	out := make([]int, len(buf), alloc)
	copy(out, buf[:])
	delete(buf)
	return out
}

format_units :: proc(units: []int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for u, i in units {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, "%d", u)
	}
	return strings.to_string(b)
}

run_preflight :: proc(corpora: []Corpus_Spec) -> int {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	for c in corpora {
		tab: text.Index_Table
		if terr := text.index_table_init(&tab, c.text, talloc); terr != .None {
			fmt.eprintfln("preflight index_table_init(%s): %v", c.name, terr)
			return 1
		}
		native := prepare_native(&tab, c.synthetic_stride, talloc, c.text)
		units, uerr := text.caret_stop_units(c.text, &tab, native, talloc)
		if uerr != .None {
			delete(native, talloc)
			text.index_table_destroy(&tab)
			fmt.eprintfln("preflight intersect(%s): %v", c.name, uerr)
			return 1
		}
		scalars := len(tab.units) - 1
		h_int := hash_units(units)
		fmt.printfln(
			"PREFLIGHT path=intersect corpus=%s bytes=%d scalars=%d utf16=%d native=%d stops=%d batch=%d checksum=0x%016x units=%s native_units=%s",
			c.name,
			len(c.text),
			scalars,
			tab.units[len(tab.units) - 1],
			len(native),
			len(units),
			c.default_batch_int,
			h_int,
			format_units(units),
			format_units(native),
		)
		delete(units, talloc)
		delete(native, talloc)
		text.index_table_destroy(&tab)

		if c.supports_public {
			pub_u, perr := text.caret_boundaries(c.text, talloc)
			if perr != .None {
				fmt.eprintfln("preflight public(%s): %v", c.name, perr)
				return 1
			}
			h_pub := hash_units(pub_u)
			fmt.printfln(
				"PREFLIGHT path=public corpus=%s bytes=%d scalars=%d utf16=%d native=n/a stops=%d batch=%d checksum=0x%016x units=%s",
				c.name,
				len(c.text),
				scalars,
				pub_u[len(pub_u) - 1],
				len(pub_u),
				c.default_batch_pub,
				h_pub,
				format_units(pub_u),
			)
			delete(pub_u, talloc)
		}
		free_all(context.temp_allocator)
	}

	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	fmt.printfln("MEM leaks=%d bad_frees=%d", leaks, bad)
	if leaks != 0 || bad != 0 {
		return 3
	}
	return 0
}

run_sample :: proc(c: Corpus_Spec, path: string, warmup: int, batch: int) -> int {
	alloc := context.allocator
	if path == "intersect" {
		tab: text.Index_Table
		if terr := text.index_table_init(&tab, c.text, alloc); terr != .None {
			fmt.eprintfln("sample index_table_init(%s): %v", c.name, terr)
			return 1
		}
		defer text.index_table_destroy(&tab)
		native := prepare_native(&tab, c.synthetic_stride, alloc, c.text)
		defer delete(native, alloc)

		// Single reference checksum outside timer.
		ref_u, rerr := text.caret_stop_units(c.text, &tab, native, alloc)
		if rerr != .None {
			fmt.eprintfln("sample ref intersect(%s): %v", c.name, rerr)
			return 1
		}
		ref_one := hash_units(ref_u)
		stop_count := len(ref_u)
		delete(ref_u, alloc)

		want_batch := u64(0)
		for _ in 0 ..< batch {
			want_batch = want_batch * 31 + ref_one
		}

		for _ in 0 ..< warmup {
			sink := u64(0)
			for _ in 0 ..< batch {
				u, err := text.caret_stop_units(c.text, &tab, native, alloc)
				if err != .None {
					fmt.eprintfln("warmup intersect(%s): %v", c.name, err)
					return 1
				}
				sink = sink * 31 + hash_units(u)
				delete(u, alloc)
			}
			if sink != want_batch {
				fmt.eprintfln("warmup intersect(%s) checksum mismatch", c.name)
				return 1
			}
		}

		sink := u64(0)
		start := time.tick_now()
		for _ in 0 ..< batch {
			u, err := text.caret_stop_units(c.text, &tab, native, alloc)
			if err != .None {
				fmt.eprintfln("timed intersect(%s): %v", c.name, err)
				return 1
			}
			sink = sink * 31 + hash_units(u)
			delete(u, alloc)
		}
		elapsed := time.tick_since(start)
		if sink != want_batch {
			fmt.eprintfln("timed intersect(%s) checksum mismatch: got=0x%016x want=0x%016x", c.name, sink, want_batch)
			return 1
		}
		per_call_us := time.duration_microseconds(elapsed) / f64(batch)
		fmt.printfln(
			"SAMPLE path=intersect corpus=%s batch=%d stops=%d per_call_us=%.6f checksum=0x%016x",
			c.name,
			batch,
			stop_count,
			per_call_us,
			ref_one,
		)
		return 0
	} else if path == "public" {
		if !c.supports_public {
			fmt.eprintfln("corpus %s does not support public path", c.name)
			return 2
		}
		ref_u, rerr := text.caret_boundaries(c.text, alloc)
		if rerr != .None {
			fmt.eprintfln("sample ref public(%s): %v", c.name, rerr)
			return 1
		}
		ref_one := hash_units(ref_u)
		stop_count := len(ref_u)
		delete(ref_u, alloc)

		want_batch := u64(0)
		for _ in 0 ..< batch {
			want_batch = want_batch * 31 + ref_one
		}

		for _ in 0 ..< warmup {
			sink := u64(0)
			for _ in 0 ..< batch {
				u, err := text.caret_boundaries(c.text, alloc)
				if err != .None {
					fmt.eprintfln("warmup public(%s): %v", c.name, err)
					return 1
				}
				sink = sink * 31 + hash_units(u)
				delete(u, alloc)
			}
			if sink != want_batch {
				fmt.eprintfln("warmup public(%s) checksum mismatch", c.name)
				return 1
			}
		}

		sink := u64(0)
		start := time.tick_now()
		for _ in 0 ..< batch {
			u, err := text.caret_boundaries(c.text, alloc)
			if err != .None {
				fmt.eprintfln("timed public(%s): %v", c.name, err)
				return 1
			}
			sink = sink * 31 + hash_units(u)
			delete(u, alloc)
		}
		elapsed := time.tick_since(start)
		if sink != want_batch {
			fmt.eprintfln("timed public(%s) checksum mismatch: got=0x%016x want=0x%016x", c.name, sink, want_batch)
			return 1
		}
		per_call_us := time.duration_microseconds(elapsed) / f64(batch)
		fmt.printfln(
			"SAMPLE path=public corpus=%s batch=%d stops=%d per_call_us=%.6f checksum=0x%016x",
			c.name,
			batch,
			stop_count,
			per_call_us,
			ref_one,
		)
		return 0
	}
	fmt.eprintfln("unknown path: %s", path)
	return 2
}

run_main :: proc() -> int {
	corpora := build_corpora()
	defer destroy_corpora(corpora[:])

	args := os.args
	if len(args) < 2 {
		fmt.eprintln("usage: bench --preflight | --sample --corpus NAME --path intersect|public --warmup W --batch B")
		return 2
	}
	if args[1] == "--preflight" {
		return run_preflight(corpora[:])
	}
	if args[1] != "--sample" {
		fmt.eprintfln("unknown mode: %s", args[1])
		return 2
	}

	corpus_name := ""
	path := ""
	warmup := 2
	batch := 0
	for i := 2; i + 1 < len(args); i += 2 {
		switch args[i] {
		case "--corpus":
			corpus_name = args[i + 1]
		case "--path":
			path = args[i + 1]
		case "--warmup":
			warmup, _ = strconv.parse_int(args[i + 1], 10)
		case "--batch":
			batch, _ = strconv.parse_int(args[i + 1], 10)
		}
	}
	if corpus_name == "" || path == "" || warmup < 1 || batch < 1 {
		fmt.eprintln("invalid --sample arguments")
		return 2
	}
	for c in corpora {
		if c.name == corpus_name {
			return run_sample(c, path, warmup, batch)
		}
	}
	fmt.eprintfln("unknown corpus: %s", corpus_name)
	return 2
}

main :: proc() {
	os.exit(run_main())
}
