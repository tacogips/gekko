#+build darwin
package gekko_surface

// Draws a target into a clipped rectangle of a frame whose encoder is already open.
//
// Pixels inside bounds and a clip take the source bytes, alpha included; there is no blending.
// All other pixels keep their value. Edges snap to device pixels by the rule of
// metal.edge_to_pixel, so a region covers what a quad of the same rectangle covers. When the
// snapped extent and the source differ by at most one pixel on both axes, texels are copied
// directly; an extra pixel repeats the last texel, and a missing pixel drops it. Otherwise the
// source is stretched with a bilinear filter and no mip levels.

import gpu "../gpu"
import "placement"
import NS "core:sys/darwin/Foundation"

@(private)
REGION_SOURCE :: #load("region.metal", string)

MAX_REGION_CLIPS :: 32

// A frame the host is painting. Everything is borrowed for the call. Metal cannot tell which
// command or attachment an encoder belongs to: the host guarantees that `encoder` is open on
// `command` with level zero of `target` as its only attachment.
Open_Frame :: struct {
	// lifetime: the frame owner keeps all three Metal objects live throughout the call.
	command: ^gpu.Command,
	encoder: ^gpu.Encoder,
	target:  ^gpu.Target,
	logical: [2]f64, // extent of the target in points
}

// Points, top-left origin. `bounds` is the whole source; one to MAX_REGION_CLIPS clips may overlap or leave the target.
Region :: struct {
	bounds: gpu.Rect,
	// lifetime: borrowed for the call.
	clips:  []gpu.Rect,
}

@(private)
Region_Constants :: struct #align (16) {
	dest:   [4]i32,
	source: [4]i32,
}
#assert(size_of(Region_Constants) == 32)

// composite_region checks everything, attaches `done` to the frame's command and then draws, so
// any error leaves the encoder and the command as they were. It may be called repeatedly in one
// pass; later calls draw over earlier ones. It never ends the encoder and never commits.
//
// `done` follows `composite`: it runs once after the frame was submitted and finished, and never
// for a frame that is dropped. Keep the target unchanged and allocated until then, or until the
// host reports the frame as abandoned. Success attaches it even when no pixel is covered.
//
// Afterwards the viewport and scissor cover the whole target; the pipeline, fragment bytes 0 and
// fragment texture 0 are changed.
composite_region :: proc(c: ^Compositor, t: ^Target, frame: Open_Frame, region: Region, done: ^Completion) -> Error {
	if t == nil || frame.command == nil || frame.encoder == nil || frame.target == nil || done == nil {
		return .Invalid_Argument
	}
	if state := compositor_state(c); state != .None {
		return state
	}
	if t.tex == nil || t.writers != 0 {
		return .Invalid_Use
	}
	if !target_owned(c, t) {
		return .Incompatible
	}
	if len(region.clips) == 0 || len(region.clips) > MAX_REGION_CLIPS {
		return .Invalid_Argument
	}
	NS.scoped_autoreleasepool()
	size, compatible := region_target(c, t, frame)
	if !compatible {
		return .Incompatible
	}
	full := gpu.Rect{0, 0, frame.logical.x, frame.logical.y}
	if !gpu.rect_valid(full) || !gpu.rect_valid(region.bounds) {
		return .Invalid_Argument
	}
	for clip in region.clips {
		if !gpu.rect_valid(clip) {
			return .Invalid_Argument
		}
	}
	b := region.bounds
	x, x_ok := snap_range(b.x, b.width, frame.logical.x, size.x)
	y, y_ok := snap_range(b.y, b.height, frame.logical.y, size.y)
	if !x_ok || !y_ok {
		return .Invalid_Argument
	}
	if c.region == nil {
		pipeline, err := build_pipeline(c.device, REGION_SOURCE, NS.AT("region_vertex"), NS.AT("region_fragment"))
		if err != .None {
			return err
		}
		c.region = pipeline
	}
	if hook_fire(.Attach) || !attach_guarded(frame.command, done) {
		return .Encoding
	}
	hook_count(.Region_Attach)

	extent := [2]int{x.hi - x.lo, y.hi - y.lo}
	sharp := placement.exact(extent.x, t.size.x) && placement.exact(extent.y, t.size.y)
	constants := Region_Constants {
		dest   = {i32(x.lo), i32(y.lo), i32(extent.x), i32(extent.y)},
		source = {i32(t.size.x), i32(t.size.y), i32(sharp), 0},
	}
	enc := frame.encoder
	gpu.restore_full(enc, size)
	enc->setRenderPipelineState(c.region)
	enc->setFragmentBytes(([^]byte)(&constants)[:size_of(constants)], 0)
	enc->setFragmentTexture(t.tex, 0)
	for clip in region.clips {
		cx := placement.cover(x, clip_range(clip.x, clip.width, frame.logical.x, size.x))
		cy := placement.cover(y, clip_range(clip.y, clip.height, frame.logical.y, size.y))
		// set_clip refuses an empty box.
		if gpu.set_clip(enc, size, {left = cx.lo, top = cy.lo, right = cx.hi, bottom = cy.hi}) {
			enc->drawPrimitives(.Triangle, 0, 3)
			hook_count(.Region_Draw)
		}
	}
	gpu.reset_clip(enc, size)
	return .None
}

@(private)
snap_range :: proc(origin, extent, length: f64, pixels: int) -> (r: placement.Range, ok: bool) {
	r.lo = placement.snap(origin, length, pixels) or_return
	r.hi = placement.snap(origin + extent, length, pixels) or_return
	return r, true
}

// Limited to the target, so a clip may be arbitrarily large.
@(private)
clip_range :: proc(origin, extent, length: f64, pixels: int) -> placement.Range {
	return {gpu.edge_to_pixel(origin, length, pixels), gpu.edge_to_pixel(origin + extent, length, pixels)}
}

// region_target validates the borrowed destination and returns its extent.
@(private)
region_target :: proc(c: ^Compositor, t: ^Target, frame: Open_Frame) -> (size: Size, ok: bool) {
	w, h := frame.target->width(), frame.target->height()
	if !raw_extent_ok(w, h) {
		return {}, false
	}
	size = {int(w), int(h)}
	// The command must keep the source texture alive by itself.
	if frame.command->commandQueue() != c.queue || !bool(frame.command->retainedReferences()) {
		return {}, false
	}
	if gpu.check_overlay(c.renderer, frame.command, frame.target, size) != .None {
		return {}, false
	}
	if !gpu.owns_encoder(c.renderer, frame.encoder) || aliases(frame.target, t.tex) {
		return {}, false
	}
	return size, true
}
