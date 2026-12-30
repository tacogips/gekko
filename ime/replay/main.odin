#+feature dynamic-literals
package main

// Test-only replay runner for ime/composition.qnt. Not part of the shipping package.
//
// Follows ui/replay/main.odin and vendor/raven/replay/main.odin: a q.Model with
// selector `op`. Each action drives the REAL session procedures from the applied op
// and its integer argument alone. State is never restored from expected columns;
// matches() compares observed values against every column on every row, including
// init. The rollback snapshot is inspected through the read-only session_saved
// projection. Offsets are recomputed from the observed text by counting scalars, not
// by the production index tables.
//
// Build/run: RAVEN_RUNNER=ime/replay bin/raven quint test ime/composition.qnt safe N S SEED
// Direct:    odin build ime/replay -out:"$(bin/raven home)/ime_replay" && "$(bin/raven home)/ime_replay" TRACE...
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../vendor/raven/quint-odin"
import ime ".."

TOKENS :: [5]string{"", "😀", "に", "にほん", "日本"}
UNITS :: [5]int{0, 2, 1, 3, 2}

Rec :: struct {
	changes:   int,
	last_kind: ime.Change_Kind,
	commands:  int,
}

Obs :: struct {
	tok, ss, se:       int,
	mlo, mhi:          int,
	stok, sss, sse:    int,
}

Sut :: struct {
	sess:  ime.Session,
	ready: bool,
	rec:   Rec,
	op:    string, // applied op (a literal owned by the model, never freed)
	arg:   i64,
	pre:   Obs, // observed before the applied operation
	res:   int,
}

// ---- hooks and observation --------------------------------------------------

on_changed :: proc(user: rawptr, kind: ime.Change_Kind, old, new: ime.View) {
	r := (^Rec)(user)
	r.changes += 1
	r.last_kind = kind
}

on_command :: proc(user: rawptr, sel: rawptr) -> bool {
	r := (^Rec)(user)
	r.commands += 1
	return true
}

// UTF-16 units of str[:upto], counting scalars.
units_in :: proc(str: string, upto: int) -> int {
	n := 0
	for r, i in str {
		if i >= upto {
			break
		}
		n += 2 if r >= 0x10000 else 1
	}
	return n
}

decode_tok :: proc(str: string) -> int {
	if len(str) < 2 || str[0] != 'a' || str[len(str) - 1] != 'b' {
		return -1
	}
	mid := str[1:len(str) - 1]
	toks := TOKENS
	for t, i in toks {
		if t == mid {
			return i
		}
	}
	return -1
}

observe :: proc(sess: ^ime.Session) -> Obs {
	o := Obs{mlo = -1, mhi = -1, stok = -1, sss = -1, sse = -1}
	v := ime.session_read(sess)
	o.tok = decode_tok(v.text)
	o.ss = units_in(v.text, v.sel_lo)
	o.se = units_in(v.text, v.sel_hi)
	if v.has_mark {
		o.mlo = units_in(v.text, v.mark_lo)
		o.mhi = units_in(v.text, v.mark_hi)
	}
	if sv, ok := ime.session_saved(sess); ok {
		o.stok = decode_tok(sv.text)
		o.sss = units_in(sv.text, sv.sel_lo)
		o.sse = units_in(sv.text, sv.sel_hi)
	}
	return o
}

// Effect kind observed through the hooks; at most one per step.
effect_kind :: proc(r: ^Rec) -> (fx: int, ok: bool) {
	n := r.changes + r.commands
	if n == 0 {
		return 0, true
	}
	if n > 1 {
		return -1, false
	}
	if r.commands == 1 {
		return 5, true
	}
	switch r.last_kind {
	case .Mark:
		return 1, true
	case .Commit:
		return 2, true
	case .Unmark:
		return 3, true
	case .Cancel:
		return 4, true
	}
	return -1, false
}

// ---- action plumbing --------------------------------------------------------

bounded :: proc(row: q.Row, name: string, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row[name])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", name, lo, hi)
		return 0, false
	}
	return v, true
}

begin_step :: proc(s: ^Sut, op: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	arg, ok := bounded(row, "arg", lo, hi)
	if !ok {
		return false
	}
	s.op = op
	s.arg = arg
	s.pre = observe(&s.sess)
	s.rec = {}
	s.res = 0
	return true
}

end_step :: proc(s: ^Sut, err: ime.Error) -> bool {
	s.res = 0 if err == .None else 1
	return true
}

destroy :: proc(s: ^Sut) {
	if s.ready {
		if e := ime.session_destroy(&s.sess); e != .None {
			fmt.eprintln("session_destroy:", e)
		}
		s.ready = false
	}
}

hooks :: proc() -> ime.Hooks {
	return ime.Hooks{changed = on_changed, command = on_command}
}

DUMMY_SEL :: rawptr(uintptr(0x1000))

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arg, ok := bounded(row, "arg", 0, 0); !ok || arg != 0 {
		return false
	}
	destroy(s)
	s.rec = {}
	if e := ime.session_init(&s.sess, "a😀b", 1, 5, hooks(), &s.rec); e != .None {
		fmt.eprintln("session_init:", e)
		return false
	}
	s.ready = true
	s.op = "init"
	s.arg = 0
	s.pre = observe(&s.sess)
	s.res = 0
	return true
}

// The relative selection for rs against a payload of width wp units.
rel_range :: proc(rs: int, wp: int) -> ime.Range {
	switch rs {
	case 0:
		return ime.MISSING
	case 1:
		return ime.Range{0, uint(wp)}
	}
	return ime.Range{1, uint(wp - 1)}
}

// The explicit replacement covering the whole middle of the current document.
whole_middle :: proc(s: ^Sut) -> ime.Range {
	w := UNITS
	return ime.Range{1, uint(w[max(s.pre.tok, 0)])}
}

do_mark :: proc(s: ^Sut, op: string, row: q.Row, explicit: bool) -> bool {
	if !begin_step(s, op, row, 4, 4 * 4 + 2) {
		return false
	}
	pt, rs := int(s.arg / 4), int(s.arg % 4)
	if pt < 1 || pt > 4 || rs > 2 || (rs == 2 && pt < 3) {
		fmt.eprintfln("%s argument %d is outside the model domain", op, s.arg)
		return false
	}
	toks, widths := TOKENS, UNITS
	repl := whole_middle(s) if explicit else ime.MISSING
	return end_step(s, ime.mark_text(&s.sess, toks[pt], rel_range(rs, widths[pt]), repl))
}

act_mark :: proc(s: ^Sut, row: q.Row) -> bool {return do_mark(s, "mark", row, false)}
act_mark_at :: proc(s: ^Sut, row: q.Row) -> bool {return do_mark(s, "mark_at", row, true)}

act_mark_empty :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "mark_empty", row, 0, 0) {
		return false
	}
	return end_step(s, ime.mark_text(&s.sess, "", ime.Range{0, 0}, ime.MISSING))
}

do_commit :: proc(s: ^Sut, op: string, row: q.Row, explicit: bool) -> bool {
	if !begin_step(s, op, row, 0, 4) {
		return false
	}
	toks := TOKENS
	repl := whole_middle(s) if explicit else ime.MISSING
	return end_step(s, ime.insert_text(&s.sess, toks[s.arg], repl))
}

act_commit :: proc(s: ^Sut, row: q.Row) -> bool {return do_commit(s, "commit", row, false)}
act_commit_at :: proc(s: ^Sut, row: q.Row) -> bool {return do_commit(s, "commit_at", row, true)}

act_unmark :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "unmark", row, 0, 0) {
		return false
	}
	return end_step(s, ime.unmark(&s.sess))
}

act_cancel :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "cancel", row, 0, 0) {
		return false
	}
	return end_step(s, ime.cancel(&s.sess))
}

// Native Escape: cancelOperation: through the command path.
act_esc :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "esc", row, 0, 0) {
		return false
	}
	ime.command(&s.sess, DUMMY_SEL, true)
	return end_step(s, .None)
}

act_command :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "command", row, 0, 0) {
		return false
	}
	ime.command(&s.sess, DUMMY_SEL, false)
	return end_step(s, .None)
}

// Host selection while idle. The unit offsets 1 and 1+w are converted to bytes by
// counting scalars of the observed text.
act_select :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "select", row, 0, 2) {
		return false
	}
	toks := TOKENS
	if s.pre.tok < 0 {
		fmt.eprintln("select: document is not a model document")
		return false
	}
	start := 1
	end := 1 + len(toks[s.pre.tok])
	lo, hi := start, end
	switch s.arg {
	case 1:
		hi = start
	case 2:
		lo = end
	}
	return end_step(s, ime.session_select(&s.sess, lo, hi))
}

// Operations the model rejects. Each must fail with Invalid_Range and change nothing.
act_invalid :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "invalid", row, 0, 3) {
		return false
	}
	widths := UNITS
	total := uint(2 + widths[max(s.pre.tok, 0)])
	err: ime.Error
	switch s.arg {
	case 0:
		err = ime.insert_text(&s.sess, "に", ime.Range{total + 1, 0})
	case 1:
		if s.pre.tok != 1 {
			fmt.eprintln("invalid 1 is only defined while the middle is the emoji")
			return false
		}
		err = ime.mark_text(&s.sess, "に", ime.MISSING, ime.Range{2, 0})
	case 2:
		err = ime.mark_text(&s.sess, "にほん", ime.Range{4, 0}, ime.MISSING)
	case 3:
		err = ime.insert_text(&s.sess, "に", ime.Range{1, max(uint)})
	}
	if err != .Invalid_Range {
		fmt.eprintfln("invalid %d was not rejected with Invalid_Range: %v", s.arg, err)
		return false
	}
	return end_step(s, err)
}

// ---- comparison -------------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: i64) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	cur := observe(&s.sess)
	fx, fx_ok := effect_kind(&s.rec)
	if !fx_ok {
		fmt.eprintfln("  more than one effect in one step: %d changes, %d commands", s.rec.changes, s.rec.commands)
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "tok", i64(cur.tok))
	compare(&ok, row, "ss", i64(cur.ss))
	compare(&ok, row, "se", i64(cur.se))
	compare(&ok, row, "mlo", i64(cur.mlo))
	compare(&ok, row, "mhi", i64(cur.mhi))
	compare(&ok, row, "stok", i64(cur.stok))
	compare(&ok, row, "sss", i64(cur.sss))
	compare(&ok, row, "sse", i64(cur.sse))
	compare(&ok, row, "res", i64(s.res))
	compare(&ok, row, "fx", i64(fx))
	compare(&ok, row, "ptok", i64(s.pre.tok))
	compare(&ok, row, "pss", i64(s.pre.ss))
	compare(&ok, row, "pse", i64(s.pre.se))
	compare(&ok, row, "pmlo", i64(s.pre.mlo))
	compare(&ok, row, "pmhi", i64(s.pre.mhi))
	compare(&ok, row, "pstok", i64(s.pre.stok))
	compare(&ok, row, "psss", i64(s.pre.sss))
	compare(&ok, row, "psse", i64(s.pre.sse))
	return ok && fx_ok
}

// ---- driver -----------------------------------------------------------------

replay_all :: proc(model: q.Model(Sut)) -> int {
	for path in os.args[1:] {
		s: Sut
		ok := q.replay(model, &s, path)
		destroy(&s) // clean up before any nonzero exit
		free_all(context.temp_allocator) // release temporary storage between traces
		if !ok {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
	}
	fmt.println("Replayed", len(os.args) - 1, "traces")
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"mark" = act_mark,
			"mark_at" = act_mark_at,
			"mark_empty" = act_mark_empty,
			"commit" = act_commit,
			"commit_at" = act_commit_at,
			"unmark" = act_unmark,
			"cancel" = act_cancel,
			"esc" = act_esc,
			"command" = act_command,
			"select" = act_select,
			"invalid" = act_invalid,
		},
		matches  = matches,
	}
	code := replay_all(model)
	delete(model.actions)

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
