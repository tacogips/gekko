package backdrop

// Portable, allocation-free decisions for composited window backgrounds.
// See window/backdrop/design.md. This package imports no window, ui,
// scene_paint, Metal, Foundation or AppKit code: the Darwin helpers in
// `window` own every pointer and feed sampled capabilities here, and the
// Quint replay drives the same decisions without a window backend.

import "core:math"

// ---- consumer types -----------------------------------------------------------

Surface :: enum u8 {
	Opaque,
	Transparent,
	Blurred,
}

Backdrop_Request :: struct {
	surface:              Surface,
	transparent_titlebar: bool,
}

Backdrop_Fallback :: enum u8 {
	None,
	Reduced_Transparency,
	Unsupported_Material,
}

Appearance :: struct {
	valid:                bool,
	surface:              Surface,
	transparent_titlebar: bool,
	fallback:             Backdrop_Fallback,
}

surface_valid :: proc(s: Surface) -> bool {
	return s == .Opaque || s == .Transparent || s == .Blurred
}

// ---- resolution ---------------------------------------------------------------

// First match wins, mirroring the Lean `resolve`/`chrome` definitions.
// The returned Appearance is a candidate: `valid` is set, but it may only
// be published through `snapshot` once installation is verified.
resolve :: proc(req: Backdrop_Request, reduced, supported: bool) -> Appearance {
	if req.surface == .Opaque {
		return {valid = true, surface = .Opaque, transparent_titlebar = req.transparent_titlebar}
	}
	if reduced {
		return {valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency}
	}
	if req.surface == .Blurred && !supported {
		return {valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Unsupported_Material}
	}
	return {valid = true, surface = req.surface, transparent_titlebar = req.transparent_titlebar}
}

resolve_surface :: proc(s: Surface, reduced, supported: bool) -> (Surface, Backdrop_Fallback) {
	switch s {
	case .Opaque:
		return .Opaque, .None
	case .Transparent:
		if reduced {return .Opaque, .Reduced_Transparency}
		return .Transparent, .None
	case .Blurred:
		if reduced {return .Opaque, .Reduced_Transparency}
		if !supported {return .Opaque, .Unsupported_Material}
		return .Blurred, .None
	}
	return .Opaque, .Unsupported_Material
}

chrome :: proc(wanted: bool, fallback: Backdrop_Fallback) -> bool {
	return fallback == .None && wanted
}

// Sticky live downgrade: once reduced, a transmitting surface stays opaque
// until the next open. Mirrors the Lean `refresh`.
refresh :: proc(prev: Appearance, reduced: bool) -> Appearance {
	if reduced && prev.surface != .Opaque {
		return {valid = prev.valid, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency}
	}
	return prev
}

appearance_same :: proc(a, b: Appearance) -> bool {
	return a == b
}

// ---- ownership plans ------------------------------------------------------------

// One successful +1 or one installed hierarchy edge. Values match the
// Quint token numbering (1 window .. 7 content).
Token :: enum u8 {
	Window        = 1,
	Metal         = 2,
	Root          = 3,
	Effect        = 4,
	Effect_Parent = 5,
	Metal_Parent  = 6,
	Content       = 7,
}

// Effective surface that determines the ownership plan. An initial
// fallback publishes Opaque and therefore uses the solid plan; a live
// downgrade keeps the original plan (see `plan_surface` in the backend).
setup_count :: proc(s: Surface) -> int {
	switch s {
	case .Opaque:
		return 3
	case .Transparent:
		return 5
	case .Blurred:
		return 7
	}
	return 3
}

// The token at 0-based index i in the setup plan for s.
setup_token :: proc(s: Surface, i: int) -> (Token, bool) {
	if i < 0 || i >= setup_count(s) {return .Window, false}
	switch s {
	case .Opaque:
		switch i {
		case 0: return .Window, true
		case 1: return .Metal, true
		case: return .Content, true
		}
	case .Transparent:
		switch i {
		case 0: return .Window, true
		case 1: return .Metal, true
		case 2: return .Root, true
		case 3: return .Metal_Parent, true
		case: return .Content, true
		}
	case .Blurred:
		switch i {
		case 0: return .Window, true
		case 1: return .Metal, true
		case 2: return .Root, true
		case 3: return .Effect, true
		case 4: return .Effect_Parent, true
		case 5: return .Metal_Parent, true
		case: return .Content, true
		}
	}
	return .Window, false
}

// The token released when depth (1-based pop position) is undone for plan s.
release_token :: proc(s: Surface, depth: int) -> (Token, bool) {
	return setup_token(s, depth - 1)
}

// Publication gate: a candidate becomes the verified snapshot only with the
// full token prefix held and the .Delegates slot completed. Mirrors the
// Lean `snapshot`/`published_iff`/`trackingFailure`.
snapshot :: proc(candidate: Appearance, held_count: int, delegates_ok: bool) -> (Appearance, bool) {
	if held_count == setup_count(candidate.surface) && delegates_ok {
		return candidate, true
	}
	return {}, false
}

published :: proc(candidate: Appearance, held_count: int, delegates_ok: bool) -> bool {
	_, ok := snapshot(candidate, held_count, delegates_ok)
	return ok
}

// ---- visibility -----------------------------------------------------------------

Visibility_Edge :: enum u8 {
	None,
	Falling,
	Rising,
}

// Shared sampler result: visible means isVisible and the Visible occlusion
// bit. Unseeded counts as a rising edge when now visible.
visibility_transition :: proc(seeded, was_visible, now_visible: bool) -> Visibility_Edge {
	if !seeded {
		if now_visible {return .Rising}
		return .None
	}
	if now_visible && !was_visible {return .Rising}
	if !now_visible && was_visible {return .Falling}
	return .None
}

// ---- arithmetic -------------------------------------------------------------------
// Straight RGBA components are finite f32 in [0,1] (signed zero allowed).
// Exact rational compositing over a common denominator d <= 256 uses u64
// intermediates; see design.md "Arithmetic and executable contract".

color_valid :: proc(c: [4]f32) -> bool {
	for v in c {
		f := f64(v)
		if math.is_nan(f) || math.is_inf(f) || f < 0 || f > 1 {return false}
	}
	return true
}

denominator_ok :: proc(d: u64) -> bool {
	return d >= 1 && d <= 256
}

// Premultiplied clear numerator: clear channel k over d, alpha b over d,
// premultiplied value over d^2.
premul :: proc(k, b: u64) -> u64 {
	return k * b
}

// Source-over alpha numerator over d^2: source a over d over destination b over d.
over_alpha :: proc(d, a, b: u64) -> u64 {
	return a * d + (d - a) * b
}

// Source-over channel numerator over d^3.
over_channel :: proc(d, c, a, k, b: u64) -> u64 {
	return premul(c, a) * d + (d - a) * premul(k, b)
}

// Byte oracle: floor((255*n + floor(D/2)) / D), ties upward.
byte_round :: proc(num, den: u64) -> u64 {
	if den == 0 {return 0}
	return (255 * num + den / 2) / den
}

// Clear byte for a premultiplied clear component over d^2.
clear_byte :: proc(d, k, b: u64) -> u64 {
	return byte_round(premul(k, b), d * d)
}

// Output alpha byte after one source-over blend.
over_alpha_byte :: proc(d, a, b: u64) -> u64 {
	return byte_round(over_alpha(d, a, b), d * d)
}

// Output channel byte after one source-over blend.
over_channel_byte :: proc(d, c, a, k, b: u64) -> u64 {
	return byte_round(over_channel(d, c, a, k, b), d * d * d)
}

// Bounded single interior blend: every input in [0,d]. Returns false and
// zeroes the outputs when any bound is violated.
blend_bounded :: proc(d, c, a, k, b: u64) -> (alpha_num, channel_num: u64, ok: bool) {
	if !denominator_ok(d) || c > d || a > d || k > d || b > d {return 0, 0, false}
	return over_alpha(d, a, b), over_channel(d, c, a, k, b), true
}
