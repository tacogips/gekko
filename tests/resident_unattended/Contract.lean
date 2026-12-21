/-
  Contract of the unattended resident scope (window/resident_unattended.odin,
  impl-plans/gekko-quiet-resident/design.md).

  Independent definitions on naturals and Booleans of the decisions the scope makes:
  `rdu_decide` (the failure latch), `rdu_scope_expired`, and the retirement / quarantine /
  Ended gates of `res_step` that the unattended scope relies on. Pure: nothing beyond Lean core.

  Scope. The theorems are universal statements about THESE definitions. They are tied to the
  shipped Odin by tests/resident_unattended/check.py: the Quint ITF rows are replayed through the
  production driver, and a separate check evaluates `rdu_decide` and `rdu_scope_expired` on the
  same stimuli. They say nothing about AppKit, focus or GPU behavior; the native consumer observes
  those.

  Failure codes: 0 none, 1 Stalled, 2 Bad_Config, 3 Drain_Timeout, any other nonzero is a
  failure the attempt itself recorded first.
-/
namespace Gekko.ResidentUnattended
set_option maxRecDepth 8192
set_option maxHeartbeats 1600000

inductive Cls | idle | live | draining | ended
  deriving DecidableEq, Repr

inductive Op | exhaust | violate | stall | closeGate | quarantine | final
  deriving DecidableEq, Repr

structure Latch where
  fail : Nat
  quit : Bool
  deriving DecidableEq, Repr

structure Fx where
  ret : Bool
  stop : Bool
  accept : Bool
  deriving DecidableEq, Repr

def first (a b : Nat) : Nat := if a = 0 then b else a

def isIdle : Cls → Bool
  | .idle => true
  | _ => false

def isLive : Cls → Bool
  | .live => true
  | _ => false

def noFx : Fx := { ret := false, stop := false, accept := false }

/-- `rdu_decide`: latch, effects and the failure to apply (or the Result failure for `final`). -/
def step (l : Latch) (op : Op) (c : Cls) (flag : Bool) (wf : Nat) : Latch × Fx × Nat :=
  match op with
  | .exhaust =>
    let n : Latch := { fail := first l.fail 1, quit := true }
    (n, { ret := isIdle c, stop := isLive c, accept := false }, n.fail)
  | .violate =>
    let n : Latch := { fail := first l.fail 2, quit := true }
    (n, { ret := isIdle c, stop := isLive c, accept := false }, n.fail)
  | .stall => (l, { ret := false, stop := isLive c, accept := false }, 1)
  | .closeGate =>
    if isLive c && !l.quit && decide (l.fail = 0) then
      (l, { ret := false, stop := flag, accept := !flag }, 1)
    else
      (l, noFx, 1)
  | .quarantine =>
    let n : Latch := { fail := first l.fail 3, quit := true }
    (n, noFx, n.fail)
  | .final => (l, noFx, if wf = 0 then l.fail else wf)

/-- `rdu_scope_expired` with the shipped bounds. -/
def expired (ns turns : Nat) : Bool := decide (30000000000 ≤ ns) || decide (100000 ≤ turns)

/-! ## The latch -/

/-- Exhaustion is never a clean quit. -/
theorem exhaust_never_clean (l : Latch) (c : Cls) (f : Bool) (wf : Nat) :
    (step l .exhaust c f wf).1.fail ≠ 0 := by
  cases c <;> by_cases h : l.fail = 0 <;> simp [step, first, h]

theorem violate_never_clean (l : Latch) (c : Cls) (f : Bool) (wf : Nat) :
    (step l .violate c f wf).1.fail ≠ 0 := by
  cases c <;> by_cases h : l.fail = 0 <;> simp [step, first, h]

theorem quarantine_never_clean (l : Latch) (c : Cls) (f : Bool) (wf : Nat) :
    (step l .quarantine c f wf).1.fail ≠ 0 := by
  cases c <;> by_cases h : l.fail = 0 <;> simp [step, first, h]

/-- An earlier failure is never overwritten, by any operation. -/
theorem first_failure_kept (l : Latch) (op : Op) (c : Cls) (f : Bool) (wf : Nat) (h : l.fail ≠ 0) :
    (step l op c f wf).1.fail = l.fail := by
  cases op <;> cases c <;> simp_all [step, first]

theorem exhaust_sets_stalled (l : Latch) (c : Cls) (f : Bool) (wf : Nat) (h : l.fail = 0) :
    (step l .exhaust c f wf).1.fail = 1 := by
  cases c <;> simp [step, first, h]

/-- Once quit is latched it stays latched. -/
theorem quit_absorbing (l : Latch) (op : Op) (c : Cls) (f : Bool) (wf : Nat) (h : l.quit = true) :
    (step l op c f wf).1.quit = true := by
  cases op <;> cases c <;> simp_all [step]

theorem latch_ops_quit (l : Latch) (c : Cls) (f : Bool) (wf : Nat) :
    (step l .exhaust c f wf).1.quit = true ∧ (step l .violate c f wf).1.quit = true ∧
      (step l .quarantine c f wf).1.quit = true := by
  cases c <;> simp [step]

/-! ## Effects by class -/

/-- From Idle: a failed Result, nothing to stop. -/
theorem idle_returns_failed (l : Latch) (f : Bool) (wf : Nat) :
    (step l .exhaust .idle f wf).2.1.ret = true ∧ (step l .exhaust .idle f wf).2.1.stop = false := by
  simp [step, isIdle, isLive]

/-- From Live: stop with the latched failure (Stalled unless an earlier failure exists). -/
theorem live_stops_with_failure (l : Latch) (f : Bool) (wf : Nat) :
    (step l .exhaust .live f wf).2.1.stop = true ∧ (step l .exhaust .live f wf).2.1.ret = false ∧
      (step l .exhaust .live f wf).2.2 = first l.fail 1 := by
  simp [step, isIdle, isLive]

/-- In Draining and Ended nothing new is admitted or stopped: only the latch moves. -/
theorem draining_ended_keep_quit (l : Latch) (f : Bool) (wf : Nat) :
    (step l .exhaust .draining f wf).2.1 = noFx ∧ (step l .exhaust .ended f wf).2.1 = noFx := by
  simp [step, isIdle, isLive, noFx]

/-! ## The close gate -/

theorem close_accept_sound (l : Latch) (c : Cls) (f : Bool) (wf : Nat)
    (h : (step l .closeGate c f wf).2.1.accept = true) :
    isLive c = true ∧ l.quit = false ∧ l.fail = 0 ∧ f = false := by
  cases c <;> cases hq : l.quit <;> cases f <;> by_cases hf : l.fail = 0 <;>
    simp_all [step, isLive, noFx]

/-- A clean Close after the progress budget expired never outranks the stall. -/
theorem close_stall_dominates (l : Latch) (wf : Nat) (hq : l.quit = false) (hf : l.fail = 0) :
    (step l .closeGate .live true wf).2.1.stop = true ∧
      (step l .closeGate .live true wf).2.1.accept = false ∧
      (step l .closeGate .live true wf).2.2 = 1 := by
  simp [step, isLive, hq, hf]

theorem close_latched_refused (l : Latch) (c : Cls) (f : Bool) (wf : Nat) (h : l.quit = true) :
    (step l .closeGate c f wf).2.1 = noFx := by
  cases c <;> cases f <;> simp [step, isLive, noFx, h]

/-! ## The Result -/

theorem final_prefers_attempt (l : Latch) (c : Cls) (f : Bool) (wf : Nat) (h : wf ≠ 0) :
    (step l .final c f wf).2.2 = wf := by
  simp [step, h]

theorem final_uses_latch (l : Latch) (c : Cls) (f : Bool) :
    (step l .final c f 0).2.2 = l.fail := by
  simp [step]

/-- A latched scope never returns a clean Result. -/
theorem final_never_clean_when_latched (l : Latch) (c : Cls) (f : Bool) (wf : Nat) (h : l.fail ≠ 0) :
    (step l .final c f wf).2.2 ≠ 0 := by
  by_cases hw : wf = 0 <;> simp [step, hw, h]

/-! ## Scope bounds -/

theorem expired_at_ns_limit (turns : Nat) : expired 30000000000 turns = true := by
  simp [expired]

theorem expired_at_turn_limit (ns : Nat) : expired ns 100000 = true := by
  simp [expired]

theorem not_expired_below (ns turns : Nat) (h1 : ns < 30000000000) (h2 : turns < 100000) :
    expired ns turns = false := by
  unfold expired
  simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not]
  omega

/-! ## Retirement, quarantine and the Ended (the `res_step` gates) -/

structure R where
  ph : Nat       -- 4 Draining, 6 Ended
  depth : Nat
  det : Bool
  timed : Bool
  out : Nat
  deriving DecidableEq, Repr

def canRetire (s : R) : Bool := decide (s.depth = 0) && decide (s.ph = 4) && s.det && decide (s.out = 0)
def canQuarantine (s : R) : Bool :=
  decide (s.depth = 0) && decide (s.ph = 4) && s.det && s.timed && decide (0 < s.out)

/-- Release needs a settled barrier. -/
theorem retire_needs_no_debt (s : R) (h : canRetire s = true) : s.out = 0 := by
  simp_all [canRetire]

/-- Quarantine needs a recorded timeout and real debt. -/
theorem quarantine_needs_timeout_and_debt (s : R) (h : canQuarantine s = true) :
    s.timed = true ∧ 0 < s.out := by
  simp_all [canQuarantine]

/-- Retirement and quarantine never both apply: a timeout never authorizes release. -/
theorem retire_quarantine_exclusive (s : R) : ¬ (canRetire s = true ∧ canQuarantine s = true) := by
  intro ⟨h1, h2⟩
  simp_all [canRetire, canQuarantine]

/-- With debt and no recorded timeout the drain waits: neither release nor quarantine. -/
theorem debt_without_timeout_waits (s : R) (h1 : 0 < s.out) (h2 : s.timed = false) :
    canRetire s = false ∧ canQuarantine s = false := by
  have h3 : s.out ≠ 0 := by omega
  simp [canRetire, canQuarantine, h2, h3]

/-- Exactly one Ended per admitted attempt: the delivery gate is consumed by the delivery. -/
def deliver (ph n : Nat) : Nat × Nat := if ph = 6 then (0, n + 1) else (ph, n)

theorem ended_once (ph n : Nat) : (deliver (deliver ph n).1 (deliver ph n).2).2 = (deliver ph n).2 := by
  by_cases h : ph = 6 <;> simp [deliver, h]

theorem ended_requires_ended_phase (ph n : Nat) (h : ph ≠ 6) : (deliver ph n).2 = n := by
  simp [deliver, h]

end Gekko.ResidentUnattended
