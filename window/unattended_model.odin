package window

// The session simulator behind the unattended Quint replay. It exists only in test builds and
// in the replay build (-define:WINDOW_UNATTENDED_MODEL=true); ordinary importers cannot name it.

WINDOW_UNATTENDED_MODEL :: #config(WINDOW_UNATTENDED_MODEL, false)

when ODIN_TEST || WINDOW_UNATTENDED_MODEL {

	// ---- model step used by the replay --------------------------------------------------
	//
	// Decision-level abstraction of one session built only from the procedures above and the
	// shared release barrier. The loop, request and completion bookkeeping mirrors the
	// Window fields of the same names.

	Model_Phase :: enum u8 {
		Live,
		Stopping,
		Draining,
		Closed,
	}

	Model :: struct {
		phase:       Model_Phase,
		dirty:       bool,
		pending:     bool,
		waiting:     bool,
		outstanding: int,
		commits:     int,
		closes:      int,
		failure:     Failure,
		probe_misses: int,
		path:        Present_Path,
		services:    int, // deliveries over the session
		delivered:   bool, // whether the last step delivered the service hook
	}

	Model_Op :: enum u8 {
		Request, // request_display
		Turn, // one loop turn; arg selects the draw outcome
		Complete, // one GPU completion
		Idle_Stall, // five seconds without a commit
		Close, // request_close
		Unwind, // Stopping -> Draining
		Cleanup, // Draining -> Closed when permitted
		Probe, // arg 0 miss, 1 hit: presentation path selection
		Service, // one service opportunity; arg bit 1: the client requests display, bit 2: it closes
		Gpu_Fail, // a published GPU failure observed by the loop
	}

	// Turn arguments.
	TURN_COMMIT :: 0
	TURN_DEFER :: 1
	TURN_SKIP :: 2
	TURN_STOP :: 3

	// Result code of one step: 1 the operation took effect, 0 refused or no-op.
	model_step :: proc(m: ^Model, op: Model_Op, arg: int) -> (code: int, fx: Turn_Effects) {
		m.delivered = false
		switch op {
		case .Request:
			if m.phase == .Live {
				m.waiting = false
				m.dirty = true
				m.pending = true
				code = 1
			}
		case .Turn:
			in_ := Turn_Input {
				live    = m.phase == .Live,
				stopped = m.phase != .Live,
				pending = m.pending,
				dirty   = m.dirty,
				waiting = m.waiting,
			}
			a := unattended_turn_decide(in_)
			fx = unattended_turn_effects(a)
			switch a {
			case .Exit, .Stall, .Idle:
			case .Drop:
				m.pending = false
				code = 1
			case .Draw:
				m.pending = false
				m.dirty = false
				code = 1
				switch arg {
				case TURN_COMMIT:
					m.commits += 1
					m.outstanding += 1
				case TURN_DEFER:
					m.dirty = true
					m.waiting = true
				case TURN_SKIP:
					m.dirty = true
					m.pending = true
				case TURN_STOP:
					m.phase = .Stopping // the candidate is abandoned: no commit
				}
			}
		case .Complete:
			if m.outstanding > 0 {
				m.outstanding -= 1
				code = 1
			}
		case .Idle_Stall:
			in_ := Turn_Input{live = m.phase == .Live, stopped = m.phase != .Live, stalled = true}
			if unattended_turn_decide(in_) == .Stall {
				if m.failure == .None {
					m.failure = .Stalled
				}
				m.phase = .Stopping
				code = 1
			}
		case .Close:
			if m.phase == .Live {
				m.phase = .Stopping
				code = 1
			}
		case .Unwind:
			if m.phase == .Stopping {
				m.phase = .Draining
				code = 1
			}
		case .Cleanup:
			if cleanup_allowed(m.phase == .Draining, false, m.outstanding > 0) {
				m.phase = .Closed
				m.closes += 1
				code = 1
			}
		case .Probe:
			if m.path == .Unselected {
				m.path = unattended_select_path(m.path, arg == 1, &m.probe_misses)
				code = 1
			}
		case .Service:
			si := Service_Input {
				hook        = true,
				enabled     = true,
				init_ok     = true,
				loop_active = true,
				live        = m.phase == .Live,
				stopped     = m.phase != .Live,
				failed      = m.failure != .None,
			}
			if unattended_service_eligible(si) {
				m.services += 1
				code = 1
				if arg & 1 != 0 {
					model_step(m, .Request, 0)
				}
				if arg & 2 != 0 {
					model_step(m, .Close, 0)
				}
				m.delivered = true // the nested steps above reset the flag
			}
		case .Gpu_Fail:
			if m.phase == .Live {
				if m.failure == .None {
					m.failure = .Gpu
				}
				m.phase = .Stopping
				code = 1
			}
		}
		return
	}
}
