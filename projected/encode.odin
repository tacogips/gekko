#+build darwin
package gekko_projected

// Encode preflight and execution. Admission runs every stage before any
// descriptor, encoder, pin or mapped write; failures leave the slot
// Reserved. After the encoder opens, the full mapped batch is written before
// any fallible per-draw work, and a failure there ends the pass exactly once
// and moves the slot to Discard (see design.md).

import "core:mem"
import gpu "../gpu"
import lt "lifetime"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Extended alias predicate: sampling a source while drawing the target must
// never read the attachment, in either view direction or through a root.
@(private)
aliases :: proc(s: ^gpu.Texture, t: ^gpu.Texture) -> bool {
	if s == t {
		return true
	}
	if s->parentTexture() == t || t->parentTexture() == s {
		return true
	}
	r := s->rootResource()
	q := t->rootResource()
	if r == (^MTL.Resource)(t) || q == (^MTL.Resource)(s) {
		return true
	}
	if r != nil && r == q {
		return true
	}
	sb := s->buffer()
	if sb != nil && sb == t->buffer() {
		return true
	}
	return false
}

// Common texture class gate for target and sources: sparse, sliced, mipmapped,
// explicitly untracked, view, heap and buffer-backing forms are unsupported.
@(private)
common_class_ok :: proc(tex: ^gpu.Texture) -> bool {
	if bool(tex->isSparse()) {
		return false
	}
	if tex->depth() != 1 || tex->arrayLength() != 1 || tex->mipmapLevelCount() != 1 {
		return false
	}
	if tex->hazardTrackingMode() == .Untracked {
		return false
	}
	if tex->parentTexture() != nil || tex->heap() != nil || tex->buffer() != nil {
		return false
	}
	return true
}

@(private)
storage_ok :: proc(tex: ^gpu.Texture) -> bool {
	#partial switch tex->storageMode() {
	case .Shared, .Managed, .Private:
		return true
	}
	return false
}

// Pure unsigned dimension gates, checked before any narrowing to int.
// Values above max(int) are rejected by the range test itself, never by
// wrapping through a cast.
@(private)
target_dims_ok :: proc(w, h: NS.UInteger, pixels: [2]int) -> bool {
	if w < 1 || w > MAX_AXIS || h < 1 || h > MAX_AXIS {
		return false
	}
	return int(w) == pixels.x && int(h) == pixels.y
}

@(private)
source_dims_ok :: proc(w, h: NS.UInteger) -> bool {
	return w >= 1 && w <= 16384 && h >= 1 && h <= 16384
}

// Ordered admission after token dispatch. No native resource is touched
// beyond read-only queries; no pin, descriptor, encoder or write happens on
// failure.
@(private)
preflight :: proc(st: ^State, slot: int, f: Frame, planes: []Plane, links: []Segment) -> Error {
	// Stage 1: shape of the frame and slices.
	if f.renderer == nil || f.command == nil || f.target == nil {
		return .Bad_Input
	}
	if len(planes) < 0 || (len(planes) > 0 && raw_data(planes) == nil) ||
	   len(links) < 0 || (len(links) > 0 && raw_data(links) == nil) {
		return .Bad_Input
	}
	p := len(planes)
	c := len(links)
	if p > st.capacity || c > st.capacity {
		return .Capacity
	}
	if c > st.capacity - p {
		return .Capacity
	}
	if p == 0 && c == 0 {
		return .Empty
	}
	for i in 0 ..< p {
		if planes[i].texture == nil {
			return .Bad_Input
		}
	}
	// Stage 2: device identity and command evidence.
	if f.renderer != st.renderer || !gpu.ready(st.renderer) ||
	   gpu.borrow_device(st.renderer) != st.device ||
	   !gpu.owns_command(st.renderer, f.command) || !gpu.owns_texture(st.renderer, f.target) {
		return .Device
	}
	for i in 0 ..< p {
		if !gpu.owns_texture(st.renderer, planes[i].texture) {
			return .Device
		}
	}
	if f.command->status() != .NotEnqueued {
		return .Busy
	}
	// Stage 3: reserved extent, then raw unsigned target extent.
	reserved := st.slots[slot].pixels
	if f.pixels != reserved {
		return .Bad_Input
	}
	tw := f.target->width()
	th := f.target->height()
	if !target_dims_ok(tw, th, f.pixels) {
		return .Bad_Input
	}
	// Stage 4: alias scan over every source, before any class rejection.
	for i in 0 ..< p {
		if aliases(planes[i].texture, f.target) {
			return .Alias
		}
	}
	// Stage 5: target storage, overlay gate, common class.
	if !storage_ok(f.target) {
		return .Unsupported
	}
	switch gpu.check_overlay(st.renderer, f.command, f.target, f.pixels) {
	case .None:
	case .Invalid_Target:
		return .Unsupported
	case .Already_Submitted:
		return .Busy
	case .Unavailable:
		return .Unavailable
	}
	if !common_class_ok(f.target) {
		return .Unsupported
	}
	// Stage 6: source classes. IOSurface-backed and shareable sources are
	// excluded; framebuffer-only destinations remain allowed above.
	for i in 0 ..< p {
		tex := planes[i].texture
		sw := tex->width()
		sh := tex->height()
		if !source_dims_ok(sw, sh) {
			return .Unsupported
		}
		if !storage_ok(tex) || tex->sampleCount() != 1 || tex->textureType() != ._2D ||
		   .ShaderRead not_in tex->usage() || bool(tex->isFramebufferOnly()) {
			return .Unsupported
		}
		if tex->pixelFormat() != .BGRA8Unorm && tex->pixelFormat() != .RGBA8Unorm {
			return .Unsupported
		}
		if rawptr(tex->iosurface()) != nil || bool(tex->isShareable()) {
			return .Unsupported
		}
		if !common_class_ok(tex) {
			return .Unsupported
		}
	}
	// Stage 7: geometry, color, UV, opacity and clip for every item.
	for i in 0 ..< p {
		if !plane_ok(planes[i]) {
			return .Bad_Input
		}
	}
	for j in 0 ..< c {
		if !segment_ok(links[j]) {
			return .Bad_Input
		}
	}
	any_visible := false
	for i in 0 ..< p {
		if _, ok := clamp_box(planes[i].clip, reserved); ok {
			any_visible = true
		}
	}
	for j in 0 ..< c {
		if _, ok := clamp_box(links[j].clip, reserved); ok {
			any_visible = true
		}
	}
	if !any_visible {
		return .Empty
	}
	return .None
}

// Retain the command, target and every plane texture, including repeated
// references; releases in unpin balance one per recorded reference.
@(private)
pin_frame :: proc(st: ^State, slot: int, f: Frame, planes: []Plane) {
	ns := &st.slots[slot]
	f.command->retain()
	ns.command = f.command
	f.target->retain()
	ns.target = f.target
	for i in 0 ..< len(planes) {
		planes[i].texture->retain()
		st.refs[slot][i] = planes[i].texture
	}
	ns.ref_count = len(planes)
}

// Encode one Reserved token's batch between the caller's own passes on the
// borrowed command. Success leaves the slot Encoded with pins held. A
// failure after the encoder opens leaves it Discard and returns
// Discard_Required; the caller must abandon the whole command and cancel.
encode :: proc(p: ^Pass, t: Token, f: Frame, planes: []Plane, links: []Segment) -> Error {
	st, err := check_handle(p)
	if err != .None {
		return err
	}
	slot, terr := check_token(p, st, t)
	if terr != .None {
		return terr
	}
	if st.life.slots[slot].ph != 1 {
		return .Busy
	}
	if perr := preflight(st, slot, f, planes, links); perr != .None {
		return perr
	}
	pn := len(planes)
	cn := len(links)
	pixels := f.pixels
	ns := &st.slots[slot]
	pin_frame(st, slot, f, planes)
	if fault_overlay_pass {
		fault_overlay_pass = false
		unpin(st, slot)
		return .Unavailable
	}
	pass_desc := gpu.overlay_pass(f.target)
	if pass_desc == nil {
		unpin(st, slot)
		return .Unavailable
	}
	pass_desc->retain()
	depth_att := pass_desc->depthAttachment()
	if depth_att == nil {
		pass_desc->release()
		unpin(st, slot)
		return .Unavailable
	}
	depth_att->setTexture(ns.depth)
	depth_att->setLoadAction(.Clear)
	depth_att->setClearDepth(1)
	depth_att->setStoreAction(.DontCare)
	enc: ^gpu.Encoder
	if fault_begin_overlay {
		fault_begin_overlay = false
	} else {
		enc = gpu.begin_overlay(f.command, pass_desc)
	}
	if enc == nil {
		pass_desc->release()
		unpin(st, slot)
		return .Unavailable
	}
	// The encoder is open: end it exactly once on every path below, write
	// the full mapped batch first, then issue draws.
	failed := false
	if st.life.slots[slot].ph != 1 {
		sat_add(st, &st.unsafe_reuse, 1)
		failed = true
	} else {
		recs := cast([^]Instance)st.mapped[slot]
		for i in 0 ..< pn {
			rec: Instance
			rec.lanes[0] = planes[i].corners[0]
			rec.lanes[1] = planes[i].corners[1]
			rec.lanes[2] = planes[i].corners[2]
			rec.lanes[3] = planes[i].corners[3]
			rec.lanes[4] = {planes[i].uv[0][0], planes[i].uv[0][1], planes[i].uv[1][0], planes[i].uv[1][1]}
			rec.lanes[5] = {planes[i].uv[2][0], planes[i].uv[2][1], planes[i].uv[3][0], planes[i].uv[3][1]}
			rec.lanes[6] = {planes[i].opacity, 0, 0, 0}
			mem.copy(rawptr(&recs[i]), rawptr(&rec), REC_BYTES)
		}
		for j in 0 ..< cn {
			rec: Instance
			rec.lanes[0] = links[j].endpoints[0]
			rec.lanes[1] = links[j].endpoints[1]
			rec.lanes[6] = links[j].rgba
			mem.copy(rawptr(&recs[pn + j]), rawptr(&rec), REC_BYTES)
		}
		sat_add(st, &st.uploaded_bytes, u64(checked_bytes(i64(pn), i64(cn), i64(st.capacity))))
		if ns.mapped_once {
			sat_add(st, &st.buffer_reuses, 1)
		}
		ns.mapped_once = true
	}
	enc->setViewport({0, 0, f64(pixels.x), f64(pixels.y), 0, 1})
	gpu.reset_clip(enc, pixels)
	enc->setCullMode(.None)
	enc->setDepthClipMode(.Clip)
	if !failed && fault_after_open {
		fault_after_open = false
		failed = true
	}
	issued := 0
	if !failed {
		enc->setRenderPipelineState(st.plane_pipe)
		enc->setDepthStencilState(st.depth_always)
		enc->setVertexBuffer(st.buffers[slot], 0, 0)
		for i in 0 ..< pn {
			box, visible := clamp_box(planes[i].clip, pixels)
			if !visible {
				continue
			}
			if !gpu.set_clip(enc, pixels, box) {
				failed = true
				break
			}
			enc->setFragmentTexture(planes[i].texture, 0)
			enc->drawPrimitives(.Triangle, 0, 6, 1, NS.UInteger(i))
			sat_add(st, &st.plane_draws, 1)
			issued += 1
			if fault_after_draws > 0 && issued == fault_after_draws {
				fault_after_draws = 0
				failed = true
				break
			}
		}
	}
	if !failed {
		enc->setRenderPipelineState(st.link_pipe)
		enc->setDepthStencilState(st.depth_less)
		enc->setVertexBuffer(st.buffers[slot], 0, 0)
		for j in 0 ..< cn {
			box, visible := clamp_box(links[j].clip, pixels)
			if !visible {
				continue
			}
			if !gpu.set_clip(enc, pixels, box) {
				failed = true
				break
			}
			enc->drawPrimitives(.Line, 0, 2, 1, NS.UInteger(pn + j))
			sat_add(st, &st.link_draws, 1)
			issued += 1
			if fault_after_draws > 0 && issued == fault_after_draws {
				fault_after_draws = 0
				failed = true
				break
			}
		}
	}
	gpu.end_overlay(enc)
	pass_desc->release()
	if failed {
		ev := lt.Event{op = 5, i = slot, token = t.gen, size = 0, obs = 1}
		code := lt.apply(&st.life, ev)
		return map_code(code, 5)
	}
	ev := lt.Event{op = 1, i = slot, token = t.gen, size = 0, obs = 1}
	code := lt.apply(&st.life, ev)
	return map_code(code, 1)
}
