package gekko_text_field

// Undo entries over committed bytes. No platform import. The arithmetic is modelled
// in History.lean. Staging allocates everything an accepted edit needs, so publishing
// cannot fail.

import "base:runtime"

@(private)
Directed :: struct {
	anchor, caret: int,
}

@(private)
Entry :: struct {
	at:       int,
	removed:  []u8, // owned
	inserted: []u8, // owned
	before:   Directed,
	after:    Directed,
	sealed:   bool, // no further typing may join
}

@(private)
History :: struct {
	allocator: runtime.Allocator,
	budget:    int,
	undo:      [dynamic]Entry, // oldest first
	redo:      [dynamic]Entry, // next redo last
	used:      int, // bytes held by undo plus redo
}

@(private)
Staged :: struct {
	active: bool,
	join:   bool,
	entry:  Entry, // owned unless join
	joined: []u8, // owned replacement for the top entry's inserted bytes
}

@(private)
entry_cost :: proc(e: Entry) -> int {
	return len(e.removed) + len(e.inserted)
}

@(private)
entry_free :: proc(h: ^History, e: Entry) {
	delete(e.removed, h.allocator)
	delete(e.inserted, h.allocator)
}

@(private)
history_init :: proc(h: ^History, budget: int, allocator: runtime.Allocator) {
	h^ = {allocator = allocator, budget = budget}
	h.undo.allocator = allocator
	h.redo.allocator = allocator
}

@(private)
history_drop_redo :: proc(h: ^History) {
	for e in h.redo {
		h.used -= entry_cost(e)
		entry_free(h, e)
	}
	clear(&h.redo)
}

@(private)
history_clear :: proc(h: ^History) {
	history_drop_redo(h)
	for e in h.undo {
		entry_free(h, e)
	}
	clear(&h.undo)
	h.used = 0
}

@(private)
history_destroy :: proc(h: ^History) {
	history_clear(h)
	delete(h.undo)
	delete(h.redo)
	h^ = {}
}

@(private)
history_seal :: proc(h: ^History) {
	if len(h.undo) > 0 {
		h.undo[len(h.undo) - 1].sealed = true
	}
}

// Common prefix and suffix on scalar boundaries.
@(private)
diff_span :: proc(before, after: string) -> (at, removed, inserted: int) {
	limit := min(len(before), len(after))
	p := 0
	for p < limit && before[p] == after[p] {
		p += 1
	}
	for p > 0 && ((p < len(before) && before[p] & 0xC0 == 0x80) || (p < len(after) && after[p] & 0xC0 == 0x80)) {
		p -= 1
	}
	s := 0
	for s < limit - p && before[len(before) - 1 - s] == after[len(after) - 1 - s] {
		s += 1
	}
	for s > 0 && before[len(before) - s] & 0xC0 == 0x80 {
		s -= 1
	}
	return p, len(before) - s - p, len(after) - s - p
}

@(private)
ends_in_space :: proc(b: []u8) -> bool {
	n := len(b)
	if n == 0 {
		return false
	}
	switch b[n - 1] {
	case ' ', '\t', '\n', '\r':
		return true
	}
	return n >= 3 && string(b[n - 3:]) == "\u3000"
}

@(private)
starts_with_space :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	switch s[0] {
	case ' ', '\t', '\n', '\r':
		return true
	}
	return len(s) >= 3 && s[:3] == "\u3000"
}

// `typing` marks a plain keystroke that may join the previous typed entry.
@(private)
history_stage :: proc(h: ^History, before, after: string, sel_before, sel_after: Directed, typing: bool) -> (st: Staged, ok: bool) {
	if h.budget == 0 || before == after {
		return {}, true
	}
	at, nr, ni := diff_span(before, after)
	if typing && nr == 0 && len(h.undo) > 0 && len(h.redo) == 0 {
		top := h.undo[len(h.undo) - 1]
		text := after[at:at + ni]
		if !top.sealed && len(top.removed) == 0 && at == top.at + len(top.inserted) &&
		   !(ends_in_space(top.inserted) && !starts_with_space(text)) &&
		   entry_cost(top) + ni <= h.budget {
			joined, err := make([]u8, len(top.inserted) + ni, h.allocator)
			if err != nil {
				return {}, false
			}
			copy(joined, top.inserted)
			copy(joined[len(top.inserted):], text)
			return Staged{active = true, join = true, joined = joined, entry = {after = sel_after}}, true
		}
	}
	removed, rerr := make([]u8, nr, h.allocator)
	if rerr != nil {
		return {}, false
	}
	inserted, ierr := make([]u8, ni, h.allocator)
	if ierr != nil {
		delete(removed, h.allocator)
		return {}, false
	}
	copy(removed, before[at:at + nr])
	copy(inserted, after[at:at + ni])
	if reserve(&h.undo, len(h.undo) + 1) != nil {
		delete(removed, h.allocator)
		delete(inserted, h.allocator)
		return {}, false
	}
	return Staged{active = true, entry = {at = at, removed = removed, inserted = inserted, before = sel_before, after = sel_after, sealed = !typing}}, true
}

@(private)
history_discard :: proc(h: ^History, st: ^Staged) {
	if st.active {
		if st.join {
			delete(st.joined, h.allocator)
		} else {
			entry_free(h, st.entry)
		}
	}
	st^ = {}
}

// Frees the oldest entries until the rest fits the budget, then closes the gap once. The newest
// entry always stays.
@(private)
history_evict :: proc(h: ^History) {
	evicted := 0
	for h.used > h.budget && len(h.undo) - evicted > 1 {
		e := h.undo[evicted]
		h.used -= entry_cost(e)
		entry_free(h, e)
		evicted += 1
	}
	if evicted == 0 {
		return
	}
	remove_range(&h.undo, 0, evicted)
	when TEXT_FIELD_COUNT_WORK {
		work.undo_moves += len(h.undo)
	}
}

@(private)
history_publish :: proc(h: ^History, st: ^Staged) {
	if !st.active {
		return
	}
	history_drop_redo(h)
	if st.join {
		top := &h.undo[len(h.undo) - 1]
		h.used += len(st.joined) - len(top.inserted)
		delete(top.inserted, h.allocator)
		top.inserted = st.joined
		top.after = st.entry.after
	} else if entry_cost(st.entry) > h.budget {
		// Only an edit of an oversized document can exceed the budget: nothing older
		// can be undone past it.
		history_clear(h)
		entry_free(h, st.entry)
		st^ = {}
		return
	} else {
		append(&h.undo, st.entry)
		h.used += entry_cost(st.entry)
	}
	history_evict(h)
	st^ = {}
}
