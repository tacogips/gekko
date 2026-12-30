package gekko_image_container

// Structural scan of the encoded bytes before any codec sees them. Every read is a
// checked slice access guarded by range_ok, so missing bytes are reported as
// Truncated rather than trapping. Never allocates.

import "core:hash"

Scan :: struct {
	format: Format,
	width:  u32, // stored
	height: u32,
	end:    int, // first byte after the container; end < len(b) means trailing bytes
	coded:  u64, // aggregate AV1 coded pixels
}

@(private)
have :: proc "contextless" (b: []u8, at, n: int) -> bool {
	return at >= 0 && n >= 0 && range_ok(u64(len(b)), u64(at), u64(n))
}

@(private)
be16 :: proc "contextless" (b: []u8, at: int) -> u32 {
	return u32(b[at]) << 8 | u32(b[at + 1])
}

@(private)
be32 :: proc "contextless" (b: []u8, at: int) -> u32 {
	return be16(b, at) << 16 | be16(b, at + 2)
}

@(private)
le16 :: proc "contextless" (b: []u8, at: int) -> u32 {
	return u32(b[at + 1]) << 8 | u32(b[at])
}

@(private)
le32 :: proc "contextless" (b: []u8, at: int) -> u32 {
	return le16(b, at + 2) << 16 | le16(b, at)
}

@(private)
PNG_SIGNATURE :: "\x89PNG\r\n\x1a\n"

@(private)
Match :: enum u8 {
	No,
	Partial, // the input ends inside the signature
	Full,
}

@(private)
match_at :: proc "contextless" (b: []u8, at: int, want: string) -> Match {
	for i in 0 ..< len(want) {
		if at + i >= len(b) {
			return .Partial
		}
		if b[at + i] != want[i] {
			return .No
		}
	}
	return .Full
}

scan :: proc "contextless" (b: []u8) -> (Scan, Error) {
	partial := false
	// PNG, JPEG, GIF and the two TIFF byte orders.
	signatures := [?]string{PNG_SIGNATURE, "\xff\xd8\xff", "GIF87a", "GIF89a", "II*\x00", "MM\x00*", "II+\x00", "MM\x00+"}
	for sig, i in signatures {
		switch match_at(b, 0, sig) {
		case .Full:
			switch i {
			case 0:
				return scan_png(b)
			case 1:
				return scan_jpeg(b)
			case 2, 3:
				return scan_gif(b)
			case 4, 5:
				return scan_tiff(b)
			case:
				return {}, .Unsupported // BigTIFF
			}
		case .Partial:
			partial = true
		case .No:
		}
	}
	// RIFF....WEBP: the size field is free.
	switch match_at(b, 0, "RIFF") {
	case .Full:
		if len(b) < 8 {
			return {}, .Truncated
		}
		switch match_at(b, 8, "WEBP") {
		case .Full:
			return scan_webp(b)
		case .Partial:
			return {}, .Truncated
		case .No:
		}
	case .Partial:
		partial = true
	case .No:
	}
	switch match_at(b, 0, "BM") {
	case .Full: return scan_bmp(b)
	case .Partial: partial = true
	case .No:
	}
	// The size precedes the ftyp signature. Preserve the other signatures' priority.
	if len(b) < 4 {
		partial = partial || (len(b) > 0 && b[0] == 0)
	} else {
		switch match_at(b, 4, "ftyp") {
		case .Full: return scan_avif(b)
		case .Partial: partial = partial || b[0] == 0 || len(b) > 4
		case .No:
		}
	}
	return {}, .Truncated if partial else .Unsupported
}

@(private)
scan_png :: proc "contextless" (b: []u8) -> (Scan, Error) {
	s := Scan{format = .PNG}
	pos := len(PNG_SIGNATURE)
	first := true
	idat := false
	for {
		if !have(b, pos, 8) {
			return {}, .Truncated
		}
		n := be32(b, pos)
		if n > 0x7FFF_FFFF {
			return {}, .Malformed
		}
		kind := string(b[pos + 4:pos + 8])
		if first && (kind != "IHDR" || n != 13) {
			return {}, .Malformed
		}
		if !have(b, pos + 8, int(n) + 4) {
			return {}, .Truncated
		}
		body := pos + 4
		if hash.crc32(b[body:pos + 8 + int(n)]) != be32(b, pos + 8 + int(n)) {
			return {}, .Malformed
		}
		switch {
		case first:
			s.width = be32(b, pos + 8)
			s.height = be32(b, pos + 12)
			if s.width == 0 || s.height == 0 {
				return {}, .Malformed
			}
			first = false
		case kind == "IHDR":
			return {}, .Malformed
		case kind == "IDAT":
			idat = true
		case kind == "IEND":
			if n != 0 || !idat {
				return {}, .Malformed
			}
			s.end = pos + 12
			return s, .None
		}
		pos += 12 + int(n)
	}
}

@(private)
scan_jpeg :: proc "contextless" (b: []u8) -> (Scan, Error) {
	s := Scan{format = .JPEG}
	pos := 2
	sof, sos := false, false
	for {
		if !have(b, pos, 1) {
			return {}, .Truncated
		}
		if b[pos] != 0xFF {
			return {}, .Malformed
		}
		for have(b, pos, 1) && b[pos] == 0xFF {
			pos += 1
		}
		if !have(b, pos, 1) {
			return {}, .Truncated
		}
		marker := b[pos]
		pos += 1
		switch {
		case marker == 0xD9:
			if !sof || !sos {
				return {}, .Malformed
			}
			s.end = pos
			return s, .None
		case marker == 0x00 || marker == 0xD8:
			return {}, .Malformed
		case marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7):
			continue
		}
		if !have(b, pos, 2) {
			return {}, .Truncated
		}
		l := int(be16(b, pos))
		if l < 2 {
			return {}, .Malformed
		}
		if !have(b, pos, l) {
			return {}, .Truncated
		}
		seg := b[pos + 2:pos + l]
		pos += l
		switch {
		case marker == 0xC4 || marker == 0xC8 || marker == 0xCC:
		// DHT, JPG and DAC are not frame headers.
		case marker >= 0xC0 && marker <= 0xCF:
			if sof || len(seg) < 6 || seg[0] == 0 {
				return {}, .Malformed
			}
			s.height, s.width = be16(seg, 1), be16(seg, 3)
			if s.height == 0 {
				return {}, .Unsupported // DNL
			}
			if s.width == 0 {
				return {}, .Malformed
			}
			sof = true
		case marker == 0xDA:
			if !sof {
				return {}, .Malformed
			}
			sos = true
			// Skip entropy data by byte stuffing to the next structural marker.
			for {
				if !have(b, pos, 1) {
					return {}, .Truncated
				}
				if b[pos] != 0xFF {
					pos += 1
					continue
				}
				if !have(b, pos, 2) {
					return {}, .Truncated
				}
				next := b[pos + 1]
				if next == 0x00 || (next >= 0xD0 && next <= 0xD7) {
					pos += 2
				} else if next == 0xFF {
					pos += 1
				} else {
					break
				}
			}
		}
	}
}

@(private)
vp8l_size :: proc "contextless" (data: []u8) -> (w, h: u32, ok: bool) {
	if len(data) < 5 || data[0] != 0x2F {
		return
	}
	bits := le32(data, 1)
	return (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1, true
}

@(private)
vp8_size :: proc "contextless" (data: []u8) -> (w, h: u32, ok: bool) {
	if len(data) < 10 || data[3] != 0x9D || data[4] != 0x01 || data[5] != 0x2A {
		return
	}
	return le16(data, 6) & 0x3FFF, le16(data, 8) & 0x3FFF, true
}

// An animation frame: a 16-byte header, then padded chunks within the frame that hold
// exactly one VP8 or VP8L image.
@(private)
webp_frame_valid :: proc "contextless" (frame: []u8) -> bool {
	images := 0
	pos := 16
	if len(frame) < pos {
		return false
	}
	for pos < len(frame) {
		if !have(frame, pos, 8) {
			return false
		}
		kind := string(frame[pos:pos + 4])
		n := u64(le32(frame, pos + 4))
		padded := n + (n & 1)
		if !range_ok(u64(len(frame)), u64(pos + 8), padded) {
			return false
		}
		data := frame[pos + 8:pos + 8 + int(n)]
		switch kind {
		case "VP8L":
			if _, _, ok := vp8l_size(data); !ok {
				return false
			}
			images += 1
		case "VP8 ":
			if w, h, ok := vp8_size(data); !ok || w == 0 || h == 0 {
				return false
			}
			images += 1
		}
		pos += 8 + int(padded)
	}
	return images == 1
}

@(private)
scan_webp :: proc "contextless" (b: []u8) -> (Scan, Error) {
	s := Scan{format = .WebP}
	total := u64(le32(b, 4)) + 8
	if total < 12 {
		return {}, .Malformed
	}
	if total > u64(len(b)) {
		return {}, .Truncated
	}
	c := b[:int(total)]
	pos := 12
	vp8x, lossy, lossless, image := false, false, false, false
	xw, xh, iw, ih: u32
	for pos < len(c) {
		if !have(c, pos, 8) {
			return {}, .Malformed
		}
		kind := string(c[pos:pos + 4])
		n := u64(le32(c, pos + 4))
		padded := n + (n & 1)
		if !range_ok(u64(len(c)), u64(pos + 8), padded) {
			return {}, .Malformed
		}
		data := c[pos + 8:pos + 8 + int(n)]
		switch kind {
		case "VP8X":
			if len(data) < 10 || vp8x {
				return {}, .Malformed
			}
			xw = (u32(data[4]) | u32(data[5]) << 8 | u32(data[6]) << 16) + 1
			xh = (u32(data[7]) | u32(data[8]) << 8 | u32(data[9]) << 16) + 1
			vp8x = true
		case "VP8L":
			w, h, ok := vp8l_size(data)
			if !ok || lossless || lossy {
				return {}, .Malformed
			}
			iw, ih = w, h
			lossless, image = true, true
		case "VP8 ":
			w, h, ok := vp8_size(data)
			// A VP8X canvas replaces these axes below, so refuse a zero axis here.
			if !ok || w == 0 || h == 0 || lossless || lossy {
				return {}, .Malformed
			}
			iw, ih = w, h
			lossy, image = true, true
		case "ANMF":
			if !webp_frame_valid(data) {
				return {}, .Malformed
			}
			image = true
		}
		pos += 8 + int(padded)
	}
	if !image {
		return {}, .Malformed
	}
	if vp8x {
		s.width, s.height = xw, xh
	} else {
		if !lossy && !lossless {
			return {}, .Malformed
		}
		s.width, s.height = iw, ih
	}
	if s.width == 0 || s.height == 0 {
		return {}, .Malformed
	}
	s.end = int(total)
	return s, .None
}

// Skips GIF sub-blocks up to and including the zero terminator.
@(private)
gif_blocks :: proc "contextless" (b: []u8, at: int) -> (int, Error) {
	pos := at
	for {
		if !have(b, pos, 1) {
			return 0, .Truncated
		}
		n := int(b[pos])
		pos += 1
		if n == 0 {
			return pos, .None
		}
		if !have(b, pos, n) {
			return 0, .Truncated
		}
		pos += n
	}
}

@(private)
gif_table :: proc "contextless" (packed: u8) -> int {
	return 3 << (uint(packed & 7) + 1) if packed & 0x80 != 0 else 0
}

@(private)
scan_gif :: proc "contextless" (b: []u8) -> (Scan, Error) {
	s := Scan{format = .GIF}
	if !have(b, 6, 7) {
		return {}, .Truncated
	}
	s.width, s.height = le16(b, 6), le16(b, 8)
	if s.width == 0 || s.height == 0 {
		return {}, .Malformed
	}
	pos := 13
	table := gif_table(b[10])
	if !have(b, pos, table) {
		return {}, .Truncated
	}
	pos += table
	images := 0
	for {
		if !have(b, pos, 1) {
			return {}, .Truncated
		}
		block := b[pos]
		pos += 1
		err: Error
		switch block {
		case 0x3B:
			if images == 0 {
				return {}, .Malformed
			}
			s.end = pos
			return s, .None
		case 0x21:
			if !have(b, pos, 1) {
				return {}, .Truncated
			}
			pos, err = gif_blocks(b, pos + 1)
		case 0x2C:
			if !have(b, pos, 9) {
				return {}, .Truncated
			}
			local := gif_table(b[pos + 8])
			pos += 9
			// Local colour table, then the LZW minimum code size byte.
			if !have(b, pos, local + 1) {
				return {}, .Truncated
			}
			pos, err = gif_blocks(b, pos + local + 1)
			images += 1
		case:
			return {}, .Malformed
		}
		if err != .None {
			return {}, err
		}
	}
}

@(private)
Tiff :: struct {
	b:      []u8,
	little: bool,
}

@(private)
t16 :: proc "contextless" (t: Tiff, at: int) -> u32 {
	return le16(t.b, at) if t.little else be16(t.b, at)
}

@(private)
t32 :: proc "contextless" (t: Tiff, at: int) -> u32 {
	return le32(t.b, at) if t.little else be32(t.b, at)
}

// One directory entry's array of SHORT or LONG values.
@(private)
Tiff_Array :: struct {
	kind:  u32,
	count: u32,
	at:    int, // offset of the first value
	seen:  bool,
}

@(private)
tiff_array :: proc "contextless" (t: Tiff, entry: int) -> (a: Tiff_Array, err: Error) {
	a.kind = t16(t, entry + 2)
	a.count = t32(t, entry + 4)
	a.seen = true
	if a.kind != 3 && a.kind != 4 || a.count == 0 {
		return {}, .Malformed
	}
	size := u64(2 if a.kind == 3 else 4) * u64(a.count)
	a.at = entry + 8
	if size > 4 {
		offset := u64(t32(t, entry + 8))
		if !range_ok(u64(len(t.b)), offset, size) {
			return {}, .Truncated
		}
		a.at = int(offset)
	}
	return a, .None
}

@(private)
tiff_value :: proc "contextless" (t: Tiff, a: Tiff_Array, i: u32) -> u32 {
	if a.kind == 3 {
		return t16(t, a.at + 2 * int(i))
	}
	return t32(t, a.at + 4 * int(i))
}

@(private)
scan_tiff :: proc "contextless" (b: []u8) -> (Scan, Error) {
	s := Scan{format = .TIFF}
	if !have(b, 0, 8) {
		return {}, .Truncated
	}
	t := Tiff{b, b[0] == 'I'}
	ifd := u64(t32(t, 4))
	if ifd < 8 {
		return {}, .Malformed
	}
	if !range_ok(u64(len(b)), ifd, 2) {
		return {}, .Truncated
	}
	count := u64(t16(t, int(ifd)))
	if !range_ok(u64(len(b)), ifd + 2, count * 12) {
		return {}, .Truncated
	}
	strips, strip_counts, tiles, tile_counts: Tiff_Array
	for i in 0 ..< int(count) {
		entry := int(ifd) + 2 + 12 * i
		tag := t16(t, entry)
		target: ^Tiff_Array
		switch tag {
		case 256, 257:
			a, err := tiff_array(t, entry)
			if err != .None {
				return {}, err
			}
			if a.count != 1 {
				return {}, .Malformed
			}
			if tag == 256 {
				s.width = tiff_value(t, a, 0)
			} else {
				s.height = tiff_value(t, a, 0)
			}
			continue
		case 273:
			target = &strips
		case 279:
			target = &strip_counts
		case 324:
			target = &tiles
		case 325:
			target = &tile_counts
		case:
			continue
		}
		a, err := tiff_array(t, entry)
		if err != .None {
			return {}, err
		}
		if target.seen {
			return {}, .Malformed
		}
		target^ = a
	}
	if s.width == 0 || s.height == 0 {
		return {}, .Malformed
	}
	// A decoder may read either family, so every declared one is checked in full.
	declared := false
	for pair in ([2][2]Tiff_Array{{strips, strip_counts}, {tiles, tile_counts}}) {
		offsets, sizes := pair[0], pair[1]
		if !offsets.seen && !sizes.seen {
			continue
		}
		if !offsets.seen || !sizes.seen || offsets.count != sizes.count {
			return {}, .Malformed
		}
		for i in 0 ..< offsets.count {
			if !range_ok(u64(len(b)), u64(tiff_value(t, offsets, i)), u64(tiff_value(t, sizes, i))) {
				return {}, .Truncated
			}
		}
		declared = true
	}
	if !declared {
		return {}, .Malformed
	}
	// TIFF has no end marker: trailing bytes are never reported.
	s.end = len(b)
	return s, .None
}
