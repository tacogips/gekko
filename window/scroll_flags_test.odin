#+build darwin
#+test
package window

import "core:testing"
import CG "core:sys/darwin/CoreGraphics"
import CF "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"

@(test)
synthetic_scroll_replaces_inherited_keyboard_state :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	event := CG.EventCreateScrollWheelEvent2(nil, .Pixel, 2, -120, 0, 0)
	if !testing.expect(t,event != nil) {return}
	defer CF.Release(auto_cast event)
	for bits in 0..<256 {
		CG.EventSetFlags(event,{.FlagMaskCommand,.FlagMaskControl})
		want := transmute(Modifiers)u8(bits)
		set_scroll_modifiers(event,want)
		native := AK.Event.eventWithCGEvent(event)
		if !testing.expect(t,native != nil) {return}
		testing.expect(t,modifiers_from_flags(transmute(u64)native->modifierFlags()) == want)
		testing.expect(t,native->scrollingDeltaY() == -120)
	}
}
