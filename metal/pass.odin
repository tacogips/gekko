#+build darwin
package gekko_metal

// The attachment and extent checks of the passes that borrow a host descriptor, and (test
// builds only, so importers see it under `odin test`) the matrix of pass shapes they judge.

import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

// Attachment and extent checks shared by the passes that borrow a host descriptor. They only
// read; callers keep their own order, errors and store rules.

// How an unused attachment is judged: surface and blur look only at its texture.
Unused_Check :: enum u8 {
	Texture_And_Resolve,
	Texture_Only,
}

// Attachment at level, slice and depth plane zero.
attachment_is_base_level :: proc(att: ^MTL.RenderPassColorAttachmentDescriptor) -> bool {
	return att->level() == 0 && att->slice() == 0 && att->depthPlane() == 0
}

// Colors one to seven, depth and stencil hold nothing. `colors` is the caller's borrowed array.
unused_attachments_empty :: proc(rpd: ^MTL.RenderPassDescriptor, colors: ^MTL.RenderPassColorAttachmentDescriptorArray, check: Unused_Check) -> bool {
	for i in 1 ..< 8 {
		extra := colors->object(NS.UInteger(i))
		if extra->texture() != nil || check == .Texture_And_Resolve && extra->resolveTexture() != nil {
			return false
		}
	}
	if check == .Texture_Only {
		return rpd->depthAttachment()->texture() == nil && rpd->stencilAttachment()->texture() == nil
	}
	depth, stencil := rpd->depthAttachment(), rpd->stencilAttachment()
	return depth->texture() == nil && depth->resolveTexture() == nil &&
		stencil->texture() == nil && stencil->resolveTexture() == nil
}

// Overrides are zero or match `w` by `h`, with no layering and no rate map.
render_area_matches :: proc(rpd: ^MTL.RenderPassDescriptor, w, h: NS.UInteger) -> bool {
	rw, rh := rpd->renderTargetWidth(), rpd->renderTargetHeight()
	return (rw == 0 || rw == w) && (rh == 0 || rh == h) &&
		rpd->renderTargetArrayLength() <= 1 && rpd->rasterizationRateMap() == nil
}

when ODIN_TEST {
	Pass_Case :: enum {
		Valid,
		Override_Match,
		Override_Mismatch,
		Layered,
		Level,
		Slice,
		Color_Resolve, // attachment zero resolves
		Color1_Texture,
		Color1_Resolve, // resolve only, no texture
		Depth_Texture,
		Depth_Resolve,
		Stencil_Texture,
		Stencil_Resolve,
	}

	// A fresh BGRA8 render target of the given extent, owned by the caller.
	pass_case_texture :: proc(device: ^MTL.Device, w, h: int) -> ^MTL.Texture {
		desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
		desc->setUsage({.RenderTarget, .ShaderRead})
		desc->setStorageMode(.Private)
		return device->newTextureWithDescriptor(desc)
	}

	// Mutates a descriptor whose attachment zero is already a `w` by `h` target.
	pass_case_apply :: proc(rpd: ^MTL.RenderPassDescriptor, c: Pass_Case, extra: ^MTL.Texture, w, h: int) {
		colors := rpd->colorAttachments()
		switch c {
		case .Valid:
		case .Override_Match:
			rpd->setRenderTargetWidth(NS.UInteger(w))
			rpd->setRenderTargetHeight(NS.UInteger(h))
		case .Override_Mismatch:
			rpd->setRenderTargetWidth(NS.UInteger(w + 1))
		case .Layered:
			rpd->setRenderTargetArrayLength(2)
		case .Level:
			colors->object(0)->setLevel(1)
		case .Slice:
			colors->object(0)->setSlice(1)
		case .Color_Resolve:
			colors->object(0)->setResolveTexture(extra)
		case .Color1_Texture:
			colors->object(1)->setTexture(extra)
		case .Color1_Resolve:
			colors->object(1)->setResolveTexture(extra)
		case .Depth_Texture:
			rpd->depthAttachment()->setTexture(extra)
		case .Depth_Resolve:
			rpd->depthAttachment()->setResolveTexture(extra)
		case .Stencil_Texture:
			rpd->stencilAttachment()->setTexture(extra)
		case .Stencil_Resolve:
			rpd->stencilAttachment()->setResolveTexture(extra)
		}
	}

	// Only surface and blur ignore a resolve texture on an otherwise unused attachment.
	pass_case_accepted :: proc(c: Pass_Case, textures_only: bool) -> bool {
		#partial switch c {
		case .Valid, .Override_Match:
			return true
		case .Color1_Resolve, .Depth_Resolve, .Stencil_Resolve:
			return textures_only
		}
		return false
	}
}
