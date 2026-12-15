#+build darwin
package gekko_text

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// A placement for a retained sprite. The owner holds the sprite until the
// frame retires. Rebuild if the sprite, scale, target or clip changes.
Prepared_Sprite :: struct {
	consts:  Sprite_Constants,
	scissor: [4]int,
}

// Compute device placement once, outside the encoder. Invisible draws own
// nothing and must be omitted from the published span.
prepare_sprite :: proc(d: Draw, logical: [2]f64, pixels: [2]int, scale: [2]f64) -> (Prepared_Sprite, bool, Error) {
	w, h := pixels.x, pixels.y
	if w <= 0 || h <= 0 || w > int(max(i32)) || h > int(max(i32)) ||
	   !finite(logical.x) || !finite(logical.y) || logical.x <= 0 || logical.y <= 0 ||
	   !finite(scale.x) || !finite(scale.y) || scale.x <= 0 || scale.y <= 0 {
		return {}, false, .Bad_Input
	}
	pl, visible, err := plan_draw(d, logical.x, logical.y, w, h, scale)
	if !visible || err != .None {return {}, false, err}
	sc := pl.scissor
	return Prepared_Sprite{
		consts = make_sprite_constants(pl.origin.x, pl.origin.y, d.sprite.width, d.sprite.height, w, h),
		scissor = {sc.left, sc.top, sc.right, sc.bottom},
	}, true, .None
}

// Preflight every span before the first encoder setter. The frame owner
// guarantees that pixels describes the borrowed attachment.
validate_prepared :: proc(p: ^Painter, s: ^Sprite, draw: ^Prepared_Sprite, pixels: [2]int) -> Error {
	if !painter_interleave_ready(p) || s == nil || !s.ready || s.texture == nil ||
	   s.device != p.renderer.device {return .Not_Ready}
	if draw == nil || pixels.x > int(max(i32)) || pixels.y > int(max(i32)) {return .Bad_Input}
	sc := draw.scissor
	if !(0 <= sc[0] && sc[0] < sc[2] && sc[2] <= pixels.x &&
	     0 <= sc[1] && sc[1] < sc[3] && sc[3] <= pixels.y) {return .Bad_Input}
	if int(draw.consts.size.x) != s.width || int(draw.consts.size.y) != s.height {return .Bad_Input}
	return .None
}

// Bind once per contiguous span of validated sprites. The borrowed encoder
// must belong to the painter and be open for the frame's full viewport.
bind_prepared :: proc(p: ^Painter, enc: ^MTL.RenderCommandEncoder) -> bool {
	if !painter_interleave_ready(p) || enc == nil || enc->device() != p.renderer.device {return false}
	enc->setRenderPipelineState(p.pipeline)
	return true
}

// Requires successful validate_prepared and bind_prepared with unchanged
// inputs. Leaves the sprite clip active. Restore it before another painter.
emit_prevalidated :: proc(enc: ^MTL.RenderCommandEncoder, s: ^Sprite, draw: ^Prepared_Sprite) {
	upload_prepared_constants(enc, ([^]Sprite_Constants)(&draw.consts)[:1])
	draw_prevalidated_at(enc, s, draw, 0)
}

// One contiguous upload per chunk. The caller preflights every placement
// and restarts the record index at zero on each new upload.
PREPARED_BATCH_CAP :: SPRITE_BATCH_CAP

upload_prepared_constants :: proc(enc: ^MTL.RenderCommandEncoder, consts: []Sprite_Constants) {
	if enc == nil || len(consts) == 0 || len(consts) > PREPARED_BATCH_CAP {return}
	n := len(consts) * size_of(Sprite_Constants)
	enc->setVertexBytes(([^]byte)(raw_data(consts))[:n], 0)
}

// Requires index < the number of records in the last upload. The vertex
// shader selects its record with vertex_id / 4 and its corner with % 4.
draw_prevalidated_at :: proc(enc: ^MTL.RenderCommandEncoder, s: ^Sprite, draw: ^Prepared_Sprite, index: int) {
	if enc == nil || s == nil || s.texture == nil || draw == nil || index < 0 || index >= PREPARED_BATCH_CAP {return}
	sc := draw.scissor
	enc->setFragmentTexture(s.texture, 0)
	enc->setScissorRect({NS.UInteger(sc[0]), NS.UInteger(sc[1]),
	                     NS.UInteger(sc[2] - sc[0]), NS.UInteger(sc[3] - sc[1])})
	enc->drawPrimitives(.TriangleStrip, NS.UInteger(4 * index), 4)
}
