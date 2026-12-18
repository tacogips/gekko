#+test
package window

// Second independent test-step file. Reuses Ind_Probe/ind_setup/ind_clock/
// ind_diag from retained_independent_test.odin (same package). These tests
// pin edges neither driver suite names:
//   - a completion whose `completed` count leads `finished` (mid-record
//     publication) must neither quarantine nor release early;
//   - a completion landing *inside* reconcile is not the sampled debt:
//     consent that turn is ignored, discharge happens next turn;
//   - an over-long GPU diagnostic is truncated to exactly DIAG_CAPACITY;
//   - an allocator returning (nil, no error) for the owner allocation is
//     still Allocation, generation consumed, guard released;
//   - a progress turn never expires, however far the injected clock has
//     run past the budget during the Pending gap.

import rt "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import gm "../metal"

Ind2_Probe :: struct {
	win:                 ^Window,
	loop_draws:          int,
	draws:               int,
	closes:              int,
	disps:               int,
	recons:              int,
	releases:            int,
	complete_in_recon:   bool,
	completed_in_recon:  bool,
}

ind2_p_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := (^Ind2_Probe)(user)
	p.win = w
	return true
}

ind2_p_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	p := (^Ind2_Probe)(user)
	p.draws += 1
	return true
}

ind2_p_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^Ind2_Probe)(user)
	p.closes += 1
}

ind2_p_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	p := (^Ind2_Probe)(user)
	p.disps += 1
}

ind2_p_reconcile :: proc(user: rawptr, renderer: ^gm.Renderer, snap: Gpu_Snapshot) -> bool {
	p := (^Ind2_Probe)(user)
	p.recons += 1
	if p.complete_in_recon && !p.completed_in_recon {
		p.completed_in_recon = true
		fake_complete(p.win, true) // completion lands during the callout
	}
	return true
}

ind2_p_release :: proc(user: rawptr, renderer: ^gm.Renderer) {
	p := (^Ind2_Probe)(user)
	p.releases += 1
}

ind2_hooks_for :: proc(p: ^Ind2_Probe) -> Retained_Hooks {
	_ = p
	return Retained_Hooks{
		live = Hooks{init = ind2_p_init, draw = ind2_p_draw, close = ind2_p_close},
		disposition = ind2_p_disposition,
		reconcile = ind2_p_reconcile,
		release = ind2_p_release,
	}
}

ind2_loop_script :: proc(w: ^Window, f: ^Fake) {
	p := (^Ind2_Probe)(w.user)
	for p.draws < p.loop_draws {
		request_display(w)
		window_frame_cycle(w)
	}
	request_close(w)
}

ind2_setup :: proc(fk: ^Fake, p: ^Ind2_Probe) -> (Config, Retained_Hooks) {
	fake_init(fk)
	fk.loop_script = ind2_loop_script
	cfg := Config{title = "ind2", width = 100, height = 100, backend = &fk.b}
	hooks := ind2_hooks_for(p)
	return cfg, hooks
}

// Sleeper for the diagnostic-truncation test: on the first sleep it records
// an error completion carrying a 300-byte diagnostic directly through
// gpu_record, exactly as a Metal handler with a long NSError text would.
ind2_long_diag_sleeper :: proc(owner: ^Retained_Owner, ns: i64) {
	p := (^Ind_Probe)(owner.user)
	p.ind_sleeps += 1
	p.ind_elapsed += ns
	if p.ind_sleeps == 1 {
		buf: [300]u8
		for i in 0 ..< len(buf) {
			buf[i] = 'x'
		}
		gpu_record(&p.win.gpu, false, string(buf[:]))
	}
}

// Allocator that refuses the owner allocation by returning (nil, .None) --
// no error, just no memory. The driver must still report Allocation.
Ind2_Nil_Alloc :: struct {
	backing: mem.Allocator,
}

ind2_nil_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old_memory: rawptr, old_size: int, loc: rt.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	a := (^Ind2_Nil_Alloc)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == size_of(Retained_Owner) {
		return nil, .None
	}
	return a.backing.procedure(a.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
retained_independent2_completed_leads_finished_replay :: proc(t: ^testing.T) {
	// Replay-style rows for two outstanding commits. gpu_record increments
	// `completed`/`failed` before the release-RMW on `finished`, so a
	// snapshot taken mid-publication can legitimately see
	// completed == submitted while finished < submitted. The gate must use
	// remaining == submitted - finished only: that transient is neither an
	// impossible-count quarantine nor a release, and the final-totals
	// agreement is judged only once finished == submitted.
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
	testing.expect_value(t, rep.result.gpu.completed, u32(0))
	testing.expect_value(t, p.recons, 0)
	testing.expect_value(t, p.releases, 0)
	if rep.status != .Pending {
		return
	}
	owner := rep.owner
	// Row 1: both handlers recorded ok, neither released `finished` yet.
	sync.atomic_store(&g_ret_owner.w.gpu.completed, u32(2))
	rep = retirement_progress(owner)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect_value(t, rep.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, rep.result.gpu.finished, u32(0))
	testing.expect_value(t, rep.result.gpu.completed, u32(2))
	testing.expect_value(t, p.recons, 1) // partial-work reconcile, consent ignored
	testing.expect_value(t, p.releases, 0)
	// Row 2: one handler releases `finished`; completed still leads by one.
	sync.atomic_store(&g_ret_owner.w.gpu.finished, u32(1))
	rep = retirement_progress(owner)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect_value(t, rep.result.gpu.finished, u32(1))
	testing.expect_value(t, rep.result.gpu.completed, u32(2))
	testing.expect_value(t, p.recons, 2)
	testing.expect_value(t, p.releases, 0)
	// Row 3: the last release lands; totals agree and the owner discharges.
	sync.atomic_store(&g_ret_owner.w.gpu.finished, u32(2))
	done := retirement_progress(owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect_value(t, done.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, done.result.gpu.finished, u32(2))
	testing.expect_value(t, done.result.gpu.completed, u32(2))
	testing.expect_value(t, done.result.gpu.failed, u32(0))
	testing.expect_value(t, p.recons, 3)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, fk.counts[.Release], 5)
}

@(test)
retained_independent2_completion_during_reconcile_not_same_turn :: proc(t: ^testing.T) {
	// The completion lands inside the reconcile callout, after the turn's
	// sample was taken at positive debt. That sample governs this turn:
	// consent is answered true but must be ignored (no release), the
	// Pending report already snapshots the published completion, and only
	// the next turn -- a fresh zero-debt sample -- discharges.
	fk: Fake
	p: Ind2_Probe
	p.loop_draws = 1
	p.complete_in_recon = true
	cfg, hooks := ind2_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, rep.timed_out)
	testing.expect_value(t, p.disps, 1)
	testing.expect_value(t, p.recons, 0) // initial turn: no host action at positive debt
	testing.expect_value(t, p.releases, 0)
	if rep.status != .Pending {
		return
	}
	rep = retirement_progress(rep.owner)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, p.completed_in_recon)
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 0)
	testing.expect_value(t, fk.counts[.Release], 0)
	// The report snapshots live counters, so it already shows the
	// completion that landed during reconcile.
	testing.expect_value(t, rep.result.gpu.finished, u32(1))
	testing.expect_value(t, rep.result.gpu.completed, u32(1))
	testing.expect_value(t, rep.result.failure, Failure.Drain_Timeout)
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect(t, done.timed_out)
	testing.expect_value(t, done.result.failure, Failure.Drain_Timeout)
	testing.expect_value(t, done.result.gpu.finished, u32(1))
	testing.expect_value(t, p.recons, 2)
	testing.expect_value(t, p.releases, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, fk.counts[.Release], 5)
}

@(test)
retained_independent2_long_gpu_diagnostic_truncated_at_capacity :: proc(t: ^testing.T) {
	// A 300-byte published diagnostic is truncated at both bounded stores:
	// gpu_record keeps the first DIAG_CAPACITY (256) bytes in err_text, and
	// the latched Result diag is exactly those 256 bytes -- no overflow, no
	// embedded terminator, diag_len == 256.
	fk: Fake
	p: Ind_Probe
	p.loop_draws = 1
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := ret_run_retained(cfg, hooks, &p, 10_000_000, ind_clock, ind2_long_diag_sleeper)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.failure, Failure.Gpu)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, rep.result.diag_len, DIAG_CAPACITY)
	testing.expect_value(t, p.ind_sleeps, 1)
	testing.expect_value(t, p.ind_elapsed, i64(1_000_000))
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.releases, 1)
	res := rep.result
	got := result_diag(&res)
	testing.expect_value(t, len(got), DIAG_CAPACITY)
	all_x := true
	for i in 0 ..< len(got) {
		if got[i] != 'x' {
			all_x = false
		}
	}
	testing.expect(t, all_x)
}

@(test)
retained_independent2_nil_owner_allocation_without_error :: proc(t: ^testing.T) {
	// Allocation failure is not only an allocator error code: a proc that
	// returns (nil, .None) for the owner-sized allocation must still yield
	// Done/Allocation before preflight, consume exactly one generation,
	// leave no owner, and release the process guard for the next attempt.
	fk: Fake
	p: Ind_Probe
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	reserve(&fk.ledger, 1024) // ledger appends must not go through the swapped allocator
	saved := context.allocator
	ia := Ind2_Nil_Alloc{backing = saved}
	gen_before := g_ret_next
	context.allocator = mem.Allocator{procedure = ind2_nil_alloc_proc, data = &ia}
	rep := run_retained(cfg, hooks, &p, 0)
	context.allocator = saved
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.failure, Failure.Allocation)
	testing.expect_value(t, rep.owner, Retirement(0))
	testing.expect(t, !rep.timed_out)
	ind_diag(t, rep.result, "retirement owner allocation failed")
	testing.expect_value(t, g_ret_next, gen_before + 1)
	testing.expect(t, g_ret_owner == nil)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	testing.expect_value(t, p.inits + p.closes + p.draws + p.disps + p.recons + p.releases, 0)
	// The guard was released: a normal attempt succeeds immediately after.
	next := run_retained(cfg, hooks, &p, 0)
	testing.expect_value(t, next.status, Retirement_Status.Done)
	testing.expect(t, result_ok(next.result))
}

@(test)
retained_independent2_progress_never_expires_with_injected_clock :: proc(t: ^testing.T) {
	// Progress turns supply expired=false unconditionally: even with the
	// injected monotonic clock run far past the (tiny) budget during the
	// Pending gap, a zero-debt deferral discharges untimed -- no new wait
	// budget, no retroactive timeout, and no sleeps on progress turns.
	fk: Fake
	p: Ind_Probe
	p.defer_recons = 1 // zero debt, held Pending by one host deferral
	cfg, hooks := ind_setup(&fk, &p)
	defer fake_destroy(&fk)
	rep := ret_run_retained(cfg, hooks, &p, 1_000_000, ind_clock, ind_sleeper)
	testing.expect_value(t, rep.status, Retirement_Status.Pending)
	testing.expect(t, !rep.timed_out)
	testing.expect_value(t, p.recons, 1)
	testing.expect_value(t, p.ind_sleeps, 0)
	if rep.status != .Pending {
		return
	}
	p.ind_elapsed = 4_000_000_000_000 // ~66 minutes past a 1ms budget
	done := retirement_progress(rep.owner)
	testing.expect_value(t, done.status, Retirement_Status.Done)
	testing.expect(t, !done.timed_out)
	testing.expect(t, result_ok(done.result))
	testing.expect_value(t, p.ind_sleeps, 0)
	testing.expect_value(t, p.recons, 2)
	testing.expect_value(t, p.releases, 1)
	testing.expect(t, g_ret_owner == nil)
}
