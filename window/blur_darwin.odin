#+build darwin
package window

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

// Keep AppKit's behind-window blur. The Metal pass owns the window tint.
// AppKit recreates material layers on appearance changes, so stripping
// their additional fill only once at creation leaves a gray veil.
@(private = "file")
g_effect_class: NS.Class

@(private = "file")
g_effect_update: proc "c" (Id, NS.SEL)

@(private = "file")
clear_material_fill :: proc(layer: Id) {
	if layer == nil {return}
	intrinsics.objc_send(nil, layer, "setBackgroundColor:", rawptr(nil))
	// This optional desktop tint layer is an AppKit implementation detail.
	// Do not hide the backdrop layer or the independent Metal view.
	if string(ObjC.object_getClassName(auto_cast layer)) == "CAChameleonLayer" {
		intrinsics.objc_send(nil, layer, "setHidden:", bool(true))
		return
	}
	// Leave blur and unrelated filters in place. AppKit may add a
	// saturation adjustment as part of the material on each update.
	filters := intrinsics.objc_send(Id, layer, "filters")
	if filters != nil {
		count := intrinsics.objc_send(NS.UInteger, filters, "count")
		for i in NS.UInteger(0)..<count {
			filter := intrinsics.objc_send(Id, filters, "objectAtIndex:", i)
			desc := intrinsics.objc_send(Id, filter, "description")
			if desc == nil {continue}
			name := intrinsics.objc_send(cstring, desc, "UTF8String")
			if name == nil || !strings.contains(string(name), "Saturat") {continue}
			copy := intrinsics.objc_send(Id, filters, "mutableCopy")
			if copy == nil {break}
			intrinsics.objc_send(nil, copy, "removeObjectAtIndex:", i)
			intrinsics.objc_send(nil, layer, "setFilters:", copy)
			copy->release()
			break
		}
	}
	children := intrinsics.objc_send(Id, layer, "sublayers")
	if children == nil {return}
	n := intrinsics.objc_send(NS.UInteger, children, "count")
	for i in NS.UInteger(0)..<n {
		clear_material_fill(intrinsics.objc_send(Id, children, "objectAtIndex:", i))
	}
}

@(private = "file")
effect_update :: proc "c" (self: Id, sel: NS.SEL) {
	context = runtime.default_context()
	g_effect_update(self, sel)
	if bd_reduced_transparency() {return}
	clear_material_fill(intrinsics.objc_send(Id, self, "layer"))
}

// Main thread only. Registration failure preserves the stock AppKit effect.
@(private = "package")
blur_effect_class :: proc() -> NS.Class {
	if g_effect_class != nil {return g_effect_class}
	base := intrinsics.objc_find_class("NSVisualEffectView")
	if base == nil {return nil}
	sel := ObjC.sel_registerName("updateLayer")
	m := class_getInstanceMethod(base, sel)
	if m == nil {return base}
	g_effect_update = auto_cast method_getImplementation(m)
	if g_effect_update == nil {return base}
	cls := ObjC.objc_allocateClassPair(base, "GekkoBackdropEffect", 0)
	if cls == nil {return base}
	if !bool(ObjC.class_addMethod(cls, sel, auto_cast effect_update, "v@:")) {
		ObjC.objc_disposeClassPair(cls)
		return base
	}
	ObjC.objc_registerClassPair(cls)
	g_effect_class = cls
	return cls
}
