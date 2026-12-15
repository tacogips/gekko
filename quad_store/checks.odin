#+build darwin
package gekko_quad_store

// Pure checked arithmetic of the persistent quad store. Nothing here touches Metal, the host
// allocator or any pointer. Every operation is called by production code and compared with the
// audited definitions in Bounds.lean (see BoundsDriver.lean and oracle_test.odin).
//
// Every signed intermediate is evaluated only after the guards that keep it inside [min(int),
// max(int)]: capacity and limit are rejected when negative before any arithmetic, 32*n is formed
// only for 0 <= n <= MAX_RECORDS, 2*c only for 0 < c <= max(int)/2, and the range sums only for
// 0 <= first <= live and 0 < count <= live - first.

STRIDE :: 32
RUN_ALIGNMENT :: 8
MAX_RECORDS :: min(int(max(u32)), max(int) / STRIDE)

@(private)
MIN_GROWTH :: 4096

Error :: enum u8 {
	None                = 0,
	Invalid_Store       = 1,
	Already_Initialized = 2,
	Not_Ready           = 3,
	Wrong_Device        = 4,
	Wrong_Pipeline      = 5,
	Invalid_Encoder     = 6,
	Invalid_Data        = 7,
	Invalid_Range       = 8,
	Overflow            = 9,
	Device_Limit        = 10,
	Allocation          = 11,
	Mapping             = 12,
}

// Saturating doubling. No negative operand is ever doubled.
@(private)
sat_double :: proc "contextless" (c: int) -> int {
	if c <= 0 {return 0}
	if c > max(int) / 2 {return max(int)}
	return 2 * c
}

// The device buffer limit, clamped in unsigned arithmetic before narrowing to int.
@(private)
clamp_limit :: proc "contextless" (raw: uint) -> int {
	return int(min(raw, uint(max(int))))
}

// Bytes of n records under a device limit. Errors return zero bytes.
@(private)
size_check :: proc "contextless" (n, limit: int) -> (bytes: int, e: Error) {
	if limit < 0 || n < 0 || n > MAX_RECORDS {return 0, .Overflow}
	bytes = STRIDE * n
	if bytes > limit {return 0, .Device_Limit}
	return bytes, .None
}

// Capacity needed to hold n records. `want == capacity` when the allocation is sufficient. A
// growth is requested exactly when `bytes > capacity`. Never rounds beyond the limit.
@(private)
grow_plan :: proc "contextless" (capacity, limit, n: int) -> (want, bytes: int, e: Error) {
	if capacity < 0 || limit < 0 {return 0, 0, .Overflow}
	if capacity > limit {return 0, 0, .Device_Limit}
	b, err := size_check(n, limit)
	if err != .None {return 0, 0, err}
	if b <= capacity {return capacity, b, .None}
	return min(limit, max(MIN_GROWTH, b, sat_double(capacity))), b, .None
}

// The one upload decision: the sizing/growth result and whether a new allocation is needed.
@(private)
Upload_Plan :: struct {
	want, bytes: int,
	grow:        bool,
	e:           Error,
}

@(private)
upload_plan :: proc "contextless" (capacity, limit, n: int) -> Upload_Plan {
	want, bytes, e := grow_plan(capacity, limit, n)
	if e != .None {return {e = e}}
	return {want = want, bytes = bytes, grow = bytes > capacity, e = .None}
}

// Shared range plan of validate_range and encode after the owner and allocation guards.
// `present` is true when both the buffer and its mapping are non-nil. Returns the byte offset and
// byte length of the span. Every violation is reported before the next sum is formed.
@(private)
range_plan :: proc "contextless" (
	capacity, limit, live, first, count: int,
	present: bool,
) -> (
	offset, span: int,
	e: Error,
) {
	if capacity < 0 || limit < 0 {return 0, 0, .Overflow}
	if capacity > limit {return 0, 0, .Device_Limit}
	live_bytes, err := size_check(live, limit)
	if err != .None {return 0, 0, err}
	if live_bytes > capacity {return 0, 0, .Invalid_Range}
	if first < 0 || first > live || first % RUN_ALIGNMENT != 0 || count <= 0 || count > live - first {
		return 0, 0, .Invalid_Range
	}
	if !present {return 0, 0, .Mapping}
	offset = STRIDE * first
	span = STRIDE * count
	if offset > capacity {return 0, 0, .Invalid_Range}
	if span > capacity - offset {return 0, 0, .Invalid_Range}
	return offset, span, .None
}

// Integer acceptance of a pixel box against the exact target extent.
@(private)
box_ok :: proc "contextless" (left, top, right, bottom, w, h: int) -> bool {
	return w > 0 && h > 0 && 0 <= left && left < right && right <= w && 0 <= top && top < bottom && bottom <= h
}
