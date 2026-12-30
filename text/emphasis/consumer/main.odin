#+build darwin
package main

// External consumer of the public emphasis API. It imports the text package the way an
// application would and sees only exported names: positional Color_Run literals still
// compile, all four flag combinations rasterize, the bitmap is an ordinary Bitmap and the
// emphasized bitmap extends the color-only one outward. Exit status 0 means every
// check passed. Build and run from the checkout root (check.py does this with -vet):
//
//   odin build text/emphasis/consumer -vet -out:"$(bin/raven home)/emphasis-consumer"
//   "$(bin/raven home)/emphasis-consumer"

import "core:fmt"
import "core:os"
import text "../.."

failures := 0

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintfln("FAIL: %s", what)
		failures += 1
	}
}

ink_sum :: proc(bm: ^text.Bitmap) -> int {
	total := 0
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			total += int(bm.pixels[y * bm.stride + 4 * x + 3])
		}
	}
	return total
}

main :: proc() {
	line: text.Line
	err := text.line_init(&line, "Fast bold text", "", 28)
	if err != .None {
		fmt.eprintfln("line_init: %v", err)
		os.exit(2)
	}
	defer text.line_destroy(&line)

	red := [4]f32{1, 0, 0, 1}
	scale := [2]f64{2, 2}

	// The positional three-field Color_Run still compiles and still works.
	colors := []text.Color_Run{{0, 4, red}, {5, 9, {0, 0, 1, 1}}}
	styled: text.Bitmap
	defer text.bitmap_destroy(&styled)
	check(text.rasterize_styled(&styled, &line, {0, 0, 0, 1}, colors, scale) == .None, "rasterize_styled")

	plain: text.Bitmap
	defer text.bitmap_destroy(&plain)
	check(text.rasterize(&plain, &line, red, scale) == .None, "rasterize")
	plain_ink := ink_sum(&plain)

	combos := [4]text.Emphasis_Flags{{}, {.Oblique}, {.Bold}, {.Oblique, .Bold}}
	for flags, i in combos {
		runs := []text.Emphasis_Run{{0, len(line.text), red, flags}}
		bm: text.Bitmap
		e := text.rasterize_emphasized(&bm, &line, {0, 0, 0, 1}, runs, scale)
		check(e == .None, "rasterize_emphasized")
		if e == .None {
			check(bm.width >= plain.width && bm.left <= plain.left, "padding grows outward")
			check(bm.top == plain.top && bm.height == plain.height, "vertical box unchanged")
			ink := ink_sum(&bm)
			if i == 0 {
				check(ink == plain_ink, "flags clear equals the color-only bitmap ink")
			}
			if .Bold in flags {
				check(ink > plain_ink, "bold adds ink")
			}
			fmt.printfln("flags=%v size=%dx%d left=%d ink=%d", flags, bm.width, bm.height, bm.left, ink)
		}
		text.bitmap_destroy(&bm)
	}

	// Mixed records: gaps, color only, oblique, bold and both in one sorted stream.
	mixed := []text.Emphasis_Run {
		{0, 4, red, {.Oblique}},
		{5, 9, {0, 0, 1, 1}, {.Bold}},
		{10, 14, {0, 0.5, 0, 1}, {.Oblique, .Bold}},
	}
	mm: text.Bitmap
	defer text.bitmap_destroy(&mm)
	check(text.rasterize_emphasized(&mm, &line, {0, 0, 0, 1}, mixed, scale) == .None, "mixed records")
	check(!text.bitmap_empty(&mm), "mixed records produce ink")

	// Invalid input leaves a zero bitmap.
	bad: text.Bitmap
	overlapping := []text.Emphasis_Run{{0, 4, red, {}}, {3, 6, red, {}}}
	check(text.rasterize_emphasized(&bad, &line, red, overlapping, scale) == .Bad_Input, "overlap rejected")
	check(bad.pixels == nil && bad.width == 0, "failed call leaves zero destination")

	if failures > 0 {
		fmt.eprintfln("%d consumer checks failed", failures)
		os.exit(1)
	}
	fmt.println("emphasis consumer: ok")
}
