#+test
#+build darwin
// A consumer that vendors its own Raven: it imports every public Gekko package
// next to a second copy of quint-odin and runs odin test. The check passes
// -collection:gekko=<checkout> -collection:raven=<its own copy>, and compares
// this import list with the public packages of the checkout.
package consumer_gaps

import "core:testing"
import q "raven:quint-odin"

import ax "gekko:accessibility"
import _ "gekko:accessibility/nodes"
import _ "gekko:accessibility/press"
import _ "gekko:atlas"
import _ "gekko:bridge"
import _ "gekko:color"
import _ "gekko:dialogs"
import _ "gekko:dialogs/file_sheet"
import _ "gekko:dialogs/file_sheet/state"
import _ "gekko:dialogs/state"
import _ "gekko:gpu"
import _ "gekko:gputest"
import _ "gekko:gputest/frame"
import _ "gekko:gputest/lifecycle"
import codec "gekko:image_codec"
import _ "gekko:image_codec/container"
import _ "gekko:image_codec/svg"
import _ "gekko:image_codec/svg/markup"
import _ "gekko:image_codec/texture"
import _ "gekko:images"
import _ "gekko:ime"
import _ "gekko:layout"
import _ "gekko:metal"
import _ "gekko:native_menu"
import _ "gekko:overlay"
import _ "gekko:pasteboard"
import _ "gekko:paths"
import _ "gekko:pixel_buffer"
import _ "gekko:pixel_buffer/decisions"
import popup "gekko:popup"
import _ "gekko:projected"
import _ "gekko:projected/lifetime"
import _ "gekko:quad_store"
import _ "gekko:region_blur"
import _ "gekko:region_blur/lifetime"
import _ "gekko:scene_paint"
import _ "gekko:shapes"
import _ "gekko:spawn_attrs"
import _ "gekko:status_item"
import _ "gekko:status_item/state"
import _ "gekko:surface"
import _ "gekko:surface/placement"
import text "gekko:text"
import _ "gekko:text_field"
import _ "gekko:text_index"
import _ "gekko:text_panes"
import _ "gekko:ui"
import _ "gekko:window"
import _ "gekko:window/backdrop"
import _ "gekko:window/fixture"
import _ "gekko:window/fixture/policy"
import _ "gekko:window/retirement"

@(test)
every_public_package_beside_another_runner :: proc(t: ^testing.T) {
	value: q.Value
	testing.expect(t, value == nil)
	element := ax.Element{role = .Group}
	testing.expect_value(t, element.parent, u64(0))
	testing.expect(t, popup.Outside.Pass_Keep != .Keep)
	font: text.Font
	_, err := text.fit("a", &font, 1)
	testing.expect_value(t, err, text.Error.Not_Ready)
	options := codec.Options{orientation = .Given, given_orientation = 6}
	testing.expect_value(t, options.given_orientation, u8(6))
}
