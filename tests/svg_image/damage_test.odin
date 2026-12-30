#+test
package svg_image_tests

import "../../image_codec"
import "../../image_codec/svg"
import "../../image_codec/svg/markup"
import "core:strings"
import "core:testing"

@(test)
fixture_work :: proc(t: ^testing.T) {
	hatch, hatch_err := markup.inspect(transmute([]u8)string(HATCH))
	testing.expectf(t, hatch_err == .None && hatch.pattern_work == 10 && hatch.pictures == 0,
	                "Matplotlib hatch resources: %v %v", hatch_err, hatch)
	picture, picture_err := markup.inspect(transmute([]u8)string(IMSHOW))
	testing.expectf(t, picture_err == .None && picture.pattern_work == 0 && picture.pictures == 1,
	                "Matplotlib picture resources: %v %v", picture_err, picture)
}

step :: proc(seed: ^u32, cap: int) -> int {
	seed^ ~= seed^ << 13
	seed^ ~= seed^ >> 17
	seed^ ~= seed^ << 5
	return int(seed^ % u32(cap))
}

mutate :: proc(buf: []u8, source: string, seed: ^u32, action: int) -> []u8 {
	first := step(seed, len(source))
	last := first+1+step(seed, min(24, len(source)-first))
	size := copy(buf, source[:first])
	switch action {
	case 0:
		for _ in first..<last {
			buf[size] = u8(step(seed, 256))
			size += 1
		}
	case 1: // Drop the selected bytes.
	case 2:
		size += copy(buf[size:], source[first:last])
		size += copy(buf[size:], source[first:last])
	case 3:
		n := last-first
		if len(source)-last >= n {
			other := last+step(seed, len(source)-last-n+1)
			size += copy(buf[size:], source[other:other+n])
			size += copy(buf[size:], source[last:other])
			size += copy(buf[size:], source[first:last])
			last = other+n
		}
	}
	size += copy(buf[size:], source[last:])
	return buf[:size]
}

CUT_START :: 2048
CUT_END :: 512
CUT_STEP :: 11 // odd, so all four places of a base64 group are met

@(test)
fixture_damage :: proc(t: ^testing.T) {
	seed: u32 = 0x19e35527
	buffer: [len(IMSHOW)+64]u8
	for fixture in ([2]string{IMSHOW,HATCH}) {
		source := strings.trim_space(fixture)
		// Every cut reads the drawing again from its start, so the long middle, where paths
		// and base64 text repeat, is cut only at every CUT_STEP-th byte.
		for i in 0..<len(source) {
			if i > CUT_START && i < len(source)-CUT_END && i%CUT_STEP != 0 {continue}
			testing.expectf(t, markup.check(transmute([]u8)source[:i]) != .None, "accepted unfinished drawing at %d", i)
		}
		for i in 0..<1500 {
			prepared, report, err := markup.prepare(mutate(buffer[:], source, &seed, i%4))
			defer markup.prepared_destroy(&prepared)
			if err != .None {
				testing.expect(t, prepared.bytes == nil && prepared.pictures == nil && prepared.raster == nil)
			} else if len(prepared.bytes) <= markup.MAX_BYTES && report.depth <= 64 && report.expanded_elements <= 20000 {
				testing.expect_value(t, markup.check(prepared.bytes), image_codec.Error.None)
			}
		}
	}
}

@(test)
picture_drawings_damaged :: proc(t: ^testing.T) {
	seed: u32 = 0xa227de4c
	buffer: [len(IMSHOW)+64]u8
	for source in ([2]string{IMSHOW,HATCH}) {
		for i in 0..<200 {
			image, err := svg.decode(mutate(buffer[:], source, &seed, i%4), {box = {96,72}})
			defer image_codec.destroy(&image)
			testing.expect(t, (err == .None) == (len(image.data) > 0))
		}
	}
}
