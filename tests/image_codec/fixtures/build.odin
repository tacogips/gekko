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

// Hand-written BMP. The top row is red/blue and every other row is blue/red.
// Header 124 with bitfields uses alpha 128. Other files are opaque.
bmp :: proc(depth: u16, height: i32, header: int = 40, bitfields := false, allocator := context.allocator) -> []u8 {
	rows := abs(int(height))
	stride := (2*int(depth) + 31)/32*4
	colors := (1 << uint(depth)) if depth <= 8 else 0
	extra_masks := 12 if bitfields && header == 40 else 0
	offset := 14 + header + extra_masks + 4*colors
	data, alloc_err := make([]u8, offset+stride*rows, allocator)
	if alloc_err != nil {return nil}
	copy(data, "BM")
	put_le(data, 2, u32(len(data)), 4)
	put_le(data, 10, u32(offset), 4)
	put_le(data, 14, u32(header), 4)
	put_le(data, 18, 2, 4)
	put_le(data, 22, u32(height), 4)
	put_le(data, 26, 1, 2)
	put_le(data, 28, u32(depth), 2)
	if bitfields {
		put_le(data, 30, 3, 4)
		switch depth {
		case 16:
			put_le(data, 54, 0xf800, 4)
			put_le(data, 58, 0x07e0, 4)
			put_le(data, 62, 0x001f, 4)
		case 32:
			put_le(data, 54, 0xff0000, 4)
			put_le(data, 58, 0x00ff00, 4)
			put_le(data, 62, 0x0000ff, 4)
			if header == 124 {put_le(data, 66, 0xff000000, 4)}
		}
	}
	if header >= 108 {
		put_le(data, 70, 0x73524742, 4) // LCS_sRGB
	}
	if colors > 0 {
		put_le(data, 14+header, 0x00ff0000, 4)
		put_le(data, 18+header, 0x000000ff, 4)
	}
	for y in 0..<rows {
		row := y if height < 0 else rows-1-y
		at := offset+row*stride
		for x in 0..<2 {
			red := (x == 0) == (y == 0)
			switch depth {
			case 1:
				if !red {data[at] |= 128 >> uint(x)}
			case 4:
				if !red {data[at] |= 16 >> uint(4*x)}
			case 8:
				data[at+x] = 0 if red else 1
			case 16:
				r := u32(0xf800 if bitfields else 0x7c00)
				put_le(data, at+2*x, r if red else 0x1f, 2)
			case 24, 32:
				value := u32(0xff0000 if red else 0xff)
				if depth == 32 {value |= 0x80000000}
				put_le(data, at+int(depth)/8*x, value, int(depth)/8)
			}
		}
	}
	return data
}

put_le :: proc(data: []u8, at: int, value: u32, count: int) {
	for i in 0..<count {data[at+i] = u8(value >> uint(8*i))}
}

put_be :: proc(data: []u8, at: int, value: u32, count: int) {
	for i in 0..<count {data[at+i] = u8(value >> uint(8*(count-1-i)))}
}

// Position of a known field in these fixtures. Callers must check success before editing.
field_at :: proc(data: []u8, field: string) -> int {
	for at in 0..=len(data)-len(field) {
		if string(data[at:at+len(field)]) == field {return at}
	}
	return -1
}

// The AVIF fixtures are immutable; tests make a copy before patching.
more_files :: proc() -> [3]File {
	return {
		{"avif", ([]u8)(AVIF_RED_BLUE)},
		{"avif-alpha", ([]u8)(AVIF_RED_BLUE_ALPHA)},
		{"avif-grid", ([]u8)(AVIF_RED_BLUE_GRID)},
	}
}
