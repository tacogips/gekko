// Hand-written image files for the image_codec tests: PNG with stored deflate and
// explicit CRCs, uncompressed TIFF, a two-frame GIF and an EXIF block. Nothing here
// uses the code under test or any Apple framework.
package image_codec_fixtures

import "core:hash"

PNG_Options :: struct {
	depth:     u8, // 0: 8
	ctype:     u8, // PNG colour type
	interlace: u8,
	gamma:     u32, // nonzero writes gAMA (value times 100000)
	srgb:      bool,
	split:     bool, // two IDAT chunks
}

be32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

chunk :: proc(out: ^[dynamic]u8, kind: string, data: []u8) {
	be32(out, u32(len(data)))
	start := len(out)
	append(out, kind)
	append(out, ..data)
	be32(out, hash.crc32(out[start:]))
}

// A zlib stream of stored blocks.
zlib :: proc(raw: []u8, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	append(&out, 0x78, 0x01)
	at := 0
	for {
		n := min(len(raw) - at, 0xFFFF)
		last := at + n == len(raw)
		append(&out, u8(last ? 1 : 0), u8(n), u8(n >> 8), u8(~n), u8(~n >> 8))
		append(&out, ..raw[at:at + n])
		at += n
		if last {
			break
		}
	}
	be32(&out, hash.adler32(raw))
	return out[:]
}

// Filtered scanlines (filter 0) for a non-interlaced picture of `row` bytes per line.
scanlines :: proc(pixels: []u8, row, height: int, allocator := context.allocator) -> []u8 {
	out := make([]u8, height * (row + 1), allocator)
	for y in 0 ..< height {
		copy(out[y * (row + 1) + 1:], pixels[y * row:][:row])
	}
	return out
}

// A PNG whose IDAT holds exactly `raw`, which the caller may make short on purpose.
png_raw :: proc(w, h: u32, raw: []u8, o: PNG_Options, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	append(&out, "\x89PNG\r\n\x1a\n")
	header := make([dynamic]u8, context.temp_allocator)
	be32(&header, w)
	be32(&header, h)
	append(&header, o.depth == 0 ? 8 : o.depth, o.ctype, 0, 0, o.interlace)
	chunk(&out, "IHDR", header[:])
	if o.gamma != 0 {
		g := make([dynamic]u8, context.temp_allocator)
		be32(&g, o.gamma)
		chunk(&out, "gAMA", g[:])
	}
	if o.srgb {
		intent := [1]u8{0}
		chunk(&out, "sRGB", intent[:])
	}
	z := zlib(raw, context.temp_allocator)
	if o.split {
		chunk(&out, "IDAT", z[:len(z) / 2])
		chunk(&out, "IDAT", z[len(z) / 2:])
	} else {
		chunk(&out, "IDAT", z)
	}
	chunk(&out, "IEND", nil)
	return out[:]
}

// A PNG of tightly packed rows.
png :: proc(w, h: u32, pixels: []u8, o: PNG_Options, allocator := context.allocator) -> []u8 {
	row := len(pixels) / int(h)
	return png_raw(w, h, scanlines(pixels, row, int(h), context.temp_allocator), o, allocator)
}

rgba_png :: proc(w, h: u32, pixels: []u8, allocator := context.allocator) -> []u8 {
	return png(w, h, pixels, {ctype = 6}, allocator)
}

// A repeatable pseudo-random picture, alpha included.
noise :: proc(n: int, allocator := context.allocator) -> []u8 {
	out := make([]u8, n, allocator)
	state := u32(0x9E3779B9)
	for &b in out {
		state ~= state << 13
		state ~= state >> 17
		state ~= state << 5
		b = u8(state >> 11)
	}
	return out
}

le16 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v), u8(v >> 8))
}

le32 :: proc(out: ^[dynamic]u8, v: u32) {
	le16(out, v)
	le16(out, v >> 16)
}

// Little-endian uncompressed RGB TIFF with one strip at the end of the file.
// `orientation` 0 leaves the tag out.
tiff :: proc(w, h: u32, rgb: []u8, orientation: u32, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	entries: u32 = orientation == 0 ? 10 : 11
	bits_at := 8 + 2 + entries * 12 + 4
	data_at := bits_at + 6
	append(&out, "II*\x00")
	le32(&out, 8)
	le16(&out, entries)
	entry :: proc(out: ^[dynamic]u8, tag, kind, count, value: u32) {
		le16(out, tag)
		le16(out, kind)
		le32(out, count)
		if kind == 3 && count == 1 {
			le16(out, value)
			le16(out, 0)
		} else {
			le32(out, value)
		}
	}
	entry(&out, 256, 4, 1, w)
	entry(&out, 257, 4, 1, h)
	entry(&out, 258, 3, 3, bits_at)
	entry(&out, 259, 3, 1, 1)
	entry(&out, 262, 3, 1, 2)
	entry(&out, 273, 4, 1, data_at)
	if orientation != 0 {
		entry(&out, 274, 3, 1, orientation)
	}
	entry(&out, 277, 3, 1, 3)
	entry(&out, 278, 4, 1, h)
	entry(&out, 279, 4, 1, w * h * 3)
	entry(&out, 284, 3, 1, 1)
	le32(&out, 0)
	for _ in 0 ..< 3 {
		le16(&out, 8)
	}
	append(&out, ..rgb)
	return out[:]
}

// 1x1 screen, black and white table, a white frame then a black frame.
two_frame_gif := [?]u8 {
	'G', 'I', 'F', '8', '9', 'a', 1, 0, 1, 0, 0x80, 0, 0,
	0, 0, 0, 0xFF, 0xFF, 0xFF,
	0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0x02, 0x02, 0x4C, 0x01, 0x00,
	0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0x02, 0x02, 0x44, 0x01, 0x00,
	0x3B,
}

// The JPEG with an EXIF orientation block inserted after its start marker.
oriented_jpeg :: proc(jpeg: []u8, orientation: u8, allocator := context.allocator) -> []u8 {
	exif := [?]u8 {
		0xFF, 0xE1, 0x00, 0x22, 'E', 'x', 'i', 'f', 0, 0,
		'M', 'M', 0, 0x2A, 0, 0, 0, 8,
		0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, 0, 0, 0, 0,
	}
	out := make([dynamic]u8, allocator)
	append(&out, ..jpeg[:2])
	append(&out, ..exif[:])
	append(&out, ..jpeg[2:])
	return out[:]
}

File :: struct {
	name: string,
	data: []u8,
}

// One small well-formed file of each type, plus variants. Allocated in `allocator`.
all_files :: proc(allocator := context.allocator) -> []File {
	out := make([dynamic]File, allocator)
	pixels := noise(8 * 6 * 4, context.temp_allocator)
	rgb := noise(8 * 6 * 3, context.temp_allocator)
	append(&out, File{"png", rgba_png(8, 6, pixels, allocator)})
	append(&out, File{"png-split", png(8, 6, pixels, {ctype = 6, split = true}, allocator)})
	append(&out, File{"tiff", tiff(8, 6, rgb, 6, allocator)})
	gif := make([]u8, len(two_frame_gif), allocator)
	copy(gif, two_frame_gif[:])
	append(&out, File{"gif", gif})
	for f in ([?]File{{"jpeg", two_jpg[:]}, {"webp", still_webp[:]}, {"webp-anim", anim_webp[:]}}) {
		data := make([]u8, len(f.data), allocator)
		copy(data, f.data)
		append(&out, File{f.name, data})
	}
	append(&out, File{"jpeg-exif", oriented_jpeg(two_jpg[:], 6, allocator)})
	return out[:]
}
