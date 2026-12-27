#+test
#+build darwin
package gekko_images

// Counts the source texture property messages emit_draws really sends. Sources and encoder
// are Objective-C objects of classes made here, so every message is observed; painter and
// target are real.

import "base:intrinsics"
import "core:fmt"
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

// Refuses the nth method install or the nth +new, counting from one, and counts what the
// fixture did.
@(private = "file")
Probe :: struct {
	refuse_install, refuse_new: int,
	installs, news:             int,
	releases, disposed:         int,
}

@(private = "file")
make_class :: proc(p: ^Probe, name: cstring, methods: []Method) -> ObjC.Class {
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), name, 0)
	if cls == nil {
		return nil
	}
	for m in methods {
		p.installs += 1
		installed: ObjC.BOOL
		if p.installs != p.refuse_install {
			installed = ObjC.class_addMethod(cls, ObjC.sel_registerName(m.name), auto_cast m.imp, m.types)
		}
		if !installed {
			ObjC.objc_disposeClassPair(cls) // never registered
			p.disposed += 1
			return nil
		}
	}
	ObjC.objc_registerClassPair(cls)
	return cls
}

@(private = "file")
new_object :: proc(p: ^Probe, cls: ObjC.Class) -> ^NS.Object {
	p.news += 1
	if p.news == p.refuse_new {
		return nil
	}
	return intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
}

// The counting sources and the recording encoder. fixture_destroy releases what was taken.
@(private = "file")
Fixture :: struct {
	first, second, encoder: ^NS.Object,
}

@(private = "file")
fixture_destroy :: proc(p: ^Probe, f: ^Fixture) {
	for object in ([3]^NS.Object{f.first, f.second, f.encoder}) {
		if object != nil {
			intrinsics.objc_send(nil, object, "release")
			p.releases += 1
		}
	}
	f^ = {}
}

@(private = "file")
fixture_build :: proc(p: ^Probe, f: ^Fixture, texture_name, encoder_name: cstring) -> bool {
	texture_class := make_class(
		p,
		texture_name,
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
	if texture_class == nil {
		return false
	}
	encoder_class := make_class(
		p,
		encoder_name,
		{
			{"device", rawptr(fake_encoder_device), "@@:"},
			{"setRenderPipelineState:", rawptr(fake_set_pipeline), "v@:@"},
			{"setFragmentTexture:atIndex:", rawptr(fake_set_texture), "v@:@Q"},
			{"setScissorRect:", rawptr(fake_set_scissor), "v@:{?=QQQQ}"},
			{"setVertexBytes:length:atIndex:", rawptr(fake_set_bytes), "v@:^vQQ"},
			{"drawPrimitives:vertexStart:vertexCount:instanceCount:", rawptr(fake_draw), "v@:QQQQ"},
		},
	)
	if encoder_class == nil {
		return false
	}
	// Each instance is owned by f as soon as it exists, so the caller's destroy releases it.
	if f.first = new_object(p, texture_class); f.first == nil {
		return false
	}
	if f.second = new_object(p, texture_class); f.second == nil {
		return false
	}
	f.encoder = new_object(p, encoder_class)
	return f.encoder != nil
}

@(private = "file")
INSTALLS :: 15

@(test)
test_fixture_refusals_register_nothing_and_leak_nothing :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	for nth in 1 ..= INSTALLS {
		p := Probe{refuse_install = nth}
		texture_name := fmt.ctprintf("GekkoRefusedTexture%d", nth)
		encoder_name := fmt.ctprintf("GekkoRefusedEncoder%d", nth)
		f: Fixture
		built := fixture_build(&p, &f, texture_name, encoder_name)
		testing.expectf(t, !built, "install %d refused: the fixture was built", nth)
		refused := texture_name if nth <= 9 else encoder_name
		testing.expectf(t, ObjC.objc_lookUpClass(refused) == nil, "install %d refused: %s is registered", nth, refused)
		testing.expectf(t, p.news == 0 && p.disposed == 1, "install %d refused: %d instances asked, %d pairs disposed", nth, p.news, p.disposed)
		fixture_destroy(&p, &f)
	}
	for nth in 1 ..= 3 {
		p := Probe{refuse_new = nth}
		f: Fixture
		built := fixture_build(&p, &f, fmt.ctprintf("GekkoShortTexture%d", nth), fmt.ctprintf("GekkoShortEncoder%d", nth))
		testing.expectf(t, !built, "new %d refused: the fixture was built", nth)
		fixture_destroy(&p, &f)
		testing.expectf(t, p.releases == nth - 1, "new %d refused: %d released, %d taken", nth, p.releases, nth - 1)
	}
	p: Probe
	f: Fixture
	testing.expect(t, fixture_build(&p, &f, "GekkoCleanTexture", "GekkoCleanEncoder"))
	fixture_destroy(&p, &f)
	testing.expect_value(t, [4]int{p.installs, p.news, p.releases, p.disposed}, [4]int{INSTALLS, 3, 3, 0})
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

	probe: Probe
	fixture: Fixture
	// Registered on the empty owner: a failed build releases whatever it took.
	defer fixture_destroy(&probe, &fixture)
	if !testing.expect(t, fixture_build(&probe, &fixture, "GekkoCountingTexture", "GekkoRecordingEncoder"), "fixture") {
		return
	}
	first, second, encoder := fixture.first, fixture.second, fixture.encoder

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
