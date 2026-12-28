package window

// Close requests: a consumer may allow, refuse or defer a close the user asked for (close
// button, performClose:, perform_close) and an application quit. Every decision is here,
// platform independent, and runs unchanged on the AppKit and the fake backend.
//
// Only Live windows with Hooks.close_request are registered, in the order they went live.
// `window_stop` unregisters, so a stopped window is never asked again and its open request
// dies with it. Requests are named by a process-wide id that is never reused and are looked
// up by id alone: a late answer never touches a window that was retired or reopened.
//
// The registry is thread local. In production everything runs on the main thread; an answer
// from another thread finds nothing and changes nothing.

import "core:sync"

Close_Id :: distinct u64 // zero is never issued

Close_Source :: enum u8 {
	Window, // the close button, performClose: or perform_close
	Quit, // the application is asked to terminate
}

// Refuse is the zero value: a hook that forgets to answer loses nothing.
Close_Answer :: enum u8 {
	Refuse,
	Allow,
	Defer, // answer later with complete_close
}

Close_Request :: struct {
	id:     Close_Id,
	source: Close_Source,
}

MAX_CLOSE_WINDOWS :: 16

// Request state of one window, embedded in Window.
Close_State :: struct {
	order:    u64, // registration order; zero while unregistered
	pending:  Close_Id, // the one unanswered request, zero for none
	source:   Close_Source,
	asking:   bool, // the hook is on the stack
	answered: bool, // complete_close was called while the hook was on the stack
	allow:    bool, // that early answer
}

@(private)
Close_Registry :: struct {
	windows:  [MAX_CLOSE_WINDOWS]^Window, // ascending order, no holes
	count:    int,
	reserved: int, // slots held across replacement prepare and close
	order:    u64, // last order issued
	quitting: bool, // a quit is waiting for an answer
	last:     u64, // order of the last window that allowed the quit
	approved: bool, // every window allowed the quit; terminate is being reissued
}

@(private, thread_local)
g_close: Close_Registry
@(private)
g_close_id: u64

@(private)
close_backend_ok :: proc(b: ^Backend, h: Hooks) -> bool {
	return h.close_request == nil || b.modal_busy != nil && b.close_now != nil && b.terminate != nil
}

// ---- registration ---------------------------------------------------------------

@(private)
close_register :: proc(w: ^Window) -> bool {
	if w.hooks.close_request == nil {
		return true
	}
	r := &g_close
	if r.count + r.reserved >= len(r.windows) {
		return false
	}
	r.order += 1
	w.close = {order = r.order}
	// Kept on purpose: close_unregister drops it when the window is destroyed.
	r.windows[r.count] = (^Window)(rawptr(w))
	r.count += 1
	return true
}

// Compares addresses only, so it is safe on storage that is about to be reset.
// A registered window that goes away cancels a waiting quit: its close hook must still run.
@(private)
close_unregister :: proc(w: ^Window) {
	r := &g_close
	for i in 0 ..< r.count {
		if r.windows[i] == w {
			copy(r.windows[i:r.count - 1], r.windows[i + 1:r.count])
			r.count -= 1
			r.windows[r.count] = nil
			w.close = {}
			close_cancel_quit()
			return
		}
	}
}

// Ends a waiting quit. Its open question dies too: answering it later must not terminate.
@(private)
close_cancel_quit :: proc() {
	r := &g_close
	if !r.quitting {
		return
	}
	r.quitting = false
	for w in r.windows[:r.count] {
		if w.close.source == .Quit {
			w.close.pending = 0
		}
	}
}

// ---- asking ---------------------------------------------------------------------

@(private)
close_ask :: proc(w: ^Window, source: Close_Source) -> Close_Answer {
	if !dispatch_begin(w) {
		return .Refuse
	}
	defer dispatch_end(w)
	id := Close_Id(sync.atomic_add(&g_close_id, 1) + 1)
	w.close.pending = id
	w.close.source = source
	w.close.asking = true
	w.close.answered = false
	answer: Close_Answer
	{
		context = w.ctx
		answer = w.hooks.close_request(w, w.user, Close_Request{id, source})
	}
	w.close.asking = false
	if w.close.pending != id {
		return .Refuse // this window stopped, or the quit was cancelled, inside the hook
	}
	if answer == .Defer && w.close.answered {
		answer = .Allow if w.close.allow else .Refuse
	}
	if answer != .Defer {
		w.close.pending = 0
	}
	return answer
}

// The answer to windowShouldClose:. True closes now. Without a hook, before Live and after
// the stop gate nothing is asked and the native close proceeds as it always did.
window_close_requested :: proc(w: ^Window) -> bool {
	if w.hooks.close_request == nil || !deliverable(w) {
		return true
	}
	if w.close.pending != 0 || g_close.quitting || w.b.modal_busy(w.b, w) {
		return false
	}
	return close_ask(w, .Window) == .Allow || w.stopped
}

// ---- quit -----------------------------------------------------------------------

// The answer to applicationShouldTerminate:. True terminates now. A deferred quit answers
// false; complete_close reissues terminate once every window allowed it.
window_quit_requested :: proc() -> bool {
	r := &g_close
	if r.approved || r.count == 0 {
		return true
	}
	if r.quitting {
		return false
	}
	for w in r.windows[:r.count] {
		if w.close.pending != 0 || w.b.modal_busy(w.b, w) {
			return false
		}
	}
	r.quitting = true
	r.last = 0
	return close_quit_advance()
}

// Asks the remaining windows in registration order. True when all of them allowed.
@(private)
close_quit_advance :: proc() -> bool {
	r := &g_close
	for {
		next: ^Window
		for w in r.windows[:r.count] {
			if w.close.order > r.last {
				next = w
				break
			}
		}
		if next == nil {
			r.quitting = false
			return true
		}
		order := next.close.order
		answer := close_ask(next, .Quit)
		if !r.quitting {
			return false // a window stopped inside the hook
		}
		switch answer {
		case .Refuse:
			r.quitting = false
			return false
		case .Defer:
			return false
		case .Allow:
			r.last = order
		}
	}
}

// ---- public controls (main thread) ------------------------------------------------

// Closes the window as its close button would: asks the hook first. For an application's own
// Command-W. True when the native window closed now. request_close never asks.
perform_close :: proc(w: ^Window) -> bool {
	if w == nil || !deliverable(w) || w.b.close_now == nil {
		return false
	}
	if !window_close_requested(w) || w.stopped {
		return false
	}
	w.b.close_now(w.b, w)
	return true
}

// Asks the application to quit, as a Quit menu item would. Returns only if it did not.
request_quit :: proc(w: ^Window) {
	if w != nil && w.b != nil && w.b.terminate != nil {
		w.b.terminate(w.b, w)
	}
}

// Answers a deferred request once. False, with no effect, for an id that is not waiting:
// zero, already answered, or of a window that stopped since. Allowing the last window of a
// quit terminates the process inside this call, so save first.
complete_close :: proc(id: Close_Id, allow: bool) -> bool {
	r := &g_close
	w: ^Window
	for c in r.windows[:r.count] {
		if id != 0 && c.close.pending == id {
			w = c
		}
	}
	if w == nil {
		return false
	}
	if w.close.asking {
		if w.close.answered {
			return false
		}
		w.close.answered, w.close.allow = true, allow
		return true
	}
	w.close.pending = 0
	if w.close.source == .Window {
		if allow {
			w.b.close_now(w.b, w)
		}
		return true
	}
	if !allow {
		r.quitting = false
		return true
	}
	r.last = w.close.order
	if close_quit_advance() {
		r.approved = true
		w.b.terminate(w.b, w)
		r.approved = false // only a fake backend returns
	}
	return true
}
