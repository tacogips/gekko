package gekko_ime

// Exact UTF-16 -> UTF-8 conversion for native string arguments. Lossless or an error:
// a lone surrogate is rejected, NUL, U+FFFD and normalization are preserved. Lengths
// are always explicit; nothing here scans for a terminator.

import "base:runtime"
import "../text_index"

@(private)
utf8_width :: proc "contextless" (cp: u32) -> int {
	switch {
	case cp < 0x80:
		return 1
	case cp < 0x800:
		return 2
	case cp < 0x10000:
		return 3
	}
	return 4
}

// Decodes the scalar at units[i]; returns the scalar and the number of units used.
@(private)
decode_unit :: proc "contextless" (units: []u16, i: int) -> (cp: u32, used: int, ok: bool) {
	u := units[i]
	if u >= 0xD800 && u <= 0xDBFF {
		if i + 1 >= len(units) {
			return 0, 0, false
		}
		lo := units[i + 1]
		if lo < 0xDC00 || lo > 0xDFFF {
			return 0, 0, false
		}
		return 0x10000 + (u32(u - 0xD800) << 10) + u32(lo - 0xDC00), 2, true
	}
	if u >= 0xDC00 && u <= 0xDFFF {
		return 0, 0, false
	}
	return u32(u), 1, true
}

// Checked UTF-8 byte count of `units`, bounded by text_index.MAX_TEXT_BYTES.
utf8_len_of_utf16 :: proc(units: []u16) -> (n: int, err: Error) {
	if len(units) > text_index.MAX_TEXT_BYTES {
		return 0, .Too_Large
	}
	i := 0
	for i < len(units) {
		cp, used, ok := decode_unit(units, i)
		if !ok {
			return 0, .Invalid_UTF8
		}
		n += utf8_width(cp)
		if n > text_index.MAX_TEXT_BYTES {
			return 0, .Too_Large
		}
		i += used
	}
	return n, .None
}

// Converts UTF-16 units to freshly allocated UTF-8. Free with `delete(out, allocator)`.
utf16_to_utf8 :: proc(units: []u16, allocator: runtime.Allocator) -> (out: []u8, err: Error) {
	n, lerr := utf8_len_of_utf16(units)
	if lerr != .None {
		return nil, lerr
	}
	buf, aerr := make([]u8, n, allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	i, o := 0, 0
	for i < len(units) {
		cp, used, ok := decode_unit(units, i)
		if !ok {
			delete(buf, allocator)
			return nil, .Invalid_UTF8
		}
		i += used
		switch utf8_width(cp) {
		case 1:
			buf[o] = u8(cp)
			o += 1
		case 2:
			buf[o] = u8(0xC0 | (cp >> 6))
			buf[o + 1] = u8(0x80 | (cp & 0x3F))
			o += 2
		case 3:
			buf[o] = u8(0xE0 | (cp >> 12))
			buf[o + 1] = u8(0x80 | ((cp >> 6) & 0x3F))
			buf[o + 2] = u8(0x80 | (cp & 0x3F))
			o += 3
		case:
			buf[o] = u8(0xF0 | (cp >> 18))
			buf[o + 1] = u8(0x80 | ((cp >> 12) & 0x3F))
			buf[o + 2] = u8(0x80 | ((cp >> 6) & 0x3F))
			buf[o + 3] = u8(0x80 | (cp & 0x3F))
			o += 4
		}
	}
	return buf, .None
}

// UTF-8 -> UTF-16 for validated text (test oracle and fixtures).
utf8_to_utf16 :: proc(s: string, allocator: runtime.Allocator) -> (out: []u16, err: Error) {
	if e := text_index.validate_line_text(s); e != .None {
		return nil, from_text_error(e)
	}
	count := 0
	for r in s {
		count += 2 if r >= 0x10000 else 1
	}
	buf, aerr := make([]u16, count, allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	i := 0
	for r in s {
		if r >= 0x10000 {
			v := u32(r) - 0x10000
			buf[i] = u16(0xD800 + (v >> 10))
			buf[i + 1] = u16(0xDC00 + (v & 0x3FF))
			i += 2
		} else {
			buf[i] = u16(r)
			i += 1
		}
	}
	return buf, .None
}
