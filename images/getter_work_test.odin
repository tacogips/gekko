#+test
#+build darwin
package gekko_images

// Counts the source texture property messages emit_draws really sends. Sources and encoder
// are Objective-C objects of classes made here, so every message is observed; painter and
// target are real.

import "base:intrinsics"
import "core:log"
import "core:mem"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import MTL "vendor:darwin/Metal"

@(private = "file")
source_gets: int
@(private = "file")
source_device: ^MTL.Device

@(private = "file")
Encoded :: struct {
	pipelines, textures, scissors, uploads, draws: int,
	bound:   ^MTL.Texture,
	scissor: MTL.ScissorRect,
}

@(private = "file")
encoded: Encoded

@(private = "file")
fake_device :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ^MTL.Device {
	source_gets += 1
	return source_device
}

@(private = "file")
fake_dimension :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.UInteger {
	source_gets += 1
	return 8
}

@(private = "file")
fake_type :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> MTL.TextureType {
	source_gets += 1
	return ._2D
}

@(private = "file")
fake_samples :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.UInteger {
	source_gets += 1
	return 1
}

@(private = "file")
fake_storage :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> MTL.StorageMode {
	source_gets += 1
	return .Shared
}

@(private = "file")
fake_format :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> MTL.PixelFormat {
	source_gets += 1
	return .RGBA8Unorm
}

@(private = "file")
fake_usage :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> MTL.TextureUsage {
	source_gets += 1
	return {.ShaderRead}
}

@(private = "file")
fake_framebuffer_only :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.BOOL {
	source_gets += 1
	return false
}

@(private = "file")
fake_encoder_device :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ^MTL.Device {
	return source_device
}

@(private = "file")
fake_set_pipeline :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, state: ^MTL.RenderPipelineState) {
	encoded.pipelines += 1
}

@(private = "file")
fake_set_texture :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, texture: ^MTL.Texture, index: NS.UInteger) {
	encoded.textures += 1
	encoded.bound = texture
}

@(private = "file")
fake_set_scissor :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, rect: MTL.ScissorRect) {
	encoded.scissors += 1
	encoded.scissor = rect
}

@(private = "file")
fake_set_bytes :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, bytes: rawptr, length, index: NS.UInteger) {
	encoded.uploads += 1
}

@(private = "file")
fake_draw :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, type: MTL.PrimitiveType, start, count, instances: NS.UInteger) {
	encoded.draws += 1
}

@(private = "file")
Method :: struct {
	name:  cstring,
	imp:   rawptr,
	types: cstring,
}

@(private = "file")
make_class :: proc(name: cstring, methods: []Method) -> ObjC.Class {
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), name, 0)
	if cls == nil {
		return nil
	}
	for m in methods {
		ObjC.class_addMethod(cls, ObjC.sel_registerName(m.name), auto_cast m.imp, m.types)
	}
	ObjC.objc_registerClassPair(cls)
	return cls
}

@(test)
test_emission_queries_each_source_once :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil, "no Metal device (the suite never skips)") {
		return
	}
	defer device->release()
	source_device = device
	painter, painter_err := painter_create(device)
	if !testing.expect_value(t, painter_err, Error.None) {
		return
	}
	defer painter_destroy(&painter)

	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, 64, 64, false)
	if !testing.expect(t, desc != nil, "target descriptor") {
		return
	}
	desc->setUsage({.RenderTarget})
	desc->setStorageMode(.Private)
	target := device->newTextureWithDescriptor(desc)
	if !testing.expect(t, target != nil, "target") {
		return
	}
	defer target->release()

	texture_class := make_class(
		"GekkoCountingTexture",
		{
			{"device", rawptr(fake_device), "@@:"},
			{"width", rawptr(fake_dimension), "Q@:"},
			{"height", rawptr(fake_dimension), "Q@:"},
			{"textureType", rawptr(fake_type), "Q@:"},
			{"sampleCount", rawptr(fake_samples), "Q@:"},
			{"storageMode", rawptr(fake_storage), "Q@:"},
			{"pixelFormat", rawptr(fake_format), "Q@:"},
			{"usage", rawptr(fake_usage), "Q@:"},
			{"isFramebufferOnly", rawptr(fake_framebuffer_only), "B@:"},
		},
	)
	encoder_class := make_class(
		"GekkoRecordingEncoder",
		{
			{"device", rawptr(fake_encoder_device), "@@:"},
			{"setRenderPipelineState:", rawptr(fake_set_pipeline), "v@:@"},
			{"setFragmentTexture:atIndex:", rawptr(fake_set_texture), "v@:@Q"},
			{"setScissorRect:", rawptr(fake_set_scissor), "v@:{?=QQQQ}"},
			{"setVertexBytes:length:atIndex:", rawptr(fake_set_bytes), "v@:^vQQ"},
			{"drawPrimitives:vertexStart:vertexCount:instanceCount:", rawptr(fake_draw), "v@:QQQQ"},
		},
	)
	if !testing.expect(t, texture_class != nil && encoder_class != nil, "classes") {
		return
	}
	new_object :: proc(cls: ObjC.Class) -> ^NS.Object {
		return intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
	}
	first := new_object(texture_class)
	second := new_object(texture_class)
	encoder := new_object(encoder_class)
	if !testing.expect(t, first != nil && second != nil && encoder != nil, "instances") {
		return
	}
	defer intrinsics.objc_send(nil, first, "release")
	defer intrinsics.objc_send(nil, second, "release")
	defer intrinsics.objc_send(nil, encoder, "release")

	// Pairs of the same texture, then the other; every third entry is a miss.
	draws: [1024]Draw
	for &d, i in draws {
		d = {
			texture = (^MTL.Texture)(rawptr(first if (i / 2) % 2 == 0 else second)),
			bounds  = {4, 4, 16, 16},
			clip    = {0, 0, 64, 64} if i % 3 != 2 else {40, 40, 8, 8},
		}
	}
	hits, texture_changes := 0, 0
	last: ^MTL.Texture
	for d, i in draws {
		if i % 3 == 2 {
			continue
		}
		hits += 1
		if d.texture != last {
			texture_changes += 1
			last = d.texture
		}
	}
	enc := (^MTL.RenderCommandEncoder)(rawptr(encoder))

	source_gets = 0
	testing.expect_value(t, validate_draws(&painter, target, {64, 64}, draws[:]), Error.None)
	preflight := source_gets

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	stats: Stats
	encoded = {}
	source_gets = 0
	{
		context.allocator = mem.tracking_allocator(&track)
		context.temp_allocator = mem.tracking_allocator(&track)
		testing.expect_value(t, emit_draws(&painter, enc, target, {64, 64}, draws[:], &stats), Error.None)
	}
	emission := source_gets
	log.infof("source getters: preflight %d, emit_draws %d, second pass %d", preflight, emission, emission - preflight)
	testing.expect_value(t, preflight, 9 * len(draws))
	testing.expect_value(t, emission, 9 * len(draws))
	testing.expect_value(t, emission - preflight, 0)
	testing.expect_value(t, track.total_allocation_count, 0)

	testing.expect_value(t, stats, Stats{u64(hits), u64(hits), 1, u64(texture_changes), 2})
	testing.expect_value(t, encoded.draws, hits)
	testing.expect_value(t, encoded.uploads, hits)
	testing.expect_value(t, encoded.pipelines, 1)
	testing.expect_value(t, encoded.textures, texture_changes)
	testing.expect_value(t, encoded.bound, draws[1022].texture)
	testing.expect_value(t, encoded.scissors, 2)
	testing.expect_value(t, encoded.scissor, MTL.ScissorRect{0, 0, 64, 64})

	// An invalid last entry is refused before anything is encoded or counted.
	draws[len(draws) - 1].bounds.width = 0
	encoded = {}
	stats = {9, 8, 7, 6, 5}
	testing.expect_value(t, emit_draws(&painter, enc, target, {64, 64}, draws[:], &stats), Error.Bad_Input)
	testing.expect_value(t, encoded, Encoded{})
	testing.expect_value(t, stats, Stats{9, 8, 7, 6, 5})
}
