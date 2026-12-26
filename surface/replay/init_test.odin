#+test
package main

// Startup of a replay session must require a renderer that is Ready, also when the failed
// attempt could not allocate its diagnostic.

import "core:mem"
import "core:testing"
import m "../../metal"
import q "../../vendor/raven/quint-odin"

@(test)
replay_init_requires_ready :: proc(t: ^testing.T) {
	row := make(q.Row)
	defer delete(row)
	row["arg"] = i64(0)

	m.init_fault_arm(.Queue)
	defer m.init_fault_arm(.Not_Run)
	s: Sut
	heap := context.allocator
	context.allocator = mem.Allocator {
		procedure = proc(
			data: rawptr,
			mode: mem.Allocator_Mode,
			size, alignment: int,
			old_memory: rawptr,
			old_size: int,
			loc := #caller_location,
		) -> ([]byte, mem.Allocator_Error) {
			return nil, .Out_Of_Memory
		},
	}
	started := act_init(&s, row)
	context.allocator = heap

	testing.expect(t, !started, "a failed init without text is still a failure")
	testing.expect(t, !s.up && !s.r_live, "no session or renderer is published")
	testing.expect(t, s.mail.block == nil, "no completion block is allocated")
	testing.expect(t, s.r == m.Renderer{}, "the partial acquisition was unwound")
	acquired, released := m.init_fault_counts()
	testing.expect(t, acquired > 0 && acquired == released, "partial references are balanced")
	if s.up {
		teardown(&s)
	}
}
