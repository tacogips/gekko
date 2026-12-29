#+build darwin
package main

import "base:intrinsics"
import "core:fmt"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import panes "../../../text_panes"

main :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	defer pool->drain()

	base := intrinsics.objc_find_class("NSView")
	assert(base != nil)
	collision := ObjC.objc_allocateClassPair(base, "GekkoTextPane", 0)
	assert(collision != nil)
	ObjC.objc_registerClassPair(collision)

	root := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(base)), "new")
	assert(root != nil)
	defer root->release()
	g: panes.Group
	err := panes.group_init(&g, rawptr(root), {wake = proc(_: rawptr) {}})
	if err != .Class || g.root != nil {
		fmt.eprintfln("expected an unpublished group after class refusal, got %v", err)
		os.exit(1)
	}
	fmt.println("PANE CLASS REFUSAL PASS")
}
