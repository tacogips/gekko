#+build darwin
package gekko_region_blur

// Test instrumentation behind REGION_BLUR_TEST_HOOKS, false in production. The
// call-site helpers compile to nothing when off. Hooks only count native effects
// and inject one failure at an acquisition site.

REGION_BLUR_TEST_HOOKS :: #config(REGION_BLUR_TEST_HOOKS, false)

Hook :: enum {
	None,
	Library,
	Pipeline_Down,
	Pipeline_Across_Source,
	Pipeline_Across,
	Pipeline_Down_Rows,
	Pipeline_Resolve_Source,
	Pipeline_Resolve,
	Texture_A,
	Texture_B,
	Scratch_Encoder,
	Destination_Encoder,
}

Event :: enum {
	Retain,
	Release,
	Pipeline_New,
	Pipeline_Free,
	Texture_New,
	Texture_Free,
	Encoder_Begin,
	Encoder_End,
}

when REGION_BLUR_TEST_HOOKS {
	@(private)
	hook_armed: Hook
	@(private)
	hook_counts: [Event]int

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
	}

	hooks_counts :: proc() -> [Event]int {
		return hook_counts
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
