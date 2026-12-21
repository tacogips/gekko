#+build darwin
package dialogs

// Standard native choice and file-selection dialogs for a macOS host that may have no
// window yet (for example a status-bar-only accessory application). Both calls are
// synchronous, main thread only and never nest. No Objective-C object, selector or raw
// pointer is visible to callers; inputs are borrowed until the call returns. Decisions
// live in `state` (shared with the replay driver); the AppKit side is native.odin. See
// impl-plans/gekko-dialogs/design.md.

import st "state"
import NS "core:sys/darwin/Foundation"

Result :: enum {
	Accepted,
	Cancelled,
	Invalid,
	Unavailable,
	Allocation,
}

#assert(int(Result.Accepted) == int(st.Outcome.Accepted))
#assert(int(Result.Cancelled) == int(st.Outcome.Cancelled))
#assert(int(Result.Invalid) == int(st.Outcome.Invalid))
#assert(int(Result.Unavailable) == int(st.Outcome.Unavailable))
#assert(int(Result.Allocation) == int(st.Outcome.Allocation))

// The single call in flight. Touched only on the main thread.
@(private)
g_machine := st.Machine{result = .Unavailable, index = -1}

// Thread, in-progress and argument checks, in that order. The machine is untouched
// unless the call is admitted.
@(private)
begin :: proc(valid: bool, kind: st.Kind, count: int) -> (token: u64, res: Result, ok: bool) {
	a, tok := st.admit(&g_machine, on_main(), valid, kind, count)
	switch a {
	case .Admitted:
		return tok, .Accepted, true
	case .Invalid:
		return 0, .Invalid, false
	case .Not_Main, .Busy:
		return 0, .Unavailable, false
	}
	return 0, .Unavailable, false
}

// Presents a modal choice. `labels` holds 2 to 4 captions in button order; the LAST is
// the cancel escape (bound to Escape). Only Accepted carries a usable index, from 0
// through len(labels)-2; every other result returns -1.
choose :: proc(title, message: string, labels: []string) -> (index: int, result: Result) {
	token, res, ok := begin(st.valid_choose(title, message, labels), .Choose, len(labels))
	if !ok {
		return -1, res
	}
	defer st.release(&g_machine, token)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	native_choose(token, title, message, labels)
	o, idx, _, took := st.take(&g_machine, token)
	if !took {
		return -1, .Unavailable
	}
	return idx, Result(o)
}

// Presents the native single-file open panel. On Accepted the caller owns `path`
// (an absolute filesystem path) and frees it once with `allocator`; every other
// result returns an empty path.
open_file :: proc(title, prompt: string, allocator := context.allocator) -> (path: string, result: Result) {
	token, res, ok := begin(st.valid_open(title, prompt), .Open, 0)
	if !ok {
		return "", res
	}
	defer st.release(&g_machine, token)
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	owned: string
	native_open(token, title, prompt, allocator, &owned)
	o, _, has_path, took := st.take(&g_machine, token)
	if !took || o != .Accepted || !has_path {
		if len(owned) > 0 {
			delete(owned, allocator)
		}
		return "", Result(o) if took else .Unavailable
	}
	return owned, .Accepted
}
