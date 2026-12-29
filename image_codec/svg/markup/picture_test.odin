#+test
package gekko_svg_markup

import "../../container"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
PNG_TWO :: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="

@(private)
PNG_BAD_CRC :: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD1In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="

@(private)
PNG_SHORT_DATA :: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="

@(private)
PNG_AT_PIXEL_LIMIT :: "iVBORw0KGgoAAAANSUhEUgAAEAAAAAgACAYAAACmkva+AAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="

@(private)
PNG_OVER_PIXEL_LIMIT :: "iVBORw0KGgoAAAANSUhEUgAAEAAAAAgBCAYAAABtziUbAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="

@(private)
picture_tag :: proc(encoded: string, attrs := "", prefix := PNG_DATA) -> string {
	return fmt.tprintf(`<image href="%s%s" %s/>`, prefix, encoded, attrs)
}

@(private)
picture_reason :: proc(t: ^testing.T, body: string, reason: Reason, at: int, message: string) {
	source := bytes_of(svg_body(body))
	prepared, report, err := prepare(source)
	defer prepared_destroy(&prepared)
	other, inspect_err := inspect(source)
	testing.expectf(t, err != .None && report.reason == reason && (at < 0 || report.at == len(ROOT)+at) &&
		other == report && inspect_err == err && prepared.bytes == nil && prepared.pictures == nil && prepared.raster == nil,
		"%s: got %v %v, want %v at %d, document %s", message, err, report, reason, at, body[:min(len(body), 200)])
}

@(test)
base64_is_strict :: proc(t: ^testing.T) {
	out: [16]u8
	for pair in ([?][2]string{
		{"Zg==", "f"}, {"Zm8=", "fo"}, {"Zm9v", "foo"}, {"Zm9vYg==", "foob"},
		{"Zm9vYmE=", "fooba"}, {"Zm9vYmFy", "foobar"}, {" Z\tg\r=\n=  ", "f"},
		{" Zm\n9v \tYmFy\r", "foobar"},
	}) {
		n, ok := base64_decode(pair[0], out[:])
		testing.expectf(t, ok && string(out[:n]) == pair[1], "strict base64 refused %q", pair[0])
	}
	for text in ([?]string{"Zg", "Zg=", "Zh==", "Zm9=", "Zg==Zg==", "=", "Z===", "-_", "&#10;", ""}) {
		_, ok := base64_decode(text, out[:])
		testing.expectf(t, !ok, "loose base64 must be refused: %q", text)
		picture_reason(t, picture_tag(text), .Base64, 0, "loose base64 must be refused")
	}
}

@(test)
picture_content :: proc(t: ^testing.T) {
	tag := picture_tag(PNG_TWO)
	prepared, report, err := prepare(bytes_of(svg_body(tag)))
	defer prepared_destroy(&prepared)
	if testing.expectf(t, err == .None && len(prepared.pictures) == 1, "handmade PNG refused: %v", report) {
		p := prepared.pictures[0]
		testing.expect(t, p.format == .PNG && p.width == 2 && p.height == 1 && report.picture_pixels == 2)
		picture_reason(t, picture_tag(PNG_TWO, prefix = JPEG_DATA), .Picture, 0, "a picture must be what it declares")
		for format in ([?]string{"R0lGODlh", "PHN2Zy8+", PNG_BAD_CRC, PNG_SHORT_DATA}) {
			picture_reason(t, picture_tag(format), .Picture, 0, "damaged or foreign picture")
		}
		for n in 1..<len(p.bytes) {
			text, alloc_err := base64.encode(p.bytes[:n], allocator = context.temp_allocator)
			if !testing.expect(t, alloc_err == nil) {return}
			picture_reason(t, picture_tag(text), .Picture, 0, "unfinished picture must be refused")
		}
		data: [256]u8
		n := copy(data[:], p.bytes)
		text, alloc_err := base64.encode(data[:n+1], allocator = context.temp_allocator)
		if !testing.expect(t, alloc_err == nil) {return}
		picture_reason(t, picture_tag(text), .Picture, 0, "trailing data must be refused")
	}
	// SOI, a 1x1 frame, one scan, one data byte, EOI.
	jpeg := [?]u8{255,216,255,192,0,11,8,0,1,0,1,1,1,17,0,255,218,0,8,1,1,0,0,63,0,0,255,217}
	text, alloc_err := base64.encode(jpeg[:], allocator = context.temp_allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	picture_reason(t, picture_tag(text), .Picture, 0, "a picture must be what it declares")
}

@(test)
picture_limits :: proc(t: ^testing.T) {
	buffer: [64*1024]u8
	image := picture_tag(PNG_TWO)
	for through_use in ([2]bool{false, true}) {
		at := copy(buffer[:], ROOT)
		if through_use {
			at += copy(buffer[at:], fmt.tprintf("<defs>%s</defs>", picture_tag(PNG_TWO, `id="r"`)))
		}
		item := `<use href="#r"/>` if through_use else image
		for _ in 0..<(MAX_PICTURES-int(through_use)) {at += copy(buffer[at:], item)}
		copy(buffer[at:], END)
		report, err := inspect(buffer[:at+len(END)])
		testing.expectf(t, err == .None && report.pictures == MAX_PICTURES &&
			report.picture_pixels == MAX_PICTURES*2, "picture count at limit: %v %v", err, report)
		at += copy(buffer[at:], item)
		at += copy(buffer[at:], END)
		report, err = inspect(buffer[:at])
		testing.expectf(t, err == .Too_Large && report.reason == .Pictures, "the number of pictures must be bounded: %v %v", err, report)
	}
	picture_reason(t, picture_tag(PNG_AT_PIXEL_LIMIT), .Picture, 0, "check PNG stream at the pixel limit")
	picture_reason(t, picture_tag(PNG_OVER_PIXEL_LIMIT), .Pictures, 0, "the pixels of all pictures must be bounded")
}

@(test)
picture_forms :: proc(t: ^testing.T) {
	for row in ([?]struct{body: string, reason: Reason, at: int}{
		{fmt.tprintf("<clipPath>%s</clipPath>", picture_tag(PNG_TWO)), .Clip, len("<clipPath>")},
		{fmt.tprintf("<text>%s</text>", picture_tag(PNG_TWO)), .Placement, len("<text>")},
		{`<image href="#p"/>`, .Picture, 0},
		{`<image HREF="`+PNG_DATA+PNG_TWO+`"/>`, .Picture, 0},
		{`<image href="https://example.invalid/p.png"/>`, .Markup, -1},
		{`<image href="file:///picture.png"/>`, .Markup, -1},
		{`<image href="data:image/svg+xml;base64,PHN2Zy8+"/>`, .Markup, -1},
		{`<image href="data:text/html;base64,PHN2Zy8+"/>`, .Markup, -1},
		{`<image href="data:image/png,abc"/>`, .Markup, -1},
		{`<g href="`+PNG_DATA+PNG_TWO+`"/>`, .Markup, -1},
		{fmt.tprintf(`<g image-rendering="pixelated">%s</g>`, picture_tag(PNG_TWO)), .Rendering, 0},
		{fmt.tprintf("%s%s", "<style>image{image-rendering:smooth}</style>", picture_tag(PNG_TWO)), .Rendering, 0},
	}) {picture_reason(t, row.body, row.reason, row.at, "unsupported picture form")}
	for attrs in ([?]string{
		`x="1000001"`, `y="1e999"`, `width="4%"`, `height="4pt"`, `height="-1"`,
		`height="0.0000001"`, `transform="translate(&quot;2&quot;)"`, `style="x:1"`,
		`style="y:1"`, `style="width:1; height:2"`, `style="transform:rotate(0)"`,
	}) {picture_reason(t, picture_tag(PNG_TWO, attrs), .Length, 0, "unsupported picture length")}
	for attrs in ([?]string{`display="none"`, `visibility="hidden"`, `style="display:none"`, `style="display:none !important;display:block"`,
	                         `style="visibility:collapse"`, `preserveAspectRatio="xMidYMid other"`}) {
		picture_reason(t, picture_tag(PNG_TWO, attrs), .Picture, 0, "unsupported picture presentation")
	}
	picture_reason(t, picture_tag("bad", `width="0"`), .Base64, 0, "validate even a zero-sized picture")
}

@(test)
picture_rows_match_lean :: proc(t: ^testing.T) {
	path := os.get_env("SVG_PICTURE_ORACLE", context.temp_allocator)
	if !testing.expect(t, path != "", "missing Lean row file") {return}
	data, err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, err == nil, "cannot read Lean rows") {return}
	defer delete(data)
	rows: map[string]string
	defer delete(rows)
	lines := string(data)
	for line in strings.split_lines_iterator(&lines) {
		key, separator, value := strings.partition(line, " | ")
		_, seen := rows[key]
		if !testing.expect(t, !seen && separator != "" && value != "", "invalid or duplicate Lean row") {continue}
		_, alloc_err := map_insert(&rows, key, value)
		if !testing.expect(t, alloc_err == nil) {return}
	}
	testing.expect_value(t, len(rows), 132)
	for canvas in ([?][2]int{{1,1}, {64,40}, {500,500}, {504,360}}) {
		for tile in ([?][2]int{{1,1}, {2,2}, {7,3}, {72,72}, {1000,1000}}) {
			for e in ([?]int{1, 3, 25000, 25001}) {
				key := fmt.tprintf("ROW charge w=%d h=%d tw=%d th=%d e=%d", canvas.x, canvas.y, tile.x, tile.y, e)
				want, found := rows[key]
				if !testing.expectf(t, found, "missing Lean row %s", key) {continue}
				n, ok := tiles_work(f64(canvas.x), f64(canvas.y), f64(tile.x), f64(tile.y), e)
				got := "work=none" if !ok else fmt.tprintf("work=%d", n)
				testing.expect_value(t, got, want)
			}
		}
	}
	for chars in 0..=12 {
		for pads in 0..=3 {
			key := fmt.tprintf("ROW base64 chars=%d pads=%d", chars, pads)
			want, found := rows[key]
			if !testing.expectf(t, found, "missing Lean row %s", key) {continue}
			text: [12]u8
			for &c in text[:chars] {c = 'A'}
			for &c in text[max(0,chars-pads):chars] {c = '='}
			out: [9]u8
			n, ok := base64_decode(string(text[:chars]), out[:])
			got := "bytes=none" if !ok else fmt.tprintf("bytes=%d", n)
			testing.expect_value(t, got, want)
		}
	}
}

@(test)
picture_damage :: proc(t: ^testing.T) {
	seed: u32 = 0x1bd82b65
	buffer: [4096]u8
	for source in ([?]string{svg_body(picture_tag(PNG_TWO)), svg_body(NESTED_PATTERNS)}) {
		for n in 0..<len(source) {
			testing.expectf(t, check(bytes_of(source[:n])) != .None, "accepted unfinished drawing at %d", n)
		}
		for i in 0..<5000 {
			input := damage(buffer[:], source, &seed, i%4)
			prepared, report, err := prepare(input)
			defer prepared_destroy(&prepared)
			if err != .None {
				testing.expect(t, prepared.bytes == nil && prepared.pictures == nil && prepared.raster == nil)
				continue
			}
			reread := Document{source = string(prepared.bytes)}
			testing.expectf(t, read(&reread, expanded = true) == .None &&
				len(prepared.bytes) <= report.expanded_bytes && reread.elements <= report.expanded_elements &&
				reread.depth <= report.depth, "expanded damaged SVG escaped report %v", report)
		}
	}
}

@(test)
picture_allocation_failures :: proc(t: ^testing.T) {
	source := bytes_of(svg_body(fmt.tprintf("%s%s", NESTED_PATTERNS, picture_tag(PNG_TWO, `id="picture"`))))
	for publish in ([2]bool{false, true}) {
		for fail_at in 0..<64 {
			owner := Failure_Allocator{backing = context.allocator, fail_at = fail_at}
			// lifetime: owner survives the operation and disposal of its result.
			allocator := mem.Allocator{fail_allocation, &owner}
			prepared, _, err := process(source, publish, allocator)
			published := prepared.bytes != nil
			if err != .None {testing.expect(t, !published && prepared.pictures == nil && prepared.raster == nil)}
			prepared_destroy(&prepared)
			prepared_destroy(&prepared)
			testing.expect_value(t, owner.live, 0)
			if owner.calls <= fail_at {
				testing.expect(t, err == .None && published == publish)
				break
			}
			testing.expect_value(t, err, container.Error.Out_Of_Memory)
			testing.expect(t, fail_at < 63, "allocation sweep did not reach success")
		}
	}
}
