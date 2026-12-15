package window

// Fake native backend for windowless tests and the Quint replay. It never starts
// NSApplication, creates a window, posts input or touches a GPU. It records an
// ordered ledger of every native effect so tests can assert acquisition and release
// order, and it lets tests script failures at each step.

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
	fail_acquire:    bool,
	fail_slot:       Slot,
	fail_prepare:    bool,
	fail_front:      bool,
	fail_sample:     bool,
	fail_attach:     bool,
	fail_wake:       bool,
	decision:        Frame_Decision, // frame_begin result
	metrics:         Metrics, // sampled and frame metrics
	complete_on_commit: int, // 0 none, 1 completes ok during commit, 2 completes with an error
	loop_script:     proc(w: ^Window, f: ^Fake),
	front_script:    proc(w: ^Window, f: ^Fake), // runs inside front, as a reentrant native call
	update_script:   proc(w: ^Window, f: ^Fake), // runs inside the resident owner update
	renderer:        gm.Renderer, // never initialized: state Empty
	user:            rawptr, // free for the test or replay driver
}

DEFAULT_METRICS :: Metrics{width = 800, height = 600, scale = 2, pixel_w = 1600, pixel_h = 1200}

fake_init :: proc(f: ^Fake) {
	f^ = {}
	f.metrics = DEFAULT_METRICS
	f.decision = .Draw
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
			fake_note(f, .Acquire, slot)
			return true
		},
		release = proc(b: ^Backend, w: ^Window, slot: Slot) {
			fake_note(fake_of(b), .Release, slot)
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
			return !f.fail_front
		},
		sample = proc(b: ^Backend, w: ^Window) -> (Metrics, bool) {
			f := fake_of(b)
			fake_note(f, .Sample)
			return f.metrics, !f.fail_sample
		},
		display = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Display)
		},
		run_loop = proc(b: ^Backend, w: ^Window) {
			f := fake_of(b)
			fake_note(f, .Run_Loop)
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
				gpu_record(&w.gpu, true, "")
			case 2:
				gpu_record(&w.gpu, false, "fake GPU error")
			}
		},
		frame_abandon = proc(b: ^Backend, w: ^Window) {
			fake_note(fake_of(b), .Frame_Abandon)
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

// Completes one outstanding submission as the Metal completion thread would.
fake_complete :: proc(w: ^Window, ok: bool) {
	gpu_record(&w.gpu, ok, "" if ok else "fake GPU error")
}
