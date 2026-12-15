#+build darwin
package gekko_quad_store

// Test instrumentation. Everything observable lives under `when HOOKS`, which is false for the
// default package build, for the external consumer and for the runner. There every call-site helper
// is a `#force_inline` pass-through or an empty procedure, so production has no hook symbols, no
// globals and no runtime branches. Build the package tests and the lifecycle replay with
// -define:QUAD_STORE_TEST_HOOKS=true. Hooks only count, record and inject one failure at an
// acquisition or comparison site. They never compute or restore expected state, and they never
// override a verdict: an injected query result is fed to the production comparison.

import MTL "vendor:darwin/Metal"

@(private)
HOOKS :: #config(QUAD_STORE_TEST_HOOKS, false)

// Native call sites recorded by the capture.
@(private)
Ev :: enum {
	Bind_Pipeline, // ptr = pipeline
	Bind_Buffer, // ptr = buffer; offset, index
	Draw, // primitive type, vertex start, vertex count, instance count, base instance (-1: absent)
	Copy, // bytes
	Create, // requested bytes
	Release, // ptr = buffer
}

// One-shot faults. Each fires at its site only once the production code reaches the site.
@(private)
Fault_Kind :: enum {
	None,
	Nil_Buffer, // newBufferWithLength returned nil (a real candidate is created and released)
	Cand_Foreign, // candidate reports another device
	Cand_Mode, // candidate is not Shared
	Cand_Short, // candidate length below the request
	Cand_Nil_Contents, // candidate contents() is nil
	Reuse_Foreign, // the existing buffer reports another device
	Reuse_Mode, // the existing buffer is not Shared
}

when HOOKS {
	// Public names of the private enums, for the replay and external fixtures. They do not exist
	// in a build without the hooks.
	Test_Fault :: Fault_Kind
	Test_Event_Kind :: Ev

	Trace_Event :: struct {
		kind: int,
		v:    [6]i64,
		ptr:  rawptr,
	}

	// Caller-owned context installed for one fixture and detached before its storage expires.
	Test_Hooks :: struct {
		fault:       Fault_Kind,
		fired:       int, // faults that fired since attach
		acquired:    int, // native +1 buffer references obtained
		released:    int, // and given back
		copies:      int, // mem.copy calls into the shared mapping
		queries:     int, // device limit queries
		events:      []Trace_Event, // preallocated capture buffer (nil: capture off)
		n:           int,
		overflow:    bool, // latched: a capture overflow is a hard failure
		limit_set:   bool, // replace the device limit query result
		limit:       int,
		enc_foreign: bool, // report a distinct comparison-only device for the encoder
	}

	@(private)
	hooks: ^Test_Hooks

	test_attach :: proc(h: ^Test_Hooks) {
		hooks = h
	}

	test_detach :: proc() {
		hooks = nil
	}

	test_arm :: proc(k: Fault_Kind) {
		if hooks != nil {
			hooks.fault = k
		}
	}

	test_armed :: proc() -> bool {
		return hooks != nil && hooks.fault != .None
	}

	test_set_limit :: proc(limit: int) {
		if hooks != nil {
			hooks.limit_set, hooks.limit = true, limit
		}
	}

	test_clear_limit :: proc() {
		if hooks != nil {
			hooks.limit_set = false
		}
	}

	test_set_encoder_foreign :: proc(on: bool) {
		if hooks != nil {
			hooks.enc_foreign = on
		}
	}

	@(private)
	hook_fault :: proc(f: Fault_Kind) -> bool {
		if hooks == nil || hooks.fault != f {
			return false
		}
		hooks.fault = .None
		hooks.fired += 1
		return true
	}

	@(private)
	hook_got :: proc() {
		if hooks != nil {
			hooks.acquired += 1
		}
	}

	@(private)
	hook_put :: proc() {
		if hooks != nil {
			hooks.released += 1
		}
	}

	@(private)
	hook_copy :: proc() {
		if hooks != nil {
			hooks.copies += 1
		}
	}

	// Observe the query, then feed an injected result to the production comparison.
	@(private)
	hook_limit :: proc(l: int) -> int {
		if hooks == nil {
			return l
		}
		hooks.queries += 1
		return hooks.limit if hooks.limit_set else l
	}

	@(private)
	hook_encoder_device :: proc(d: ^MTL.Device) -> rawptr {
		if hooks != nil && hooks.enc_foreign {
			// A pointer value that is never messaged: only compared with the captured device.
			return rawptr(uintptr(0xF0F0F0))
		}
		return rawptr(d)
	}

	@(private)
	trace :: proc(kind: Ev, ptr: rawptr, v: ..int) {
		if hooks == nil || hooks.events == nil {
			return
		}
		if hooks.n >= len(hooks.events) {
			hooks.overflow = true
			return
		}
		e := &hooks.events[hooks.n]
		e^ = {}
		e.kind = int(kind)
		e.ptr = ptr
		for x, i in v {
			if i < len(e.v) {
				e.v[i] = i64(x)
			}
		}
		hooks.n += 1
	}
} else {
	@(private)
	hook_fault :: #force_inline proc(f: Fault_Kind) -> bool {
		return false
	}

	@(private)
	hook_got :: #force_inline proc() {}

	@(private)
	hook_put :: #force_inline proc() {}

	@(private)
	hook_copy :: #force_inline proc() {}

	@(private)
	hook_limit :: #force_inline proc(l: int) -> int {
		return l
	}

	@(private)
	hook_encoder_device :: #force_inline proc(d: ^MTL.Device) -> rawptr {
		return rawptr(d)
	}

	@(private)
	trace :: #force_inline proc(kind: Ev, ptr: rawptr, v: ..int) {}
}
