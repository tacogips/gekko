#+build darwin
package gekko_shapes

import gpu "../gpu"
import gm "../metal"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

@(private)
SHADER_SOURCE :: #load("shapes.metal", string)

// Inst mirrors the MSL Inst: five float4 and one uint4, 96 bytes.
Inst :: struct #align (16) {
	box:   [4]f32,
	clip:  [4]f32,
	color: [4]f32,
	a:     [4]f32,
	b:     [4]f32,
	meta:  [4]u32,
}
#assert(size_of(Inst) == 96)
#assert(offset_of(Inst, clip) == 16)
#assert(offset_of(Inst, color) == 32)
#assert(offset_of(Inst, a) == 48)
#assert(offset_of(Inst, b) == 64)
#assert(offset_of(Inst, meta) == 80)

// Frame_Constants mirrors the MSL Frame (setVertexBytes slot 1).
@(private)
Frame_Constants :: struct #align (16) {
	size: [2]f32,
	base: u32,
	pad:  u32,
}
#assert(size_of(Frame_Constants) == 16)

Shape :: enum u32 {
	Fill   = 0,
	Border = 1,
	Round_Line = 2,
	Butt_Line = 3,
	Arc    = 4,
	Shadow = 5,
}

// Single owner. The renderer outlives this painter. Retire every frame
// referencing the current upload before replacing the records or destroying it.
Painter :: struct {
	renderer: ^gpu.Renderer,
	pipeline: ^MTL.RenderPipelineState,
	buffer:   ^MTL.Buffer,
	mapped:   [^]Inst, // valid until buffer release
	capacity: int, // bytes
	count:    int, // initialized records
}

init :: proc(p: ^Painter, r: ^gpu.Renderer) -> bool {
	if p == nil || p.pipeline != nil || !gpu.ready(r) {return false}
	NS.scoped_autoreleasepool()
	device := gpu.borrow_device(r)
	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	if src == nil {
		return false
	}
	options := MTL.CompileOptions.alloc()->init()
	if options == nil {
		src->release()
		return false
	}
	options->setFastMathEnabled(false)
	library, _ := device->newLibraryWithSource(src, options)
	options->release()
	src->release()
	if library == nil {
		return false
	}
	vfn := library->newFunctionWithName(NS.AT("shape_vertex"))
	ffn := library->newFunctionWithName(NS.AT("shape_fragment"))
	library->release()
	if vfn == nil || ffn == nil {
		if vfn != nil {
			vfn->release()
		}
		if ffn != nil {
			ffn->release()
		}
		return false
	}
	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	if desc == nil {
		vfn->release()
		ffn->release()
		return false
	}
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(gm.PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceRGBBlendFactor(.SourceAlpha)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	pipe_err: ^NS.Error
	pipeline := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	desc->release()
	vfn->release()
	ffn->release()
	if pipeline == nil {
		return false
	}
	p.pipeline = pipeline
	p.renderer = r
	return true
}

destroy :: proc(p: ^Painter) {
	if p == nil {return}
	if p.buffer != nil {p.buffer->release()}
	if p.pipeline != nil {p.pipeline->release()}
	p^ = {}
}

Upload_Error :: enum {None, Limit, Failed}

// Copy exactly the initialized records into reusable shared storage.
// A failed resize leaves the last successful upload intact.
upload :: proc(p: ^Painter, records: []Inst) -> (grew: bool, err: Upload_Error) {
	if p == nil || p.pipeline == nil {return false, .Failed}
	n := len(records)
	if n == 0 {
		p.count = 0
		return false, .None
	}
	if n > min(int(max(u32)), max(int) / size_of(Inst)) {return false, .Limit}
	bytes := n * size_of(Inst)
	if p.capacity < bytes {
		NS.scoped_autoreleasepool()
		device := gpu.borrow_device(p.renderer)
		limit := int(min(uint(device->maxBufferLength()), uint(max(int))))
		if bytes > limit {return false, .Limit}
		want := min(limit, max(4096, bytes, min(p.capacity, max(int) / 2) * 2))
		next := device->newBufferWithLength(NS.UInteger(want), MTL.ResourceOptions{})
		if next == nil {return false, .Failed}
		mapped := ([^]Inst)(next->contents())
		if mapped == nil {
			next->release()
			return false, .Failed
		}
		if p.buffer != nil {p.buffer->release()}
		p.buffer, p.capacity, p.mapped = next, want, mapped
		grew = true
	}
	copy(p.mapped[:n], records)
	p.count = n
	return grew, .None
}

// One instanced strip per contiguous span. No new buffer, encoder or submission.
// The caller supplies a full viewport and scissor for this pixel extent.
emit :: proc(p: ^Painter, enc: ^gpu.Encoder, pixels: [2]int, first, count: int) -> bool {
	if p == nil || p.buffer == nil || p.pipeline == nil || enc == nil ||
	   pixels.x <= 0 || pixels.y <= 0 || first < 0 || count <= 0 ||
	   first > p.count || count > p.count - first || enc->device() != gpu.borrow_device(p.renderer) {
		return false
	}
	consts := Frame_Constants{size = {f32(pixels.x), f32(pixels.y)}, base = u32(first)}
	enc->setRenderPipelineState(p.pipeline)
	enc->setVertexBuffer(p.buffer, 0, 0)
	enc->setVertexBytes(&consts, size_of(Frame_Constants), 1)
	enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))
	return true
}
