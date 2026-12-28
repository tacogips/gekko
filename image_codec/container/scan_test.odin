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
	case .BMP, .AVIF, .Unknown:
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

// Bounded output over a caller's buffer. A write that does not fit clears ok and writes
// nothing, and a builder that is not ok returns no bytes to scan.
@(private = "file")
Writer :: struct {
	buf: []u8, // lifetime: the caller's buffer, which outlives the returned bytes
	len: int,
	ok:  bool,
}

@(private = "file")
put :: proc(w: ^Writer, bytes: ..u8) {
	if !w.ok || len(bytes) > len(w.buf) - w.len {
		w.ok = false
		return
	}
	w.len += copy(w.buf[w.len:], bytes)
}

@(private = "file")
put_string :: proc(w: ^Writer, s: string) {
	put(w, ..transmute([]u8)s)
}

@(private = "file")
written :: proc(w: Writer) -> ([]u8, bool) {
	if !w.ok {
		return nil, false
	}
	return w.buf[:w.len], true
}

// A RIFF/WEBP file holding a VP8X canvas of 5x3 and one ANMF chunk with `frame` as payload.
@(private = "file")
animated_webp :: proc(buf: []u8, frame: []u8) -> ([]u8, bool) {
	w := Writer{buf, 0, true}
	le :: proc(w: ^Writer, v: u32) {
		put(w, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
	}
	put_string(&w, "RIFF")
	le(&w, 0)
	put_string(&w, "WEBPVP8X")
	le(&w, 10)
	put(&w, 0x02, 0, 0, 0, 4, 0, 0, 2, 0, 0)
	put_string(&w, "ANMF")
	le(&w, u32(len(frame)))
	put(&w, ..frame)
	if len(frame) & 1 != 0 {
		put(&w, 0)
	}
	if !w.ok {
		return nil, false
	}
	n := u32(w.len - 8)
	buf[4], buf[5], buf[6], buf[7] = u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24)
	return written(w)
}

// A frame header (16 zero bytes) followed by the given bytes.
@(private = "file")
frame_of :: proc(buf: []u8, chunks: string) -> ([]u8, bool) {
	w := Writer{buf, 0, true}
	header: [16]u8
	put(&w, ..header[:])
	put_string(&w, chunks)
	return written(w)
}

// Scans a fixture only when it was built whole.
@(private = "file")
expect_built :: proc(t: ^testing.T, name: string, data: []u8, built: bool, want: Error, loc := #caller_location) {
	if testing.expectf(t, built, "%s: the fixture did not fit its storage", name, loc = loc) {
		expect_scan(t, name, data, want, loc = loc)
	}
}

@(private = "file")
expect_frame :: proc(t: ^testing.T, name: string, chunks: string, want: Error, loc := #caller_location) {
	frame_buf: [64]u8
	out: [128]u8
	frame, ok := frame_of(frame_buf[:], chunks)
	data: []u8
	if ok {
		data, ok = animated_webp(out[:], frame)
	}
	expect_built(t, name, data, ok, want, loc = loc)
}

@(test)
scan_webp_frames_need_an_image :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	out: [128]u8
	empty, built := animated_webp(out[:], nil)
	testing.expect_value(t, len(empty), 38)
	expect_built(t, "empty frame", empty, built, .Malformed)
	short_frame: [15]u8
	short, short_built := animated_webp(out[:], short_frame[:])
	expect_built(t, "short frame header", short, short_built, .Malformed)
	expect_frame(t, "frame header alone", "", .Malformed)
	expect_frame(t, "no image chunk", "ALPH\x02\x00\x00\x00ab", .Malformed)
	expect_frame(t, "partial chunk header", "VP8L", .Malformed)
	expect_frame(t, "inner length past frame", "VP8L\x09\x00\x00\x00\x2f\x00\x00\x00\x00", .Malformed)
	expect_frame(t, "inner padding missing", "VP8L\x05\x00\x00\x00\x2f\x00\x00\x00\x00", .Malformed)
	expect_frame(t, "huge inner length", "VP8L\xff\xff\xff\xff\x2f\x00\x00\x00\x00", .Malformed)
	expect_frame(t, "short image", "VP8L\x04\x00\x00\x00\x2f\x00\x00\x00", .Malformed)
	expect_frame(t, "bad signature", "VP8L\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00", .Malformed)
	frame_buf: [64]u8
	frame, frame_built := frame_of(frame_buf[:], "ALPH\x01\x00\x00\x00a\x00VP8L\x05\x00\x00\x00\x2f\x00\x00\x00\x00\x00")
	good, good_built := animated_webp(out[:], frame)
	if !testing.expect(t, frame_built && good_built, "good frame: the fixture did not fit its storage") {
		return
	}
	s, e := scan(good)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, [2]u32{s.width, s.height}, [2]u32{5, 3})

	// A lossy frame on the 5x3 canvas; bytes 68 and 70 are the low bytes of the VP8 axes.
	lossy := [72]u8{
		0 = 'R', 1 = 'I', 2 = 'F', 3 = 'F', 4 = 64, 8 = 'W', 9 = 'E', 10 = 'B', 11 = 'P',
		12 = 'V', 13 = 'P', 14 = '8', 15 = 'X', 16 = 10, 20 = 2, 24 = 4, 27 = 2,
		30 = 'A', 31 = 'N', 32 = 'M', 33 = 'F', 34 = 34,
		54 = 'V', 55 = 'P', 56 = '8', 57 = ' ', 58 = 10, 62 = 0x10, 65 = 0x9D, 66 = 1, 67 = 0x2A, 68 = 1, 70 = 1,
	}
	s, e = scan(lossy[:])
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, s.format, Format.WebP)
	testing.expect_value(t, [2]u32{s.width, s.height}, [2]u32{5, 3})
	testing.expect_value(t, s.end, 72)
	for dims in ([3][2]u8{{0, 1}, {1, 0}, {0, 0}}) {
		lossy[68], lossy[70] = dims[0], dims[1]
		expect_scan(t, "zero VP8 axis", lossy[:], .Malformed)
	}
}

// A still lossy image under a VP8X canvas: bytes 44 and 46 are the low bytes of the VP8 axes,
// 45 and 47 the high bytes (the top two bits of each are the scale).
@(test)
scan_webp_still_lossy_axes :: proc(t: ^testing.T) {
	still := [48]u8{
		0 = 'R', 1 = 'I', 2 = 'F', 3 = 'F', 4 = 40, 8 = 'W', 9 = 'E', 10 = 'B', 11 = 'P',
		12 = 'V', 13 = 'P', 14 = '8', 15 = 'X', 16 = 10, 24 = 4, 27 = 2,
		30 = 'V', 31 = 'P', 32 = '8', 33 = ' ', 34 = 10, 41 = 0x9D, 42 = 1, 43 = 0x2A,
	}
	for dims in ([5][2]u16{{0, 3}, {5, 0}, {0, 0}, {0x4000, 3}, {5, 0x8000}}) {
		still[44], still[45] = u8(dims[0]), u8(dims[0] >> 8)
		still[46], still[47] = u8(dims[1]), u8(dims[1] >> 8)
		_, e := scan(still[:])
		testing.expectf(t, e == .Malformed, "still VP8 %dx%d: %v", dims[0], dims[1], e)
	}
	still[44], still[45], still[46], still[47] = 5, 0, 3, 0
	s, e := scan(still[:])
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, s.format, Format.WebP)
	testing.expect_value(t, [2]u32{s.width, s.height}, [2]u32{5, 3})
	testing.expect_value(t, s.end, 48)
}

@(private = "file")
Tag_Entry :: struct {
	tag, kind: u16,
	count:     u32,
	value:     u32, // the inline field, or the offset of the array
}

// The entry list over caller storage: an entry that does not fit clears ok.
@(private = "file")
Tag_List :: struct {
	items: []Tag_Entry, // lifetime: the caller's array
	count: int,
	ok:    bool,
}

@(private = "file")
add_tag :: proc(list: ^Tag_List, e: Tag_Entry) {
	if !list.ok || list.count >= len(list.items) {
		list.ok = false
		return
	}
	list.items[list.count] = e
	list.count += 1
}

@(private = "file")
tags_tiff :: proc(buf: []u8, big: bool, entries: []Tag_Entry) -> ([]u8, bool) {
	w := Writer{buf, 0, true}
	put16 :: proc(w: ^Writer, big: bool, v: u16) {
		if big {put(w, u8(v >> 8), u8(v))} else {put(w, u8(v), u8(v >> 8))}
	}
	put32 :: proc(w: ^Writer, big: bool, v: u32) {
		if big {
			put(w, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
		} else {
			put(w, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
		}
	}
	put_string(&w, big ? "MM" : "II")
	put16(&w, big, 42)
	put32(&w, big, 8)
	put16(&w, big, u16(len(entries)))
	for e in entries {
		put16(&w, big, e.tag)
		put16(&w, big, e.kind)
		put32(&w, big, e.count)
		if e.kind == 3 && e.count <= 2 {
			// Inline shorts fill the field from its start in the file's byte order.
			put16(&w, big, u16(e.value))
			put16(&w, big, u16(e.value))
		} else {
			put32(&w, big, e.value)
		}
	}
	put32(&w, big, 0)
	return written(w)
}

// The geometry and the `good` pair, then whichever of the `other` pair is given.
@(private = "file")
pair_tiff :: proc(buf: []u8, storage: []Tag_Entry, big: bool, good, other: [2]u16, offset, size: Maybe(Tag_Entry)) -> ([]u8, bool) {
	list := Tag_List{storage, 0, true}
	add_tag(&list, {256, 4, 1, 2})
	add_tag(&list, {257, 4, 1, 2})
	add_tag(&list, {good[0], 4, 1, 0})
	add_tag(&list, {good[1], 4, 1, 8})
	if e, ok := offset.?; ok {
		e.tag = other[0]
		add_tag(&list, e)
	}
	if e, ok := size.?; ok {
		e.tag = other[1]
		add_tag(&list, e)
	}
	if !list.ok {
		return nil, false
	}
	return tags_tiff(buf, big, list.items[:list.count])
}

// The scan verdict is only meaningful when the directory holds every declared entry: a
// silently dropped pair would still scan cleanly.
@(private = "file")
expect_pair :: proc(t: ^testing.T, name: string, big: bool, good, other: [2]u16, offset, size: Maybe(Tag_Entry), want: Error, loc := #caller_location) {
	out: [128]u8
	storage: [6]Tag_Entry
	data, built := pair_tiff(out[:], storage[:], big, good, other, offset, size)
	if !testing.expectf(t, built, "%s: the fixture did not fit its storage", name, loc = loc) {
		return
	}
	entries := 4
	if _, ok := offset.?; ok {
		entries += 1
	}
	if _, ok := size.?; ok {
		entries += 1
	}
	count := int(data[8]) << 8 | int(data[9]) if big else int(data[9]) << 8 | int(data[8])
	if !testing.expectf(t, count == entries && len(data) == 14 + 12 * entries, "%s: %d directory entries in %d bytes, want %d", name, count, len(data), entries, loc = loc) {
		return
	}
	expect_scan(t, name, data, want, loc = loc)
}

@(test)
scan_fixture_builders_refuse_exhausted_storage :: proc(t: ^testing.T) {
	frame_buf: [20]u8
	out: [128]u8
	for n in 0 ..< len(frame_buf) {
		data, built := frame_of(frame_buf[:n], "VP8L")
		testing.expectf(t, !built && data == nil, "frame in %d bytes: %d bytes built", n, len(data))
	}
	frame, frame_built := frame_of(frame_buf[:], "VP8L")
	testing.expect(t, frame_built && len(frame) == 20)
	// 38 bytes of headers and the 20-byte frame.
	for n in 0 ..< 58 {
		data, built := animated_webp(out[:n], frame)
		testing.expectf(t, !built && data == nil, "webp in %d bytes: %d bytes built", n, len(data))
	}
	webp, webp_built := animated_webp(out[:58], frame)
	testing.expect(t, webp_built && len(webp) == 58)

	storage: [6]Tag_Entry
	pair := Tag_Entry{0, 4, 1, 0}
	good, other := [2]u16{273, 279}, [2]u16{324, 325}
	for n in 0 ..< len(storage) {
		data, built := pair_tiff(out[:], storage[:n], false, good, other, pair, pair)
		testing.expectf(t, !built && data == nil, "tiff with %d entry slots: %d bytes built", n, len(data))
	}
	for n in 0 ..< 86 {
		data, built := pair_tiff(out[:n], storage[:], false, good, other, pair, pair)
		testing.expectf(t, !built && data == nil, "tiff in %d bytes: %d bytes built", n, len(data))
	}
	tiff, tiff_built := pair_tiff(out[:86], storage[:], false, good, other, pair, pair)
	testing.expect(t, tiff_built && len(tiff) == 86)
}

@(test)
scan_tiff_checks_every_declared_pair :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for big in ([]bool{false, true}) {
		for reversed in ([]bool{false, true}) {
			// The good family and the family under test; `reversed` swaps strips and tiles.
			good := [2]u16{273, 279}
			other := [2]u16{324, 325}
			if reversed {good, other = other, good}
			long :: proc(v: u32) -> Tag_Entry {return {0, 4, 1, v}}
			expect_pair(t, "one family", big, good, other, nil, nil, .None)
			expect_pair(t, "two good families", big, good, other, long(0), long(8), .None)
			expect_pair(t, "extent outside", big, good, other, long(1 << 20), long(8), .Truncated)
			expect_pair(t, "size outside", big, good, other, long(0), long(1 << 20), .Truncated)
			expect_pair(t, "offsets alone", big, good, other, long(0), nil, .Malformed)
			expect_pair(t, "sizes alone", big, good, other, nil, long(8), .Malformed)
			expect_pair(t, "counts differ", big, good, other, long(0), Tag_Entry{0, 3, 2, 4}, .Malformed)
		}
	}
}
