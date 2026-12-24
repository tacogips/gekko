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
