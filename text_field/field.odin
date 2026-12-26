#+build darwin
// One small editable text field behind ime: single-line or bounded multi-line, with
// standard editing commands, clipboard, undo, painted-layout geometry and a slot
// that owns one native view. Colour, glyphs and chrome stay in the host. Main thread
// only. See docs/migration/gekko-text-field.md.
package gekko_text_field

import "base:runtime"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import ime "../ime"
import pasteboard "../pasteboard"
import tx "../text"

MAX_SINGLE_BYTES :: 4096
MAX_MULTI_BYTES :: 16384

Resolve :: enum u8 {
	Unset,
	Commit,
	Cancel,
}

Line_Breaks :: enum u8 {
	Reject,
	Space,
}

Error :: enum u8 {
	None,
	Bad_Config,
	Invalid_Text,
	Too_Long,
	Invalid_Range,
	Composing,
	Busy,
	Not_Ready,
	Wrong_View,
	View_In_Use,
	Allocation,
	Layout,
}

Refusal :: enum u8 {
	Too_Long,
	Line_Break,
	Nul,
	Invalid_Text,
	Invalid_Range,
	Rejected,
	Composing,
	Allocation,
	Clipboard_Read,
	Clipboard_Write,
}

Clipboard :: struct {
	user:  rawptr,
	read:  proc(user: rawptr, allocator: runtime.Allocator) -> (data: []u8, present, ok: bool),
	write: proc(user: rawptr, value: string) -> bool,
}

system_clipboard :: proc() -> Clipboard {
	return Clipboard {
		read = proc(user: rawptr, allocator: runtime.Allocator) -> (data: []u8, present, ok: bool) {
			bytes, has, err := pasteboard.read_text(allocator)
			return bytes, has, err == .None
		},
		write = proc(user: rawptr, value: string) -> bool {
			return pasteboard.write_text(value) == .None
		},
	}
}

Config :: struct {
	multiline:   bool,
	limit:       int, // bytes, 1 ..= the MAX for the mode
	line_breaks: Line_Breaks, // single-line only
	allow_nul:   bool,
	undo_bytes:  int, // 0 disables undo, otherwise at least 2 * limit
	resolve:     Resolve, // required; used by presses and as the slot default
	clipboard:   Clipboard, // a nil procedure refuses the operation
}

Change :: struct {
	kind:                             enum u8 {
		Mark,
		Commit,
		Cancel,
		Undo,
		Redo,
		Selection,
	},
	text_changed, committed_changed: bool,
	revision:                         u64,
}

// Every field is optional.
Hooks :: struct {
	user:       rawptr,
	permit:     proc(user: rawptr) -> bool, // may native input edit now?
	command:    proc(user: rawptr, c: ime.Edit_Command, k: ime.Key_State) -> bool, // true consumes
	key:        proc(user: rawptr, event: rawptr, k: ime.Key_State) -> ime.Key_Route,
	equivalent: proc(user: rawptr, event: rawptr, k: ime.Key_State) -> bool, // before the shortcuts
	validate:   proc(user: rawptr, text: string) -> bool, // read only; field edits return Busy here
	changed:    proc(user: rawptr, c: Change),
	refused:    proc(user: rawptr, r: Refusal),
	settled:    proc(user: rawptr), // outermost native message ended, swap applied
}

@(private)
Origin :: enum u8 {
	Typing,
	Edit, // paste, delete, host insert, composition
	Undo,
	Redo,
}

// Private fields; keep at a stable address.
Field :: struct {
	session:     ime.Session,
	config:      Config,
	hooks:       Hooks,
	allocator:   runtime.Allocator,
	inited:      bool,
	reversed:    bool, // the caret is the low end of the selection
	composed_at: Directed, // selection before the composition
	snap:        Directed, // where an accepted idle edit's selection moves to, low end first
	has_snap:    bool,
	history:     History,
	staged:      Staged,
	origin:      Origin,
	refusal:     Refusal, // why accept said no
	pending:     Change, // published by the session hook
	published:   bool,
	rev:         u64,
	text_rev:    u64, // layout staleness
	in_use:      int,
	validating:  bool,
	refusing:    bool, // the host is ending a composition
	has_column:  bool,
	column:      f64,
	stops:       [dynamic]int, // caret stops of the text at `stops_rev`; owned, see field_stops
	stops_rev:   u64,
	stops_built: bool,
	slot:        ^Slot, // active or pending
	view:        Layout_State,
}

@(private)
composing :: proc(f: ^Field) -> bool {
	return ime.has_marked_text(&f.session)
}

@(private)
active :: proc(f: ^Field) -> bool {
	return f.slot != nil && f.slot.active == f
}

// ---------------------------------------------------------------------------------
// Lifetime

@(private)
config_valid :: proc(c: Config) -> bool {
	max_limit := MAX_MULTI_BYTES if c.multiline else MAX_SINGLE_BYTES
	if c.limit < 1 || c.limit > max_limit || c.resolve == .Unset {
		return false
	}
	if c.multiline && c.line_breaks != .Reject {
		return false
	}
	return c.undo_bytes == 0 || c.undo_bytes >= 2 * c.limit
}

// Copies `value` with each hard-break scalar replaced by one space. Every break is one
// UTF-16 unit, so native ranges stay valid.
@(private)
spaced :: proc(value: string, allocator: runtime.Allocator) -> (out: string, ok: bool) {
	b, err := make([]u8, len(value), allocator)
	if err != nil {
		return "", false
	}
	n := 0
	for r, i in value {
		if tx.is_hard_break(r) {
			b[n] = ' '
			n += 1
		} else {
			_, w := decode(value[i:])
			copy(b[n:], value[i:i + w])
			n += w
		}
	}
	return string(b[:n]), true
}

// The payload as the session should see it. `owned` must be freed with f.allocator.
@(private)
prepare :: proc(f: ^Field, value: string) -> (out: string, owned: []u8, ok: bool) {
	if f.config.multiline || f.config.line_breaks != .Space {
		return value, nil, true
	}
	has := false
	for r in value {
		if tx.is_hard_break(r) {
			has = true
			break
		}
	}
	if !has {
		return value, nil, true
	}
	// spaced returns a prefix of its allocation; keep the whole allocation to free it.
	s, sok := spaced(value, f.allocator)
	if !sok {
		return "", nil, false
	}
	return s, ([^]u8)(raw_data(s))[:len(value)], true
}

init :: proc(f: ^Field, config: Config, hooks: Hooks, value: string, allocator := context.allocator) -> Error {
	if f == nil || !config_valid(config) {
		return .Bad_Config
	}
	if f.inited {
		return .Busy
	}
	f^ = {config = config, hooks = hooks, allocator = allocator}
	if !config.allow_nul && strings.index_byte(value, 0) >= 0 {
		return .Invalid_Text
	}
	if !tx.utf8_strict_valid(value) {
		return .Invalid_Text
	}
	prepared, owned, ok := prepare(f, value)
	if !ok {
		return .Allocation
	}
	defer delete(owned, allocator)
	err := ime.session_init_with_options(
		&f.session,
		prepared,
		len(prepared),
		len(prepared),
		ime.Hooks{changed = session_changed, caret = session_caret, hit = session_hit},
		f,
		ime.Options{multiline = config.multiline, accept = session_accept},
		allocator,
	)
	if err != .None {
		return error_of(err)
	}
	ime.session_set_route(&f.session, ime.Route {
		permit     = route_permit,
		deliver    = route_deliver,
		key        = route_key,
		equivalent = route_equivalent,
		action     = route_action,
		settled    = route_settled,
	})
	history_init(&f.history, config.undo_bytes, allocator)
	f.inited = true
	return .None
}

destroy :: proc(f: ^Field) -> Error {
	if f == nil || !f.inited {
		return .None
	}
	if f.slot != nil || f.in_use > 0 || f.validating || f.session.busy > 0 || f.session.pins > 0 {
		return .Busy
	}
	if ime.session_destroy(&f.session) != .None {
		return .Busy
	}
	history_destroy(&f.history)
	layout_destroy(f)
	delete(f.stops)
	f^ = {}
	return .None
}

// ---------------------------------------------------------------------------------
// Queries

text :: proc(f: ^Field) -> string {
	return ime.session_read(&f.session).text
}

committed :: proc(f: ^Field) -> string {
	if v, ok := ime.session_saved(&f.session); ok {
		return v.text
	}
	return text(f)
}

selection :: proc(f: ^Field) -> (anchor, caret: int) {
	v := ime.session_read(&f.session)
	if f.reversed {
		return v.sel_hi, v.sel_lo
	}
	return v.sel_lo, v.sel_hi
}

marked :: proc(f: ^Field) -> (lo, hi: int, ok: bool) {
	v := ime.session_read(&f.session)
	return v.mark_lo, v.mark_hi, v.has_mark
}

revision :: proc(f: ^Field) -> u64 {
	return f.rev
}

// ---------------------------------------------------------------------------------
// Session hooks

@(private)
session_accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
	f := (^Field)(user)
	f.has_snap = false
	if f.staged.active {
		history_discard(&f.history, &f.staged)
	}
	before := old.text
	saved, had_mark := ime.session_saved(&f.session)
	if had_mark {
		before = saved.text
	}
	checked := f.origin != .Undo && f.origin != .Redo
	if checked && kind != .Cancel {
		if !f.config.allow_nul && strings.index_byte(proposed.text, 0) >= 0 {
			f.refusal = .Nul
			return false
		}
		if len(proposed.text) > f.config.limit && len(proposed.text) > len(old.text) {
			f.refusal = .Too_Long
			return false
		}
		if f.hooks.validate != nil {
			f.validating = true
			valid := f.hooks.validate(f.hooks.user, proposed.text)
			f.validating = false
			if !valid {
				f.refusal = .Rejected
				return false
			}
		}
	}
	// Committed text changes when the edit leaves no mark, other than by cancelling.
	commits := !proposed.has_mark && kind != .Cancel
	committed_changed := commits && proposed.text != before
	if commits && checked {
		sel_before := f.composed_at
		if !had_mark {
			a, c := selection(f)
			sel_before = {a, c}
		}
		typing := f.origin == .Typing && !had_mark
		// An edit can join its neighbours into one cluster around the new selection.
		lo, hi, snapped := snap_selection(proposed.text, proposed.sel_lo, proposed.sel_hi, f.allocator)
		if !snapped {
			f.refusal = .Allocation
			return false
		}
		st, ok := history_stage(&f.history, before, proposed.text, sel_before, {lo, hi}, typing)
		if !ok {
			f.refusal = .Allocation
			return false
		}
		f.staged = st
		f.snap, f.has_snap = {lo, hi}, true
	}
	if proposed.has_mark && !had_mark {
		a, c := selection(f)
		f.composed_at = {a, c}
	}
	f.pending = {text_changed = proposed.text != old.text, committed_changed = committed_changed}
	switch {
	case f.origin == .Undo:
		f.pending.kind = .Undo
	case f.origin == .Redo:
		f.pending.kind = .Redo
	case kind == .Cancel:
		f.pending.kind = .Cancel
	case proposed.has_mark:
		f.pending.kind = .Mark
	case:
		f.pending.kind = .Commit
	}
	return true
}

@(private)
session_changed :: proc(user: rawptr, kind: ime.Change_Kind, old, new: ime.View) {
	f := (^Field)(user)
	// Composition, deletion, paste and undo all seal typing.
	sealing := f.origin != .Typing || kind != .Commit || new.has_mark
	history_publish(&f.history, &f.staged)
	if sealing {
		history_seal(&f.history)
	}
	// Cancelling restores the selection from before the composition, direction included.
	f.reversed = kind == .Cancel && f.composed_at.anchor > f.composed_at.caret
	f.has_column = false
	f.rev += 1
	f.text_rev += 1
	f.pending.revision = f.rev
	f.view.scrolled = false
	f.published = true
}

// ---------------------------------------------------------------------------------
// Reporting

@(private)
refuse :: proc(f: ^Field, r: Refusal) {
	if f.hooks.refused != nil {
		f.in_use += 1
		f.hooks.refused(f.hooks.user, r)
		f.in_use -= 1
	}
}

@(private)
notify :: proc(f: ^Field, c: Change) {
	if active(f) {
		ime.invalidate_coordinates(f.session.view)
	}
	if f.hooks.changed != nil {
		f.in_use += 1
		f.hooks.changed(f.hooks.user, c)
		f.in_use -= 1
	}
}

@(private)
error_of :: proc(e: ime.Error) -> Error {
	#partial switch e {
	case .None:
		return .None
	case .Invalid_Range:
		return .Invalid_Range
	case .Too_Large:
		return .Too_Long
	case .Allocation:
		return .Allocation
	case .Busy:
		return .Busy
	case .Composing:
		return .Composing
	case .Not_Ready:
		return .Not_Ready
	}
	return .Invalid_Text
}

@(private)
refusal_of :: proc(f: ^Field, e: ime.Error) -> Refusal {
	#partial switch e {
	case .Rejected:
		return f.refusal
	case .Invalid_Range:
		return .Invalid_Range
	case .Hard_Break:
		return .Line_Break
	case .Too_Large:
		return .Too_Long
	case .Allocation:
		return .Allocation
	case .Composing:
		return .Composing
	}
	return .Invalid_Text
}

@(private)
public_error :: proc(f: ^Field, e: ime.Error) -> Error {
	if e != .Rejected {
		return error_of(e)
	}
	#partial switch f.refusal {
	case .Too_Long:
		return .Too_Long
	case .Allocation:
		return .Allocation
	}
	return .Invalid_Text
}

// The session is idle again here; its own hooks may not move the selection.
@(private)
apply_snap :: proc(f: ^Field) {
	if f.has_snap {
		f.has_snap = false
		ime.session_select(&f.session, f.snap.anchor, f.snap.caret)
	}
}

// The caret stops of the current text, built once per text revision. The slice is borrowed
// until the next call after an edit: use it before any host hook can run. A failed build
// publishes nothing, so the next call builds again.
@(private)
field_stops :: proc(f: ^Field) -> ([]int, bool) {
	if !f.stops_built || f.stops_rev != f.text_rev {
		built, ok := caret_stops(text(f), f.allocator)
		if !ok {
			return nil, false
		}
		delete(f.stops)
		f.stops, f.stops_rev, f.stops_built = built, f.text_rev, true
	}
	return f.stops[:], true
}

// Public endpoints must be caret stops of `value`, so no later edit splits a cluster.
@(private)
check_endpoints :: proc(f: ^Field, value: string, anchor, caret: int) -> Error {
	stops, ok := caret_stops(value, f.allocator)
	if !ok {
		return .Allocation
	}
	defer delete(stops)
	if !is_stop(stops[:], anchor) || !is_stop(stops[:], caret) {
		return .Invalid_Range
	}
	return .None
}

// Reports the outcome of one session mutation to the host.
@(private)
finish :: proc(f: ^Field, e: ime.Error) {
	published := f.published
	f.published = false
	if e != .None {
		f.has_snap = false
		history_discard(&f.history, &f.staged)
		refuse(f, refusal_of(f, e))
		return
	}
	apply_snap(f)
	if published {
		notify(f, f.pending)
	}
}

// ---------------------------------------------------------------------------------
// Editing

// One insertion through the session. A missing `repl` targets the mark, then the
// selection.
@(private)
edit :: proc(f: ^Field, value: string, repl: ime.Range, origin: Origin) -> ime.Error {
	f.published = false
	payload, owned, ok := prepare(f, value)
	if !ok {
		refuse(f, .Allocation)
		return .Allocation
	}
	defer delete(owned, f.allocator)
	f.origin = origin
	e := ime.insert_text(&f.session, payload, repl)
	finish(f, e)
	return e
}

@(private)
replace_bytes :: proc(f: ^Field, lo, hi: int, value: string, origin: Origin) -> ime.Error {
	r, ok := ime.bytes_to_range(text(f), lo, hi)
	if !ok {
		return .Invalid_Range
	}
	return edit(f, value, r, origin)
}

@(private)
busy :: proc(f: ^Field) -> Error {
	if f == nil || !f.inited {
		return .Not_Ready
	}
	if f.validating || f.session.busy > 0 {
		return .Busy
	}
	return .None
}

set_text :: proc(f: ^Field, value: string, anchor, caret: int) -> Error {
	if e := busy(f); e != .None {
		return e
	}
	if composing(f) {
		return .Composing
	}
	if !f.config.allow_nul && strings.index_byte(value, 0) >= 0 {
		return .Invalid_Text
	}
	if !tx.utf8_strict_valid(value) {
		return .Invalid_Text
	}
	payload, owned, ok := prepare(f, value)
	if !ok {
		return .Allocation
	}
	defer delete(owned, f.allocator)
	if len(payload) > f.config.limit && len(payload) > len(text(f)) {
		return .Too_Long
	}
	if e := check_endpoints(f, payload, anchor, caret); e != .None {
		return e
	}
	changed := payload != text(f)
	f.in_use += 1
	defer f.in_use -= 1
	if e := ime.session_reset(&f.session, payload, min(anchor, caret), max(anchor, caret)); e != .None {
		return error_of(e)
	}
	history_clear(&f.history)
	f.reversed = anchor > caret
	f.has_column = false
	f.view.scrolled = false
	f.rev += 1
	f.text_rev += 1
	notify(f, {kind = .Commit, text_changed = changed, committed_changed = changed, revision = f.rev})
	return .None
}

@(private)
set_selection :: proc(f: ^Field, anchor, caret: int) -> Error {
	old_anchor, old_caret := selection(f)
	if e := ime.session_select(&f.session, min(anchor, caret), max(anchor, caret)); e != .None {
		return error_of(e)
	}
	f.reversed = anchor > caret
	if anchor == old_anchor && caret == old_caret {
		return .None
	}
	history_seal(&f.history)
	f.has_column = false
	f.view.scrolled = false
	f.rev += 1
	layout_follow(f)
	notify(f, {kind = .Selection, revision = f.rev})
	return .None
}

select :: proc(f: ^Field, anchor, caret: int) -> Error {
	if e := busy(f); e != .None {
		return e
	}
	// While composing, the session refuses with Composing whatever the endpoints are.
	if !composing(f) {
		if e := check_endpoints(f, text(f), anchor, caret); e != .None {
			return e
		}
	}
	f.in_use += 1
	defer f.in_use -= 1
	return set_selection(f, anchor, caret)
}

insert :: proc(f: ^Field, value: string) -> Error {
	if e := busy(f); e != .None {
		return e
	}
	if composing(f) {
		return .Composing
	}
	f.in_use += 1
	defer f.in_use -= 1
	return public_error(f, edit(f, value, ime.MISSING, .Edit))
}

@(private)
undo_step :: proc(f: ^Field, redo: bool) {
	from := &f.history.redo if redo else &f.history.undo
	to := &f.history.undo if redo else &f.history.redo
	if len(from) == 0 {
		return
	}
	if reserve(to, len(to) + 1) != nil {
		refuse(f, .Allocation)
		return
	}
	e := from[len(from) - 1]
	removed := e.inserted if !redo else e.removed
	added := e.removed if !redo else e.inserted
	// Move the entry first so a changed hook sees the final stacks.
	pop(from)
	append(to, e)
	r, ok := ime.bytes_to_range(text(f), e.at, e.at + len(removed))
	err := ime.Error.Invalid_Range
	f.published = false
	if ok {
		f.origin = .Redo if redo else .Undo
		err = ime.insert_text(&f.session, string(added), r)
	}
	if err != .None {
		pop(to)
		append(from, e)
		finish(f, err)
		return
	}
	sel := e.after if redo else e.before
	if ime.session_select(&f.session, min(sel.anchor, sel.caret), max(sel.anchor, sel.caret)) == .None {
		f.reversed = sel.anchor > sel.caret
	}
	finish(f, .None)
}

@(private)
copy_selection :: proc(f: ^Field, cut: bool) {
	v := ime.session_read(&f.session)
	if v.sel_lo == v.sel_hi {
		return
	}
	c := f.config.clipboard
	written := false
	if c.write != nil {
		// The clipboard borrows live document storage until its callback returns.
		f.session.busy += 1
		written = c.write(c.user, v.text[v.sel_lo:v.sel_hi])
		f.session.busy -= 1
	}
	if !written {
		refuse(f, .Clipboard_Write)
		return
	}
	if cut {
		replace_bytes(f, v.sel_lo, v.sel_hi, "", .Edit)
	}
}

@(private)
paste :: proc(f: ^Field) {
	c := f.config.clipboard
	if c.read == nil {
		refuse(f, .Clipboard_Read)
		return
	}
	data, present, ok := c.read(c.user, f.allocator)
	defer delete(data, f.allocator)
	if !ok {
		refuse(f, .Clipboard_Read)
		return
	}
	if !present || len(data) == 0 {
		return
	}
	edit(f, string(data), ime.MISSING, .Edit)
}

@(private)
while_composing_refused :: proc(op: ime.Edit_Op) -> bool {
	#partial switch op {
	case .Select_All, .Copy, .Cut, .Paste, .Undo, .Redo:
		return true
	}
	return false
}

// Default behaviour of one command, without the command hook. False leaves it
// unhandled.
perform :: proc(f: ^Field, c: ime.Edit_Command) -> bool {
	if busy(f) != .None || c.op == .None {
		return false
	}
	f.in_use += 1
	defer f.in_use -= 1
	if composing(f) {
		if c.op == .Cancel {
			resolve_now(f, .Cancel)
		} else if while_composing_refused(c.op) {
			refuse(f, .Composing)
		}
		return true
	}
	#partial switch c.op {
	case .Tab, .Backtab, .Cancel:
		return false
	case .Newline:
		if !f.config.multiline {
			return false
		}
		edit(f, "\n", ime.MISSING, .Edit)
		return true
	case .Up, .Down:
		if !f.config.multiline {
			return false
		}
	case .Select_All:
		set_selection(f, 0, len(text(f)))
		return true
	case .Copy, .Cut:
		copy_selection(f, c.op == .Cut)
		return true
	case .Paste:
		paste(f)
		return true
	case .Undo, .Redo:
		undo_step(f, c.op == .Redo)
		return true
	}
	value := text(f)
	anchor, caret := selection(f)
	lo, hi := min(anchor, caret), max(anchor, caret)
	#partial switch c.op {
	case .Delete_Backward, .Delete_Forward, .Delete_Word_Backward, .Delete_Word_Forward,
	     .Delete_To_Line_Start, .Delete_To_Line_End, .Delete_To_Paragraph_Start, .Delete_To_Paragraph_End:
		if lo != hi {
			replace_bytes(f, lo, hi, "", .Edit)
			return true
		}
	}
	stops, ok := field_stops(f)
	if !ok {
		refuse(f, .Allocation)
		return true
	}
	// Only the line and paragraph commands pay for scanning to the paragraph.
	para_lo, para_hi, line_lo, line_hi: int
	#partial switch c.op {
	case .Line_Start, .Line_End, .Delete_To_Line_Start, .Delete_To_Line_End,
	     .Paragraph_Start, .Paragraph_End, .Delete_To_Paragraph_Start, .Delete_To_Paragraph_End:
		para_lo, para_hi = paragraph_bounds(value, caret)
		line_lo, line_hi = para_lo, para_hi
	}
	#partial switch c.op {
	case .Line_Start, .Line_End, .Delete_To_Line_Start, .Delete_To_Line_End:
		found, err := ensure_rows_result(f)
		if err != .None {
			refuse(f, .Allocation if err == .Allocation else .Invalid_Text)
			return true
		}
		if found {
			row := f.view.rows[row_index(f, caret)]
			line_lo, line_hi = row.lo, row.hi
		}
	}
	target := caret
	column := f.column
	keep_column := false
	#partial switch c.op {
	case .Left:
		target = lo if !c.extend && lo != hi else stop_before(stops, caret)
	case .Right:
		target = hi if !c.extend && lo != hi else stop_after(stops, caret)
	case .Word_Left:
		target = word_stop(value, stops, caret, false)
	case .Word_Right:
		target = word_stop(value, stops, caret, true)
	case .Line_Start:
		target = line_lo
	case .Line_End:
		target = line_hi
	case .Paragraph_Start:
		target = para_lo
	case .Paragraph_End:
		target = para_hi
	case .Document_Start:
		target = 0
	case .Document_End:
		target = len(value)
	case .Up, .Down:
		target, column = vertical(f, stops, caret, c.op == .Down)
		keep_column = true
	case .Delete_Backward:
		replace_bytes(f, stop_before(stops, caret), caret, "", .Edit)
		return true
	case .Delete_Forward:
		replace_bytes(f, caret, stop_after(stops, caret), "", .Edit)
		return true
	case .Delete_Word_Backward:
		replace_bytes(f, word_stop(value, stops, caret, false), caret, "", .Edit)
		return true
	case .Delete_Word_Forward:
		replace_bytes(f, caret, word_stop(value, stops, caret, true), "", .Edit)
		return true
	case .Delete_To_Line_Start:
		if line_lo < caret {
			replace_bytes(f, line_lo, caret, "", .Edit)
		}
		return true
	case .Delete_To_Line_End:
		if line_hi > caret {
			replace_bytes(f, caret, line_hi, "", .Edit)
		}
		return true
	case .Delete_To_Paragraph_Start:
		if para_lo < caret {
			replace_bytes(f, para_lo, caret, "", .Edit)
		}
		return true
	case .Delete_To_Paragraph_End:
		end := para_hi if para_hi > caret else caret + break_at(value, caret)
		if end > caret {
			replace_bytes(f, caret, end, "", .Edit)
		}
		return true
	case:
		return false
	}
	set_selection(f, anchor if c.extend else target, target)
	if keep_column {
		f.has_column, f.column = true, column
	}
	return true
}

// A command from the input method, a key equivalent or an action.
@(private)
run_command :: proc(f: ^Field, c: ime.Edit_Command, k: ime.Key_State) -> bool {
	if composing(f) {
		if c.op == .Cancel {
			resolve_now(f, .Cancel)
		} else if while_composing_refused(c.op) {
			refuse(f, .Composing)
		}
		return true
	}
	if k.marked_at_entry {
		#partial switch c.op {
		case .Newline, .Tab, .Backtab, .Cancel:
			return true // this key event ended a composition
		}
	}
	if f.hooks.command != nil {
		f.in_use += 1
		consumed := f.hooks.command(f.hooks.user, c, k)
		f.in_use -= 1
		if consumed {
			return true
		}
	}
	return perform(f, c)
}

// ---------------------------------------------------------------------------------
// Compositions

// Ends the composition in the document only. The changed hook is not called.
@(private)
resolve_quiet :: proc(f: ^Field, how: Resolve) -> (c: Change, changed: bool, err: ime.Error) {
	if !composing(f) {
		return
	}
	f.origin = .Edit
	f.published = false
	err = ime.unmark(&f.session) if how == .Commit else ime.cancel(&f.session)
	if how == .Commit && err == .Rejected {
		reason := f.refusal
		if reason == .Allocation {
			history_discard(&f.history, &f.staged)
			return {}, false, .Allocation
		}
		refuse(f, reason)
		err = ime.cancel(&f.session)
	}
	if err != .None {
		history_discard(&f.history, &f.staged)
		return
	}
	apply_snap(f)
	c, changed = f.pending, f.published
	f.published = false
	return
}

// Ends the composition while the field stays attached and tells the input method.
@(private)
resolve_now :: proc(f: ^Field, how: Resolve) -> ime.Error {
	if !composing(f) {
		return .None
	}
	c, changed, err := resolve_quiet(f, how)
	if err != .None {
		refuse(f, refusal_of(f, err))
		return err
	}
	if active(f) {
		was := f.refusing
		f.refusing = true
		ime.discard_marked_text(f.session.view)
		f.refusing = was
	}
	if changed {
		notify(f, c)
	}
	return .None
}

resolve :: proc(f: ^Field, how: Resolve) -> Error {
	if e := busy(f); e != .None {
		return e
	}
	f.in_use += 1
	defer f.in_use -= 1
	return public_error(f, resolve_now(f, f.config.resolve if how == .Unset else how))
}

// ---------------------------------------------------------------------------------
// Route

@(private)
route_permit :: proc(user: rawptr, kind: ime.Message_Kind) -> bool {
	f := (^Field)(user)
	if kind == .Query {
		return true
	}
	if f.refusing {
		return false
	}
	return f.hooks.permit == nil || f.hooks.permit(f.hooks.user)
}

@(private)
route_deliver :: proc(user: rawptr, m: ime.Message) -> ime.Delivery {
	f := (^Field)(user)
	f.in_use += 1
	defer f.in_use -= 1
	switch m.kind {
	case .Insert:
		was_marked := composing(f)
		e := edit(f, m.text, m.replacement, .Typing)
		if e == .None {
			return .Handled
		}
		f.session.last = e
		refused_by_policy := e == .Hard_Break || (e == .Rejected && f.refusal != .Allocation)
		if was_marked && composing(f) && refused_by_policy {
			// A refused commit ends the composition: no input method would own it.
			resolve_now(f, .Cancel)
			f.session.last = e
		}
		return .Refused
	case .Mark:
		payload, owned, ok := prepare(f, m.text)
		if !ok {
			f.session.last = .Allocation
			refuse(f, .Allocation)
			return .Refused
		}
		defer delete(owned, f.allocator)
		f.origin = .Edit
		f.published = false
		e := ime.mark_text(&f.session, payload, m.selected, m.replacement)
		finish(f, e)
		f.session.last = e
		return .Handled if e == .None else .Refused
	case .Unmark:
		if !composing(f) {
			return .Handled
		}
		f.origin = .Edit
		f.published = false
		e := ime.unmark(&f.session)
		if e == .Rejected && f.refusal == .Allocation {e = .Allocation}
		finish(f, e)
		f.session.last = e
		if e == .Rejected {
			resolve_now(f, .Cancel)
			f.session.last = e
		}
		return .Handled if e == .None else .Refused
	case .Cancel, .Command:
		c, known := ime.edit_command(ime.selector_name(m.selector))
		if m.kind == .Cancel {
			c, known = {.Cancel, false}, true
		}
		if known {
			run_command(f, c, m.key)
		}
		return .Handled
	case .Query:
	}
	return .Handled
}

@(private)
route_key :: proc(user: rawptr, event: rawptr, k: ime.Key_State) -> ime.Key_Route {
	f := (^Field)(user)
	if f.hooks.key != nil {
		return f.hooks.key(f.hooks.user, event, k)
	}
	return .Interpret
}

@(private)
FLAG_SHIFT :: u64(1) << 17
@(private)
FLAG_CONTROL :: u64(1) << 18
@(private)
FLAG_OPTION :: u64(1) << 19
@(private)
FLAG_COMMAND :: u64(1) << 20

@(private)
route_equivalent :: proc(user: rawptr, event: rawptr, k: ime.Key_State) -> bool {
	f := (^Field)(user)
	f.in_use += 1
	defer f.in_use -= 1
	if f.hooks.equivalent != nil && f.hooks.equivalent(f.hooks.user, event, k) {
		return true
	}
	if k.flags & FLAG_COMMAND == 0 {
		return false
	}
	NS.scoped_autoreleasepool()
	chars := intrinsics.objc_send(^NS.String, (^NS.Object)(event), "charactersIgnoringModifiers")
	if chars == nil {
		return false
	}
	c, ok := ime.edit_shortcut(chars->odinString(), k.flags & FLAG_SHIFT != 0, k.flags & FLAG_OPTION != 0, k.flags & FLAG_CONTROL != 0)
	if !ok {
		return false
	}
	if !route_permit(user, .Command) {
		f.session.last = .Rejected
		return false
	}
	return run_command(f, c, k)
}

@(private)
route_action :: proc(user: rawptr, op: ime.Edit_Op) -> bool {
	f := (^Field)(user)
	f.in_use += 1
	defer f.in_use -= 1
	return run_command(f, {op, false}, ime.current_key(&f.session))
}

@(private)
route_settled :: proc(user: rawptr) {
	f := (^Field)(user)
	settled, hook_user := f.hooks.settled, f.hooks.user
	// Applying a pending swap may let the host destroy the field.
	if f.slot != nil && f.slot.active == f {
		slot_apply(f.slot)
	}
	if settled != nil {
		settled(hook_user)
	}
}
