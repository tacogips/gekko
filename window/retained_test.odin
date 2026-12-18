#+test
package window

// Retained retirement driver tests over the fake backend. Every scenario is
// windowless: the loop script submits real frame cycles through the
// production session and closes, or closes from init, exactly as a native
// run would; GPU completion is injected with `fake_complete`.

import rt "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import gm "../metal"

Ret_Probe :: struct {
	win:            ^Window,
	inits:          int,
	closes:         int,
	draws:          int,
	recons:         int,
	releases:       int,
	disps:          int,
	disp_seq:       [8]u32,
	disp_ok:        [8]bool,
	order:          [32]int,
	order_n:        int,
	reject_init:    bool,
	draw_fails:     bool,
	close_in_draw:  bool,
	defer_in_draw:  bool,
	close_in_init:  bool,
	loop_draws:     int,
	defer_recons:   int, // first this many reconcile calls answer false
	probe_nested:   bool,
	nested_progress: Retirement_Status,
	nested_entry:   Retirement_Report,
	nested_ordinary: Result,
	last_snap:      Gpu_Snapshot,
	renderer_seen_recon: bool,
	renderer_seen_release: bool,
	fake_elapsed:   i64,
	sleeps:         int,
	last_sleep:     i64,
	sleep_step:     i64, // 0: advance by the requested ns; else advance by this
}

ret_note :: proc(p: ^Ret_Probe, code: int) {
	if p.order_n < len(p.order) {
		p.order[p.order_n] = code
		p.order_n += 1
	}
}

ret_p_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := (^Ret_Probe)(user)
	p.win = w
	p.inits += 1
	ret_note(p, 1)
	if p.close_in_init {
		request_close(w)
	}
	return !p.reject_init
}

ret_p_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	p := (^Ret_Probe)(user)
	p.draws += 1
	ret_note(p, 2)
	if p.defer_in_draw {
		defer_frame(w)
		return true
	}
	if p.close_in_draw {
		request_close(w)
	}
	return !p.draw_fails
}

ret_p_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^Ret_Probe)(user)
	p.closes += 1
	ret_note(p, 4)
}

ret_p_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	p := (^Ret_Probe)(user)
	if p.disps < len(p.disp_seq) {
		p.disp_seq[p.disps] = sequence
		p.disp_ok[p.disps] = committed
	}
	p.disps += 1
	ret_note(p, 3)
}

ret_p_reconcile :: proc(user: rawptr, renderer: ^gm.Renderer, snap: Gpu_Snapshot) -> bool {
	p := (^Ret_Probe)(user)
	p.recons += 1
	p.last_snap = snap
	p.renderer_seen_recon = renderer != nil
	ret_note(p, 5)
	if p.probe_nested && p.recons == 1 {
		p.nested_progress = retirement_progress(Retirement(g_ret_owner.gen)).status
		p.nested_entry = run_retained(
			Config{title = "nested", width = 10, height = 10},
			retained_hooks_for(p),
			user,
			0,
		)
		p.nested_ordinary = run(Config{title = "nested", width = 10, height = 10}, Hooks{draw = ret_p_draw}, user)
	}
	return p.recons > p.defer_recons
}

ret_p_release :: proc(user: rawptr, renderer: ^gm.Renderer) {
	p := (^Ret_Probe)(user)
	p.releases += 1
	p.renderer_seen_release = renderer != nil
	ret_note(p, 6)
}

retained_hooks_for :: proc(p: ^Ret_Probe) -> Retained_Hooks {
	_ = p
	return Retained_Hooks{
		live = Hooks{init = ret_p_init, draw = ret_p_draw, close = ret_p_close},
		disposition = ret_p_disposition,
		reconcile = ret_p_reconcile,
		release = ret_p_release,
	}
}

ret_loop_script :: proc(w: ^Window, f: ^Fake) {
	p := (^Ret_Probe)(w.user)
	for p.draws < p.loop_draws {
		request_display(w)
		window_frame_cycle(w)
	}
	request_close(w)
}

ret_setup :: proc(fk: ^Fake, p: ^Ret_Probe) -> (cfg: Config, hooks: Retained_Hooks) {
	fake_init(fk)
	fk.loop_script = ret_loop_script
	return Config{title = "ret", width = 100, height = 100, backend = &fk.b}, retained_hooks_for(p)
}

ret_order_index :: proc(p: ^Ret_Probe, code: int) -> int {
	for i in 0 ..< p.order_n {
		if p.order[i] == code {
			return i
		}
	}
	return -1
}

ret_fake_clock :: proc(owner: ^Retained_Owner) -> i64 {
	return (^Ret_Probe)(owner.user).fake_elapsed
}

ret_fake_sleep :: proc(owner: ^Retained_Owner, ns: i64) {
	p := (^Ret_Probe)(owner.user)
	p.sleeps += 1
	p.last_sleep = ns
	if p.sleep_step == 0 {
		p.fake_elapsed += ns
	} else {
		p.fake_elapsed += p.sleep_step
	}
}

@(test)
retained_zero_debt_done_immediately :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 1_000_000)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.owner, Retirement(0))
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, rep.result.reason, Reason.Requested)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.disps, 0)
	testing.expect(t, p.renderer_seen_recon && p.renderer_seen_release)
	testing.expect(t, ret_order_index(&p, 4) < ret_order_index(&p, 5))
	testing.expect(t, ret_order_index(&p, 5) < ret_order_index(&p, 6))
	testing.expect_value(t, fk.counts[.Release], 5)
	testing.expect_value(t, retirement_progress(Retirement(999999)).status, Retirement_Status.Stale)
}

@(test)
retained_budget_zero_pending_until_late_completion :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, rep.owner != 0)
	testing.expect(t, rep.timed_out)
	testing.expect_value(t, rep.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, rep.result.gpu.submitted, u32(1))
	testing.expect_value(t, rep.result.gpu.finished, u32(0))
	testing.expect_value(t, p.disps, 1)
	testing.expect(t, p.disp_ok[0] && p.disp_seq[0] == 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.recons, 0) // no host action at positive debt in the initial run
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, fk.counts[.Release], 0) // renderer still retained
	testing.expect(t, !window_cleanup(p.win)) // legacy cleanup refuses retained sessions
	fake_complete(p.win, true) // late completion after the budget returned
	next := retirement_progress(rep.owner)
	testing.expect_value(t, next.status, Retirement_Status.Done)
	testing.expect_value(t, next.owner, Retirement(0))
	testing.expect(t, next.timed_out)
	testing.expect_value(t, next.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, next.result.gpu.finished, u32(1))
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 1)
	stale := retirement_progress(rep.owner)
	testing.expect_value(t, stale.status, Retirement_Status.Stale)
	testing.expect_value(t, stale.owner, Retirement(0))
	testing.expect_value(t, stale.result.failure, Failure.None)
}

@(test)
retained_never_completing_across_turns_then_discharge :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	for _ in 0 ..< 10 {
		next := retirement_progress(rep.owner)
		testing.expect_value(t, next.status, Retirement_Status.Pending)
		testing.expect_value(t, next.owner, rep.owner)
		testing.expect(t, next.timed_out)
	}
	testing.expect_value(t, p.recons, 10) // one partial reconcile per progress turn
	testing.expect_value(t, p.releases, 0)
	fake_complete(p.win, false) // late GPU failure must not overwrite the timeout
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, done.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, done.result.gpu.failed, u32(1))
	testing.expect_value(t, p.releases, 1)
}

@(test)
retained_host_deferral_at_zero_debt :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.defer_recons = 2
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, rep.result.failure, Failure.None)
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, fk.counts[.Release], 0)
	rep = retirement_progress(rep.owner)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, !rep.timed_out)
	rep = retirement_progress(rep.owner)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, p.recons, 3)
	testing.expect_value(t, p.releases, 1)
}

@(test)
retained_gpu_error_is_first_failure :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	cfg, hooks := ret_setup(&fk, &p)
	fk.complete_on_commit = 2
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 1_000_000)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.failure, Failure.Gpu)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, rep.result.gpu.submitted, u32(1))
	testing.expect_value(t, rep.result.gpu.finished, u32(1))
	testing.expect_value(t, rep.result.gpu.failed, u32(1))
	testing.expect_value(t, rep.result.gpu.completed, u32(0))
	testing.expect_value(t, p.releases, 1)
	testing.expect(t, p.disp_ok[0])
}

@(test)
retained_two_commits_dispositions_in_order :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 2
	cfg, hooks := ret_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, p.disps, 2)
	testing.expect(t, p.disp_seq[0] == 1 && p.disp_ok[0])
	testing.expect(t, p.disp_seq[1] == 2 && p.disp_ok[1])
}

@(test)
retained_disposition_false_paths :: proc(t: ^testing.T) {
	// Draw rejection.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		p.draw_fails = true
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.Draw_Rejected)
		testing.expect_value(t, p.disps, 1)
		testing.expect(t, !p.disp_ok[0] && p.disp_seq[0] == 1)
		testing.expect_value(t, rep.result.gpu.submitted, u32(0))
	}
	// Close inside draw: the frame is abandoned, never committed.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		p.close_in_draw = true
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.None)
		testing.expect_value(t, rep.result.reason, Reason.Requested)
		testing.expect_value(t, p.disps, 1)
		testing.expect(t, !p.disp_ok[0])
		testing.expect_value(t, fk.counts[.Frame_Commit], 0)
	}
	// Defer inside draw: disposition false, dirty retained, no commit.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		p.defer_in_draw = true
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, p.disps, 1)
		testing.expect(t, !p.disp_ok[0])
		testing.expect_value(t, fk.counts[.Frame_Commit], 0)
		testing.expect_value(t, fk.counts[.Frame_Abandon], 1)
	}
}

@(test)
retained_nonretained_callers_see_no_disposition :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	cfg, hooks := ret_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	r := run(cfg, hooks.live, &p)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, p.disps, 0)
	testing.expect_value(t, p.closes, 1)
}

@(test)
retained_init_rejected_and_close_in_init_full_protocol :: proc(t: ^testing.T) {
	{
		fk: Fake
		p: Ret_Probe
		p.reject_init = true
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.Init_Rejected)
		testing.expect_value(t, p.inits, 1)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, p.recons, 1)
		testing.expect_value(t, p.releases, 1)
		testing.expect_value(t, fk.counts[.Run_Loop], 0)
	}
	{
		fk: Fake
		p: Ret_Probe
		p.close_in_init = true
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.None)
		testing.expect_value(t, rep.result.reason, Reason.Requested)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, p.releases, 1)
		testing.expect_value(t, fk.counts[.Run_Loop], 0)
	}
}

@(test)
retained_startup_rollback_at_every_slot :: proc(t: ^testing.T) {
	slots := [?]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	want_failure := [?]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	for i in 0 ..< len(slots) {
		fk: Fake
		p: Ret_Probe
		cfg, hooks := ret_setup(&fk, &p)
		fk.fail_acquire = true
		fk.fail_slot = slots[i]
		rep := run_retained(cfg, hooks, &p, 0)
		if !testing.expect_value(t, rep.status, Retirement_Status.Done) { fake_destroy(&fk); return }
		if !testing.expect_value(t, rep.result.failure, want_failure[i]) { fake_destroy(&fk); return }
		testing.expect_value(t, p.inits + p.closes + p.draws + p.disps + p.recons + p.releases, 0)
		// Exactly the acquired prefix was released, in reverse order.
		released := 0
		for e in fk.ledger {
			if e.op == .Release {
				want_slot := Slot.Renderer
				if released < i {
					want_slot = slots[i - released - 1]
				}
				testing.expect_value(t, e.slot, want_slot)
				released += 1
			}
		}
		testing.expect_value(t, released, i)
		testing.expect_value(t, fk.counts[.Close_Native], 1 if i >= 3 else 0)
		fake_destroy(&fk)
	}
}

@(test)
retained_invalid_configuration_is_done_without_acquisition :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	for rep in ([2]Retirement_Report{
		run_retained(cfg, hooks, &p, -1),
		run_retained(cfg, hooks, &p, DRAIN_DEADLINE_NS + 1),
	}) {
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.Bad_Config)
		testing.expect_value(t, rep.owner, Retirement(0))
	}
	no_reconcile := hooks
	no_reconcile.reconcile = nil
	testing.expect_value(t, run_retained(cfg, no_reconcile, &p, 0).result.failure, Failure.Bad_Config)
	no_close := hooks
	no_close.live.close = nil
	testing.expect_value(t, run_retained(cfg, no_close, &p, 0).result.failure, Failure.Bad_Config)
	no_disposition := hooks
	no_disposition.disposition = nil
	testing.expect_value(t, run_retained(cfg, no_disposition, &p, 0).result.failure, Failure.Bad_Config)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	testing.expect_value(t, p.inits + p.recons + p.releases, 0)
	// Generation exhaustion is a checked Done, never a wrap to zero.
	saved_next := g_ret_next
	g_ret_next = max(u64)
	testing.expect_value(t, run_retained(cfg, hooks, &p, 0).result.failure, Failure.Bad_Config)
	g_ret_next = saved_next
	// The guard survived every refusal.
	testing.expect_value(t, run_retained(cfg, hooks, &p, 0).status, Retirement_Status.Done)
}

ret_fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old_memory: rawptr, old_size: int, loc: rt.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	_ = data
	_ = mode
	_ = size
	_ = alignment
	_ = old_memory
	_ = old_size
	_ = loc
	return nil, .Out_Of_Memory
}

@(test)
retained_allocation_failure_is_done :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = ret_fail_alloc}
	rep := run_retained(cfg, hooks, &p, 0)
	context.allocator = saved
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.failure, Failure.Allocation)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	testing.expect_value(t, p.inits + p.releases, 0)
	testing.expect_value(t, run_retained(cfg, hooks, &p, 0).status, Retirement_Status.Done)
}

Ret_Off :: struct {
	gen:   Retirement,
	cfg:   Config,
	hooks: Retained_Hooks,
	prog:  Retirement_Report,
	entry: Retirement_Report,
}

ret_off_main :: proc(o: ^Ret_Off) {
	o.prog = retirement_progress(o.gen)
	o.entry = run_retained(o.cfg, o.hooks, nil, 0)
}

@(test)
retained_wrong_thread_entry_and_progress :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	o := Ret_Off{gen = rep.owner, cfg = cfg, hooks = hooks}
	th := thread.create_and_start_with_poly_data(&o, ret_off_main)
	if !testing.expect(t, th != nil) { return }
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, o.prog.status, Retirement_Status.Wrong_Thread)
	testing.expect_value(t, o.prog.owner, Retirement(0))
	testing.expect_value(t, o.entry.status, Retirement_Status.Wrong_Thread)
	// The owner was untouched by both off-thread calls.
	fake_complete(p.win, true)
	testing.expect_value(t, retirement_progress(rep.owner).status, Retirement_Status.Done)
}

@(test)
retained_recursive_calls_are_busy_or_nested :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.probe_nested = true
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, p.nested_progress, Retirement_Status.Busy)
	testing.expect_value(t, p.nested_entry.status, Retirement_Status.Done)
	testing.expect_value(t, p.nested_entry.result.failure, Failure.Nested_Run)
	testing.expect_value(t, p.nested_ordinary.failure, Failure.Nested_Run)
	testing.expect_value(t, p.releases, 1)
}

@(test)
retained_stale_handle_across_reuse_and_nested_admission :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	cfg, hooks := ret_setup(&fk, &p)
	defer fake_destroy(&fk)
	first := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, first.status, Retirement_Status.Done)
	gen1 := Retirement(g_ret_next)
	// A second attempt becomes pending; the first handle is stale against it.
	p.loop_draws = 1
	second := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, second.status, Retirement_Status.Pending)
	// Without a pending owner the ordinary run below would actually start
	// and wait forever for the deliberately withheld fake GPU completion.
	if second.status != .Pending {
		return
	}
	testing.expect(t, second.owner != gen1)
	testing.expect_value(t, retirement_progress(gen1).status, Retirement_Status.Stale)
	// Neither admission path may run while the owner is pending.
	testing.expect_value(t, run(cfg, hooks.live, &p).failure, Failure.Nested_Run)
	testing.expect_value(t, run_retained(cfg, hooks, &p, 0).result.failure, Failure.Nested_Run)
	testing.expect_value(t, retirement_progress(Retirement(0)).status, Retirement_Status.Stale)
	fake_complete(p.win, true)
	done := retirement_progress(second.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, retirement_progress(gen1).status, Retirement_Status.Stale)
}

@(test)
retained_impossible_counts_quarantine :: proc(t: ^testing.T) {
	fk: Fake
	p: Ret_Probe
	p.loop_draws = 1
	p.defer_recons = 1 // pending by host deferral at zero debt, no failure yet
	cfg, hooks := ret_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect_value(t, rep.result.failure, Failure.None)
	testing.expect_value(t, p.recons, 1)
	// Corrupt the finished count beyond the frozen submission total.
	sync.atomic_store(&g_ret_owner.w.gpu.finished, u32(5))
	q := retirement_progress(rep.owner)
	testing.expect_value(t, q.status, Retirement_Status.Pending)
	testing.expect_value(t, q.result.failure, Failure.Submission)
	testing.expect_value(t, p.recons, 1)
	q2 := retirement_progress(rep.owner)
	testing.expect_value(t, q2.status, Retirement_Status.Pending)
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 0)
	// Test-only repair so the process guard is released for later tests:
	// restore honest counts and clear the sticky quarantine directly.
	sync.atomic_store(&g_ret_owner.w.gpu.finished, u32(1))
	g_ret_owner.quarantined = false
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, done.result.failure, Failure.Submission)
	testing.expect_value(t, p.releases, 1)
}

@(test)
retained_injected_clock_exact_expiry_and_slot_exhaustion :: proc(t: ^testing.T) {
	// Exact expiry: three 1ms sleeps reach a 3ms budget exactly.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := ret_run_retained(cfg, hooks, &p, 3_000_000, ret_fake_clock, ret_fake_sleep)
		testing.expect_value(t, rep.status, Retirement_Status.Pending)
		testing.expect(t, rep.timed_out)
		testing.expect_value(t, p.sleeps, 3)
		testing.expect_value(t, p.fake_elapsed, i64(3_000_000))
		fake_complete(p.win, true)
		testing.expect_value(t, retirement_progress(rep.owner).status, Retirement_Status.Done)
	}
	// Slot exhaustion: the fake sleeper advances 1ns per call, so only the
	// 5000-sleep bound can expire a maximal budget.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		p.sleep_step = 1
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := ret_run_retained(cfg, hooks, &p, DRAIN_DEADLINE_NS, ret_fake_clock, ret_fake_sleep)
		testing.expect_value(t, rep.status, Retirement_Status.Pending)
		testing.expect(t, rep.timed_out)
		testing.expect_value(t, rep.result.failure, Failure.Drain_Timeout)
		testing.expect_value(t, p.sleeps, 5000)
		testing.expect_value(t, fk.counts[.Release], 0)
		fake_complete(p.win, true)
		testing.expect_value(t, retirement_progress(rep.owner).status, Retirement_Status.Done)
	}
	// Clock regression fails closed without sleeping.
	{
		fk: Fake
		p: Ret_Probe
		p.loop_draws = 1
		p.sleep_step = -1
		p.fake_elapsed = 10
		cfg, hooks := ret_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := ret_run_retained(cfg, hooks, &p, DRAIN_DEADLINE_NS, ret_fake_clock, ret_fake_sleep)
		testing.expect_value(t, rep.status, Retirement_Status.Pending)
		testing.expect(t, rep.timed_out)
		testing.expect_value(t, p.sleeps, 1)
		fake_complete(p.win, true)
		testing.expect_value(t, retirement_progress(rep.owner).status, Retirement_Status.Done)
	}
}
