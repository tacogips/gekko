#+test
package nested_svg_tests

import "../../image_codec"
import "../../image_codec/svg"
import "core:testing"
import "core:fmt"

ROOT :: `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="40">`

same_pixels :: proc(actual, expected: string) -> bool {
	options := svg.Options{box = {64, 40}}
	want, want_err := svg.decode(transmute([]u8)expected, options)
	if want_err != .None {return false}
	defer image_codec.destroy(&want)
	got, got_err := svg.decode(transmute([]u8)actual, options)
	if got_err != .None {return false}
	defer image_codec.destroy(&got)
	if got.width != want.width || got.height != want.height || len(got.data) != len(want.data) {return false}
	opaque := false
	for channel, i in want.data {
		if abs(int(channel)-int(got.data[i])) > 1 {return false}
		if i % 4 == 3 && channel == 255 {opaque = true}
	}
	return opaque
}

@(test)
matplotlib_pixels :: proc(t: ^testing.T) {
	testing.expect(t, same_pixels(#load("files/plot.svg", string), #load("files/plot_flat.svg", string)),
	               "plot and flat plot differ")
}

@(test)
nested_pixels :: proc(t: ^testing.T) {
	for pair in ([?][2]string{
		{`<defs><rect id="r" width="8" height="8"/><g id="g"><use href="#r"/></g><symbol id="s"><use href="#g"/></symbol></defs><use href="#s" x="3"/>`,
		 `<rect x="3" width="8" height="8"/>`},
		{`<use href="#later"/><defs><use id="later" href="#r" x="6"/><rect id="r" width="9" height="8"/></defs>`,
		 `<rect x="6" width="9" height="8"/>`},
		{`<defs><path id="p" d="M0 0H8V8H0Z" transform="scale(2)"/></defs><use href="#p" x="3" transform="scale(2)"/>`,
		 `<path d="M6 0H38V32H6Z"/>`},
		{`<defs><rect id="f" width="8" height="8" fill="blue"/><rect id="s" width="8" height="8" style="fill: green"/></defs><use href="#f" fill="red"/><use href="#s" x="16" style="fill: yellow" opacity="0.7"/>`,
		 `<rect width="8" height="8" fill="blue"/><g opacity="0.7"><rect x="16" width="8" height="8" style="fill: green"/></g>`},
		{`<defs><rect id="r" width="8" height="8"/></defs><use href="#r" width="30" height="30"/>`,
		 `<rect width="8" height="8"/>`},
		{`<defs><rect id="r" width="30" height="30" clip-path="url(#b)"/><clipPath id="a"><rect x="5" width="10" height="30"/></clipPath><clipPath id="b"><rect y="3" width="30" height="10"/></clipPath></defs><use href="#r" clip-path="url(#a)"/>`,
		 `<g clip-path="url(#a)"><rect width="30" height="30" clip-path="url(#b)"/></g><defs><clipPath id="a"><rect x="5" width="10" height="30"/></clipPath><clipPath id="b"><rect y="3" width="30" height="10"/></clipPath></defs>`},
		{`<defs><symbol id="s" viewBox="0 0 4 4"><rect x="1" y="1" width="2" height="2"/></symbol></defs><use href="#s" x="4" width="16" height="16"/>`,
		 `<rect x="8" y="4" width="8" height="8"/>`},
		{`<defs><rect id="r" width="4" height="4" transform="scale(2)"/><clipPath id="c"><use href="#r" x="5"/></clipPath></defs><rect width="20" height="20" clip-path="url(#c)"/>`,
		 `<rect width="20" height="20" clip-path="url(#c)"/><defs><clipPath id="c"><rect x="5" width="8" height="8"/></clipPath></defs>`},
		{`<defs><rect id="r" width="16" height="16"/><clipPath id="c"><rect width="8" height="8"/></clipPath></defs><use href="#r" x="5" clip-path="url(#c)"/>`,
		 `<g transform="translate(5 0)"><g clip-path="url(#c)"><rect width="16" height="16"/></g></g><defs><clipPath id="c"><rect width="8" height="8"/></clipPath></defs>`},
		{`<defs><rect id="r" width="8" height="8"/><rect id="r" width="20" height="20"/></defs><use href="#r"/>`,
		 `<rect width="8" height="8"/>`},
	}) {
		testing.expectf(t, same_pixels(fmt.tprintf("%s%s</svg>", ROOT, pair[0]), fmt.tprintf("%s%s</svg>", ROOT, pair[1])),
		                "nested and flat pictures differ: %s", pair[0])
	}
}

step :: proc(seed: ^u32, cap: int) -> int {
	seed^ ~= seed^ << 13
	seed^ ~= seed^ >> 17
	seed^ ~= seed^ << 5
	return int(seed^ % u32(cap))
}

@(test)
random_drawings :: proc(t: ^testing.T) {
	seed: u32 = 0x8170633a
	for i in 0..<200 {
		x, y := 2+step(&seed, 15), 2+step(&seed, 10)
		tx, ty := 1+step(&seed, 5), step(&seed, 6)
		sx, sy := 1+step(&seed, 2), 1+step(&seed, 2)
		w, h := 3+step(&seed, 6), 2+step(&seed, 7)
		extra := 1+step(&seed, 15)
		red, green, blue := step(&seed, 256), step(&seed, 256), step(&seed, 256)
		color := fmt.tprintf("#%02x%02x%02x", red, green, blue)
		actual := fmt.tprintf(`%s<defs><rect id="r" width="%d" height="%d" fill="%s" transform="scale(%d %d)"/><g id="p"><use href="#r" x="%d" y="%d"/><use href="#r" x="%d" y="%d"/></g><symbol id="s"><use href="#p"/></symbol></defs><use href="#s" x="%d" y="%d"/></svg>`,
		                      ROOT, w, h, color, sx, sy, tx, ty, tx+extra, ty, x, y)
		expected := fmt.tprintf(`%s<rect x="%d" y="%d" width="%d" height="%d" fill="%s"/><rect x="%d" y="%d" width="%d" height="%d" fill="%s"/></svg>`,
		                        ROOT, x+tx, y+ty, w*sx, h*sy, color, x+tx+extra, y+ty, w*sx, h*sy, color)
		testing.expectf(t, same_pixels(actual, expected), "random drawing %d differs from flat picture", i)
	}
}

@(test)
damaged_drawings :: proc(t: ^testing.T) {
	seed: u32 = 0xd5a748d2
	source := #load("files/plot.svg", string)
	options := svg.Options{box = {64, 40}}
	buf: [4096]u8
	for i in 0..<300 {
		first := step(&seed, len(source))
		last := first+1+step(&seed, min(len(source)-first, 24))
		size := copy(buf[:], source[:first])
		switch i % 4 {
		case 0:
			for _ in first..<last {
				buf[size] = u8(step(&seed, 256))
				size += 1
			}
		case 1: // Delete the selected bytes.
		case 2:
			size += copy(buf[size:], source[first:last])
			size += copy(buf[size:], source[first:last])
		case 3:
			if len(source)-last >= last-first {
				count := last-first
				other := last+step(&seed, len(source)-last-count+1)
				size += copy(buf[size:], source[other:other+count])
				size += copy(buf[size:], source[last:other])
				size += copy(buf[size:], source[first:last])
				last = other+count
			} else {
				size += copy(buf[size:], source[first:last])
			}
		}
		size += copy(buf[size:], source[last:])
		image, err := svg.decode(buf[:size], options)
		defer image_codec.destroy(&image)
		if err == .None {testing.expect(t, len(image.data) > 0)}
	}
	for _ in 0..<30 {
		s := fmt.tprintf(`%s<use href="https://example.invalid/%d.svg#p"/></svg>`, ROOT, step(&seed, 10_000))
		image, err := svg.decode(transmute([]u8)s, options)
		defer image_codec.destroy(&image)
		testing.expect_value(t, err, image_codec.Error.Unsupported)
	}
}

@(test)
refusals_reach_the_caller :: proc(t: ^testing.T) {
	options := svg.Options{box = {64, 40}}
	budget: [4096]u8
	at := copy(budget[:], ROOT+`<defs><rect id="n0"/>`)
	for i in 1..=13 {
		at += len(fmt.bprintf(budget[at:], `<g id="n%d"><use href="#n%d"/><use href="#n%d"/></g>`, i, i-1, i-1))
	}
	at += copy(budget[at:], `</defs><use href="#n13"/></svg>`)
	for row in ([?]struct{source: string, err: image_codec.Error, reason: svg.Reason}{
		{ROOT+`<use id="c" href="#c"/></svg>`, .Unsupported, .Cycle},
		{string(budget[:at]), .Too_Large, .Elements},
		{ROOT+`<use href="https://example.invalid/r"/></svg>`, .Unsupported, .Markup},
		{ROOT+`<rect width="64" height="40"/></svg>`, .None, .None},
	}) {
		raw := transmute([]u8)row.source
		report, inspected := svg.inspect(raw)
		image, decoded := svg.decode(raw, options)
		defer image_codec.destroy(&image)
		testing.expect_value(t, inspected, row.err)
		testing.expect_value(t, decoded, row.err)
		testing.expect_value(t, report.reason, row.reason)
		if decoded == .None {testing.expect_value(t, [2]u32{image.width, image.height}, [2]u32{64, 40})}
	}
}
