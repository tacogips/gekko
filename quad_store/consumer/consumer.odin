#+build darwin
package quad_store_consumer

// An application-shaped client of quad_store, written the way the ported Emaki chart painter uses
// it. It imports gpu, quad_store and non-native core packages only: no Metal, no selectors, no
// resource options, no shader constants and no private helpers. A separate runner owns the Metal
// fixtures, submission, waits and readback and hands this client public gpu handles and ordinary
// data.
//
// The application owns everything that is policy: clipping and snapping (once, through
// gpu.quad_pixel_box), the grouping of adjacent compatible items into spans, padding of each new
// run to RUN_ALIGNMENT records, the CPU record array and its allocator, span order, cache decisions
// and when the frame is submitted. The store owns only the shared buffer.

import gpu "../../gpu"
import quad_store ".."

// One visible rectangle in logical points. Adjacent items with the same `run` share one span.
Item :: struct {
	quad: gpu.Quad,
	run:  int,
}

Span :: struct {
	first, count: int,
}

Frame :: struct {
	store:     quad_store.Store,
	records:   [dynamic]quad_store.Record,
	spans:     [dynamic]Span,
	pixels:    [2]int,
	creations: u64, // owner counters accumulated from the Delta of every upload
	uploads:   u64,
	bytes:     u64,
}

// Initialize the frame's store on a ready renderer. The frame must stay at a stable address.
frame_init :: proc(f: ^Frame, r: ^gpu.Renderer) -> quad_store.Error {
	f^ = {}
	f.records = make([dynamic]quad_store.Record)
	f.spans = make([dynamic]Span)
	if e := quad_store.init(&f.store, r); e != .None {
		delete(f.records)
		delete(f.spans)
		f^ = {}
		return e
	}
	return .None
}

// Retire every command that references the buffer first. Safe more than once.
frame_destroy :: proc(f: ^Frame) {
	if f == nil {return}
	quad_store.destroy(&f.store)
	delete(f.records)
	delete(f.spans)
	f^ = {}
}

// Rebuild the frame for a target of exactly `pixels` and `logical` points: clip and snap each
// item once, prepare its record, group adjacent runs, pad each new run behind conspicuous
// sentinel records, append a tail sentinel and upload the whole array in one replacement. A
// failure leaves zero spans and zero drawable records.
frame_build :: proc(f: ^Frame, items: []Item, logical: [2]f64, pixels: [2]int) -> quad_store.Error {
	clear(&f.records)
	clear(&f.spans)
	f.pixels = pixels
	// Invalidate the previous prefix first so no earlier frame can be drawn after a failure.
	if _, e := quad_store.upload(&f.store, nil); e != .None {
		return e
	}
	sentinel, sok := quad_store.prepare({0, 0, pixels.x, pixels.y}, pixels, {1, 0, 1, 1})
	if !sok {
		return .Invalid_Data
	}
	run := 0
	for it in items {
		box, ok := gpu.quad_pixel_box(it.quad, logical.x, logical.y, pixels.x, pixels.y)
		if !ok {
			continue // a miss consumes no record, no padding and starts no span
		}
		rec, rok := quad_store.prepare(box, pixels, it.quad.rgba)
		if !rok {
			continue
		}
		if len(f.spans) == 0 || it.run != run {
			pad := (quad_store.RUN_ALIGNMENT - len(f.records) % quad_store.RUN_ALIGNMENT) % quad_store.RUN_ALIGNMENT
			for _ in 0 ..< pad {
				append(&f.records, sentinel)
			}
			append(&f.spans, Span{len(f.records), 0})
			run = it.run
		}
		append(&f.records, rec)
		f.spans[len(f.spans) - 1].count += 1
	}
	if len(f.spans) == 0 {
		return .None // nothing visible: the empty reset above already left zero drawable records
	}
	for _ in 0 ..< 5 {
		append(&f.records, sentinel)
	}
	d, e := quad_store.upload(&f.store, f.records[:])
	if e != .None {
		clear(&f.spans)
		return e
	}
	f.creations += d.buffer_creations
	f.uploads += d.buffer_uploads
	f.bytes += d.uploaded_bytes
	return .None
}

// Check every span before the first setter of any of them.
frame_validate :: proc(f: ^Frame) -> quad_store.Error {
	for s in f.spans {
		if e := quad_store.validate_range(&f.store, s.first, s.count); e != .None {
			return e
		}
	}
	return .None
}

// Draw span `i` into a borrowed encoder. The host owns the encoder, any independent draw between
// spans and the submission; this call leaves the vertex bindings dirty.
frame_encode_span :: proc(f: ^Frame, enc: ^gpu.Encoder, i: int) -> quad_store.Error {
	if i < 0 || i >= len(f.spans) {
		return .Invalid_Range
	}
	s := f.spans[i]
	return quad_store.encode(&f.store, enc, s.first, s.count)
}
