#+build darwin
package gekko_atlas

// Test instrumentation. Every observable piece lives under `when HOOKS`, which is false for the
// default package build and for the external consumer. There the call-site helpers are
// `#force_inline` empty procedures, so the production build has no hook symbols, no globals, no
// tag fields and no runtime branches. Build the replay, the event fixtures and the instrumented
// consumer with -define:ATLAS_TEST_HOOKS=true. Hooks only count, record and inject one failure
// at an acquisition site. They never restore or compute expected state.

@(private)
HOOKS :: #config(ATLAS_TEST_HOOKS, false)

// Native call sites recorded by the capture. Private: the same-package tests name them.
@(private)
Ev :: enum {
	Replace, // x, y, w, h, offset, stride, span
	Pipeline, // pipeline state bind
	Constants, // records, bytes
	Texture, // page index (ptr = texture)
	Scissor, // left, top, width, height
	Draw, // vertex start, vertex count, instances, base instance, overload (0 single, 1 instanced, 2 base)
	Restore, // final scissor restore
	Record, // origin xy, size xy, atlas xy, scissor ltrb
}

// One-shot faults. Nil_At k: acquisition k returns nil (k-1 acquisitions succeeded).
// Fail_After k: acquisition k succeeded, then the operation fails through the ordinary unwind.
@(private)
Fault_Kind :: enum {
	None,
	Nil_At,
	Fail_After,
	Nil_Descriptor,
	Nil_Texture,
	Reject_Texture,
}

when HOOKS {
	Trace_Event :: struct {
		kind: int,
		v:    [10]i64,
		ptr:  rawptr,
	}

	Tag_Entry :: struct {
		owner: rawptr,
		tag:   u8,
	}

	// Caller-owned context installed for one fixture and detached before its storage expires.
	Test_Hooks :: struct {
		fault:          Fault_Kind,
		fault_step:     int, // the acquisition k of Nil_At / Fail_After
		fired:          int, // faults that fired since attach
		acquired:       int, // explicit atlas-owned +1 references obtained
		released:       int, // and given back
		events:         []Trace_Event, // preallocated capture buffer (nil: capture off)
		n:              int,
		overflow:       bool, // latched: a capture overflow is a hard failure
		renderer_tag:   u8, // logical device tag of the renderer used by the next operation
		encoder_tag:    u8, // logical device tag of the encoder of the next preflight
		target_tag:     u8, // logical device tag of the target of the next preflight (0: same as the pipeline)
		tags:           [16]Tag_Entry, // owner -> tag, set on publication, cleared on release
	}

	@(private)
	hooks: ^Test_Hooks

	test_attach :: proc(h: ^Test_Hooks) {
		hooks = h
	}

	test_detach :: proc() {
		hooks = nil
	}

	test_arm_nil_at :: proc(k: int) {
		if hooks != nil {
			hooks.fault, hooks.fault_step = .Nil_At, k
		}
	}

	test_arm_fail_after :: proc(k: int) {
		if hooks != nil {
			hooks.fault, hooks.fault_step = .Fail_After, k
		}
	}

	test_arm_nil_descriptor :: proc() {
		if hooks != nil {
			hooks.fault, hooks.fault_step = .Nil_Descriptor, 0
		}
	}

	test_arm_nil_texture :: proc() {
		if hooks != nil {
			hooks.fault, hooks.fault_step = .Nil_Texture, 0
		}
	}

	test_arm_reject_texture :: proc() {
		if hooks != nil {
			hooks.fault, hooks.fault_step = .Reject_Texture, 0
		}
	}

	// The logical device tag recorded for a published owner (0 for empty or untagged).
	test_tag_of :: proc(owner: rawptr) -> int {
		return int(hook_tag_get(owner))
	}

	// True while an armed fault has not fired.
	test_armed :: proc() -> bool {
		return hooks != nil && hooks.fault != .None
	}

	@(private)
	hook_fault :: proc(f: Fault_Kind, step := 0) -> bool {
		if hooks == nil || hooks.fault != f || (step != 0 && hooks.fault_step != step) {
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
	hook_tag_set :: proc(owner: rawptr, tag: u8) {
		if hooks == nil {
			return
		}
		for &e in hooks.tags {
			if e.owner == nil || e.owner == owner {
				e = {owner, tag}
				return
			}
		}
		hooks.overflow = true
	}

	@(private)
	hook_tag_get :: proc(owner: rawptr) -> u8 {
		if hooks == nil {
			return 0
		}
		for e in hooks.tags {
			if e.owner == owner {
				return e.tag
			}
		}
		return 0
	}

	@(private)
	hook_tag_clear :: proc(owner: rawptr) {
		if hooks == nil {
			return
		}
		for &e in hooks.tags {
			if e.owner == owner {
				e = {}
			}
		}
	}

	// Tag comparisons are ANDed with real pointer equality by the callers.
	@(private)
	tag_foreign_renderer :: proc(owner: rawptr) -> bool {
		return hooks != nil && hooks.renderer_tag != hook_tag_get(owner)
	}

	@(private)
	tag_foreign_slot :: proc(pipeline, slot: rawptr) -> bool {
		return hooks != nil && hook_tag_get(slot) != hook_tag_get(pipeline)
	}

	@(private)
	tag_foreign_encoder :: proc(owner: rawptr) -> bool {
		return hooks != nil && hooks.encoder_tag != hook_tag_get(owner)
	}

	// The attachment's simulated device, independent of the encoder's. Zero means unset.
	@(private)
	tag_foreign_target :: proc(owner: rawptr) -> bool {
		return hooks != nil && hooks.target_tag != 0 && hooks.target_tag != hook_tag_get(owner)
	}

	@(private)
	tag_publish :: proc(owner: rawptr) {
		if hooks != nil {
			hook_tag_set(owner, hooks.renderer_tag)
		}
	}

	@(private)
	tag_inherit :: proc(owner, from: rawptr) {
		hook_tag_set(owner, hook_tag_get(from))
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

	// Record the live prefix of the constants about to be uploaded, one event per record.
	@(private)
	trace_records :: proc(consts: []Atlas_Constants, scissors: [][4]u32) {
		if hooks == nil || hooks.events == nil {
			return
		}
		for c, i in consts {
			s := scissors[i]
			trace(
				.Record, nil,
				int(c.origin.x), int(c.origin.y), int(c.size.x), int(c.size.y), int(c.atlas.x), int(c.atlas.y),
				int(s[0]), int(s[1]), int(s[2]), int(s[3]),
			)
		}
	}
} else {
	@(private)
	hook_fault :: #force_inline proc(f: Fault_Kind, step := 0) -> bool {
		return false
	}

	@(private)
	hook_got :: #force_inline proc() {}

	@(private)
	hook_put :: #force_inline proc() {}

	@(private)
	hook_tag_set :: #force_inline proc(owner: rawptr, tag: u8) {}

	@(private)
	hook_tag_clear :: #force_inline proc(owner: rawptr) {}

	@(private)
	tag_foreign_renderer :: #force_inline proc(owner: rawptr) -> bool {
		return false
	}

	@(private)
	tag_foreign_slot :: #force_inline proc(pipeline, slot: rawptr) -> bool {
		return false
	}

	@(private)
	tag_foreign_encoder :: #force_inline proc(owner: rawptr) -> bool {
		return false
	}

	@(private)
	tag_foreign_target :: #force_inline proc(owner: rawptr) -> bool {
		return false
	}

	@(private)
	tag_publish :: #force_inline proc(owner: rawptr) {}

	@(private)
	tag_inherit :: #force_inline proc(owner, from: rawptr) {}

	@(private)
	trace :: #force_inline proc(kind: Ev, ptr: rawptr, v: ..int) {}

	@(private)
	trace_records :: #force_inline proc(consts: []Atlas_Constants, scissors: [][4]u32) {}
}
