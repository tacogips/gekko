#+build darwin
package gekko_surface

import "base:intrinsics"

// The atomic ID hooks are only enabled in instrumented builds.
_ :: intrinsics

// Test instrumentation. Everything observable lives under `when SURFACE_TEST_HOOKS`, which is
// false for production and for the external consumer, so none of it is part of the public
// surface there. The private call-site helpers (hook_fire, hook_count) compile to nothing when
// the hooks are off. Hooks only count effects and inject one failure at an acquisition site;
// they never restore or compute expected state.

SURFACE_TEST_HOOKS :: #config(SURFACE_TEST_HOOKS, false)

// Acquisition and effect sites that can fail once on demand.
Hook :: enum {
	None,
	Library,
	Function,
	Pipeline,
	Descriptor,
	Texture,
	Command,
	Encoder,
	Attach,
}

// Native effects counted by the production code at the effect site.
Event :: enum {
	Pipeline_New,
	Pipeline_Free,
	Retain,
	Release,
	Texture_New,
	Texture_Free,
	Begin,
	End,
	Attach,
	Commit,
	Drop, // a prepared (attached, unsubmitted) producer command discarded
	Composite_End,
	Composite_Attach,
	Region_Attach,
	Region_Draw, // one per clip that covers a pixel
}

when SURFACE_TEST_HOOKS {
	@(private)
	hook_armed: Hook
	@(private)
	hook_counts: [Event]int
	@(private)
	disposed_mark: u64

	// Arm one failure at the next occurrence of the named site.
	hooks_arm :: proc(h: Hook) {
		hook_armed = h
	}

	hooks_armed :: proc() -> Hook {
		return hook_armed
	}

	hooks_reset :: proc() {
		hook_armed = .None
		hook_counts = {}
		disposed_mark = disposed_total()
	}

	// Handlers that Metal delivered for never-submitted commands since the last reset.
	hooks_disposed :: proc() -> int {
		return int(disposed_total() - disposed_mark)
	}

	hooks_counts :: proc() -> [Event]int {
		return hook_counts
	}

	// Simulate exhaustion of the process-wide instance id space (or restore a lower mark).
	hooks_set_id_mark :: proc(v: u64) {
		intrinsics.atomic_store(&id_high_water, v)
	}

	hooks_id_mark :: proc() -> u64 {
		return intrinsics.atomic_load(&id_high_water)
	}

	@(private)
	hook_fire :: proc(h: Hook) -> bool {
		if hook_armed == h && h != .None {
			hook_armed = .None
			return true
		}
		return false
	}

	@(private)
	hook_count :: proc(e: Event) {
		hook_counts[e] += 1
	}
} else {
	@(private)
	hook_fire :: #force_inline proc(h: Hook) -> bool {
		return false
	}

	@(private)
	hook_count :: #force_inline proc(e: Event) {}
}
