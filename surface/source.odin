#+build darwin
package gekko_surface

// A copyable token for one texture allocation, for consumers that sample a target.
// ensure replaces the texture and its serial together, so a token taken before a
// resize, a release or a compositor reinitialization is rejected by borrow. The
// target and compositor storage must stay addressable while a token is used.

import gpu "../gpu"

Source :: struct {
	target:   ^Target,
	owner_id: u64,
	serial:   u64,
}

// Borrowed for immediate use; nothing is retained for the caller.
View :: struct {
	renderer: ^gpu.Renderer,
	texture:  ^gpu.Texture,
	size:     Size,
}

source :: proc(c: ^Compositor, t: ^Target) -> (Source, Error) {
	if t == nil {
		return {}, .Invalid_Argument
	}
	if err := compositor_state(c); err != .None {
		return {}, err
	}
	if t.tex == nil {
		return {}, .Invalid_Use
	}
	if !target_owned(c, t) {
		return {}, .Incompatible
	}
	return Source{target = t, owner_id = t.owner_id, serial = t.serial}, .None
}

borrow :: proc(s: Source) -> (View, Error) {
	t := s.target
	if t == nil {
		return {}, .Invalid_Argument
	}
	if t.tex == nil || t.owner_id != s.owner_id || t.serial != s.serial {
		return {}, .Incompatible
	}
	c := t.owner
	if c == nil {
		return {}, .Incompatible
	}
	if err := compositor_state(c); err != .None {
		return {}, err
	}
	if !target_owned(c, t) {
		return {}, .Incompatible
	}
	return View{renderer = c.renderer, texture = t.tex, size = t.size}, .None
}
