#+test
package gekko_image_container

import "core:testing"
import fx "../../tests/image_codec/fixtures"

@(private = "file")
formats_of :: proc(name: string) -> Format {
	switch name {
	case "png", "png-split":
		return .PNG
	case "jpeg", "jpeg-exif":
		return .JPEG
	case "webp", "webp-anim":
		return .WebP
	case "gif":
		return .GIF
	case "tiff":
		return .TIFF
	}
	return .Unknown
}

@(test)
scan_every_prefix :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	files := fx.all_files()
	testing.expect_value(t, len(files), 8)
	for f in files {
		whole, err := scan(f.data)
		testing.expectf(t, err == .None && whole.end == len(f.data) && whole.format == formats_of(f.name), "%s: %v %v", f.name, whole, err)
		bad := 0
		for n in 0 ..< len(f.data) {
			// An exact-length allocation: a read past the prefix would trap.
			prefix := make([]u8, n)
			copy(prefix, f.data[:n])
			if _, e := scan(prefix); e != .Truncated {
				bad += 1
				if bad == 1 {
					testing.expectf(t, false, "%s: prefix %d of %d: %v", f.name, n, len(f.data), e)
				}
			}
		}
		testing.expectf(t, bad == 0, "%s: %d prefixes not Truncated", f.name, bad)
	}
}

@(private = "file")
size_of_fixture :: proc(name: string) -> [2]u32 {
	switch formats_of(name) {
	case .PNG, .TIFF:
		return {8, 6}
	case .GIF:
		return {1, 1}
	case .JPEG:
		return {16, 8}
	case .WebP:
		return {5, 3}
	case .Unknown:
	}
	return {}
}

@(test)
scan_sizes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for f in fx.all_files() {
		s, err := scan(f.data)
		testing.expect_value(t, err, Error.None)
		testing.expectf(t, [2]u32{s.width, s.height} == size_of_fixture(f.name), "%s: %dx%d", f.name, s.width, s.height)
	}
}

@(private = "file")
expect_scan :: proc(t: ^testing.T, name: string, data: []u8, want: Error, loc := #caller_location) {
	_, err := scan(data)
	testing.expectf(t, err == want, "%s: got %v want %v", name, err, want, loc = loc)
}

// Rewrites every chunk CRC of a PNG after an edit.
@(private = "file")
edit_png :: proc(kind: string, replacement: string) -> []u8 {
	pixels := fx.noise(2 * 2 * 4)
	src := fx.rgba_png(2, 2, pixels)
	out := make([dynamic]u8)
	append(&out, ..src[:8])
	for pos := 8; pos < len(src); {
		n := int(src[pos]) << 24 | int(src[pos + 1]) << 16 | int(src[pos + 2]) << 8 | int(src[pos + 3])
		name := string(src[pos + 4:pos + 8])
		body := src[pos + 8:pos + 8 + n]
		if name == kind {
			switch replacement {
			case "drop":
			case "twice":
				fx.chunk(&out, name, body)
				fx.chunk(&out, name, body)
			}
		} else {
			fx.chunk(&out, name, body)
		}
		pos += 12 + n
	}
	return out[:]
}

@(test)
scan_malformed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	pixels := fx.noise(2 * 2 * 4)

	bad_crc := fx.rgba_png(2, 2, pixels)
	bad_crc[len(bad_crc) - 1] ~= 1
	expect_scan(t, "bad crc", bad_crc, .Malformed)
	expect_scan(t, "second IHDR", edit_png("IHDR", "twice"), .Malformed)
	expect_scan(t, "no IDAT", edit_png("IDAT", "drop"), .Malformed)
	expect_scan(t, "zero axis", fx.png_raw(0, 2, pixels, {ctype = 6}), .Malformed)

	// A JPEG with its frame header repeated.
	jpeg := fx.two_jpg[:]
	for i in 2 ..< len(jpeg) - 4 {
		if jpeg[i] == 0xFF && jpeg[i + 1] == 0xC0 {
			n := 2 + int(jpeg[i + 2]) << 8 + int(jpeg[i + 3])
			two := make([dynamic]u8)
			append(&two, ..jpeg[:i + n])
			append(&two, ..jpeg[i:])
			expect_scan(t, "two frame headers", two[:], .Malformed)
			break
		}
	}

	webp := make([]u8, len(fx.still_webp))
	copy(webp, fx.still_webp[:])
	webp[16] += 100 // the first chunk size now reaches past the RIFF size
	expect_scan(t, "webp chunk past riff", webp, .Malformed)

	tiff := fx.tiff(2, 2, fx.noise(12), 0)
	// The StripByteCounts entry (tag 279): make its count 2.
	for i := 10; i + 12 <= len(tiff); i += 12 {
		if tiff[i] == 0x17 && tiff[i + 1] == 0x01 {
			tiff[i + 4] = 2
		}
	}
	expect_scan(t, "tiff count mismatch", tiff, .Malformed)

	expect_scan(t, "text", transmute([]u8)string("plain text, not a picture"), .Unsupported)
	expect_scan(t, "pdf", transmute([]u8)string("%PDF-1.7\n%%EOF\n"), .Unsupported)
	expect_scan(t, "bigtiff", transmute([]u8)string("II+\x00\x08\x00\x00\x00"), .Unsupported)
	expect_scan(t, "empty", nil, .Truncated)
}

// Damaged input must return, never trap: the scan reads an allocation of exactly the
// file's length with bounds checks on.
@(test)
scan_never_reads_outside :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	calls := 0
	for f in fx.all_files() {
		for i in 0 ..< min(64, len(f.data)) {
			damaged := make([]u8, len(f.data))
			copy(damaged, f.data)
			damaged[i] = ~damaged[i]
			_, _ = scan(damaged)
			calls += 1
		}
	}
	testing.expect(t, calls > 400)
}

@(test)
png_raw_sizes :: proc(t: ^testing.T) {
	testing.expect_value(t, png_raw_size(8, 8, 8, 6, 0), 8 * 33)
	// Adam7 of 8x8 RGBA: passes 1x1, 1x1, 2x1, 2x2, 4x2, 4x4, 8x4.
	testing.expect_value(t, png_raw_size(8, 8, 8, 6, 1), 5 + 5 + 9 + 2 * 9 + 2 * 17 + 4 * 17 + 4 * 33)
	testing.expect_value(t, png_raw_size(5, 1, 1, 0, 0), 2)
	testing.expect_value(t, png_raw_size(1, 1, 4, 2, 0), 0)
	testing.expect_value(t, png_raw_size(1, 1, 16, 3, 0), 0)
	testing.expect_value(t, png_raw_size(0, 1, 8, 6, 0), 0)
}

@(test)
limits_resolved :: proc(t: ^testing.T) {
	l, err := limits_resolve({})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, l, Limits{MAX_ENCODED, MAX_AXIS, MAX_PIXELS, MAX_OUTPUT})
	for bad in ([?]Limits{{encoded = -1}, {output = -1}, {encoded = MAX_ENCODED + 1}, {axis = MAX_AXIS + 1}, {pixels = MAX_PIXELS + 1}, {output = MAX_OUTPUT + 1}}) {
		_, e := limits_resolve(bad)
		testing.expect_value(t, e, Error.Invalid_Argument)
	}
}
