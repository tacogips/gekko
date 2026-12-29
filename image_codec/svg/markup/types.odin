package gekko_svg_markup

import "base:runtime"

MAX_BYTES             :: 4 << 20
MAX_EXPANDED_ELEMENTS :: 100_000
MAX_EXPANDED_BYTES    :: 16 << 20
MAX_EXPANDED_DEPTH    :: 160
MAX_REFERENCES        :: 100_000

Reason :: enum u8 {
	None, Markup, References, Cycle, Depth, Elements, Bytes, Length, Viewport, Clip, Placement, Stylesheet,
}

Report :: struct {
	reason: Reason,
	at, references, elements, expanded_elements, expanded_bytes, depth: int,
}

Prepared :: struct {
	bytes: []u8, // lifetime: borrows encoded, or aliases owned until prepared_destroy.
	owned: []u8,
	allocator: runtime.Allocator,
}

@(private)
Document :: struct {
	source: string, // lifetime: borrows encoded for the call.
	nodes: []Node, // lifetime: owned by the call's document.
	ids: []Identifier, // lifetime: owned by the call's document.
	refs: []Reference, // lifetime: owned by the call's document.
	elements, identifiers, references, uses, first, depth, stars: int,
	has_doctype: bool,
	reference_limit_at: int,
	report: Report,
}

@(private)
Visit_State :: enum u8 {New, Active, Done}

@(private)
Cost :: struct {elements, bytes, height: int}

@(private)
Node :: struct {
	kind: string, // lifetime: borrows Document.source.
	first, attrs_at, tag_end, close, last, next: int,
	ref_first, ref_end, use_ref: int,
	empty, in_text, in_clip: bool,
	state: Visit_State,
	cost: Cost,
}

@(private)
Identifier :: struct {
	name: string, // lifetime: borrows Document.source.
	node, end: int,
	paint_only: bool,
	state: Visit_State,
	cost: Cost,
}

@(private)
Reference :: struct {
	name: string, // lifetime: borrows Document.source.
	href: bool,
}
