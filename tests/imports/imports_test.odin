#+build darwin
#+test
package imports

// Odin type-checks test declarations in imported packages during downstream
// tests. Import the public packages with the defaults a new application gets.
import "core:testing"
import _ "../../atlas"
import _ "../../bridge"
import _ "../../dialogs"
import _ "../../gpu"
import image_codec "../../image_codec"
import _ "../../image_codec/container"
import _ "../../image_codec/texture"
import _ "../../images"
import _ "../../ime"
import _ "../../layout"
import _ "../../pasteboard"
import _ "../../paths"
import _ "../../region_blur"
import _ "../../quad_store"
import _ "../../gputest"
import _ "../../shapes"
import spawn "../../spawn_attrs"
import _ "../../status_item"
import surface "../../surface"
import _ "../../text"
import _ "../../ui"
import _ "../../window"

@(test)
default_imports :: proc(t: ^testing.T) {
	testing.expect(t, !surface.SURFACE_TEST_HOOKS)
	testing.expect(t, !image_codec.IMAGE_CODEC_TEST_HOOKS)
}

// The public spawn-attribute lifecycle, with the native values read back. No process is started.
foreign import libSystem "system:System"

@(default_calling_convention = "c")
foreign libSystem {
	posix_spawnattr_getflags :: proc(attr: ^rawptr, flags: ^i16) -> i32 ---
	posix_spawnattr_getpgroup :: proc(attr: ^rawptr, group: ^i32) -> i32 ---
	posix_spawnattr_getsigdefault :: proc(attr: ^rawptr, set: ^u32) -> i32 ---
	posix_spawnattr_getsigmask :: proc(attr: ^rawptr, set: ^u32) -> i32 ---
}

@(test)
spawn_attribute_lifecycle :: proc(t: ^testing.T) {
	attrs: spawn.Attrs
	slot, err := spawn.attrs_borrow(&attrs)
	testing.expect(t, slot == nil)
	testing.expect_value(t, err.status, spawn.Status.Not_Initialized)
	testing.expect_value(t, spawn.attrs_destroy(&attrs), spawn.Error{})

	testing.expect_value(t, spawn.attrs_init(&attrs, spawn.DEFAULT_CONFIG), spawn.Error{})
	testing.expect_value(t, spawn.attrs_init(&attrs, spawn.DEFAULT_CONFIG).status, spawn.Status.Already_Initialized)
	slot, err = spawn.attrs_borrow(&attrs)
	testing.expect_value(t, err, spawn.Error{})
	testing.expect(t, slot == &attrs.native && slot^ != nil)
	flags: i16
	group: i32 = -1
	defaults, blocked: u32 = 0, 1
	testing.expect_value(t, posix_spawnattr_getflags(slot, &flags), 0)
	testing.expect_value(t, posix_spawnattr_getpgroup(slot, &group), 0)
	testing.expect_value(t, posix_spawnattr_getsigdefault(slot, &defaults), 0)
	testing.expect_value(t, posix_spawnattr_getsigmask(slot, &blocked), 0)
	testing.expect_value(t, flags, 0x400e)
	testing.expect_value(t, group, 0)
	testing.expect_value(t, defaults, 0xffff_ffff)
	testing.expect_value(t, blocked, 0)

	copied := attrs
	_, copy_err := spawn.attrs_borrow(&copied)
	testing.expect_value(t, copy_err.status, spawn.Status.Copied_Owner)
	testing.expect_value(t, spawn.attrs_destroy(&copied).status, spawn.Status.Copied_Owner)
	testing.expect_value(t, spawn.attrs_destroy(&attrs), spawn.Error{})
	testing.expect_value(t, spawn.attrs_destroy(&attrs), spawn.Error{})
	testing.expect(t, attrs.native == nil && attrs.self == nil)
}
