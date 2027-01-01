#+build darwin
package gekko_text

import CF "core:sys/darwin/CoreFoundation"
import CT "core:sys/darwin/CoreText"

MAX_FONT_AXES :: 32

Font_Axis :: struct {
	id:          i64,
	lo, def, hi: f64,
}

Font_Axes :: struct {
	count: int,
	items: [MAX_FONT_AXES]Font_Axis, // ascending id
}

@(private)
integer_i64 :: proc(number: rawptr) -> (i64, bool) {
	value: i64
	if number == nil || !CF.NumberGetValue(CF.NumberRef(number), .SInt64Type, &value) {
		return 0, false
	}
	return value, true
}

@(private)
number_f64 :: proc(number: rawptr) -> (f64, bool) {
	if number == nil {
		return 0, false
	}
	value: f64
	if !CF.NumberGetValue(CF.NumberRef(number), .Float64Type, &value) {
		return 0, false
	}
	return value, true
}

// font_axes reads variation axes in ascending tag order. A font without axes
// yields an empty set. Malformed limits and repeated tags are rejected.
// lifetime: the caller owns font through the read.
font_axes :: proc(font: CT.FontRef) -> (Font_Axes, bool) {
	if font == nil {return {}, false}
	if set, ok := font_table_axes(font); ok {
		return set, true
	}
	return coretext_axes(font)
}

@(private)
coretext_axes :: proc(font: CT.FontRef) -> (set: Font_Axes, ok: bool) {
	axes := font_cf_made(CT.FontCopyVariationAxes(font))
	if axes == nil {
		return set, true
	}
	defer font_cf_release(axes)
	count := int(CF.ArrayGetCount(axes))
	if count < 0 || count > MAX_FONT_AXES {
		return set, false
	}
	for index in 0 ..< count {
		// lifetime: axes retains the entry and its values through this read.
		entry := CF.DictionaryRef(CF.ArrayGetValueAtIndex(axes, CF.Index(index)))
		if entry == nil {
			return set, false
		}
		id, id_ok := integer_i64(CF.DictionaryGetValue(entry, rawptr(CT.kFontVariationAxisIdentifierKey)))
		lo, lo_ok := number_f64(CF.DictionaryGetValue(entry, rawptr(CT.kFontVariationAxisMinimumValueKey)))
		def, def_ok := number_f64(CF.DictionaryGetValue(entry, rawptr(CT.kFontVariationAxisDefaultValueKey)))
		hi, hi_ok := number_f64(CF.DictionaryGetValue(entry, rawptr(CT.kFontVariationAxisMaximumValueKey)))
		if !id_ok || !lo_ok || !def_ok || !hi_ok || !finite(lo) || !finite(hi) || !(lo <= def && def <= hi) {
			return set, false
		}
		at := set.count
		for at > 0 && set.items[at - 1].id > id {
			set.items[at] = set.items[at - 1]
			at -= 1
		}
		if at > 0 && set.items[at - 1].id == id {
			return set, false
		}
		set.items[at] = Font_Axis{id, lo, def, hi}
		set.count += 1
	}
	return set, true
}

@(private)
FVAR_TAG :: u32(0x66766172)

@(private = "file")
be16 :: proc(bytes: []u8, at: int) -> int {
	return int(bytes[at]) << 8 | int(bytes[at + 1])
}

@(private = "file")
be32 :: proc(bytes: []u8, at: int) -> u32 {
	return u32(bytes[at]) << 24 | u32(bytes[at + 1]) << 16 | u32(bytes[at + 2]) << 8 | u32(bytes[at + 3])
}

// CoreText rounds fractional limits on some installed faces (for example Skia).
// Only whole-number limits take this path so their values match CoreText's.
@(private)
fvar_axes :: proc(table: []u8) -> (Font_Axes, bool) {
	if len(table) < 16 || be16(table, 0) != 1 || be16(table, 2) != 0 || be16(table, 6) != 2 {
		return {}, false
	}
	at, count, size := be16(table, 4), be16(table, 8), be16(table, 10)
	if at < 16 || at > len(table) || size < 20 || count < 1 || count > MAX_FONT_AXES ||
	   count > (len(table) - at) / size {
		return {}, false
	}
	instances, instance_size := be16(table, 12), be16(table, 14)
	axis_end := at + count * size
	if instances > 0 {
		min_size := 4 + 4 * count
		if (instance_size != min_size && instance_size != min_size + 2) ||
		   instances > (len(table) - axis_end) / instance_size {
			return {}, false
		}
	}

	set: Font_Axes
	for index in 0 ..< count {
		record := at + index * size
		id := i64(be32(table, record))
		lo := i32(be32(table, record + 4))
		def := i32(be32(table, record + 8))
		hi := i32(be32(table, record + 12))
		if lo > def || def > hi || ((lo | def | hi) & 0xFFFF) != 0 {
			return {}, false
		}
		slot := set.count
		for slot > 0 && set.items[slot - 1].id > id {
			set.items[slot] = set.items[slot - 1]
			slot -= 1
		}
		if slot > 0 && set.items[slot - 1].id == id {
			return {}, false
		}
		set.items[slot] = Font_Axis{id, f64(lo) / 65536, f64(def) / 65536, f64(hi) / 65536}
		set.count += 1
	}
	return set, true
}

@(private)
font_table_axes :: proc(font: CT.FontRef) -> (Font_Axes, bool) {
	data := font_cf_made(CT.FontCopyTable(font, CT.FontTableTag(FVAR_TAG), {}))
	if data == nil {
		return {}, false
	}
	defer font_cf_release(data)
	// lifetime: data owns the borrowed bytes through fvar_axes.
	length, bytes := int(CF.DataGetLength(data)), ([^]u8)(CF.DataGetBytePtr(data))
	if length <= 0 || bytes == nil {
		return {}, false
	}
	return fvar_axes(bytes[:length])
}
