#+test
package window

// Independent retained-driver tests added by the test step. These use their
// own probe/allocator types (existing tests in retained_test.odin are
// untouched) and pin properties the original suite does not name: partial
// two-command drain, repeated candidate sequences, long deferral without
// timeout, counter-corruption variants, reentrancy from disposition/close/
// release, owner/context/renderer identity across the Pending gap with a
// balanced counting allocator, owner-sized allocation failure consuming a
// generation, and wrong-thread precedence over stale/bad-config.

import rt "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import gm "../metal"

Ind_Probe :: struct {
	win:            ^Window,
	cfg:            Config,
	hooks:          Retained_Hooks,
	expected_user:  rawptr,
	user_mismatch:  int,
	inits:          int,
	closes:         int,
	draws:          int,
	recons:         int,
	releases:       int,
	disps:          int,
	disp_seq:       [8]u32,
	disp_ok:        [8]bool,
	defer_first:    int, // first this many draws defer the frame
	defer_recons:   int, // first this many reconcile calls answer false
	loop_draws:     int,
	probe_disp:     bool,
	probe_close:    bool,
	probe_release:  bool,
	probe_init:     bool,
	probe_draw:     bool,
	disp_prog:      Retirement_Status,
	close_prog:     Retirement_Status,
	rel_prog:       Retirement_Status,
	init_prog_rep:  Retirement_Report,
	draw_prog_rep:  Retirement_Report,
	init_bogus:     Retirement_Status,
	init_zero:      Retirement_Status,
	draw_bogus:     Retirement_Status,
	draw_zero:      Retirement_Status,
	disp_entry:     Retirement_Report,
	close_entry:    Retirement_Report,
	rel_entry:      Retirement_Report,
	init_entry:     Retirement_Report,
	draw_entry:     Retirement_Report,
	disp_ordinary:  Result,
	close_ordinary: Result,
	rel_ordinary:   Result,
	init_ordinary:  Result,
	draw_ordinary:  Result,
	disp_resident:  Result,
	close_resident: Result,
	rel_resident:   Result,
	init_resident:  Result,
	draw_resident:  Result,
	ind_elapsed:    i64,
	ind_sleeps:     int,
	ind_complete_at: int,
	ind_complete_ok: bool,
	ind_completed:  bool,
	init_renderer:  ^gm.Renderer,
	recon_renderer: ^gm.Renderer,
	rel_renderer:   ^gm.Renderer,
	owner_at_recon: ^Retained_Owner,
	owner_at_rel:   ^Retained_Owner,
	alloc_data_recon: rawptr,
	alloc_data_rel:   rawptr,
}

ind_check_user :: proc(p: ^Ind_Probe, user: rawptr) {
	if user != p.expected_user {
		p.user_mismatch += 1
	}
}

ind_nested_calls :: proc(p: ^Ind_Probe) -> (Retirement_Report, Retirement_Report, Result, Result) {
	prog := Retirement_Report{status = .Stale}
	if g_ret_owner != nil {
		prog = retirement_progress(Retirement(g_ret_owner.gen))
	}
	entry := run_retained(p.cfg, p.hooks, rawptr(p), 0)
	ordinary := run(p.cfg, p.hooks.live, rawptr(p))
	// The claim fails before the nil turn is examined, so this is safe.
	resident := run_resident(nil, rawptr(p))
	return prog, entry, ordinary, resident
}

ind_p_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	p.win = w
	p.inits += 1
	p.init_renderer = renderer
	if p.probe_init {
		prog, entry, ordinary, resident := ind_nested_calls(p)
		p.init_prog_rep = prog
		p.init_entry = entry
		p.init_ordinary = ordinary
		p.init_resident = resident
		p.init_bogus = retirement_progress(Retirement(999999)).status
		p.init_zero = retirement_progress(Retirement(0)).status
	}
	return true
}

ind_p_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	p.draws += 1
	if p.probe_draw && p.draws == 1 {
		prog, entry, ordinary, resident := ind_nested_calls(p)
		p.draw_prog_rep = prog
		p.draw_entry = entry
		p.draw_ordinary = ordinary
		p.draw_resident = resident
		p.draw_bogus = retirement_progress(Retirement(999999)).status
		p.draw_zero = retirement_progress(Retirement(0)).status
	}
	if p.draws <= p.defer_first {
		defer_frame(w)
	}
	return true
}

ind_p_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	p.closes += 1
	if p.probe_close {
		prog, entry, ordinary, resident := ind_nested_calls(p)
		p.close_prog = prog.status
		p.close_entry = entry
		p.close_ordinary = ordinary
		p.close_resident = resident
	}
}

ind_p_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	if p.disps < len(p.disp_seq) {
		p.disp_seq[p.disps] = sequence
		p.disp_ok[p.disps] = committed
	}
	p.disps += 1
	if p.probe_disp {
		prog, entry, ordinary, resident := ind_nested_calls(p)
		p.disp_prog = prog.status
		p.disp_entry = entry
		p.disp_ordinary = ordinary
		p.disp_resident = resident
	}
}

ind_p_reconcile :: proc(user: rawptr, renderer: ^gm.Renderer, snap: Gpu_Snapshot) -> bool {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	p.recons += 1
	p.recon_renderer = renderer
	p.owner_at_recon = g_ret_owner
	p.alloc_data_recon = context.allocator.data
	return p.recons > p.defer_recons
}

ind_p_release :: proc(user: rawptr, renderer: ^gm.Renderer) {
	p := (^Ind_Probe)(user)
	ind_check_user(p, user)
	p.releases += 1
	p.rel_renderer = renderer
	p.owner_at_rel = g_ret_owner
	p.alloc_data_rel = context.allocator.data
	if p.probe_release {
		prog, entry, ordinary, resident := ind_nested_calls(p)
		p.rel_prog = prog.status
		p.rel_entry = entry
		p.rel_ordinary = ordinary
		p.rel_resident = resident
	}
}

ind_hooks_for :: proc(p: ^Ind_Probe) -> Retained_Hooks {
	_ = p
	return Retained_Hooks{
		live = Hooks{init = ind_p_init, draw = ind_p_draw, close = ind_p_close},
		disposition = ind_p_disposition,
		reconcile = ind_p_reconcile,
		release = ind_p_release,
	}
}

ind_clock :: proc(owner: ^Retained_Owner) -> i64 {
	return (^Ind_Probe)(owner.user).ind_elapsed
}

ind_sleeper :: proc(owner: ^Retained_Owner, ns: i64) {
	p := (^Ind_Probe)(owner.user)
	p.ind_sleeps += 1
	p.ind_elapsed += ns
	if p.ind_complete_at > 0 && p.ind_sleeps == p.ind_complete_at && !p.ind_completed {
		p.ind_completed = true
		fake_complete(p.win, p.ind_complete_ok)
	}
}

ind_loop_script :: proc(w: ^Window, f: ^Fake) {
	p := (^Ind_Probe)(w.user)
	for p.draws < p.loop_draws {
		request_display(w)
		window_frame_cycle(w)
	}
	request_close(w)
}

ind_setup :: proc(fk: ^Fake, p: ^Ind_Probe) -> (Config, Retained_Hooks) {
	fake_init(fk)
	fk.loop_script = ind_loop_script
	cfg := Config{title = "ind", width = 100, height = 100, backend = &fk.b}
	hooks := ind_hooks_for(p)
	p.cfg = cfg
	p.hooks = hooks
	p.expected_user = rawptr(p)
	return cfg, hooks
}

// Counting allocator mirroring the ret_fail_alloc signature in
// retained_test.odin. Delegates everything to the backing allocator and
// tracks outstanding allocations; with fail_owner set it refuses exactly
// the Retained_Owner-sized allocation the driver makes at entry.
Ind_Alloc :: struct {
	backing:     mem.Allocator,
	outstanding: int,
	allocs:      int,
	frees:       int,
	fail_owner:  bool,
}

ind_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old_memory: rawptr, old_size: int, loc: rt.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	a := (^Ind_Alloc)(data)
	is_alloc := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if a.fail_owner && is_alloc && size == size_of(Retained_Owner) {
		return nil, .Out_Of_Memory
	}
	p, err := a.backing.procedure(a.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if is_alloc {
		if p != nil {
			a.outstanding += 1
			a.allocs += 1
		}
	} else if mode == .Free {
		if old_memory != nil {
			a.outstanding -= 1
			a.frees += 1
		}
	} else if (mode == .Resize || mode == .Resize_Non_Zeroed) && p != nil && old_memory == nil {
		a.outstanding += 1
		a.allocs += 1
	}
	return p, err
}

@(test)
retained_independent_two_outstanding_partial_then_discharge :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 2
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, rep.timed_out)
	testing.expect_value(t, rep.result.gpu.submitted, u32(2))
	testing.expect_value(t, rep.result.gpu.finished, u32(0))
	testing.expect_value(t, p.recons, 0)
	testing.expect_value(t, p.closes, 1)
	// One of two finishes: a progress turn reconciles once for the partial
	// work, ignores consent, stays Pending, and preserves the timeout.
	fake_complete(p.win, true)
	rep = retirement_progress(rep.owner)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, rep.timed_out)
	testing.expect_value(t, rep.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, rep.result.gpu.finished, u32(1))
	testing.expect_value(t, rep.result.gpu.completed, u32(1))
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, p.closes, 1)
	// The second completion discharges; close still fired exactly once.
	fake_complete(p.win, true)
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, done.result.gpu.finished, u32(2))
	testing.expect_value(t, done.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, p.recons, 2)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.inits, 1)
}

@(test)
retained_independent_repeated_candidate_after_abandon :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 2
	p.defer_first = 1
	cfg, hooks := ind_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	// The deferred first draw abandons candidate sequence 1; the retry
	// reuses sequence 1 and only then submits. Pair by draw order.
	testing.expect_value(t, p.draws, 2)
	testing.expect_value(t, p.disps, 2)
	testing.expect_value(t, p.disp_seq[0], u32(1))
	testing.expect(t, !p.disp_ok[0])
	testing.expect_value(t, p.disp_seq[1], u32(1))
	testing.expect(t, p.disp_ok[1])
	testing.expect_value(t, rep.result.gpu.submitted, u32(1))
	testing.expect_value(t, fk.counts[.Frame_Abandon], 1)
	testing.expect_value(t, fk.counts[.Frame_Commit], 1)
}

@(test)
retained_independent_long_deferral_never_times_out :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.defer_recons = 25
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	owner := rep.owner
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, !rep.timed_out)
	for _ in 0 ..< 24 {
		rep = retirement_progress(owner)
		if !testing.expect_value(t, rep.status, Retirement_Status.Pending) { return }
		if !testing.expect_value(t, rep.owner, owner) { return }
		if !testing.expect(t, !rep.timed_out) { return }
		testing.expect_value(t, rep.result.failure, Failure.None)
	}
	testing.expect_value(t, p.recons, 25)
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, fk.counts[.Release], 0)
	testing.expect_value(t, p.closes, 1)
	done := retirement_progress(owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect(t, result_ok(done.result))
	testing.expect(t, !done.timed_out)
	testing.expect_value(t, p.recons, 26)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.closes, 1)
}

@(test)
retained_independent_max_budget_and_zero_budget_gpu_error_boundary :: proc(t: ^testing.T) {
	// The maximal budget is accepted (only one past it is Bad_Config,
	// covered by the original suite); zero debt discharges immediately.
	{
		fk: Fake
		p: Ind_Probe
		cfg, hooks := ind_setup(&fk, &p)
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, DRAIN_DEADLINE_NS)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect(t, result_ok(rep.result))
		testing.expect_value(t, p.releases, 1)
	}
	// Synchronous GPU error at zero budget: elapsed (0) >= budget (0) is
	// expired, but the zero-debt sample never latches timed, and the
	// published GPU failure latched first remains the result failure.
	{
		fk: Fake
		p: Ind_Probe
		p.loop_draws = 1
		cfg, hooks := ind_setup(&fk, &p)
		fk.complete_on_commit = 2
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		testing.expect_value(t, rep.result.failure, Failure.Gpu)
		testing.expect(t, !rep.timed_out)
		testing.expect_value(t, rep.result.gpu.submitted, u32(1))
		testing.expect_value(t, rep.result.gpu.finished, u32(1))
		testing.expect_value(t, rep.result.gpu.failed, u32(1))
		testing.expect_value(t, rep.result.gpu.completed, u32(0))
		testing.expect_value(t, p.recons, 1)
		testing.expect_value(t, p.releases, 1)
	}
}

@(test)
retained_independent_impossible_completed_and_submitted_counts :: proc(t: ^testing.T) {
	// Variant 1: finished == submitted but completed+failed != submitted.
	// (The original suite corrupts finished > submitted instead.)
	{
		fk: Fake
		p: Ind_Probe
		p.loop_draws = 1
		p.defer_recons = 1
		cfg, hooks := ind_setup(&fk, &p)
		fk.complete_on_commit = 1
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		if !testing.expect_value(t, rep.status, Retirement_Status.Pending) { return }
		testing.expect_value(t, rep.result.failure, Failure.None)
		sync.atomic_store(&g_ret_owner.w.gpu.completed, u32(0))
		q := retirement_progress(rep.owner)
		testing.expect_value(t, q.status, Retirement_Status.Pending)
		testing.expect_value(t, q.result.failure, Failure.Submission)
		testing.expect(t, !q.timed_out)
		testing.expect_value(t, p.recons, 1) // no reconcile while quarantined
		q = retirement_progress(rep.owner)
		testing.expect_value(t, q.status, Retirement_Status.Pending)
		testing.expect_value(t, p.recons, 1)
		testing.expect_value(t, p.releases, 0)
		// Test-only repair (clears the guard for later tests), as in the
		// original quarantine test; the latched failure must survive.
		sync.atomic_store(&g_ret_owner.w.gpu.completed, u32(1))
		g_ret_owner.quarantined = false
		done := retirement_progress(rep.owner)
		testing.expect_value(t, done.status, Retirement_Status.Done)
		testing.expect_value(t, done.result.failure, Failure.Submission)
		testing.expect_value(t, p.releases, 1)
	}
	// Variant 2: the live submitted counter moves after it was frozen.
	{
		fk: Fake
		p: Ind_Probe
		p.loop_draws = 1
		p.defer_recons = 1
		cfg, hooks := ind_setup(&fk, &p)
		fk.complete_on_commit = 1
		defer fake_destroy(&fk)
		rep := run_retained(cfg, hooks, &p, 0)
		if !testing.expect_value(t, rep.status, Retirement_Status.Pending) { return }
		sync.atomic_store(&g_ret_owner.w.gpu.submitted, u32(7))
		q := retirement_progress(rep.owner)
		testing.expect_value(t, q.status, Retirement_Status.Pending)
		testing.expect_value(t, q.result.failure, Failure.Submission)
		testing.expect_value(t, p.recons, 1)
		testing.expect_value(t, p.releases, 0)
		sync.atomic_store(&g_ret_owner.w.gpu.submitted, u32(1))
		g_ret_owner.quarantined = false
		done := retirement_progress(rep.owner)
		testing.expect_value(t, done.status, Retirement_Status.Done)
		testing.expect_value(t, done.result.failure, Failure.Submission)
		testing.expect_value(t, p.releases, 1)
	}
}

@(test)
retained_independent_reentrancy_from_disposition_close_release :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 1
	p.probe_disp = true
	p.probe_close = true
	p.probe_release = true
	cfg, hooks := ind_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, p.disps, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.releases, 1)
	// From every later hook the owner is busy and both admissions nested.
	for prog in ([3]Retirement_Status{p.disp_prog, p.close_prog, p.rel_prog}) {
		testing.expect_value(t, prog, Retirement_Status.Busy)
	}
	for entry in ([3]Retirement_Report{p.disp_entry, p.close_entry, p.rel_entry}) {
		testing.expect_value(t, entry.status, Retirement_Status.Done)
		testing.expect_value(t, entry.result.failure, Failure.Nested_Run)
		testing.expect_value(t, entry.owner, Retirement(0))
		testing.expect(t, !entry.timed_out)
	}
	for ordinary in ([3]Result{p.disp_ordinary, p.close_ordinary, p.rel_ordinary}) {
		testing.expect_value(t, ordinary.failure, Failure.Nested_Run)
	}
	for resident in ([3]Result{p.disp_resident, p.close_resident, p.rel_resident}) {
		testing.expect_value(t, resident.failure, Failure.Nested_Run)
	}
}

@(test)
retained_independent_owner_identity_context_and_allocator_balance :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.defer_recons = 1 // Pending by deferral; release happens on the next turn
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	reserve(&fk.ledger, 1024) // ledger appends must not pollute the counted allocator
	ia := Ind_Alloc{backing = context.allocator}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = ind_alloc_proc, data = &ia}
	rep := run_retained(cfg, hooks, &p, 0)
	between_owner := g_ret_owner
	// Poison the ambient context: the next turn must still run hooks and
	// free the owner with the allocator captured at entry, not this one.
	context.allocator = mem.Allocator{procedure = ret_fail_alloc}
	next := retirement_progress(rep.owner)
	context.allocator = saved
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, next.status, Retirement_Status.Done)
	testing.expect(t, result_ok(next.result))
	testing.expect_value(t, p.user_mismatch, 0)
	testing.expect(t, p.init_renderer != nil)
	testing.expect_value(t, p.recon_renderer, p.init_renderer)
	testing.expect_value(t, p.rel_renderer, p.init_renderer)
	testing.expect_value(t, p.alloc_data_recon, rawptr(&ia))
	testing.expect_value(t, p.alloc_data_rel, rawptr(&ia))
	// Stable owner allocation and Window address across the Pending gap.
	if between_owner != nil {
		testing.expect_value(t, p.owner_at_recon, between_owner)
		testing.expect_value(t, p.owner_at_rel, between_owner)
		testing.expect_value(t, &between_owner.w, p.win)
	} else {
		testing.expect(t, false)
	}
	testing.expect(t, g_ret_owner == nil)
	// Every context-allocator allocation of the attempt was returned,
	// including the owner freed with the original allocator on Done.
	testing.expect(t, ia.allocs >= 1)
	testing.expect_value(t, ia.outstanding, 0)
	testing.expect_value(t, ia.allocs, ia.frees)
}

@(test)
retained_independent_owner_sized_allocation_failure_consumes_generation :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	reserve(&fk.ledger, 1024) // ledger appends must not pollute the counted allocator
	ia := Ind_Alloc{backing = context.allocator, fail_owner = true}
	saved := context.allocator
	gen_before := g_ret_next
	context.allocator = mem.Allocator{procedure = ind_alloc_proc, data = &ia}
	rep := run_retained(cfg, hooks, &p, 0)
	context.allocator = saved
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.failure, Failure.Allocation)
	testing.expect_value(t, rep.owner, Retirement(0))
	testing.expect_value(t, g_ret_next, gen_before + 1) // reserved, never reused
	testing.expect(t, g_ret_owner == nil)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	testing.expect_value(t, p.inits + p.closes + p.draws + p.disps + p.recons + p.releases, 0)
	testing.expect_value(t, ia.allocs, 0)
	testing.expect_value(t, ia.outstanding, 0)
	// With the refusal lifted the same allocator serves a balanced run.
	ia.fail_owner = false
	context.allocator = mem.Allocator{procedure = ind_alloc_proc, data = &ia}
	rep = run_retained(cfg, hooks, &p, 0)
	context.allocator = saved
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, g_ret_next, gen_before + 2)
	testing.expect_value(t, ia.outstanding, 0)
	testing.expect_value(t, ia.allocs, ia.frees)
}

Ind_Off :: struct {
	cfg:         Config,
	hooks:       Retained_Hooks,
	bogus:       Retirement_Status,
	bogus_owner: Retirement,
	zero:        Retirement_Status,
	bad_entry:   Retirement_Status,
	bad_timed:   bool,
}

ind_off_main :: proc(o: ^Ind_Off) {
	b := retirement_progress(Retirement(999999))
	o.bogus = b.status
	o.bogus_owner = b.owner
	o.zero = retirement_progress(Retirement(0)).status
	bad := run_retained(o.cfg, o.hooks, nil, -1)
	o.bad_entry = bad.status
	o.bad_timed = bad.timed_out
}

@(test)
retained_independent_wrong_thread_precedes_stale_and_bad_config :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	o := Ind_Off{cfg = cfg, hooks = hooks}
	th := thread.create_and_start_with_poly_data(&o, ind_off_main)
	if !testing.expect(t, th != nil) { return }
	thread.join(th)
	thread.destroy(th)
	// Thread check precedes stale-handle checks and budget validation.
	testing.expect_value(t, o.bogus, Retirement_Status.Wrong_Thread)
	testing.expect_value(t, o.bogus_owner, Retirement(0))
	testing.expect_value(t, o.zero, Retirement_Status.Wrong_Thread)
	testing.expect_value(t, o.bad_entry, Retirement_Status.Wrong_Thread)
	testing.expect(t, !o.bad_timed)
	// Neither off-thread call consumed the guard or a generation-backed
	// owner: a normal main-thread attempt still succeeds.
	testing.expect_value(t, run_retained(cfg, hooks, &p, 0).status, Retirement_Status.Done)
}

@(test)
retained_independent_call_error_payloads_are_zero :: proc(t: ^testing.T) {
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 1
	cfg, hooks := ind_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	done := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, done.result.gpu.submitted, u32(1))
	for stale in ([2]Retirement_Report{retirement_progress(Retirement(999999)), retirement_progress(Retirement(0))}) {
		testing.expect_value(t, stale.status, Retirement_Status.Stale)
		testing.expect_value(t, stale.owner, Retirement(0))
		testing.expect(t, !stale.timed_out)
		testing.expect_value(t, stale.result.failure, Failure.None)
		testing.expect_value(t, stale.result.reason, Reason.None)
		testing.expect_value(t, stale.result.gpu.submitted, u32(0))
		testing.expect_value(t, stale.result.gpu.finished, u32(0))
		testing.expect_value(t, stale.result.gpu.completed, u32(0))
		testing.expect_value(t, stale.result.gpu.failed, u32(0))
		testing.expect(t, !stale.result.gpu.settled)
	}
}

@(test)
retained_independent_reentrancy_from_init_and_draw :: proc(t: ^testing.T) {
	// Design: recursive calls from every hook are refused, and progress
	// checks stale (zero/absent/mismatched) before busy. The original
	// suite probes reconcile; the earlier independent test probes
	// disposition/close/release. Init and draw are the remaining hooks.
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 1
	p.probe_init = true
	p.probe_draw = true
	cfg, hooks := ind_setup(&fk, &p)
	fk.complete_on_commit = 1
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect(t, result_ok(rep.result))
	testing.expect_value(t, p.inits, 1)
	testing.expect_value(t, p.draws, 1)
	testing.expect_value(t, p.disps, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 1)
	// Correct handle while busy: Busy with a fully zero payload.
	for busy_rep in ([2]Retirement_Report{p.init_prog_rep, p.draw_prog_rep}) {
		testing.expect_value(t, busy_rep.status, Retirement_Status.Busy)
		testing.expect_value(t, busy_rep.owner, Retirement(0))
		testing.expect(t, !busy_rep.timed_out)
		testing.expect_value(t, busy_rep.result.failure, Failure.None)
		testing.expect_value(t, busy_rep.result.reason, Reason.None)
		testing.expect_value(t, busy_rep.result.gpu.submitted, u32(0))
		testing.expect_value(t, busy_rep.result.gpu.finished, u32(0))
		testing.expect_value(t, busy_rep.result.gpu.completed, u32(0))
		testing.expect_value(t, busy_rep.result.gpu.failed, u32(0))
		testing.expect(t, !busy_rep.result.gpu.settled)
	}
	// Stale precedes busy: bogus and zero handles are Stale even mid-hook.
	testing.expect_value(t, p.init_bogus, Retirement_Status.Stale)
	testing.expect_value(t, p.init_zero, Retirement_Status.Stale)
	testing.expect_value(t, p.draw_bogus, Retirement_Status.Stale)
	testing.expect_value(t, p.draw_zero, Retirement_Status.Stale)
	// Both admissions, ordinary and resident, are nested refusals.
	for entry in ([2]Retirement_Report{p.init_entry, p.draw_entry}) {
		testing.expect_value(t, entry.status, Retirement_Status.Done)
		testing.expect_value(t, entry.result.failure, Failure.Nested_Run)
		testing.expect_value(t, entry.owner, Retirement(0))
		testing.expect(t, !entry.timed_out)
	}
	testing.expect_value(t, p.init_ordinary.failure, Failure.Nested_Run)
	testing.expect_value(t, p.draw_ordinary.failure, Failure.Nested_Run)
	testing.expect_value(t, p.init_resident.failure, Failure.Nested_Run)
	testing.expect_value(t, p.draw_resident.failure, Failure.Nested_Run)
}

@(test)
retained_independent_mid_drain_gpu_error_precedes_expiry :: proc(t: ^testing.T) {
	// Two outstanding commits and a 3ms injected budget. The injected
	// sleeper publishes a GPU error for the first command during the
	// second sleep, before expiry. That published failure must win over
	// the later drain expiry, while timed_out still latches: the exact
	// middle case between the synchronous-error test (Gpu, untimed) and
	// the late-error test (timeout wins).
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 2
	p.ind_complete_at = 2
	p.ind_complete_ok = false
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := ret_run_retained(cfg, hooks, &p, 3_000_000, ind_clock, ind_sleeper)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, rep.timed_out)
	testing.expect_value(t, rep.result.failure, Failure.Gpu)
	testing.expect_value(t, rep.result.gpu.submitted, u32(2))
	testing.expect_value(t, rep.result.gpu.finished, u32(1))
	testing.expect_value(t, rep.result.gpu.completed, u32(0))
	testing.expect_value(t, rep.result.gpu.failed, u32(1))
	testing.expect_value(t, p.ind_sleeps, 3)
	testing.expect_value(t, p.ind_elapsed, i64(3_000_000))
	testing.expect_value(t, p.recons, 0)
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, fk.counts[.Release], 0)
	// The second command completes ok late; discharge keeps Gpu first.
	fake_complete(p.win, true)
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect(t, done.timed_out)
	testing.expect_value(t, done.result.failure, Failure.Gpu)
	testing.expect_value(t, done.result.gpu.finished, u32(2))
	testing.expect_value(t, done.result.gpu.completed, u32(1))
	testing.expect_value(t, done.result.gpu.failed, u32(1))
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.closes, 1)
}

@(test)
retained_independent_generation_consumption_by_path :: proc(t: ^testing.T) {
	// Generation accounting by entry path: bad-config refusals happen
	// before reservation and consume nothing; a startup rollback after
	// reservation consumes exactly one generation, never reused; each
	// later pending attempt takes the next integer. (Allocation failure
	// consuming one generation is covered separately above.)
	fk: Fake
	p: Ind_Probe
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	gen0 := g_ret_next
	bad_budget := run_retained(cfg, hooks, &p, -1)
	testing.expect_value(t, bad_budget.status, Retirement_Status.Done)
	testing.expect_value(t, bad_budget.result.failure, Failure.Bad_Config)
	no_reconcile := hooks
	no_reconcile.reconcile = nil
	testing.expect_value(t, run_retained(cfg, no_reconcile, &p, 0).result.failure, Failure.Bad_Config)
	testing.expect_value(t, g_ret_next, gen0)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	// Rollback at the first acquisition slot still consumed a generation.
	fk.fail_acquire = true
	fk.fail_slot = .Renderer
	rolled := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rolled.status, Retirement_Status.Done)
	testing.expect_value(t, rolled.result.failure, Failure.Renderer)
	testing.expect_value(t, rolled.owner, Retirement(0))
	testing.expect_value(t, g_ret_next, gen0 + 1)
	testing.expect_value(t, p.inits + p.closes + p.draws + p.disps + p.recons + p.releases, 0)
	testing.expect(t, g_ret_owner == nil)
	fk.fail_acquire = false
	// First pending attempt carries gen0+2 across the whole gap.
	p.defer_recons = 1
	first := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, first.status, Retirement_Status.Pending)
	testing.expect_value(t, first.owner, Retirement(gen0 + 2))
	testing.expect_value(t, g_ret_next, gen0 + 2)
	// Resident and ordinary admission are both refused during the gap.
	testing.expect_value(t, run_resident(nil, &p).failure, Failure.Nested_Run)
	testing.expect_value(t, run(cfg, hooks.live, &p).failure, Failure.Nested_Run)
	testing.expect_value(t, retirement_progress(first.owner).status, Retirement_Status.Done)
	testing.expect(t, g_ret_owner == nil)
	// The next pending attempt takes the following generation.
	p.defer_recons = p.recons + 1
	second := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, second.status, Retirement_Status.Pending)
	testing.expect_value(t, second.owner, Retirement(gen0 + 3))
	testing.expect_value(t, g_ret_next, gen0 + 3)
	testing.expect_value(t, retirement_progress(Retirement(gen0 + 2)).status, Retirement_Status.Stale)
	testing.expect_value(t, retirement_progress(second.owner).status, Retirement_Status.Done)
	testing.expect(t, g_ret_owner == nil)
}
