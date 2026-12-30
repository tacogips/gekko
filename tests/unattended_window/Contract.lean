/-
  Contract of the unattended window mode (window/unattended.odin, impl-plans/gekko-background/design.md).
  Independent definitions on Booleans and naturals of the decisions window/unattended.odin makes:
  the loop-turn decision, the stall priority, the singleton decision, the release barrier and the
  one-session machine of `model_step`. Pure: no IO, nothing beyond the Lean core.

  Scope. The theorems are universal statements about THESE definitions. They are connected to
  production by the pairwise comparison of Quint and the Odin replay on every row of every
  checked trace (tests/unattended_window/check.py). They say nothing about AppKit, focus or GPU
  behavior; the native consumer observes those.

  Turn codes: 0 exit, 1 stall, 2 draw, 3 drop, 4 idle. Singleton codes: 0 create, 1 reuse,
  2 reject config, 3 reject nested. Machine phase codes: 0 live, 1 stopping, 2 draining, 3 closed.
-/
namespace Gekko.Unattended
set_option maxRecDepth 8192
set_option maxHeartbeats 1600000

/-! ## Turn decision -/

def act (live stopped pending dirty guarded inDraw nested waiting stalled : Bool) : Nat :=
  if stopped = true ∨ live = false then 0
  else if stalled = true then 1
  else if pending = true ∧ dirty = false then 3
  else if pending = true ∧ dirty = true ∧ guarded = false ∧ inDraw = false ∧ nested = false ∧ waiting = false then 2
  else 4

/-- Drawing needs every precondition at once. -/
theorem draw_sound (live stopped pending dirty guarded inDraw nested waiting stalled : Bool)
    (h : act live stopped pending dirty guarded inDraw nested waiting stalled = 2) :
    live = true ∧ stopped = false ∧ stalled = false ∧ pending = true ∧ dirty = true ∧
    guarded = false ∧ inDraw = false ∧ nested = false ∧ waiting = false := by
  revert h
  cases live <;> cases stopped <;> cases pending <;> cases dirty <;> cases guarded <;>
    cases inDraw <;> cases nested <;> cases waiting <;> cases stalled <;> first | decide | simp [act]

/-- Deferral waits for an explicit request: no draw while waiting. -/
theorem waiting_never_draws (live stopped pending dirty guarded inDraw nested stalled : Bool) :
    act live stopped pending dirty guarded inDraw nested true stalled ≠ 2 := by
  cases live <;> cases stopped <;> cases pending <;> cases dirty <;> cases guarded <;>
    cases inDraw <;> cases nested <;> cases stalled <;> first | decide | simp [act]

/-- Nested, in-draw and startup-guarded turns never draw. -/
theorem reentry_never_draws (live stopped pending dirty waiting stalled : Bool) :
    act live stopped pending dirty true false false waiting stalled ≠ 2 ∧
    act live stopped pending dirty false true false waiting stalled ≠ 2 ∧
    act live stopped pending dirty false false true waiting stalled ≠ 2 := by
  cases live <;> cases stopped <;> cases pending <;> cases dirty <;> cases waiting <;>
    cases stalled <;> first | decide | simp [act]

/-- A stopped or not-live session only exits. -/
theorem stopped_exits (live pending dirty guarded inDraw nested waiting stalled : Bool) :
    act live true pending dirty guarded inDraw nested waiting stalled = 0 := by
  simp [act]

/-- The no-progress deadline wins over a drawable request: repeated requests cannot reset it. -/
theorem stall_beats_draw (pending dirty guarded inDraw nested waiting : Bool) :
    act true false pending dirty guarded inDraw nested waiting true = 1 := by
  simp [act]

/-- A request with no dirty work is consumed, never drawn. -/
theorem clean_request_dropped (guarded inDraw nested waiting : Bool) :
    act true false true false guarded inDraw nested waiting false = 3 := by
  simp [act]

/-! ## Application singleton -/

def single (exists_ accessory active running key visible : Bool) : Nat :=
  if exists_ = false then 0
  else if running = true then 3
  else if accessory = false ∨ active = true ∨ key = true ∨ visible = true then 2
  else 1

theorem single_reuse_is_inert (exists_ accessory active running key visible : Bool)
    (h : single exists_ accessory active running key visible = 1) :
    exists_ = true ∧ accessory = true ∧ active = false ∧ running = false ∧ key = false ∧ visible = false := by
  revert h
  cases exists_ <;> cases accessory <;> cases active <;> cases running <;> cases key <;>
    cases visible <;> first | decide | simp [single]

theorem single_fresh_creates (accessory active running key visible : Bool) :
    single false accessory active running key visible = 0 := by
  simp [single]

theorem single_running_is_nested (accessory active key visible : Bool) :
    single true accessory active true key visible = 3 := by
  simp [single]

def inertPolicy (policy : Int) : Bool := decide (policy = 1 ∨ policy = 2)

def created (setOk exists_ : Bool) (policy : Int) (active running key visible : Bool) : Bool :=
  setOk && exists_ && inertPolicy policy && !active && !running && !key && !visible

theorem created_requires_success_and_inertia (setOk exists_ : Bool) (policy : Int)
    (active running key visible : Bool) :
    created setOk exists_ policy active running key visible = true ↔
      setOk = true ∧ exists_ = true ∧ (policy = 1 ∨ policy = 2) ∧
      active = false ∧ running = false ∧ key = false ∧ visible = false := by
  simp [created, inertPolicy, Bool.and_eq_true, and_assoc]

/-! ## Release barrier -/

def allowed (draining active outstanding : Bool) : Bool :=
  draining && !active && !outstanding

theorem debt_blocks_release (draining active : Bool) : allowed draining active true = false := by
  simp [allowed]

theorem active_blocks_release (draining outstanding : Bool) : allowed draining true outstanding = false := by
  simp [allowed]

theorem release_needs_draining (active outstanding : Bool) : allowed false active outstanding = false := by
  simp [allowed]

/-! ## One session -/

structure M where
  ph : Nat
  out : Nat
  com : Nat
  cls : Nat
  dirty : Nat
  pend : Nat
  wait : Nat

def M0 : M := { ph := 0, out := 0, com := 0, cls := 0, dirty := 0, pend := 0, wait := 0 }

def request (m : M) : M :=
  if m.ph = 0 then { m with wait := 0, dirty := 1, pend := 1 } else m

def complete (m : M) : M :=
  if 0 < m.out then { m with out := m.out - 1 } else m

def close (m : M) : M :=
  if m.ph = 0 then { m with ph := 1 } else m

def unwind (m : M) : M :=
  if m.ph = 1 then { m with ph := 2 } else m

def cleanup (m : M) : M :=
  if m.ph = 2 ∧ m.out = 0 then { m with ph := 3, cls := m.cls + 1 } else m

/-- One loop turn; `o` is the outcome of an eligible draw: 0 commit, 1 defer, 2 skip, 3 stop in draw. -/
def turn (m : M) (o : Nat) : M :=
  if m.ph = 0 ∧ m.pend = 1 ∧ m.dirty = 1 ∧ m.wait = 0 then
    (if o = 0 then { m with pend := 0, dirty := 0, com := m.com + 1, out := m.out + 1 }
     else if o = 1 then { m with pend := 0, dirty := 1, wait := 1 }
     else if o = 2 then { m with pend := 1, dirty := 1 }
     else { m with pend := 0, dirty := 0, ph := 1 })
  else if m.ph = 0 ∧ m.pend = 1 ∧ m.dirty = 0 then { m with pend := 0 }
  else m

def stall (m : M) : M :=
  if m.ph = 0 then { m with ph := 1 } else m

def inv (m : M) : Prop :=
  (m.cls = 0 ∨ (m.cls = 1 ∧ m.ph = 3)) ∧ (m.ph = 3 → m.out = 0) ∧ (m.cls = 1 → m.ph = 3) ∧ m.ph ≤ 3

theorem inv_init : inv M0 := by
  simp [inv, M0]

theorem inv_request (m : M) (h : inv m) : inv (request m) := by
  unfold inv at *
  unfold request
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_complete (m : M) (h : inv m) : inv (complete m) := by
  unfold inv at *
  unfold complete
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_close (m : M) (h : inv m) : inv (close m) := by
  unfold inv at *
  unfold close
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_unwind (m : M) (h : inv m) : inv (unwind m) := by
  unfold inv at *
  unfold unwind
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_cleanup (m : M) (h : inv m) : inv (cleanup m) := by
  unfold inv at *
  unfold cleanup
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_stall (m : M) (h : inv m) : inv (stall m) := by
  unfold inv at *
  unfold stall
  repeat' split
  all_goals (simp_all; try omega)

theorem inv_turn (m : M) (o : Nat) (h : inv m) : inv (turn m o) := by
  unfold inv at *
  unfold turn
  repeat' split
  all_goals (simp_all; try omega)

/-- The stop gate is absorbing: once stopped, request, turn and stall change nothing. -/
theorem stop_absorbing (m : M) (o : Nat) (h : m.ph ≠ 0) :
    request m = m ∧ turn m o = m ∧ stall m = m ∧ close m = m := by
  simp [request, turn, stall, close, h]

/-- A stalled session fails and stops; it is never closed by the stall itself. -/
theorem stall_stops_without_close (m : M) (h : m.ph = 0) :
    (stall m).ph = 1 ∧ (stall m).cls = m.cls := by
  simp [stall, h]

/-- Release with outstanding debt is refused; the session closes only at zero debt. -/
theorem debt_refuses_cleanup (m : M) (h : 0 < m.out) : cleanup m = m := by
  have hne : m.out ≠ 0 := by omega
  simp [cleanup, hne]

/-- Cleanup closes exactly once. -/
theorem cleanup_once (m : M) (h : m.ph = 2) (h0 : m.out = 0) :
    (cleanup m).cls = m.cls + 1 ∧ (cleanup m).ph = 3 ∧ cleanup (cleanup m) = cleanup m := by
  simp [cleanup, h, h0]

/-- A stop inside the draw abandons the candidate: no commit and no new debt. -/
theorem stop_in_draw_abandons (m : M) (h1 : m.ph = 0) (h2 : m.pend = 1) (h3 : m.dirty = 1) (h4 : m.wait = 0) :
    (turn m 3).com = m.com ∧ (turn m 3).out = m.out ∧ (turn m 3).ph = 1 := by
  simp [turn, h1, h2, h3, h4]

/-- A commit adds one commit and one debt, never more. -/
theorem commit_counts_once (m : M) (h1 : m.ph = 0) (h2 : m.pend = 1) (h3 : m.dirty = 1) (h4 : m.wait = 0) :
    (turn m 0).com = m.com + 1 ∧ (turn m 0).out = m.out + 1 := by
  simp [turn, h1, h2, h3, h4]

/-- A deferred frame waits: the next turn is a no-op until an explicit request. -/
theorem deferral_waits (m : M) (h1 : m.ph = 0) (h2 : m.pend = 1) (h3 : m.dirty = 1) (h4 : m.wait = 0) :
    turn (turn m 1) 0 = turn m 1 ∧ (request (turn m 1)).wait = 0 := by
  simp [turn, request, h1, h2, h3, h4]

/-! ## Service opportunity (Hooks.unattended_service) -/

/-- Delivery eligibility: hook, mode, init, loop, live, and none of stop, failure, expiry, startup
guard, draw, nested depth, active service, GPU error. Pending work, dirty state, GPU debt and a
deferral wait are deliberately not inputs. -/
def svc (hook enabled initOk loop live stopped failed expired guarded inDraw nested active gpuErr : Bool) : Bool :=
  hook && enabled && initOk && loop && live && !stopped && !failed && !expired && !guarded && !inDraw &&
    !nested && !active && !gpuErr

/-- Delivery needs every precondition and every exclusion absent, so each exclusion alone gives
zero calls. -/
theorem service_iff (hook enabled initOk loop live stopped failed expired guarded inDraw nested active gpuErr : Bool) :
    svc hook enabled initOk loop live stopped failed expired guarded inDraw nested active gpuErr = true ↔
    (hook = true ∧ enabled = true ∧ initOk = true ∧ loop = true ∧ live = true ∧ stopped = false ∧
      failed = false ∧ expired = false ∧ guarded = false ∧ inDraw = false ∧ nested = false ∧
      active = false ∧ gpuErr = false) := by
  simp [svc, and_assoc]

/-- The ready state delivers at depth zero whatever the request, dirty, debt or deferral state. -/
theorem service_ready_delivers :
    svc true true true true true false false false false false false false false = true := by
  decide

/-- Recursive delivery is impossible: an active service excludes another. -/
theorem service_no_recursion (hook enabled initOk loop live stopped failed expired guarded inDraw nested gpuErr : Bool) :
    svc hook enabled initOk loop live stopped failed expired guarded inDraw nested true gpuErr = false := by
  simp [svc]

/-- An expired stall budget, a stop or a GPU error all suppress delivery. -/
theorem service_suppressed (hook enabled initOk loop live failed guarded inDraw nested active : Bool) :
    (∀ g, svc hook enabled initOk loop live true failed false guarded inDraw nested active g = false) ∧
    (∀ g, svc hook enabled initOk loop live false failed true guarded inDraw nested active g = false) ∧
    svc hook enabled initOk loop live false failed false guarded inDraw nested active true = false := by
  refine ⟨?_, ?_, ?_⟩ <;> simp [svc]

/-- One service opportunity of the session machine. `r` is the client's display request and `c` its
close request, applied in that order; a stopped session is not delivered and changes nothing. -/
def reqIf (m : M) (r : Bool) : M := if r = true then request m else m

def closeIf (m : M) (c : Bool) : M := if c = true then close m else m

def service (m : M) (r c : Bool) : M :=
  if m.ph = 0 then closeIf (reqIf m r) c else m

theorem inv_reqIf (m : M) (r : Bool) (h : inv m) : inv (reqIf m r) := by
  unfold reqIf
  split
  · exact inv_request m h
  · exact h

theorem inv_closeIf (m : M) (c : Bool) (h : inv m) : inv (closeIf m c) := by
  unfold closeIf
  split
  · exact inv_close m h
  · exact h

theorem inv_service (m : M) (r c : Bool) (h : inv m) : inv (service m r c) := by
  unfold service
  split
  · exact inv_closeIf _ c (inv_reqIf m r h)
  · exact h

/-- An idle poll changes nothing, including pending work, deferral and debt. -/
theorem service_poll_is_noop (m : M) : service m false false = m := by
  simp [service, reqIf, closeIf]

/-- A stopped session is never changed by a service opportunity. -/
theorem service_stopped_noop (m : M) (r c : Bool) (h : m.ph ≠ 0) : service m r c = m := by
  simp [service, h]

/-- Service never commits or adds debt: only a draw does. -/
theorem service_no_progress (m : M) (r c : Bool) :
    (service m r c).com = m.com ∧ (service m r c).out = m.out := by
  cases r <;> cases c <;> by_cases h : m.ph = 0 <;>
    simp [service, reqIf, closeIf, request, close, h]

/-- A request from service wakes a deferred frame: it clears the wait and queues the draw. -/
theorem service_request_wakes (m : M) (h : m.ph = 0) :
    (service m true false).wait = 0 ∧ (service m true false).pend = 1 ∧ (service m true false).dirty = 1 := by
  simp [service, reqIf, closeIf, request, h]

/-- Close in the same call wins: after it, the pending frame is not drawn. -/
theorem service_close_blocks_draw (m : M) (r : Bool) (o : Nat) (h : m.ph = 0) :
    turn (service m r true) o = service m r true := by
  cases r <;> simp [service, reqIf, closeIf, request, close, turn, h]

end Gekko.Unattended
