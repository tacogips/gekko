package gekko_image_container

// Require exactly one complete zlib stream with the expected scanline byte count and a
// valid Adler-32. ImageIO tolerates incomplete streams. Ported from Bukko
// image_book/container.odin. The stream is consumed through a counting writer, so the
// memory used is the inflate window plus the joined IDAT data.

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:io"
import "core:mem"

// `b` must be a PNG that `scan` accepted. Returns None, Malformed or Out_Of_Memory.
png_stream_check :: proc(b: []u8, allocator := context.allocator) -> Error {
	if len(b) < 33 {
		return .Malformed
	}
	w, h := be32(b, 16), be32(b, 20)
	depth, ctype, interlace := b[24], b[25], b[28]
	if b[26] != 0 || b[27] != 0 {
		return .Malformed
	}
	want := png_raw_size(w, h, depth, ctype, interlace)
	if want == 0 || want > u64(max(int)) {
		return .Malformed
	}
	// A single IDAT chunk is inflated in place; only a split stream is joined.
	total, count := 0, 0
	first: []u8
	for pos := 8; have(b, pos, 12); {
		n := int(be32(b, pos))
		if !have(b, pos + 8, n) {
			return .Malformed
		}
		if string(b[pos + 4:pos + 8]) == "IDAT" {
			if count == 0 {
				first = b[pos + 8:pos + 8 + n]
			}
			total += n
			count += 1
		}
		pos += 12 + n
	}
	z := first
	joined: []u8
	defer delete(joined, allocator)
	if count > 1 {
		err: runtime.Allocator_Error
		joined, err = make([]u8, total, allocator)
		if err != nil {
			return .Out_Of_Memory
		}
		at := 0
		for pos := 8; have(b, pos, 12); {
			n := int(be32(b, pos))
			if string(b[pos + 4:pos + 8]) == "IDAT" {
				at += copy(joined[at:], b[pos + 8:pos + 8 + n])
			}
			pos += 12 + n
		}
		z = joined
	}
	if len(z) < 6 {
		return .Malformed
	}
	watch := Watch{parent = allocator}
	context.allocator = mem.Allocator{watch_proc, &watch}
	input := z
	src := compress.init_context_from_slice(&input)
	counting: io.Counting_Stream
	sink := io.to_writer(io.counting_stream_to_stream(&counting))
	err := deflate.decompress_zlib_to_writer(sink, &src, int(want), {max_output_size = int(want)})
	if watch.failed {
		return .Out_Of_Memory
	}
	if err == nil && counting.bytes_written == i64(want) && len(src.window) == 0 {
		return .None
	}
	return .Malformed
}

// Wraps an allocator and records whether it ever refused a request.
@(private = "file")
Watch :: struct {
	parent: mem.Allocator,
	failed: bool,
}

@(private = "file")
watch_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	w := (^Watch)(data)
	out, err := w.parent.procedure(w.parent.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil && err != .Mode_Not_Implemented {
		w.failed = true
	}
	return out, err
}

// The exact inflated size implied by the header, or 0 when the combination is not a
// legal PNG header. Adam7 sums the seven reduced images.
png_raw_size :: proc "contextless" (w, h: u32, depth, ctype, interlace: u8) -> u64 {
	channels: u64
	switch ctype {
	case 0, 3:
		channels = 1
	case 2:
		channels = 3
	case 4:
		channels = 2
	case 6:
		channels = 4
	case:
		return 0
	}
	switch depth {
	case 1, 2, 4, 8, 16:
	case:
		return 0
	}
	if (ctype == 2 || ctype == 4 || ctype == 6) && depth < 8 || ctype == 3 && depth == 16 {
		return 0
	}
	// The axis bound keeps every product below 2^63.
	if w == 0 || h == 0 || w > MAX_AXIS || h > MAX_AXIS || interlace > 1 {
		return 0
	}
	bpp := channels * u64(depth)
	if interlace == 0 {
		return u64(h) * ((u64(w) * bpp + 7) / 8 + 1)
	}
	xs := [7]u64{0, 4, 0, 2, 0, 1, 0}
	ys := [7]u64{0, 0, 4, 0, 2, 0, 1}
	dx := [7]u64{8, 8, 4, 4, 2, 2, 1}
	dy := [7]u64{8, 8, 8, 4, 4, 2, 2}
	total: u64
	for p in 0 ..< 7 {
		if u64(w) <= xs[p] || u64(h) <= ys[p] {
			continue
		}
		pw := (u64(w) - xs[p] + dx[p] - 1) / dx[p]
		ph := (u64(h) - ys[p] + dy[p] - 1) / dy[p]
		total += ph * ((pw * bpp + 7) / 8 + 1)
	}
	return total
}
