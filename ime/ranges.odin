package gekko_ime

// Strict UTF-16 <-> byte range conversion by one scan, for hosts that keep their own
// document and no index table. No platform import and no allocation. `value` must be
// valid UTF-8. The same acceptance rule as resolve_range: in bounds, no wrapping, both
// ends on scalar starts.

// Runes visited by bytes_to_range, for the cost tests. Counted in test builds only.
@(private, thread_local)
range_runes: int

range_to_bytes :: proc(value: string, r: Range) -> (lo, hi: int, ok: bool) {
	if is_missing(r) || r.length > max(uint) - r.location {
		return 0, 0, false
	}
	end := r.location + r.length
	unit := uint(0)
	lo, hi = -1, -1
	for c, i in value {
		if unit == r.location {
			lo = i
		}
		if unit == end {
			hi = i
			break
		}
		unit += 2 if c >= 0x10000 else 1
		if unit > end {
			break
		}
	}
	if unit == r.location && lo < 0 {
		lo = len(value)
	}
	if unit == end && hi < 0 {
		hi = len(value)
	}
	if lo < 0 || hi < 0 {
		return 0, 0, false
	}
	return lo, hi, true
}

bytes_to_range :: proc(value: string, lo, hi: int) -> (r: Range, ok: bool) {
	if lo < 0 || lo > hi || hi > len(value) {
		return MISSING, false
	}
	unit, ulo, uhi := 0, -1, -1
	for c, i in value {
		when ODIN_TEST {
			range_runes += 1
		}
		if i == lo {
			ulo = unit
		}
		// Nothing past the high end matters. An end inside a scalar is never met and stays -1.
		if i >= hi {
			if i == hi {
				uhi = unit
			}
			break
		}
		unit += 2 if c >= 0x10000 else 1
	}
	if lo == len(value) {
		ulo = unit
	}
	if hi == len(value) {
		uhi = unit
	}
	if ulo < 0 || uhi < 0 {
		return MISSING, false
	}
	return Range{uint(ulo), uint(uhi - ulo)}, true
}

// Intersects a nonempty query with value and widens the ends to whole scalars.
// The caller supplies valid UTF-8. Returned byte offsets borrow no storage.
clip_range :: proc(value: string, r: Range) -> (lo, hi: int, actual: Range, ok: bool) {
	if is_missing(r) || r.length == 0 do return 0, 0, MISSING, false
	end := r.location + min(r.length, max(uint) - r.location)
	start, stop := -1, len(value)
	unit, low, high := uint(0), uint(0), uint(0)
	for c, i in value {
		if unit >= end {stop = i; break}
		next := unit + (2 if c >= 0x10000 else 1)
		if start < 0 && next > r.location {
			start, low = i, unit
		}
		high = next
		unit = next
	}
	if start < 0 do return 0, 0, MISSING, false
	return start, stop, {low, high - low}, true
}
