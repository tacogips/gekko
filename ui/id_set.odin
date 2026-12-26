package ui

// The target IDs registered by the open build, so a duplicate is found without scanning the
// staged commands. Open addressing over whole u64 IDs with linear probing, at most half full.
// NO_ID is never a target ID and marks a free slot.

import "core:mem"

@(private)
ID_Set :: struct {
	slots:     []ID, // owned by the window, a power of two long or empty
	count:     int,
	allocator: mem.Allocator,
}

@(private)
ID_SET_MIN :: 16

@(private)
id_set_home :: proc "contextless" (s: ^ID_Set, id: ID) -> int {
	h := u64(id) * 0x9E3779B97F4A7C15
	return int((h ~ (h >> 32)) & u64(len(s.slots) - 1))
}

// The slot holding id, or the free slot where it belongs. The set must not be empty.
@(private)
id_set_find :: proc(s: ^ID_Set, id: ID) -> int {
	i := id_set_home(s, id)
	for {
		when ODIN_TEST {
			registration_work.probes += 1
		}
		if s.slots[i] == id || s.slots[i] == NO_ID {
			return i
		}
		i = (i + 1) & (len(s.slots) - 1)
	}
}

@(private)
id_set_contains :: proc(s: ^ID_Set, id: ID) -> bool {
	return len(s.slots) > 0 && s.slots[id_set_find(s, id)] == id
}

// Makes room for one more ID. False when the allocation fails, leaving the set unchanged.
@(private)
id_set_reserve :: proc(s: ^ID_Set) -> bool {
	if s.count < len(s.slots) / 2 {
		return true
	}
	if len(s.slots) > max(int) / (2 * size_of(ID)) {
		return false
	}
	grown, err := make([]ID, max(ID_SET_MIN, 2 * len(s.slots)), s.allocator)
	if err != nil {
		return false
	}
	old := s.slots
	s.slots = grown
	for id in old {
		if id != NO_ID {
			s.slots[id_set_find(s, id)] = id
		}
	}
	delete(old, s.allocator)
	return true
}

// Only after a successful reserve, for an absent nonzero ID: cannot fail.
@(private)
id_set_insert :: proc(s: ^ID_Set, id: ID) {
	s.slots[id_set_find(s, id)] = id
	s.count += 1
}

// Empties the set and keeps its storage.
@(private)
id_set_clear :: proc(s: ^ID_Set) {
	mem.zero_slice(s.slots)
	s.count = 0
}

@(private)
id_set_destroy :: proc(s: ^ID_Set) {
	delete(s.slots, s.allocator)
	s^ = {}
}
