#+build darwin
package gekko_pixel_buffer

// Private full-target sampling pipelines. Straight alpha multiplies RGB by source alpha;
// premultiplied alpha adds RGB directly. Alpha is As + Ad * (1 - As) in both modes.

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import m "../metal"

@(private)
SHADER_SOURCE :: #load("draw.metal", string)

// Builds both pipelines on `device`. Returns +1 pipelines and the 1-based obligation that
// failed (0 none): 3 is reserved for the cache, 4 and 5 for the two pipelines. Temporaries
// are released on every path.
@(private)
make_pipelines :: proc(device: ^MTL.Device, f: ^Fault_Plan) -> (straight, premultiplied: ^MTL.RenderPipelineState, failed_at: u8) {
	NS.scoped_autoreleasepool()
	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	if src == nil {return nil, nil, 4}
	library, _ := device->newLibraryWithSource(src, nil)
	src->release()
	if library == nil {return nil, nil, 4}
	defer library->release()
	vfn := library->newFunctionWithName(NS.AT("pixel_buffer_vertex"))
	if vfn == nil {return nil, nil, 4}
	defer vfn->release()
	ffn := library->newFunctionWithName(NS.AT("pixel_buffer_fragment"))
	if ffn == nil {return nil, nil, 4}
	defer ffn->release()

	// Object allocation failure of the descriptor is Allocation (code 7), not a pipeline error.
	desc: ^MTL.RenderPipelineDescriptor
	if !should_fail(&f.descriptor) {
		desc = MTL.RenderPipelineDescriptor.alloc()->init()
	}
	if desc == nil {return nil, nil, 7}
	defer desc->release()
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(m.PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)

	err: ^NS.Error
	att->setSourceRGBBlendFactor(.SourceAlpha)
	if !should_fail(&f.pipeline_a) {
		straight = device->newRenderPipelineStateWithDescriptor_error(desc, &err)
	}
	if straight == nil {return nil, nil, 4}
	// Pipeline A is a real +1 from here: count it, and count its release on rollback.
	bump(&totals.pipelines_made)
	att->setSourceRGBBlendFactor(.One)
	if !should_fail(&f.pipeline_b) {
		premultiplied = device->newRenderPipelineStateWithDescriptor_error(desc, &err)
	}
	if premultiplied == nil {
		straight->release()
		bump(&totals.pipelines_released)
		return nil, nil, 5
	}
	bump(&totals.pipelines_made)
	return straight, premultiplied, 0
}
