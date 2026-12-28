#+build darwin
package gekko_scene_paint


// Test instrumentation. Every type, state, counter, observation and fault procedure lives
// under `when SCENE_PAINT_TEST_HOOKS`, which is false for production, the consumer and the
// smoke executable, so none of it exists in the public surface there. The call-site helpers
// (hook_fire, hook_count) compile to nothing when the hooks are off. Hooks only count
// effects, inject one failure at an acquisition site and expose the package's private
// state for observation. They never restore or compute expected state.

@(private)
SCENE_PAINT_TEST_HOOKS :: #config(SCENE_PAINT_TEST_HOOKS, false)

when SCENE_PAINT_TEST_HOOKS {
	// Acquisition and effect sites that can fail once on demand.
	Site :: enum {
		None,
		Renderer, // capture renderer creation
		Pipeline, // text pipeline creation
		Upload, // sprite texture creation
		Target, // capture target texture
		Buffer, // capture readback buffer
		Command, // command buffer creation
		Encode, // composite encoding (before the encoder opens)
		Blit, // capture blit (after the composite encoded)
		Completion, // capture completion verification
	}

	// Native and cache effects counted at the effect site.
	Event :: enum {
		Pipeline_New,
		Pipeline_Free,
		Renderer_New,
		Renderer_Free,
		Retain,
		Release,
		Sprite_New,
		Sprite_Free,
		Hit,
		Miss,
		Target_New,
		Target_Free,
		Buffer_New,
		Buffer_Free,
		Output_New,
		Encode,
		Blit,
		Commit,
		Wait,
		Drop, // a command that was created but never committed
		Unbind, // a cold binding rolled back or destroyed
		Key_Compare, // full key comparisons of the sprite cache lookup
		Key_Probe, // index positions examined, including the empty one that ends a miss
		Spare_Scan, // slots examined while looking for a spare one
	}

	Mode_Observed :: enum {
		Unbound,
		Draw,
		Capture,
	}

	// The private state the Quint comparison tuple needs.
	Observation :: struct {
		live:         bool,
		mode:         Mode_Observed,
		max_quads:    int,
		max_labels:   int,
		generation:   u64,
		pixel_w:      int,
		pixel_h:      int,
		keys:         int, // unique active sprite keys
		session:      bool, // an accepted adapter session is recorded
		adapter:      bool,
		target_w:     int,
		target_h:     int,
		buffer_len:   int,
	}

	// One active cache key, borrowed from the painter, in first-use order.
	Key_Observed :: struct {
		text:   string,
		family: string,
		size:   f64,
		tint:   [4]f32,
		scale:  [2]f64,
		weight: Label_Weight,
	}

	@(private)
	hook_armed: Site
	@(private)
	hook_counts: [Event]int
	// Fault injection: every key hashes alike, so that only full comparison tells keys apart.
	@(private)
	hook_collide: bool

	// Arm one failure at the next occurrence of the named site.
	hooks_arm :: proc(s: Site) {
		hook_armed = s
	}

	hooks_armed :: proc() -> Site {
		return hook_armed
	}

	hooks_reset :: proc() {
		hook_armed = .None
		hook_counts = {}
		hook_collide = false
	}

	hooks_collide :: proc(on: bool) {
		hook_collide = on
	}

	hooks_counts :: proc() -> [Event]int {
		return hook_counts
	}

	observe :: proc(p: ^Painter) -> Observation {
		if p == nil || p.state == nil {
			return {}
		}
		st := (^State)(p.state)
		o := Observation {
			live       = true,
			max_quads  = st.max_quads,
			max_labels = st.max_labels,
			generation = st.generation,
			pixel_w    = st.pixel_w,
			pixel_h    = st.pixel_h,
			keys       = st.active_n,
			session    = st.session_host != nil,
			adapter    = st.adapter,
			target_w   = st.target_w,
			target_h   = st.target_h,
			buffer_len = st.buffer_len,
		}
		switch st.mode {
		case .Unbound:
			o.mode = .Unbound
		case .Draw:
			o.mode = .Draw
		case .Capture:
			o.mode = .Capture
		}
		return o
	}

	observe_key :: proc(p: ^Painter, i: int) -> (k: Key_Observed, ok: bool) {
		if p == nil || p.state == nil {
			return {}, false
		}
		st := (^State)(p.state)
		if i < 0 || i >= st.active_n {
			return {}, false
		}
		s := &st.slots[st.active[i]]
		return Key_Observed{text = s.key.text, family = s.key.family, size = s.key.size, tint = s.key.tint, scale = s.key.scale, weight = s.key.weight}, true
	}

	@(private)
	hook_fire :: proc(s: Site) -> bool {
		if hook_armed == s && s != .None {
			hook_armed = .None
			return true
		}
		return false
	}

	@(private)
	hook_count :: proc(e: Event) {
		hook_counts[e] += 1
	}

	@(private)
	hook_hash :: proc(h: u64) -> u64 {
		return 0 if hook_collide else h
	}
} else {
	@(private)
	Site :: enum {
		None,
		Renderer,
		Pipeline,
		Upload,
		Target,
		Buffer,
		Command,
		Encode,
		Blit,
		Completion,
	}

	@(private)
	Event :: enum {
		Pipeline_New,
		Pipeline_Free,
		Renderer_New,
		Renderer_Free,
		Retain,
		Release,
		Sprite_New,
		Sprite_Free,
		Hit,
		Miss,
		Target_New,
		Target_Free,
		Buffer_New,
		Buffer_Free,
		Output_New,
		Encode,
		Blit,
		Commit,
		Wait,
		Drop,
		Unbind,
		Key_Compare,
		Key_Probe,
		Spare_Scan,
	}

	@(private)
	hook_fire :: #force_inline proc(s: Site) -> bool {
		return false
	}

	@(private)
	hook_count :: #force_inline proc(e: Event) {}

	@(private)
	hook_hash :: #force_inline proc(h: u64) -> u64 {
		return h
	}
}
