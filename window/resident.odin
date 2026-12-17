#+build darwin
package window

// Resident window lifecycle: one blocking scope in which an application that already owns
// an accessory NSApplication opens, closes and reopens a single rendered window while its own
// event source (a status item) stays live. See tests/resident_window/design.md.
//
// This file is the whole public surface. The decision function and the driver are in
// resident_driver.odin and are private to the package.
//
// Only the application's turn callback advances time: it pumps its own event source with a
// positive wait. The driver never pumps, polls in a spin, or enters NSApplication.run. It
// holds the process-wide run guard from entry to return, so `run` and `run_resident` exclude
// each other, even between two windows.

import NS "core:sys/darwin/Foundation"

// What the caller can rely on at a turn. Live means a successfully fronted, unstopped
// session. Every other phase means there is no usable window.
Resident_Phase :: enum {
	Idle, // no session
	Live, // a session is open
	Draining, // a session was stopped and still releases resources
	Ended, // an attempt finished; `result` is valid. Delivered exactly once.
}

Resident_Action :: enum {
	Wait, // keep the current state
	Open, // request a window (honored only from Idle, below the serial limit)
	Close, // request the open window to close
	Quit, // terminal: stop everything and return
}

Resident_Event :: struct {
	phase:   Resident_Phase,
	attempt: u64, // the latest admitted open, refused ones included; zero before the first
	result:  Result, // valid only for Ended
}

Resident_Request :: struct {
	action: Resident_Action,
	config: Config, // used only by an admitted Open; its backend must be nil
	hooks:  Hooks, // likewise, e.g. scene_paint's hooks()
	user:   rawptr, // hook context: borrowed from an admitted open until its Ended is delivered
}

// Runs the resident scope on the main thread, after the caller created an accessory
// application (for example with status_item.begin_accessory) and before anything pumps it
// elsewhere. `turn` is called once per Idle, Live or Draining boundary and once per Ended.
// It runs the application's event source (with a positive wait), then returns one decision;
// it must not call back into this package's drivers. Returns the Result of the owned
// attempt on a terminal quit, an empty Result for an idle quit, or a driver failure
// (Nested_Run, Not_Main_Thread, Bad_Config).
run_resident :: proc(
	turn: proc(event: Resident_Event, user: rawptr) -> Resident_Request,
	user: rawptr,
) -> Result {
	if !run_claim() {
		return Result{failure = .Nested_Run}
	}
	defer run_release()
	if !bool(NS.Thread.isMainThreadStatic()) {
		return Result{failure = .Not_Main_Thread}
	}
	if turn == nil {
		return Result{failure = .Bad_Config}
	}
	if f := ak_resident_preflight(&resident_backend); f != .None {
		return Result{failure = f}
	}
	d: Driver
	rd_init(&d, &resident_backend, turn, user)
	return rd_run(&d)
}
