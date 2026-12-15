#+build darwin
package gputest

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import gpu "../gpu"

// Read one immutable CPU upload, such as images.upload_rgba8, into tightly
// packed RGBA rows. The caller holds a live lease and guarantees that no GPU
// writes or concurrent uploads have occurred. No ownership is transferred.
read_upload_rgba8 :: proc(f: ^Fixture, tex: ^gpu.Texture, size: [2]int, dst: []u8) -> Status {
	r := renderer(f)
	if r == nil {return .Owner}
	// An active scope refuses before arguments, faults, allocation, Metal or copies.
	if f.rec.scope != .None {return .Busy}
	if tex == nil || !axis_ok(size.x, size.y) {return .Bad_Input}
	plan := plan_readback(size.x, size.y)
	if plan.decision != .Ok {return .Overflow}
	if len(dst) != plan.packed {return .Bad_Input}
	if !gpu.owns_texture(r, tex) {return .Device_Mismatch}
	if tex->textureType() != ._2D || tex->pixelFormat() != .RGBA8Unorm ||
	   tex->sampleCount() != 1 || tex->mipmapLevelCount() != 1 ||
	   tex->width() != NS.UInteger(size.x) || tex->height() != NS.UInteger(size.y) ||
	   tex->usage() != (MTL.TextureUsage{.ShaderRead}) {
		return .Bad_Input
	}
	mode := tex->storageMode()
	if mode != .Shared && mode != .Managed {return .Bad_Input}
	region := MTL.Region{size = {NS.UInteger(size.x), NS.UInteger(size.y), 1}}
	tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(raw_data(dst), NS.UInteger(plan.row), region, 0)
	f.native.copies += 1
	return .Ok
}
