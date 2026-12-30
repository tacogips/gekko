#+build darwin
package main

// Warmed, uninstrumented timing of rasterize, rasterize_styled, rasterize_emphasized with
// flags clear and rasterize_emphasized with flags on the same shaped lines, for normal sparse
// Latin, dense alternating styles, Japanese and mixed bidi with emoji. Shaping and upload are
// outside the timed region. Build and run from the checkout root (check.py does this):
//
//   odin build text/emphasis/bench -o:speed -out:"$(bin/raven home)/emphasis-bench"
//   "$(bin/raven home)/emphasis-bench" [--warmup N] [--iterations N]
//
// Prints one `BENCH` row per (line, mode) with median and p95 microseconds and the sample
// count. Work counts come from the instrumented `WORK` rows of the test build, not from here.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import text "../.."

Mode :: enum {
	Ordinary,
	Styled,
	Flags_Clear,
	Emphasized,
}

Case :: struct {
	name:  string,
	text:  string,
	every: int,
}

main :: proc() {
	warmup, iterations := 10, 100
	args := os.args
	for i := 1; i + 1 < len(args); i += 2 {
		switch args[i] {
		case "--warmup":
			warmup, _ = strconv.parse_int(args[i + 1], 10)
		case "--iterations":
			iterations, _ = strconv.parse_int(args[i + 1], 10)
		}
	}
	if warmup < 10 || iterations < 100 {
		fmt.eprintln("at least 10 warmups and 100 iterations are required")
		os.exit(2)
	}
	cases := [4]Case {
		{"normal", "The quick brown fox jumps over the lazy dog, again and again and again.", 12},
		{"dense", "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnop", 1},
		{"japanese", "日本語のテキストを強調表示します。日本語のテキストを強調表示します。", 3},
		{"mixed", "abc שלום مرحبا 👍🏽 🇯🇵 é def ghi שלום 😀 xyz jkl mno", 2},
	}
	red, blue := [4]f32{1, 0, 0, 1}, [4]f32{0, 0, 1, 1}
	flag_sets := [4]text.Emphasis_Flags{{}, {.Oblique}, {.Bold}, {.Oblique, .Bold}}
	scale := [2]f64{2, 2}
	for c in cases {
		line: text.Line
		if err := text.line_init(&line, c.text, "", 16); err != .None {
			fmt.eprintfln("line_init %s: %v", c.name, err)
			os.exit(1)
		}
		stops := text.line_stops(&line)
		colors := make([dynamic]text.Color_Run)
		clear_runs := make([dynamic]text.Emphasis_Run)
		runs := make([dynamic]text.Emphasis_Run)
		for i in 0 ..< len(stops) - 1 {
			group := i / c.every
			color := red if group % 2 == 0 else blue
			from, to := stops[i].byte_offset, stops[i + 1].byte_offset
			append(&colors, text.Color_Run{from, to, color})
			append(&clear_runs, text.Emphasis_Run{from, to, color, {}})
			append(&runs, text.Emphasis_Run{from, to, color, flag_sets[group % 4]})
		}
		for mode in Mode {
			samples := make([]f64, iterations)
			for n in 0 ..< warmup + iterations {
				bm: text.Bitmap
				start := time.tick_now()
				err: text.Error
				switch mode {
				case .Ordinary:
					err = text.rasterize(&bm, &line, blue, scale)
				case .Styled:
					err = text.rasterize_styled(&bm, &line, blue, colors[:], scale)
				case .Flags_Clear:
					err = text.rasterize_emphasized(&bm, &line, blue, clear_runs[:], scale)
				case .Emphasized:
					err = text.rasterize_emphasized(&bm, &line, blue, runs[:], scale)
				}
				elapsed := time.tick_since(start)
				if err != .None {
					fmt.eprintfln("%s %v: %v", c.name, mode, err)
					os.exit(1)
				}
				text.bitmap_destroy(&bm)
				if n >= warmup {
					samples[n - warmup] = time.duration_microseconds(elapsed)
				}
			}
			slice.sort(samples)
			fmt.printfln(
				"BENCH line=%s mode=%v stops=%d scale=%vx%v warmup=%d samples=%d median_us=%.1f p95_us=%.1f min_us=%.1f max_us=%.1f",
				c.name,
				mode,
				len(stops) - 1,
				scale.x,
				scale.y,
				warmup,
				iterations,
				samples[iterations / 2],
				samples[iterations * 95 / 100],
				samples[0],
				samples[iterations - 1],
			)
			delete(samples)
		}
		delete(colors)
		delete(clear_runs)
		delete(runs)
		text.line_destroy(&line)
	}
}
