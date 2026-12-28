#+build darwin
package file_sheet

// One nonblocking single-file chooser attached to a window as a sheet. Main thread only, no
// nested loop, no waiting and no activation. The application keeps every policy: title,
// message, allowed extensions, what a chosen path means and whether it may still be acted
// on. A path grants no authority. No Objective-C object, selector or raw pointer is visible
// here. Decisions live in `state` (shared with the replay driver); the AppKit side is
// native.odin. See impl-plans/gekko-sheets/design.md and README.md.
//
// Ownership. `begin` borrows every string and the extension slice only until it returns;
// the package copies what it keeps. `poll` writes a chosen path into the caller's own
// bytes, which the caller keeps for as long as it likes. The package keeps no pointer to
// caller memory after any call returns.

import "base:runtime"
import st "state"
import NS "core:sys/darwin/Foundation"

// A distinct nonzero request identity (never reused within the process). Zero is no request.
Request :: distinct u64

Reason :: enum {
	Invalid, // malformed text or extension list, or an unusable owner number
	Busy, // the parent already has a request, or already shows a sheet
	Unavailable, // not the main thread, no live parent, or no request ids left
	Allocation, // native storage or objects could not be created
}

Status :: enum {
	Unavailable, // not the main thread: nothing was consumed or touched
	Pending, // the sheet is still showing (or completing)
	Stale, // not a live request (already consumed, cancelled or never issued)
	Cancelled, // the user dismissed the sheet; no bytes
	Failed, // an unusable selection, a short output slice or an unexpected response; no bytes
	Chosen, // exactly one file; `n` bytes were written
}

Options :: struct {
	title:      string, // optional
	message:    string, // optional
	prompt:     string, // optional confirm button caption
	extensions: []string, // bare suffixes ("pdf"); empty means unrestricted
}

// The longest path poll can deliver (a 4096 byte representation includes its NUL).
MAX_PATH :: st.MAX_PATH - 1

// Maximum number of bare suffixes accepted by begin.
MAX_EXTENSIONS :: st.MAX_EXTENSIONS

// The package state; touched only on the main thread.
@(private)
g_table := st.Table {
	limit = st.CAPACITY,
}

@(private)
Native_Slot :: struct {
	panel:    rawptr, // retained by the package while the sheet is live
	block:    rawptr, // the creator's block ownership, until handed to AppKit
	observer: rawptr, // the retained close observer token
}

@(private)
g_native: [st.CAPACITY]Native_Slot

// The package owns the retained panel. Only the main thread touches this slot.
@(private)
g_prewarm: struct {
	panel: rawptr,
	building: bool,
}

// Builds the next file dialog without showing it or taking focus. Call on the
// main thread while the application rests, after the shared application exists.
// The first construction may block for over a second. A waiting panel is success.
prewarm :: proc() -> (reason: Reason, ok: bool) {
	if !on_main() || !g_presenter.app_ready() {
		return .Unavailable, false
	}
	if g_prewarm.building {
		return .Busy, false
	}
	if g_prewarm.panel != nil {
		return .Invalid, true
	}
	pool := NS.AutoreleasePool.alloc()->init()
	if pool == nil {
		return .Allocation, false
	}
	defer pool->drain()
	g_prewarm.building = true
	defer g_prewarm.building = false
	g_prewarm.panel = g_presenter.panel_new()
	if g_prewarm.panel == nil {
		return .Allocation, false
	}
	return .Invalid, true
}

// Releases an unused prewarmed dialog. Harmless on a worker or with no waiting dialog.
discard_prewarmed :: proc() {
	if !on_main() || g_prewarm.panel == nil {
		return
	}
	panel := g_prewarm.panel // lifetime: ownership moves from the slot through release_panel.
	g_prewarm.panel = nil
	g_presenter.release_panel(panel)
}

// Starts the sheet on the window `owner` (its window number, sampled immediately before this
// call on the main thread; for a Gekko window see window.native_window_number). On success
// the returned request is nonzero and one terminal result will eventually be polled; on
// failure there is no request and nothing is left behind.
begin :: proc(owner: int, options: Options) -> (request: Request, reason: Reason, ok: bool) {
	if !on_main() {
		return 0, .Unavailable, false
	}
	valid := st.valid_options(options.title, options.message, options.prompt, options.extensions)
	admit, slot, id := st.reserve(&g_table, true, valid, owner)
	switch admit {
	case .Admitted:
	case .Not_Main, .Exhausted:
		return 0, .Unavailable, false
	case .Invalid:
		return 0, .Invalid, false
	case .Busy:
		return 0, .Busy, false
	case .Full:
		return 0, .Allocation, false
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	why, started := setup(slot, id, owner, options)
	if !started {
		rollback(slot, id)
		return 0, why, false
	}
	switch st.started(&g_table, slot, id) {
	case .Pending, .Done:
		apply_release(slot, st.unpin(&g_table, slot))
		return Request(id), .Invalid, true
	case .Revoked:
		rollback(slot, id)
		return 0, .Unavailable, false
	}
	return 0, .Unavailable, false
}

// The current state of a request, consuming a terminal result exactly once. `out` is the
// caller's byte slice: only Chosen writes it (exactly `n` bytes, no terminator). A slice that
// is too short consumes the result as Failed with nothing written.
poll :: proc(request: Request, out: []u8) -> (status: Status, n: int) {
	if !on_main() {
		return .Unavailable, 0
	}
	r, count, slot := st.poll(&g_table, u64(request), len(out))
	switch r {
	case .Stale:
		return .Stale, 0
	case .Pending:
		return .Pending, 0
	case .Cancelled, .Failed, .Chosen:
	}
	if r == .Chosen {
		copy(out, st.path_bytes(&g_table, slot)[:count])
	}
	apply_release(slot, st.settle(&g_table, slot))
	switch r {
	case .Chosen:
		return .Chosen, count
	case .Cancelled:
		return .Cancelled, 0
	case .Failed, .Stale, .Pending:
	}
	return .Failed, 0
}

// Revokes a pending or unread request and consumes the handle immediately. A stale handle is
// ignored; a worker thread does nothing. No later poll is needed.
cancel :: proc(request: Request) {
	if !on_main() {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	revoke_id(u64(request))
}

// ---- internals --------------------------------------------------------------------------

@(private)
take_panel :: proc() -> rawptr {
	panel := g_prewarm.panel // lifetime: the returned panel belongs to the setup slot.
	if panel != nil {
		g_prewarm.panel = nil
		return panel
	}
	return g_presenter.panel_new()
}

@(private)
MODAL_OK :: 1 // NSModalResponseOK
@(private)
MODAL_CANCEL :: 0 // NSModalResponseCancel

// Everything native, in acquisition order: observer, panel, configuration, block, start.
// Rechecks the live setup and the parent identity after every native call.
@(private)
setup :: proc(slot: int, id: u64, owner: int, o: Options) -> (reason: Reason, ok: bool) {
	p := &g_presenter
	n := &g_native[slot]
	win := p.window(owner)
	if win == nil {
		return .Unavailable, false
	}
	if p.has_sheet(win) {
		return .Busy, false
	}
	alive :: proc(s: int, request: u64, parent: int, window: rawptr) -> bool {
		return st.in_setup(&g_table, s, request) && g_presenter.window(parent) == window
	}

	n.observer = p.observe(win, id)
	if n.observer == nil {
		return .Allocation, false
	}
	if !st.acquire(&g_table, slot, id, .Observer) {
		p.unobserve(n.observer)
		n.observer = nil
		return .Unavailable, false
	}
	if !alive(slot, id, owner, win) {
		return .Unavailable, false
	}

	n.panel = take_panel()
	if n.panel == nil {
		return .Allocation, false
	}
	if !st.acquire(&g_table, slot, id, .Sheet) {
		p.release_panel(n.panel)
		n.panel = nil
		return .Unavailable, false
	}
	if !alive(slot, id, owner, win) {
		return .Unavailable, false
	}
	if !p.panel_setup(n.panel, o.title, o.message, o.prompt, o.extensions) {
		return .Allocation, false
	}
	if !alive(slot, id, owner, win) {
		return .Unavailable, false
	}

	n.block = p.block_new(id)
	if n.block == nil {
		return .Allocation, false
	}
	if !alive(slot, id, owner, win) {
		return .Unavailable, false
	}

	// The record is complete before the start is sent, so an inline completion finds it.
	if !st.begin_sent(&g_table, slot, id) {
		return .Unavailable, false
	}
	p.begin_sheet(n.panel, win, n.block)
	// AppKit copied what it needs: the creator's ownership ends here, success or inline end.
	p.release_block(n.block)
	n.block = nil
	return .Invalid, true
}

// Reverse-order release of a failed or revoked setup (the begin frame still pins the record).
@(private)
rollback :: proc(slot: int, id: u64) {
	rv := st.revoke(&g_table, id)
	if rv.end_sheet {
		g_presenter.end_sheet(g_table.rec[slot].owner, g_native[slot].panel)
	}
	apply_release(slot, st.unpin(&g_table, slot))
}

// The close observer and cancel: revoke, end the matching sheet once, release when unpinned.
@(private)
revoke_id :: proc(id: u64) -> bool {
	rv := st.revoke(&g_table, id)
	if !rv.found {
		return false
	}
	slot := st.find(&g_table, id)
	st.pin(&g_table, slot)
	if rv.end_sheet {
		g_presenter.end_sheet(g_table.rec[slot].owner, g_native[slot].panel)
	}
	apply_release(slot, st.unpin(&g_table, slot))
	return true
}

// Physical release of what `settle` named. A slot without resources is forgotten.
@(private)
apply_release :: proc(slot: int, rel: st.Release) {
	if rel == {} {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	n := &g_native[slot]
	if .Sheet in rel {
		if n.block != nil {
			g_presenter.release_block(n.block)
			n.block = nil
		}
		if n.panel != nil {
			g_presenter.release_panel(n.panel)
			n.panel = nil
		}
	}
	if .Observer in rel {
		if n.observer != nil {
			g_presenter.unobserve(n.observer)
			n.observer = nil
		}
	}
}

// The sheet completion, by value request id. Duplicates and stale ids resolve no record.
@(private)
sheet_completed :: proc(id: u64, response: int) {
	if !on_main() {
		return
	}
	slot, ok := st.claim(&g_table, id)
	if !ok {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	buf: [st.MAX_PATH]u8
	status := st.Status.Failed
	n := 0
	switch response {
	case MODAL_OK:
		status, n = extract(g_native[slot].panel, buf[:])
	case MODAL_CANCEL:
		status = .Cancelled
	}
	// The bytes are copied into the record before the pool drains; publish only if current.
	st.publish(&g_table, slot, id, status, buf[:n])
	apply_release(slot, st.unpin(&g_table, slot))
}

// Exactly one file URL with a complete, nonempty representation that fits the buffer.
@(private)
extract :: proc(panel: rawptr, buf: []u8) -> (status: st.Status, n: int) {
	p := &g_presenter
	urls := p.urls(panel)
	if urls == nil || p.url_count(urls) != 1 {
		return .Failed, 0
	}
	url := p.url_at(urls, 0)
	if url == nil || !p.url_is_file(url) {
		return .Failed, 0
	}
	rep := p.url_path(url)
	if rep == nil {
		return .Failed, 0
	}
	bytes := ([^]u8)(rawptr(rep))
	length, ok := st.path_length(bytes)
	if !ok || length > len(buf) {
		return .Failed, 0
	}
	copy(buf, bytes[:length])
	return .Chosen, length
}

// The parent closes: revoke even an unread choice.
@(private)
parent_closed :: proc(id: u64) {
	if !on_main() {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	revoke_id(id)
}

@(private)
sheet_block :: proc "c" (user: rawptr, response: rawptr) {
	context = runtime.default_context()
	sheet_completed(u64(uintptr(user)), int(uintptr(response)))
}

@(private)
close_block :: proc "c" (user: rawptr, _: rawptr) {
	context = runtime.default_context()
	parent_closed(u64(uintptr(user)))
}
