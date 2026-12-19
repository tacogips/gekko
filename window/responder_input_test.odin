#+build darwin
package window

import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"

@(test)
responder_distinguishes_primary_and_secondary :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	Case :: struct {name: cstring, event: AK.EventType, kind: Pointer_Kind, button: int}
	for c in ([]Case{
		{"mouseDown:",.LeftMouseDown,.Down,0},
		{"mouseDragged:",.LeftMouseDragged,.Drag,0},
		{"mouseUp:",.LeftMouseUp,.Up,0},
		{"mouseMoved:",.MouseMoved,.Move,0},
		{"rightMouseDown:",.RightMouseDown,.Down,1},
		{"rightMouseDragged:",.RightMouseDragged,.Drag,1},
		{"rightMouseUp:",.RightMouseUp,.Up,1},
	}) {
		e := AK.Event.mouseEventWithType(c.event,{}, {},0,0,nil,1,1,0)
		if !testing.expect(t,e != nil) {return}
		r := decode_responder(ObjC.sel_registerName(c.name),e,true)
		testing.expect_value(t,r.kind,.Pointer)
		testing.expect_value(t,r.button,c.button)
		testing.expect_value(t,r.pointer.kind,c.kind)
		if c.button == 0 {
			testing.expect_value(t,r.pressed,u64(1) if c.kind == .Down || c.kind == .Drag else u64(0))
		}
		testing.expect_value(t,decode_responder(ObjC.sel_registerName("keyDown:"),e,true).kind,.Ignored)
	}
}
