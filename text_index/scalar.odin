package gekko_text_index

import "core:unicode/utf8"

scalar_width16 :: proc "contextless" (r: rune) -> uint {
	return 2 if r >= 0x10000 else 1
}

// Count UTF-16 units without building a table. Each malformed byte counts as
// one replacement scalar.
utf16_length :: proc "contextless" (text: string) -> uint {
	units, _, _ := count_units(text, false, false)
	return uint(units)
}

// Clamp the byte request and back up over continuation bytes before decoding
// the prefix. This also floors requests at isolated continuation bytes.
byte_to_utf16 :: proc "contextless" (text: string, offset: uint) -> uint {
	units, _ := byte_to_utf16_scan(text, offset, false)
	return units
}

// Clamp at the end and floor a request inside a surrogate pair.
utf16_to_byte :: proc "contextless" (text: string, units: uint) -> uint {
	offset, _, _ := utf16_to_byte_scan(text, units, false)
	return offset
}

// Accept only an exact unit boundary, counting malformed bytes as replacement
// scalars. Refuse offsets inside a surrogate pair or past the end.
utf16_to_byte_exact :: proc "contextless" (text: string, units: uint) -> (offset: uint, ok: bool) {
	offset, ok, _ = utf16_to_byte_scan(text, units, false)
	if !ok {return 0, false}
	return
}

// Count units in a borrowed byte prefix or interval. A cut through a scalar
// and malformed UTF-8 both fail. Encoded U+FFFD and NUL are ordinary scalars.
utf16_length_checked :: proc "contextless" (prefix: string) -> (units: int, ok: bool) {
	units, ok, _ = count_units(prefix, true, false)
	return
}

@(private)
count_units :: proc "contextless" (text: string, $strict, $track: bool) -> (units: int, ok: bool, scalars: int) {
	for i := 0; i < len(text); {
		r, width := utf8.decode_rune_in_string(text[i:])
		when strict {
			if r == utf8.RUNE_ERROR && width == 1 {return 0, false, scalars}
		}
		when track {scalars += 1}
		units += int(scalar_width16(r))
		i += width
	}
	return units, true, scalars
}

@(private)
byte_to_utf16_scan :: proc "contextless" (text: string, offset: uint, $track: bool) -> (units: uint, scalars: int) {
	end := int(min(offset, uint(len(text))))
	for end > 0 && end < len(text) && !utf8.rune_start(text[end]) {
		end -= 1
	}
	count, _, steps := count_units(text[:end], false, track)
	return uint(count), steps
}

@(private)
utf16_to_byte_scan :: proc "contextless" (text: string, units: uint, $track: bool) -> (offset: uint, exact: bool, scalars: int) {
	seen: uint
	for i := 0; i < len(text); {
		r, width := utf8.decode_rune_in_string(text[i:])
		when track {scalars += 1}
		next := seen + scalar_width16(r)
		if units < next {return uint(i), units == seen, scalars}
		i += width
		seen = next
	}
	return uint(len(text)), units == seen, scalars
}

// Variants for callers that record the number of scalars decoded by a scan.
byte_to_utf16_counted :: proc "contextless" (text: string, offset: uint) -> (units: uint, scalars: int) {
	return byte_to_utf16_scan(text, offset, true)
}

utf16_to_byte_counted :: proc "contextless" (text: string, units: uint) -> (offset: uint, scalars: int) {
	offset, _, scalars = utf16_to_byte_scan(text, units, true)
	return
}
