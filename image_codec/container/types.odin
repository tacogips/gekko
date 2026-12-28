// Package container holds everything image_codec decides before any native call:
// types, ceilings, the framing scan, the size plan, the PNG stream check and the
// alpha conversion. It imports no Apple framework.
package gekko_image_container

Format :: enum u8 {
	Unknown,
	PNG,
	JPEG,
	WebP,
	GIF,
	TIFF,
	BMP,
	AVIF,
}

Formats :: bit_set[Format;u8]

ALL_FORMATS :: Formats{.PNG, .JPEG, .WebP, .GIF, .TIFF}

KNOWN_FORMATS :: ALL_FORMATS + Formats{.BMP, .AVIF}

Error :: enum u8 {
	None,
	Invalid_Argument, // caller error: bad option, stride, extent or quality
	Unsupported,      // unknown type, type not in `formats`, or refused animation
	Malformed,        // complete but contradictory or undecodable
	Truncated,        // the data ends before its container does
	Too_Large,        // a limit was exceeded, including the encoded output limit
	Out_Of_Memory,    // the supplied allocator refused
	Cancelled,
	Native,           // a framework object could not be created
}

// Ceilings. A zero field in Limits selects the ceiling; a larger value is Invalid_Argument.
MAX_ENCODED :: 64 << 20  // bytes
MAX_AXIS    :: 32768
MAX_PIXELS  :: 64 << 20
MAX_OUTPUT  :: 256 << 20 // bytes

Limits :: struct {
	encoded: int, // input bytes
	axis:    u32, // each stored and each output axis
	pixels:  u64, // stored pixels
	output:  int, // decoded bytes
}

// Replaces zero fields with the ceilings and refuses negative or larger values.
limits_resolve :: proc "contextless" (l: Limits) -> (Limits, Error) {
	r := l
	if r.encoded < 0 || r.output < 0 {
		return {}, .Invalid_Argument
	}
	if r.encoded == 0 {r.encoded = MAX_ENCODED}
	if r.axis == 0 {r.axis = MAX_AXIS}
	if r.pixels == 0 {r.pixels = MAX_PIXELS}
	if r.output == 0 {r.output = MAX_OUTPUT}
	if r.encoded > MAX_ENCODED || r.axis > MAX_AXIS || r.pixels > MAX_PIXELS || r.output > MAX_OUTPUT {
		return {}, .Invalid_Argument
	}
	return r, .None
}

Fit   :: struct {width, height: u32} // largest proportional size inside the box, never enlarged
Exact :: struct {width, height: u32} // displayed size; may distort or enlarge
Size  :: union {Fit, Exact}          // nil: full size

// Byte order in memory; alpha is always the fourth byte.
Channels :: enum u8 {
	RGBA,
	BGRA,
}

Alpha :: enum u8 {
	Premultiplied,
	Straight,
	Opaque, // ignore the alpha byte; encode only
}

Layout :: struct {
	channels: Channels,
	alpha:    Alpha,
}

Cancel :: struct {
	ctx:  rawptr,
	poll: proc(ctx: rawptr) -> bool, // nil: never cancelled
}

Options :: struct {
	formats:     Formats, // empty: all five
	limits:      Limits,
	size:        Size,
	layout:      Layout,
	animation:   enum u8 {First_Frame, Reject},
	orientation: enum u8 {Apply, Ignore, Given}, // Given: use given_orientation, not the file's
	trailing:    enum u8 {Allow, Reject},
	verify:      enum u8 {Framing, Stream},
	cancel:      Cancel,
	given_orientation: u8, // 1 ..= 8 with .Given, otherwise 0
}

Info :: struct {
	format:        Format,
	width, height: u32, // stored
	displayed:     [2]u32, // full decoded size: after orientation, unless it is ignored
	orientation:   u8, // the file's value, 1 ..= 8; 1 when absent
	frames:        int, // frames or pages reported by ImageIO, at least 1
	orientation_present: bool, // the file has an orientation tag
}
