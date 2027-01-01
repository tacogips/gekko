package window

// Fake native backend for windowless tests and the Quint replay. It never starts
// NSApplication, creates a window, posts input or touches a GPU. It records an
// ordered ledger of every native effect so tests can assert acquisition and release
// order, and it lets tests script failures at each step.

import "core:sync"

import bd "backdrop"
import gm "../metal"

Fake_Op :: enum u8 {
	Preflight,
	Acquire,
	Release,
	Quiesce,
	Detach,
	Close_Native,
	Prepare_Loop,
	Front,
	Sample,
	Display,
	Run_Loop,
	Loop_Stop,
	Loop_Wake,
	Frame_Begin,
	Frame_Attach,
	Frame_Commit,
	Frame_Abandon,
	Update,
	Close_Now,
	Terminate,
	Clock_On,
	Clock_Off,
	Set_Policy,
	Activate,
	Toggle_Full_Screen,
}

Ledger_Entry :: struct {
	op:   Fake_Op,
	slot: Slot, // Acquire and Release only
}

Fake :: struct {
	b:               Backend,
	ledger:          [dynamic]Ledger_Entry,
	counts:          [Fake_Op]int,
	// Scripted behavior.
	preflight_fail:  Failure,
	policy:          Policy,
	active:          bool,
	refuse_policy:   bool,
	activation:      Activation,
	fail_acquire:    bool,
	fail_slot:       Slot,
	fail_prepare:    bool,
	fail_front:      bool,
	fail_sample:     bool,
	fail_attach:     bool,
	fail_wake:       bool,
	// Appearance simulation: capabilities sampled at .View, and a tracking
	// failure after the content edge that must never publish a snapshot.
	reduced:         bool,
	material_supported: bool,
	fail_tracking:   bool,
	// Per-token .View failure injection: when fail_token != 0, the .View
	// acquisition stops before pushing that Quint token (1..7) and
	// returns false holding only the earlier prefix.
	fail_token:     bd.Token,
	// Independent physical accounting, counted per token popped in
	// reverse during .View release: hierarchy disconnects (edges),
	// explicit closes (the window token while not natively closed)
	// and balancing +1 releases (owned objects).
	phys_disconnects: int,
	phys_closes:     int,
	phys_releases:   int,
	visible:         bool, // sampled visibility for the fake front seed
	decision:        Frame_Decision, // frame_begin result
	metrics:         Metrics, // sampled and frame metrics
	complete_on_commit: int, // 0 none, 1 completes ok during commit, 2 completes with an error
	loop_script:     proc(w: ^Window, f: ^Fake),
	front_script:    proc(w: ^Window, f: ^Fake), // runs inside front, as a reentrant native call
	sample_script:  proc(w: ^Window, f: ^Fake), // runs inside sample before its result is read
	borrows:        int, // renderer borrows (not a ledger op, so ledger-shaped tests are unaffected)
	update_script:   proc(w: ^Window, f: ^Fake), // runs inside the resident owner update
	renderer:        gm.Renderer, // Empty unless a test initializes it; the test keeps and destroys it
	// Opt-in: the test hands the initialized `renderer` to the session, whose .Renderer release
	// retires it. A run that never acquires that slot leaves it with the test.
	owns_renderer:   bool,
	modal:           bool, // a sheet or modal window is up
	foreign_delegate: bool, // the application already has its own delegate
	exits:           int, // terminate requests that were allowed to end the process
	visibility:      Visibility, // sampled for Hooks.visibility
	visibility_samples: int,
	cursor_shapes: [64]Cursor,
	cursor_count: int,
	reduced_motion:  bool, // scripted system setting
	fail_clock:      bool,
	clock_id:        int, // the live frame source, zero for none
	clock_ids:       int, // sources made so far
	full_screen_facts: Full_Screen_Facts,
	full_screen_samples: int,
	toggle_script:   proc(w: ^Window, f: ^Fake),
	user:            rawptr, // free for the test or replay driver
}

DEFAULT_METRICS :: Metrics{width = 800, height = 600, scale = 2, pixel_w = 1600, pixel_h = 1200}

fake_init :: proc(f: ^Fake) {
	f^ = {}
	f.metrics = DEFAULT_METRICS
	f.decision = .Draw
	f.material_supported = true
	f.visible = true
	f.full_screen_facts.can = true
	f.b = fake_backend(f)
}

fake_destroy :: proc(f: ^Fake) {
	delete(f.ledger)
	f.ledger = nil
}

fake_note :: proc(f: ^Fake, op: Fake_Op, slot: Slot = .Renderer) {
	f.counts[op] += 1
	append(&f.ledger, Ledger_Entry{op, slot})
}

fake_of :: proc(b: ^Backend) -> ^Fake {
	return (^Fake)(b.data)
}

fake_backend :: proc(owner: ^Fake) -> Backend {
	return Backend {
		data = owner,
		fake = true,
		preflight = proc(b: ^Backend) -> Failure {
			f := fake_of(b)
			fake_note(f, .Preflight)
			return f.preflight_fail
		},
		acquire = proc(b: ^Backend, w: ^Window, slot: Slot) -> bool {
			f := fake_of(b)
			if f.fail_acquire && f.fail_slot == slot {
				return false // a failed acquisition owns nothing and is not recorded
			}
			// As ak_quit_attach: only a window with the hook needs the delegate.
			if slot == .Delegates && f.foreign_delegate && w.hooks.close_request != nil {
				return false
			}
			if slot == .Delegates && f.fail_tracking {
				return false // content attached, snapshots stay invalid
			}
			fake_note(f, .Acquire, slot)
			ns := &w.native_state
			if slot == .View {
				ns.candidate = bd.resolve(w.config.appearance, f.reduced, f.material_supported)
				ns.plan_surface = ns.candidate.surface
				for i in 0 ..< bd.setup_count(ns.plan_surface) {
					tok, ok := bd.setup_token(ns.plan_surface, i)
					if !ok {continue}
					if int(f.fail_token) != 0 && tok == f.fail_token {
						fake_pop_tokens(f, w) // failed slot rolls back locally
						return false
					}
					if ns.n_tokens < len(ns.tokens) {
						ns.tokens[ns.n_tokens] = tok
						ns.n_tokens += 1
					}
				}
			} else if slot == .Delegates {
				// Tests with a fake backend explicitly simulate installation.
				window_publish_appearance(w, ns.candidate, ns.n_tokens, true)
			}
			return true
		},
		release = proc(b: ^Backend, w: ^Window, slot: Slot) {
			f := fake_of(b)
			fake_note(f, .Release, slot)
			if slot == .Renderer && Capture_Phase(sync.atomic_load(&w.capture.phase)) != .Empty {
				capture_clear(w)
			}
			if slot == .Renderer && f.owns_renderer {
				window_release_renderer(w, &f.renderer)
			}
			if slot == .View {
				fake_pop_tokens(f, w)
				w.native_state.vis_seeded = false
				w.native_state.vis_cached = false
				w.native_state.root = nil
				w.native_state.effect = nil
			}
		},
		quiesce = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Quiesce)
		},
		detach = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Detach)
		},
		close_native = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Close_Native)
		},
		prepare_loop = proc(b: ^Backend, w: ^Window) -> bool {
			f := fake_of(b)
			fake_note(f, .Prepare_Loop)
			return !f.fail_prepare
		},
		front = proc(b: ^Backend, w: ^Window) -> bool {
			f := fake_of(b)
			fake_note(f, .Front)
			if f.front_script != nil {
				f.front_script(w, f)
			}
			if !f.fail_front {
				window_seed_visibility(w, f.visible)
			}
			return !f.fail_front
		},
		sample = proc(b: ^Backend, w: ^Window) -> (Metrics, bool) {
			f := fake_of(b)
			fake_note(f, .Sample)
			if f.sample_script != nil {
				f.sample_script(w, f)
			}
			return f.metrics, !f.fail_sample
		},
		display = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Display)
		},
		run_loop = proc(b: ^Backend, w: ^Window) {
			f := fake_of(b)
			fake_note(f, .Run_Loop)
			activation_turn(b, w.config.activate && !w.stopped && !w.config.nonactivating)
			if f.loop_script != nil {
				f.loop_script(w, f)
			}
		},
		loop_stop = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Loop_Stop)
		},
		loop_wake = proc(b: ^Backend, w: ^Window) -> bool {
			f := fake_of(b)
			fake_note(f, .Loop_Wake)
			return !f.fail_wake
		},
		native = proc(b: ^Backend, w: ^Window) -> Native {
			return {}
		},
		renderer = proc(b: ^Backend, w: ^Window) -> ^gm.Renderer {
			fake_of(b).borrows += 1
			return &fake_of(b).renderer
		},
		frame_begin = proc(b: ^Backend, w: ^Window, fr: ^Frame) -> Frame_Decision {
			f := fake_of(b)
			fake_note(f, .Frame_Begin)
			fr.metrics = f.metrics
			return f.decision
		},
		frame_attach = proc(b: ^Backend, w: ^Window) -> bool {
			f := fake_of(b)
			fake_note(f, .Frame_Attach)
			return !f.fail_attach
		},
		frame_commit = proc(b: ^Backend, w: ^Window) {
			f := fake_of(b)
			fake_note(f, .Frame_Commit)
			switch f.complete_on_commit {
			case 1:
				fake_complete(w, true)
			case 2:
				fake_complete(w, false)
			}
		},
		frame_abandon = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Frame_Abandon)
		},
		modal_busy = proc(b: ^Backend, w: ^Window) -> bool {
			return fake_of(b).modal
		},
		close_now = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Close_Now)
			window_native_closed(w)
		},
		visibility = proc(b: ^Backend, w: ^Window) -> Visibility {
			f := fake_of(b)
			f.visibility_samples += 1
			return f.visibility
		},
		cursor = proc(b: ^Backend, w: ^Window, shape: Cursor) -> bool {
			f := fake_of(b)
			if f.cursor_count == len(f.cursor_shapes) {return false}
			f.cursor_shapes[f.cursor_count] = shape
			f.cursor_count += 1
			return true
		},
		frame_clock = proc(b: ^Backend, w: ^Window, on: bool) -> bool {
			f := fake_of(b)
			if on && f.fail_clock {
				return false
			}
			fake_note(f, .Clock_On if on else .Clock_Off)
			f.clock_ids += int(on)
			f.clock_id = f.clock_ids if on else 0
			return true
		},
		reduce_motion = proc(b: ^Backend, w: ^Window) -> bool {
			return fake_of(b).reduced_motion
		},
		full_screen = proc(b: ^Backend, w: ^Window) -> Full_Screen_Facts {
			// lifetime: the fake owner outlives its backend.
			f := fake_of(b)
			f.full_screen_samples += 1
			return f.full_screen_facts
		},
		toggle_full_screen = proc(b: ^Backend, w: ^Window) {
			// lifetime: the fake owner outlives its backend and its synchronous script.
			f := fake_of(b)
			fake_note(f, .Toggle_Full_Screen)
			if f.toggle_script != nil {
				f.toggle_script(w, f)
			}
		},
		terminate = proc(b: ^Backend, w: ^Window) {
			f := fake_of(b)
			fake_note(f, .Terminate)
			if window_quit_requested() {
				f.exits += 1
			}
		},
		update = proc(b: ^Backend, w: ^Window) {
			f := fake_of(b)
			fake_note(f, .Update)
			if f.update_script != nil {
				f.update_script(w, f)
			}
		},
	}
}

// Pops the exact held prefix in reverse, counting disconnects, closes
// and releases independently per token.
@(private)
fake_pop_tokens :: proc(f: ^Fake, w: ^Window) {
	for w.native_state.n_tokens > 0 {
		w.native_state.n_tokens -= 1
		switch w.native_state.tokens[w.native_state.n_tokens] {
		case .Content, .Metal_Parent, .Effect_Parent:
			f.phys_disconnects += 1
		case .Window:
			if !w.native_closed {f.phys_closes += 1}
			f.phys_releases += 1
		case .Metal, .Root, .Effect:
			f.phys_releases += 1
		}
	}
}

// Completes one outstanding submission as the Metal completion thread would. Only a window
// a fake backend owns is credited, so a call on a native window changes nothing.
fake_complete :: proc(w: ^Window, ok: bool) {
	// Read before the record, whose `finished` increment is the last access to `w`.
	if w == nil || w.b == nil || !w.b.fake {return}
	gpu_record(&w.gpu, ok, "" if ok else "fake GPU error")
}

// One frame of fake source `id` at a scripted time. As on AppKit, a source that was removed
// reaches nobody, even if a newer one exists. True if the host heard a tick.
fake_frame :: proc(w: ^Window, f: ^Fake, id: int, now_us, interval_us: i64) -> bool {
	return id != 0 && id == f.clock_id && window_frame_tick(w, now_us, interval_us)
}

// lifetime: f owns both its backend and the state shared by successive fake runs.
fake_activation :: proc(f: ^Fake) {
	f.b.activation = &f.activation
	f.b.policy = proc(b: ^Backend) -> Policy {return fake_of(b).policy}
	f.b.set_policy = proc(b: ^Backend, policy: Policy) {
		f := fake_of(b)
		fake_note(f, .Set_Policy)
		if !f.refuse_policy do f.policy = policy
	}
	f.b.app_state = proc(b: ^Backend) -> (bool, bool) {return true, fake_of(b).active}
	f.b.activate = proc(b: ^Backend) {fake_note(fake_of(b), .Activate)}
}
