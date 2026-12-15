#+build darwin
package gekko_images

// Borrowed-encoder image painter and checked one-time RGBA8 upload for macOS Metal.
// See design.md for the invariants and implementation.md for decisions. Only the
// declarations here are public; planning, validation helpers and creation hooks are private.

import metal "../metal"
import MTL "vendor:darwin/Metal"

// Largest 2D texture edge supported by every macOS Metal GPU family.
@(private)
MAX_DIM :: 16384
// Conservative single-call pitch limit: one maximum-width RGBA row.
@(private)
MAX_PITCH :: 65536

Error :: enum u8 {
	None,
	Bad_Input,
	Not_Ready,
	Device_Mismatch,
	Unsupported,
	Metal,
}

// Two owned (+1) pipeline references built from one library. Move-only by convention:
// never copy a live value for destruction and treat the fields as read-only.
Painter :: struct {
	straight, premultiplied: ^MTL.RenderPipelineState,
}

// Caller-owned additive counts of what emit_draws actually issued.
Stats :: struct {
	draws, constant_uploads, pipeline_sets, texture_sets, scissor_sets: u64,
}

// The zero value selects straight (non-premultiplied) input.
Alpha :: enum u8 {
	Straight,
	Premultiplied,
}

// One image placement. `bounds` is the whole image rectangle in logical points, `clip` the
// effective already intersected mask. The texture is borrowed.
Draw :: struct {
	texture:      ^MTL.Texture,
	bounds, clip: metal.Rect,
	alpha:        Alpha,
}

// Per-draw constants copied with setVertexBytes. Mirrors the MSL `ImageConstants`.
@(private)
Image_Constants :: struct #align (16) {
	rect: [4]f32, // NDC left, top, right, bottom of the integer coverage box
	box:  [4]f32, // unclipped image rectangle in target pixels: x, y, width, height
}
#assert(size_of(Image_Constants) == 32)
#assert(align_of(Image_Constants) == 16)
#assert(offset_of(Image_Constants, rect) == 0)
#assert(offset_of(Image_Constants, box) == 16)
#assert(size_of(Image_Constants) < 4096)
