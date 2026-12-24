#+build darwin
package gekko_image_codec

// Test instrumentation behind IMAGE_CODEC_TEST_HOOKS, false in production. The
// call-site helpers compile to nothing when off. Hooks count native objects, inject
// one failure at a named site and observe decode decisions. All state is per thread.

IMAGE_CODEC_TEST_HOOKS :: #config(IMAGE_CODEC_TEST_HOOKS, false)

// Native fault sites.
Site :: enum u8 {
	Keys,
	Data,
	Source_Options,
	Source,
	Properties,
	Edge_Number,
	Decode_Options,
	Frame,
	Color_Space,
	Context,
	Provider,
	Image,
	Consumer,
	Type_Name,
	Quality_Number,
	Encode_Options,
	Destination,
	Finalize,
}

// Cancellation checkpoints.
Stage :: enum u8 {
	Entry,
	After_Source,
	After_Decode,
	After_Draw,
	Row,
	Before_Finalize,
	Publish,
}

when IMAGE_CODEC_TEST_HOOKS {
	Hook_State :: struct {
		armed:      Maybe(Site),
		fired:      bool,
		live:       int, // native objects acquired and not yet released
		acquired:   int, // native objects ever acquired
		reached:    [Site]int,
		prefill:    u8, // nonzero fills the output before the draw
		barrier:    proc(stage: Stage),
		last_edge:  u32, // edge of the last decode request
		last_frame: [2]u32, // size of the last decoded frame
	}

	@(private, thread_local)
	hook_state: Hook_State

	hooks_reset :: proc() {
		hook_state = {}
	}

	// Fail the next arrival at the site, once.
	hooks_arm :: proc(site: Site) {
		hook_state.armed = site
		hook_state.fired = false
	}

	hooks_prefill :: proc(value: u8) {
		hook_state.prefill = value
	}

	hooks_barrier :: proc(callback: proc(stage: Stage)) {
		hook_state.barrier = callback
	}

	hooks_state :: proc() -> Hook_State {
		return hook_state
	}

	@(private)
	hook_fire :: proc(site: Site) -> bool {
		hook_state.reached[site] += 1
		if armed, ok := hook_state.armed.?; ok && armed == site {
			hook_state.armed = nil
			hook_state.fired = true
			return true
		}
		return false
	}

	@(private)
	hook_live :: proc(delta: int) {
		hook_state.live += delta
		if delta > 0 {
			hook_state.acquired += delta
		}
	}

	@(private)
	hook_stage :: proc(stage: Stage) {
		if hook_state.barrier != nil {
			hook_state.barrier(stage)
		}
	}

	@(private)
	hook_prefill :: proc(data: []u8) {
		if hook_state.prefill != 0 {
			for &b in data {
				b = hook_state.prefill
			}
		}
	}

	@(private)
	hook_edge :: proc(edge: u32) {
		hook_state.last_edge = edge
	}

	@(private)
	hook_frame :: proc(w, h: u32) {
		hook_state.last_frame = {w, h}
	}
} else {
	@(private)
	hook_fire :: #force_inline proc(site: Site) -> bool {
		return false
	}
	@(private)
	hook_live :: #force_inline proc(delta: int) {}
	@(private)
	hook_stage :: #force_inline proc(stage: Stage) {}
	@(private)
	hook_prefill :: #force_inline proc(data: []u8) {}
	@(private)
	hook_edge :: #force_inline proc(edge: u32) {}
	@(private)
	hook_frame :: #force_inline proc(w, h: u32) {}
}
