#+build darwin
package gekko_gpu

// Completion latches: a consumer that must not import Foundation or Metal can
// still learn when one command finished. One latch serves one command. The
// latch storage must stay at a stable address and outlive every possible
// callback, including one from a command that was later abandoned.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"

Latch_State :: enum u32 {
	Pending,
	Completed,
	Failed,
}

Latch :: struct {
	state: u32,
	block: ^NS.Block, // owned +1 while initialized
}

// The autorelease pool a consumer needs around frame work, without importing Foundation.
scoped_pool :: NS.scoped_autoreleasepool

@(private)
latch_done :: proc "c" (user: rawptr, cmd: ^Command) {
	context = runtime.default_context()
	state := Latch_State.Completed if completed(cmd) else Latch_State.Failed
	// Last access to the latch: the release store publishes completion.
	intrinsics.atomic_store_explicit(&(^Latch)(user).state, u32(state), .Release)
}

// False when l is nil, already initialized, or the block cannot be allocated.
latch_init :: proc(l: ^Latch) -> bool {
	if l == nil || l.block != nil {return false}
	intrinsics.atomic_store_explicit(&l.state, u32(Latch_State.Pending), .Release)
	l.block = NS.Block_createLocalWithParam(l, latch_done)
	return l.block != nil
}

// Borrowed block for on_complete or a window frame hook; nil when uninitialized.
latch_block :: proc(l: ^Latch) -> ^NS.Block {
	return l.block if l != nil else nil
}

latch_state :: proc(l: ^Latch) -> Latch_State {
	if l == nil {return .Pending}
	return Latch_State(intrinsics.atomic_load_explicit(&l.state, .Acquire))
}

// Releases the latch's own reference. Commands keep their copy, so this does not
// revoke a pending callback; the storage rule above still applies.
latch_destroy :: proc(l: ^Latch) {
	if l == nil || l.block == nil {return}
	l.block->release()
	l.block = nil
}
