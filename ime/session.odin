package gekko_ime

// Portable single-line editing session behind the AppKit NSTextInputClient adapter.
// See ime/design.md. Nothing here touches Apple frameworks, so every transition can
// be tested and replayed (ime/replay) without a view or an event loop.
//
// A session owns the document bytes and a matching text_index.Index_Table. Provisional
// (marked) text is part of the document. The first mark moves the idle snapshot into
// rollback storage; cancel moves it back. Every mutation stages fresh storage, then
// publishes, notifies the host with borrowed old/new views, and only afterwards frees
// the superseded storage. A rejected request changes nothing and emits nothing.
//
// Main thread only. The caller keeps the session address, allocator and hook context
// stable while the session is initialized.

import "base:runtime"
import "../text_index"

// Foundation's NSNotFound is the signed maximum, not the unsigned maximum. An unsigned
// maximum location is therefore an ordinary out-of-bounds location.
NOT_FOUND :: uint(max(i64))

Range :: struct {
	location: uint, // UTF-16 units
	length:   uint,
}

MISSING :: Range{NOT_FOUND, 0}

is_missing :: proc "contextless" (r: Range) -> bool {
	return r.location == NOT_FOUND
}

Point :: struct {
	x, y: f64,
}

Rect :: struct {
	x, y, w, h: f64,
}

Error :: enum {
	None,
	Bad_Input, // nil, unrelated object or other malformed argument
	Invalid_Range, // out of bounds, wrapping, or not on a scalar boundary
	Invalid_UTF8, // malformed UTF-8 or a lone UTF-16 surrogate
	Hard_Break, // line break in single-line text
	Too_Large, // beyond text_index.MAX_TEXT_BYTES
	Allocation,
	Busy, // nested edit, or detach/destroy during delivery or key dispatch
	Not_Ready, // session not initialized
	Bound, // session or view already bound
	Composing, // host edit while a composition is active
	Rejected, // host declined the proposed transition
	Native, // native text system failure
}

@(private = "package")
from_text_error :: proc(e: text_index.Error) -> Error {
	#partial switch e {
	case .None:
		return .None
	case .Invalid_UTF8:
		return .Invalid_UTF8
	case .Hard_Break:
		return .Hard_Break
	case .Too_Large:
		return .Too_Large
	case .Allocation:
		return .Allocation
	}
	return .Bad_Input
}

Change_Kind :: enum {
	Mark, // setMarkedText accepted (an empty payload ends the composition)
	Commit, // insertText accepted
	Unmark, // marked text kept as is
	Cancel, // original document restored
}

// Borrowed view of a published document. Valid only for the duration of the call
// that received it.
View :: struct {
	text:     string,
	sel_lo:   int, // half-open byte selection
	sel_hi:   int,
	has_mark: bool,
	mark_lo:  int,
	mark_hi:  int,
}

// Acceptance views are borrowed for the duration of the call. A false result
// leaves the session and composition unchanged. Nested mutations are busy.
Options :: struct {
	multiline: bool,
	accept: proc(user: rawptr, kind: Change_Kind, old, proposed: View) -> bool,
}

Hooks :: struct {
	// One call per accepted mark or insert (even with identical bytes) and per
	// effective unmark or cancel. Cannot veto. Copy anything that must outlive it.
	changed: proc(user: rawptr, kind: Change_Kind, old, new: View),
	// Selector pointer (an Objective-C SEL) for every command the adapter forwards.
	command: proc(user: rawptr, sel: rawptr) -> (handled: bool),
	// First covered fragment (or caret) for the byte span, in screen points.
	caret:   proc(user: rawptr, v: View, lo, hi: int) -> (rect: Rect, actual_hi: int, ok: bool),
	// Optional. Byte offset for a screen point.
	hit:     proc(user: rawptr, v: View, p: Point) -> (offset: int, ok: bool),
}

// An owned document: bytes, table and half-open byte selection.
Snapshot :: struct {
	bytes:  []u8,
	table:  text_index.Index_Table,
	sel_lo: int,
	sel_hi: int,
}

Session :: struct {
	allocator:   runtime.Allocator,
	inited:      bool,
	live:        Snapshot,
	saved:       Snapshot, // rollback storage, valid iff has_saved
	has_saved:   bool,
	has_mark:    bool,
	mark_lo:     int,
	mark_hi:     int,
	hooks:       Hooks,
	options:     Options,
	user:        rawptr,
	last:        Error, // outcome of the most recent mutation request
	busy:        int, // mutation guard and hook depth
	pins:        int, // key dispatch pins
	settlement_pending: bool, // an edit ended while another operation held a pin
	in_key_down: bool,
	bound:       bool,
	view:        rawptr, // nonretained backlink while bound
	gate:        Gate,
	route:       Route, // empty unless the host routes native messages
	key:         Key_State, // the key event being dispatched
	delivering:  bool, // Route.deliver is running
	discard: Discard_State, // adapter-owned transition state
	answered: Answered, // last valid native ranges, without borrowed text
	generation: u64, // published document and selection revision
}

// ---------------------------------------------------------------------------------
// Snapshots

@(private = "package")
snapshot_free :: proc(snap: ^Snapshot, allocator: runtime.Allocator) {
	if snap.bytes != nil {
		delete(snap.bytes, allocator)
	}
	text_index.index_table_destroy(&snap.table)
	snap^ = {}
}

@(private = "package")
boundary_ok :: proc(t: ^text_index.Index_Table, b: int) -> bool {
	n := len(t.bytes)
	if n == 0 || b < 0 || b > t.bytes[n - 1] {
		return false
	}
	return text_index.table_utf16_to_byte(t, text_index.table_byte_to_utf16(t, b)) == b
}

@(private)
table_init :: proc(t: ^text_index.Index_Table, src: string, multiline: bool, allocator: runtime.Allocator) -> text_index.Error {
	if multiline {return text_index.index_table_init_multiline(t, src, allocator)}
	return text_index.index_table_init(t, src, allocator)
}

// Copies `src` (validated) into a fresh snapshot with a table and the given selection.
@(private = "package")
snapshot_make :: proc(src: string, lo, hi: int, multiline: bool, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	if len(src) > text_index.MAX_TEXT_BYTES {
		return {}, .Too_Large
	}
	buf, aerr := make([]u8, len(src), allocator)
	if aerr != nil {
		return {}, .Allocation
	}
	copy(buf, src)
	snap.bytes = buf
	terr := table_init(&snap.table, string(buf), multiline, allocator)
	if terr != .None {
		delete(buf, allocator)
		return {}, from_text_error(terr)
	}
	if lo > hi || !boundary_ok(&snap.table, lo) || !boundary_ok(&snap.table, hi) {
		snapshot_free(&snap, allocator)
		return {}, .Invalid_Range
	}
	snap.sel_lo = lo
	snap.sel_hi = hi
	return snap, .None
}

// ---------------------------------------------------------------------------------
// Range resolution

// Resolves UTF-16 range (location, length) to byte endpoints. Both endpoints must be
// exact scalar starts, so a surrogate interior is rejected. Subtraction guards keep
// the sum from wrapping before it is formed.
resolve_range :: proc(t: ^text_index.Index_Table, r: Range) -> (lo, hi: int, ok: bool) {
	if t == nil || len(t.bytes) != len(t.units) {return 0, 0, false}
	n := len(t.units)
	if n == 0 {
		return 0, 0, false
	}
	total := uint(t.units[n - 1])
	if r.location > total {
		return 0, 0, false
	}
	if r.length > total - r.location {
		return 0, 0, false
	}
	k0, ok0 := text_index.scalar_for_unit(t, int(r.location))
	if !ok0 {
		return 0, 0, false
	}
	k1, ok1 := text_index.scalar_for_unit(t, int(r.location + r.length))
	if !ok1 {
		return 0, 0, false
	}
	return t.bytes[k0], t.bytes[k1], true
}

@(private = "package")
units_range :: proc(t: ^text_index.Index_Table, lo, hi: int) -> Range {
	ul := text_index.table_byte_to_utf16(t, lo)
	uh := text_index.table_byte_to_utf16(t, hi)
	return Range{uint(ul), uint(uh - ul)}
}

// Replacement target against the pre-edit document: an explicit range wins, then the
// current mark, then the selection.
resolve_target :: proc(s: ^Session, repl: Range) -> (a, b: int, err: Error) {
	if s == nil || !s.inited {return 0, 0, .Not_Ready}
	if is_missing(repl) {
		if s.has_mark {
			return s.mark_lo, s.mark_hi, .None
		}
		return s.live.sel_lo, s.live.sel_hi, .None
	}
	lo, hi, ok := resolve_range(&s.live.table, repl)
	if !ok {
		return 0, 0, .Invalid_Range
	}
	return lo, hi, .None
}

// New document = live[:a] + payload + live[b:], built in fresh storage. The selection
// is set by the caller. Frees only its own staging on failure.
@(private = "package")
stage_splice :: proc(s: ^Session, a, b: int, payload: string) -> (next: Snapshot, err: Error) {
	d := len(s.live.bytes)
	p := len(payload)
	if a < 0 || a > b || b > d {
		return {}, .Invalid_Range
	}
	if p > text_index.MAX_TEXT_BYTES - (d - (b - a)) {
		return {}, .Too_Large
	}
	n := d - (b - a) + p
	buf, aerr := make([]u8, n, s.allocator)
	if aerr != nil {
		return {}, .Allocation
	}
	copy(buf[:a], s.live.bytes[:a])
	copy(buf[a:a + p], payload)
	copy(buf[a + p:], s.live.bytes[b:])
	next.bytes = buf
	if terr := table_init(&next.table, string(buf), s.options.multiline, s.allocator); terr != .None {
		delete(buf, s.allocator)
		return {}, from_text_error(terr)
	}
	return next, .None
}

@(private = "package")
view_of :: proc(s: ^Session) -> View {
	v := View {
		text   = string(s.live.bytes),
		sel_lo = s.live.sel_lo,
		sel_hi = s.live.sel_hi,
	}
	if s.has_mark {
		v.has_mark = true
		v.mark_lo = s.mark_lo
		v.mark_hi = s.mark_hi
	}
	return v
}

@(private)
accepted :: proc(s: ^Session, kind: Change_Kind, old, proposed: View) -> bool {
	return s.options.accept == nil || s.options.accept(s.user, kind, old, proposed)
}

@(private)
notify :: proc(s: ^Session, kind: Change_Kind, old: View) {
	if s.hooks.changed != nil {
		s.hooks.changed(s.user, kind, old, view_of(s))
	}
}

// ---------------------------------------------------------------------------------
// Lifetime

session_init :: proc(
	s: ^Session,
	src: string,
	sel_lo, sel_hi: int,
	hooks: Hooks,
	user: rawptr,
	allocator := context.allocator,
) -> Error {
	return session_init_with_options(s, src, sel_lo, sel_hi, hooks, user, {}, allocator)
}

session_init_with_options :: proc(s: ^Session, src: string, sel_lo, sel_hi: int, hooks: Hooks, user: rawptr, options: Options, allocator := context.allocator) -> Error {
	if s == nil {
		return .Bad_Input
	}
	if s.inited {
		return .Bound
	}
	snap, err := snapshot_make(src, sel_lo, sel_hi, options.multiline, allocator)
	if err != .None {
		return err
	}
	s^ = {}
	s.allocator = allocator
	s.live = snap
	s.hooks = hooks
	s.options = options
	s.user = user
	s.inited = true
	return .None
}

// Refuses a bound, busy or pinned session. Otherwise frees live and saved storage with
// their original allocator and zeros the owner. Repeating it is harmless.
session_destroy :: proc(s: ^Session) -> Error {
	if s == nil || !s.inited {
		if s != nil {
			s^ = {}
		}
		return .None
	}
	if s.bound || s.busy > 0 || s.pins > 0 || s.discard.sending {
		return .Busy
	}
	snapshot_free(&s.live, s.allocator)
	if s.has_saved {
		snapshot_free(&s.saved, s.allocator)
	}
	s^ = {}
	return .None
}

// Borrowed read-only projection of the current document.
session_read :: proc(s: ^Session) -> View {
	if s == nil || !s.inited {
		return {}
	}
	return view_of(s)
}

// Read-only projection of the rollback snapshot.
session_saved :: proc(s: ^Session) -> (v: View, ok: bool) {
	if s == nil || !s.inited || !s.has_saved {
		return {}, false
	}
	return View{text = string(s.saved.bytes), sel_lo = s.saved.sel_lo, sel_hi = s.saved.sel_hi}, true
}

// Atomically replaces the document and selection. Idle only.
session_reset :: proc(s: ^Session, src: string, sel_lo, sel_hi: int) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	if s.has_mark {
		return .Composing
	}
	s.busy += 1
	defer s.busy -= 1
	snap, err := snapshot_make(src, sel_lo, sel_hi, s.options.multiline, s.allocator)
	if err != .None {
		return err
	}
	displaced := s.live
	s.live = snap
	s.generation += 1
	snapshot_free(&displaced, s.allocator)
	return .None
}

// Moves the selection without touching bytes. Idle only; no notification.
session_select :: proc(s: ^Session, lo, hi: int) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	if s.has_mark {
		return .Composing
	}
	if lo > hi || !boundary_ok(&s.live.table, lo) || !boundary_ok(&s.live.table, hi) {
		return .Invalid_Range
	}
	s.live.sel_lo = lo
	s.live.sel_hi = hi
	s.generation += 1
	return .None
}

// ---------------------------------------------------------------------------------
// Mutations. Each records its outcome in s.last.

@(private)
// lifetime: the caller owns s, and flush guards it while the input context runs.
record_edit :: proc(s: ^Session, marked: bool, err: Error) {
	if s == nil do return
	s.last = err
	if marked && !s.has_mark do ended(s)
	flush(s)
}

mark_text :: proc(s: ^Session, payload: string, rel, repl: Range) -> Error {
	marked := s != nil && s.has_mark
	err := mark_text_inner(s, payload, rel, repl)
	record_edit(s, marked, err)
	return err
}

@(private)
mark_text_inner :: proc(s: ^Session, payload: string, rel, repl: Range) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	s.busy += 1
	defer s.busy -= 1

	a, b, terr := resolve_target(s, repl)
	if terr != .None {
		return terr
	}
	ptab: text_index.Index_Table
	if e := table_init(&ptab, payload, s.options.multiline, s.allocator); e != .None {
		return from_text_error(e)
	}
	defer text_index.index_table_destroy(&ptab)

	ri, rj := len(payload), len(payload)
	if !is_missing(rel) {
		lo, hi, ok := resolve_range(&ptab, rel)
		if !ok {
			return .Invalid_Range
		}
		ri, rj = lo, hi
	}

	next, serr := stage_splice(s, a, b, payload)
	if serr != .None {
		return serr
	}
	p := len(payload)
	sel_lo, sel_hi := a + ri, a + rj
	if p == 0 {
		sel_lo, sel_hi = a, a
	}
	if !boundary_ok(&next.table, sel_lo) || !boundary_ok(&next.table, sel_hi) || !boundary_ok(&next.table, a + p) {
		snapshot_free(&next, s.allocator)
		return .Invalid_Range
	}
	next.sel_lo = sel_lo
	next.sel_hi = sel_hi

	old_view := view_of(s)
	proposed := View{text = string(next.bytes), sel_lo = sel_lo, sel_hi = sel_hi}
	if p > 0 {proposed.has_mark = true; proposed.mark_lo = a; proposed.mark_hi = a + p}
	if !accepted(s, .Mark, old_view, proposed) {snapshot_free(&next, s.allocator); return .Rejected}
	old_live := s.live
	had_saved := s.has_saved
	old_saved := s.saved
	s.live = next
	if p == 0 {
		// An empty payload ends the composition, even when the target was empty.
		s.has_mark = false
		s.has_saved = false
		s.saved = {}
		s.generation += 1
		notify(s, .Mark, old_view)
		snapshot_free(&old_live, s.allocator)
		if had_saved {
			snapshot_free(&old_saved, s.allocator)
		}
		return .None
	}
	s.has_mark = true
	s.mark_lo = a
	s.mark_hi = a + p
	if !had_saved {
		s.saved = old_live // original idle snapshot moves into rollback storage
		s.has_saved = true
	}
	s.generation += 1
	notify(s, .Mark, old_view)
	if had_saved {
		snapshot_free(&old_live, s.allocator)
	}
	return .None
}

insert_text :: proc(s: ^Session, payload: string, repl: Range) -> Error {
	marked := s != nil && s.has_mark
	err := insert_text_inner(s, payload, repl)
	record_edit(s, marked, err)
	return err
}

@(private)
insert_text_inner :: proc(s: ^Session, payload: string, repl: Range) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	s.busy += 1
	defer s.busy -= 1

	if !s.options.multiline {
		if e := text_index.validate_line_text(payload); e != .None {return from_text_error(e)}
	}
	a, b, terr := resolve_target(s, repl)
	if terr != .None {
		return terr
	}
	next, serr := stage_splice(s, a, b, payload)
	if serr != .None {
		return serr
	}
	end := a + len(payload)
	if !boundary_ok(&next.table, end) {
		snapshot_free(&next, s.allocator)
		return .Invalid_Range
	}
	next.sel_lo = end
	next.sel_hi = end

	old_view := view_of(s)
	proposed := View{text = string(next.bytes), sel_lo = end, sel_hi = end}
	if !accepted(s, .Commit, old_view, proposed) {snapshot_free(&next, s.allocator); return .Rejected}
	old_live := s.live
	had_saved := s.has_saved
	old_saved := s.saved
	s.live = next
	s.has_mark = false
	s.has_saved = false
	s.saved = {}
	s.generation += 1
	notify(s, .Commit, old_view)
	snapshot_free(&old_live, s.allocator)
	if had_saved {
		snapshot_free(&old_saved, s.allocator)
	}
	return .None
}

// Keeps visible bytes and selection, ends the composition. Idle is a no-op.
unmark :: proc(s: ^Session) -> Error {
	marked := s != nil && s.has_mark
	err := unmark_inner(s)
	record_edit(s, marked, err)
	return err
}

@(private)
unmark_inner :: proc(s: ^Session) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	if !s.has_mark {
		return .None
	}
	s.busy += 1
	defer s.busy -= 1
	old_view := view_of(s)
	proposed := old_view
	proposed.has_mark = false
	proposed.mark_lo, proposed.mark_hi = 0, 0
	if !accepted(s, .Unmark, old_view, proposed) {return .Rejected}
	old_saved := s.saved
	s.has_mark = false
	s.has_saved = false
	s.saved = {}
	s.generation += 1
	notify(s, .Unmark, old_view)
	snapshot_free(&old_saved, s.allocator)
	return .None
}

// Restores the original document and selection by move. Idle is a no-op.
cancel :: proc(s: ^Session) -> Error {
	marked := s != nil && s.has_mark
	err := cancel_inner(s)
	record_edit(s, marked, err)
	return err
}

@(private)
cancel_inner :: proc(s: ^Session) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 {
		return .Busy
	}
	if !s.has_mark {
		return .None
	}
	s.busy += 1
	defer s.busy -= 1
	old_view := view_of(s)
	proposed := View{text = string(s.saved.bytes), sel_lo = s.saved.sel_lo, sel_hi = s.saved.sel_hi}
	if !accepted(s, .Cancel, old_view, proposed) {return .Rejected}
	old_live := s.live
	s.live = s.saved
	s.saved = {}
	s.has_saved = false
	s.has_mark = false
	s.generation += 1
	notify(s, .Cancel, old_view)
	snapshot_free(&old_live, s.allocator)
	return .None
}

// Forwards a command selector to the host. Escape while composing is a cancel.
// Returns whether the command was handled.
command :: proc(s: ^Session, sel: rawptr, is_cancel: bool) -> bool {
	if s == nil || !s.inited || sel == nil {
		return false
	}
	if is_cancel && s.has_mark {
		return cancel(s) == .None // records .Busy in s.last when re-entered
	}
	if s.busy > 0 || s.hooks.command == nil {
		return false
	}
	s.busy += 1
	defer s.busy -= 1
	return s.hooks.command(s.user, sel)
}

// ---------------------------------------------------------------------------------
// Queries. Pure with respect to the session; they see the last published snapshot.

selected_range :: proc(s: ^Session) -> Range {
	if s == nil || !s.inited {
		return MISSING
	}
	return units_range(&s.live.table, s.live.sel_lo, s.live.sel_hi)
}

marked_range :: proc(s: ^Session) -> Range {
	if s == nil || !s.inited || !s.has_mark {
		return MISSING
	}
	return units_range(&s.live.table, s.mark_lo, s.mark_hi)
}

has_marked_text :: proc(s: ^Session) -> bool {
	return s != nil && s.inited && s.has_mark
}

// Borrowed bytes of the nonempty intersection widened to scalar boundaries.
substring :: proc(s: ^Session, r: Range) -> (str: string, actual: Range, ok: bool) {
	if s == nil || !s.inited || is_missing(r) || r.length == 0 {
		return "", MISSING, false
	}
	table := &s.live.table
	total := uint(table.units[len(table.units) - 1])
	if r.location >= total do return "", MISSING, false
	end := r.location + min(r.length, total - r.location)
	lo := text_index.table_utf16_to_byte(table, int(r.location))
	hi := text_index.table_utf16_to_byte(table, int(end))
	if text_index.table_byte_to_utf16(table, hi) != int(end) {
		hi = text_index.table_utf16_to_byte(table, int(end) + 1)
	}
	return string(s.live.bytes[lo:hi]), units_range(table, lo, hi), true
}

rect_valid :: proc(r: Rect) -> bool {
	return text_index.finite(r.x) && text_index.finite(r.y) && text_index.finite(r.w) && text_index.finite(r.h) && r.w >= 0 && r.h >= 0
}

// Caret geometry from the host hook, validated: finite components, nonnegative sizes
// and an aligned actual prefix of the request (nonempty for a nonempty request).
first_rect :: proc(s: ^Session, r: Range) -> (rect: Rect, actual: Range, ok: bool) {
	if s == nil || !s.inited || is_missing(r) || s.busy > 0 || s.hooks.caret == nil {
		return {}, MISSING, false
	}
	lo, hi, rok := resolve_range(&s.live.table, r)
	if !rok {
		return {}, MISSING, false
	}
	s.busy += 1
	rc, actual_hi, hok := s.hooks.caret(s.user, view_of(s), lo, hi)
	s.busy -= 1
	if !hok || !rect_valid(rc) {
		return {}, MISSING, false
	}
	if actual_hi < lo || actual_hi > hi || !boundary_ok(&s.live.table, actual_hi) {
		return {}, MISSING, false
	}
	if hi > lo && actual_hi == lo {
		return {}, MISSING, false
	}
	return rc, units_range(&s.live.table, lo, actual_hi), true
}

// Exact UTF-16 offset for a screen point, or NOT_FOUND.
index_for_point :: proc(s: ^Session, p: Point) -> uint {
	if s == nil || !s.inited || s.busy > 0 || s.hooks.hit == nil || !text_index.finite(p.x) || !text_index.finite(p.y) {
		return NOT_FOUND
	}
	s.busy += 1
	off, ok := s.hooks.hit(s.user, view_of(s), p)
	s.busy -= 1
	if !ok || !boundary_ok(&s.live.table, off) {
		return NOT_FOUND
	}
	return uint(text_index.table_byte_to_utf16(&s.live.table, off))
}
