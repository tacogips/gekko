package state_test

import "core:testing"
import state "../../../dialogs/file_sheet/state"

OWNER_A :: 101
OWNER_B :: 202

// Drives one request to Pending exactly as the host does.
open :: proc(t: ^state.Table, owner: int) -> (slot: int, id: u64) {
	a: state.Admit
	a, slot, id = state.reserve(t, true, true, owner)
	if a != .Admitted {
		return -1, 0
	}
	state.acquire(t, slot, id, .Observer)
	state.acquire(t, slot, id, .Sheet)
	state.begin_sent(t, slot, id)
	state.started(t, slot, id)
	state.unpin(t, slot)
	return slot, id
}

@(test)
text_and_extension_validation :: proc(t: ^testing.T) {
	testing.expect(t, state.valid_text("", 0, state.MAX_TEXT))
	testing.expect(t, !state.valid_text("a\x00b", 0, state.MAX_TEXT))
	testing.expect(t, !state.valid_text("\xff", 0, state.MAX_TEXT))
	testing.expect(t, state.valid_text("café 日本", 0, state.MAX_TEXT))
	good := [?]string{"pdf", "EPUB", "txt", "7z"}
	testing.expect(t, state.valid_extensions(good[:]))
	testing.expect(t, state.valid_extensions(nil))
	for bad in ([]string{"", ".pdf", "p.df", "p df", "*", "*.pdf", "a/b", "a\\b", "pdf\n", "é", "a\x00", "abcdefghijklmnopq"}) {
		one := [1]string{bad}
		testing.expect(t, !state.valid_extensions(one[:]))
		mixed := [2]string{"pdf", bad}
		testing.expect(t, !state.valid_extensions(mixed[:]))
	}
	many: [65]string
	for i in 0 ..< len(many) {
		many[i] = "a"
	}
	testing.expect(t, state.valid_extensions(many[:48]), "48 extensions must be accepted")
	testing.expect(t, state.valid_extensions(many[:64]), "64 extensions must be accepted")
	testing.expect(t, !state.valid_extensions(many[:]))
	testing.expect(t, !state.valid_options("a\x00", "", "", nil))
	testing.expect(t, !state.valid_options("", "", "", []string{"bad."}))
}

@(test)
path_length_boundaries :: proc(t: ^testing.T) {
	buf: [state.MAX_PATH + 8]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'a'
	}
	buf[0] = '/'
	buf[4095] = 0 // 4095 bytes plus the NUL fit exactly
	n, ok := state.path_length(raw_data(buf[:]))
	testing.expect(t, ok)
	testing.expect_value(t, n, 4095)
	buf[4095] = 'a'
	buf[4096] = 0 // 4096 bytes: no NUL inside the bounded buffer
	_, ok = state.path_length(raw_data(buf[:]))
	testing.expect(t, !ok)
	buf[0] = 0 // empty
	_, ok = state.path_length(raw_data(buf[:]))
	testing.expect(t, !ok)
}

@(test)
reserve_order_and_owner_isolation :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	a, _, _ := state.reserve(&tb, false, false, 0)
	testing.expect_value(t, a, state.Admit.Not_Main)
	a, _, _ = state.reserve(&tb, true, false, OWNER_A)
	testing.expect_value(t, a, state.Admit.Invalid)
	a, _, _ = state.reserve(&tb, true, true, 0)
	testing.expect_value(t, a, state.Admit.Invalid)
	testing.expect_value(t, state.count_records(&tb), 0)
	slot, id := open(&tb, OWNER_A)
	testing.expect(t, id != 0)
	a, _, _ = state.reserve(&tb, true, true, OWNER_A)
	testing.expect_value(t, a, state.Admit.Busy)
	slot_b, id_b := open(&tb, OWNER_B)
	testing.expect(t, id_b > id)
	testing.expect(t, slot_b != slot)
	a, _, _ = state.reserve(&tb, true, true, 303)
	testing.expect_value(t, a, state.Admit.Full)
	// Consuming A neither frees B nor disturbs its request.
	rv := state.revoke(&tb, id)
	testing.expect(t, rv.found && rv.end_sheet)
	rel := state.settle(&tb, slot)
	testing.expect_value(t, rel, state.Release{.Sheet, .Observer})
	testing.expect_value(t, state.count_records(&tb), 1)
	r, _, _ := state.poll(&tb, id_b, 8)
	testing.expect_value(t, r, state.Poll.Pending)
}

@(test)
ids_increase_fail_closed_at_exhaustion :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	_, a := open(&tb, OWNER_A)
	state.revoke(&tb, a)
	state.settle(&tb, 0)
	_, b := open(&tb, OWNER_A)
	testing.expect(t, b > a)
	tb.last = max(u64)
	ad, _, _ := state.reserve(&tb, true, true, OWNER_B)
	testing.expect_value(t, ad, state.Admit.Exhausted)
	testing.expect_value(t, state.count_records(&tb), 1)
}

@(test)
claim_publish_poll_once :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	slot, id := open(&tb, OWNER_A)
	_, ok := state.claim(&tb, id + 1)
	testing.expect(t, !ok) // stale id
	cslot, ok2 := state.claim(&tb, id)
	testing.expect(t, ok2 && cslot == slot)
	_, ok = state.claim(&tb, id)
	testing.expect(t, !ok) // duplicate callback
	src := [?]u8{'/', 'a', 'b'}
	testing.expect(t, state.publish(&tb, slot, id, .Chosen, src[:]))
	src[1] = 'Z' // source mutation after the copy
	rel := state.unpin(&tb, slot)
	testing.expect_value(t, rel, state.Release{.Sheet}) // the sheet goes at completion
	testing.expect_value(t, state.count_live(&tb, .Observer), 1) // the observer waits for the poll
	testing.expect(t, !state.publish(&tb, slot, id, .Cancelled, nil)) // second publish
	r, n, ps := state.poll(&tb, id, 3)
	testing.expect_value(t, r, state.Poll.Chosen)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(state.path_bytes(&tb, ps)), "/ab")
	rel = state.settle(&tb, ps)
	testing.expect_value(t, rel, state.Release{.Observer})
	testing.expect_value(t, state.count_records(&tb), 0)
	r, _, _ = state.poll(&tb, id, 3)
	testing.expect_value(t, r, state.Poll.Stale)
	_, ok = state.claim(&tb, id)
	testing.expect(t, !ok)
}

@(test)
short_output_and_overlong_publish_fail :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	slot, id := open(&tb, OWNER_A)
	state.claim(&tb, id)
	state.publish(&tb, slot, id, .Chosen, []u8{'/', 'x', 'y', 'z'})
	state.unpin(&tb, slot)
	r, n, ps := state.poll(&tb, id, 3)
	testing.expect_value(t, r, state.Poll.Failed)
	testing.expect_value(t, n, 0)
	state.settle(&tb, ps)
	slot, id = open(&tb, OWNER_A)
	state.claim(&tb, id)
	long: [state.MAX_PATH]u8
	state.publish(&tb, slot, id, .Chosen, long[:]) // 4096 bytes cannot be a path
	state.unpin(&tb, slot)
	r, n, ps = state.poll(&tb, id, 8192)
	testing.expect_value(t, r, state.Poll.Failed)
	state.settle(&tb, ps)
	slot, id = open(&tb, OWNER_A)
	state.claim(&tb, id)
	state.publish(&tb, slot, id, .Chosen, nil) // empty
	state.unpin(&tb, slot)
	r, _, ps = state.poll(&tb, id, 8)
	testing.expect_value(t, r, state.Poll.Failed)
	state.settle(&tb, ps)
	testing.expect_value(t, state.count_records(&tb), 0)
}

@(test)
revocation_defers_release_while_pinned :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	slot, id := open(&tb, OWNER_A)
	cs, _ := state.claim(&tb, id) // a completion frame is active
	testing.expect_value(t, cs, slot)
	rv := state.revoke(&tb, id)
	testing.expect(t, rv.found && rv.end_sheet)
	testing.expect_value(t, state.settle(&tb, slot), state.Release{}) // pinned: nothing released
	testing.expect_value(t, state.count_records(&tb), 1) // the owner stays reserved
	ad, _, _ := state.reserve(&tb, true, true, OWNER_A)
	testing.expect_value(t, ad, state.Admit.Busy)
	testing.expect(t, !state.publish(&tb, slot, id, .Chosen, []u8{'/', 'a'})) // revoked: cannot publish
	rv = state.revoke(&tb, id)
	testing.expect(t, !rv.found) // a second revocation does nothing
	rel := state.unpin(&tb, slot)
	testing.expect_value(t, rel, state.Release{.Sheet, .Observer})
	testing.expect_value(t, state.count_records(&tb), 0)
	testing.expect_value(t, tb.acquired, tb.released)
}

@(test)
setup_rollback_and_inline_completion :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	// Rollback after the observer only: the sheet was never acquired and is never ended.
	_, slot, id := state.reserve(&tb, true, true, OWNER_A)
	state.acquire(&tb, slot, id, .Observer)
	rv := state.revoke(&tb, id)
	testing.expect(t, rv.found && !rv.end_sheet)
	testing.expect_value(t, state.started(&tb, slot, id), state.Started.Revoked)
	testing.expect_value(t, state.unpin(&tb, slot), state.Release{.Observer})
	testing.expect_value(t, state.count_records(&tb), 0)
	// Inline completion during setup, then the begin tail.
	_, slot, id = state.reserve(&tb, true, true, OWNER_A)
	state.acquire(&tb, slot, id, .Observer)
	state.acquire(&tb, slot, id, .Sheet)
	state.begin_sent(&tb, slot, id)
	_, ok := state.claim(&tb, id)
	testing.expect(t, ok)
	state.publish(&tb, slot, id, .Cancelled, nil)
	testing.expect_value(t, state.unpin(&tb, slot), state.Release{}) // still pinned by begin
	testing.expect_value(t, state.started(&tb, slot, id), state.Started.Done)
	testing.expect_value(t, state.unpin(&tb, slot), state.Release{.Sheet})
	r, _, ps := state.poll(&tb, id, 0)
	testing.expect_value(t, r, state.Poll.Cancelled)
	state.settle(&tb, ps)
	testing.expect_value(t, state.count_records(&tb), 0)
	testing.expect_value(t, tb.acquired, tb.released)
}

@(test)
close_owner_revokes_unread_choice :: proc(t: ^testing.T) {
	tb: state.Table
	state.init(&tb, 2)
	slot, id := open(&tb, OWNER_A)
	state.claim(&tb, id)
	state.publish(&tb, slot, id, .Chosen, []u8{'/', 'q'})
	state.unpin(&tb, slot)
	rv, cs := state.close_owner(&tb, OWNER_A)
	testing.expect(t, rv.found && !rv.end_sheet && cs == slot)
	testing.expect_value(t, state.settle(&tb, slot), state.Release{.Observer})
	r, _, _ := state.poll(&tb, id, 8)
	testing.expect_value(t, r, state.Poll.Stale)
	rv, _ = state.close_owner(&tb, OWNER_A)
	testing.expect(t, !rv.found)
}
