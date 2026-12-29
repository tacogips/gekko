#+build darwin
package gekko_text_panes

import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ime "../ime"

@(private)
ax_string :: proc(str: string) -> rawptr {
	obj := NS.String.alloc()->initWithBytes(raw_data(str), NS.UInteger(len(str)), NS.UTF8StringEncoding)
	return rawptr(Object(obj)->autorelease()) if obj != nil else nil
}

@(private)
ax_pane :: proc "contextless" (self: rawptr) -> ^Pane {
	p := view_slot(self)^
	return p if p != nil && p.phase == .Open && p.part_count > 0 else nil
}

@(private)
imp_ax_element :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	return ax_pane(self) != nil
}

@(private)
imp_ax_role :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	return ax_string("AXTextArea") if ax_pane(self) != nil else nil
}

@(private)
imp_ax_label :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	p := ax_pane(self)
	return ax_string(p.name) if p != nil else nil
}

@(private)
imp_ax_frame :: proc "c" (self: rawptr, _: NS.SEL) -> NS.Rect {
	context = runtime.default_context()
	p := ax_pane(self)
	if p == nil do return {}
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	r := p.parts[0]
	left, top, right, bottom := r.x, r.y, r.x+r.w, r.y+r.h
	for q in p.parts[1:p.part_count] {
		left, top = min(left, q.x), min(top, q.y)
		right, bottom = max(right, q.x+q.w), max(bottom, q.y+q.h)
	}
	screen, ok := ime.view_to_screen(p.g.root, {left, top, right-left, bottom-top})
	if !ok do return {}
	return {{NS.Float(screen.x), NS.Float(screen.y)}, {NS.Float(screen.w), NS.Float(screen.h)}}
}

@(private)
imp_ax_value :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	p := ax_pane(self)
	if p == nil do return nil
	g := p.g
	g.moving += 1
	defer g.moving -= 1
	doc, ok := ime.view_document(self)
	return ax_string(doc.text) if ok && p.phase == .Open else nil
}

@(private)
imp_ax_count :: proc "c" (self: rawptr, _: NS.SEL) -> NS.UInteger {
	context = runtime.default_context()
	p := ax_pane(self)
	if p == nil do return 0
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	g := p.g
	g.moving += 1
	defer g.moving -= 1
	doc, ok := ime.view_document(self)
	if !ok || p.phase != .Open do return 0
	r, valid := ime.bytes_to_range(doc.text, 0, len(doc.text))
	return NS.UInteger(r.length) if valid else 0
}

@(private)
imp_ax_selected :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	p := ax_pane(self)
	if p == nil do return nil
	g := p.g
	g.moving += 1
	defer g.moving -= 1
	doc, ok := ime.view_document(self)
	if !ok || p.phase != .Open do return nil
	if _, valid := ime.bytes_to_range(doc.text, doc.sel_lo, doc.sel_hi); !valid do return nil
	return ax_string(doc.text[doc.sel_lo:doc.sel_hi])
}

@(private)
imp_ax_range :: proc "c" (self: rawptr, _: NS.SEL) -> NS._NSRange {
	context = runtime.default_context()
	missing := NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}
	p := ax_pane(self)
	if p == nil do return missing
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	g := p.g
	g.moving += 1
	defer g.moving -= 1
	doc, ok := ime.view_document(self)
	if !ok || p.phase != .Open do return missing
	r, valid := ime.bytes_to_range(doc.text, doc.sel_lo, doc.sel_hi)
	return {NS.UInteger(r.location), NS.UInteger(r.length)} if valid else missing
}

@(private)
imp_ax_focused :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	p := ax_pane(self)
	return p != nil && p.g.current == p.id
}

@(private)
imp_ax_set_focused :: proc "c" (self: rawptr, _: NS.SEL, on: bool) {
	context = runtime.default_context()
	p := ax_pane(self)
	if p == nil || !on do return
	context = p.g.ctx
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	focus(p.g, p.id)
}
