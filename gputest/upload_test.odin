#+build darwin
#+test
package gputest

import "core:testing"
import MTL "vendor:darwin/Metal"

@(test)
read_immutable_upload :: proc(t: ^testing.T) {
	f: Fixture
	if !testing.expect_value(t, init(&f), Status.Ok) {return}
	defer testing.expect_value(t, destroy(&f), Status.Ok)
	src := [8]u8{12, 23, 34, 255, 45, 56, 67, 78}
	dst: [8]u8
	tex := new_texture(&f, {1, 2}, .RGBA8Unorm, {.ShaderRead}, .Shared)
	if !testing.expect(t, tex != nil) {return}
	defer drop_texture(&f, &tex)
	region := MTL.Region{size = {1, 2, 1}}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, &src, 4)
	testing.expect_value(t, read_upload_rgba8(nil, tex, {1, 2}, dst[:]), Status.Owner)
	testing.expect_value(t, read_upload_rgba8(&f, nil, {1, 2}, dst[:]), Status.Bad_Input)
	testing.expect_value(t, read_upload_rgba8(&f, tex, {1, 2}, dst[:7]), Status.Bad_Input)
	testing.expect_value(t, read_upload_rgba8(&f, tex, {2, 1}, dst[:]), Status.Bad_Input)
	testing.expect_value(t, read_upload_rgba8(&f, tex, {max(int), 2}, dst[:]), Status.Bad_Input)
	for format in ([?]MTL.PixelFormat{.BGRA8Unorm, .RGBA8Unorm}) {
		mode := MTL.StorageMode.Shared if format == .BGRA8Unorm else MTL.StorageMode.Private
		bad := new_texture(&f, {1, 2}, format, {.ShaderRead}, mode)
		if !testing.expect(t, bad != nil) {return}
		defer drop_texture(&f, &bad)
		testing.expect_value(t, read_upload_rgba8(&f, bad, {1, 2}, dst[:]), Status.Bad_Input)
	}
	testing.expect(t, dst == [8]u8{})
	testing.expect_value(t, native_counts(&f).copies, 0)
	testing.expect_value(t, read_upload_rgba8(&f, tex, {1, 2}, dst[:]), Status.Ok)
	testing.expect(t, dst == src)
	testing.expect_value(t, native_counts(&f).copies, 1)
}
