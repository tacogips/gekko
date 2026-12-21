/-
  Host contract of detached status graphs (impl-plans/gekko-detached-status/design.md).

  A slot carries one host fixed for its lifetime. Only a registered attach requests a system
  registration. This file models the DECISIONS: which host a transition selects, what it
  preserves and what a retirement invalidates. It says nothing about AppKit; the native probes
  establish behavior and ownership. tests/unattended_status_item/check.py ties it to the shipped
  Odin by replaying the Quint traces through the real facade.

  `life` is the slot lifetime (the authority of a handle); `serial` is the monotonic high-water
  mark of attaches; `regs` counts registration requests since process start.
-/
namespace Gekko.DetachedStatus

inductive Host | none | registered | detached
  deriving DecidableEq, Repr

structure St where
  live : Bool
  host : Host
  life : Nat
  rev : Nat
  serial : Nat
  qlen : Nat
  ovf : Bool
  regs : Nat
  deriving DecidableEq, Repr

def attach (h : Host) (s : St) : St :=
  { live := true, host := h, life := s.serial + 1, rev := s.serial + 1, serial := s.serial + 1,
    qlen := 0, ovf := false, regs := if h = Host.registered then s.regs + 1 else s.regs }

/-- A failed preparation or commit (`ok = false`) changes nothing at all. -/
def update (ok : Bool) (s : St) : St :=
  if ok then { s with rev := s.serial + 1, serial := s.serial + 1, qlen := 0, ovf := false } else s

def detach (s : St) : St :=
  { s with live := false, host := Host.none, qlen := 0, ovf := false }

/-- A handle carries the lifetime it was issued with. -/
def valid (s : St) (l : Nat) : Bool := s.live && decide (s.life = l)

theorem attach_detached_requests_nothing (s : St) : (attach Host.detached s).regs = s.regs := by
  simp [attach]

theorem attach_registered_requests_one (s : St) : (attach Host.registered s).regs = s.regs + 1 := by
  simp [attach]

theorem attach_host (h : Host) (s : St) : (attach h s).host = h := by
  simp [attach]

theorem update_preserves_host (ok : Bool) (s : St) : (update ok s).host = s.host := by
  cases ok <;> simp [update]

theorem update_preserves_regs (ok : Bool) (s : St) : (update ok s).regs = s.regs := by
  cases ok <;> simp [update]

theorem update_preserves_life (ok : Bool) (s : St) : (update ok s).life = s.life := by
  cases ok <;> simp [update]

theorem update_abort_preserves_committed_state (s : St) : update false s = s := by
  simp [update]

theorem update_commit_advances_revision (s : St) :
    (update true s).rev = s.serial + 1 ∧ (update true s).serial = s.serial + 1 := by
  simp [update]

theorem update_commit_clears_queue (s : St) :
    (update true s).qlen = 0 ∧ (update true s).ovf = false := by
  simp [update]

theorem detach_invalidates_authority (s : St) (l : Nat) : valid (detach s) l = false := by
  simp [valid, detach]

theorem detach_keeps_serial (s : St) : (detach s).serial = s.serial := by
  simp [detach]

theorem detach_requests_nothing (s : St) : (detach s).regs = s.regs := by
  simp [detach]

theorem reuse_cannot_revive (h : Host) (s : St) (l : Nat) (hv : valid s l = true)
    (hb : s.life ≤ s.serial) : valid (attach h (detach s)) l = false := by
  have h1 : s.life = l := by
    simp [valid] at hv
    exact hv.2
  have h2 : valid (attach h (detach s)) l = decide (s.serial + 1 = l) := rfl
  rw [h2]
  apply decide_eq_false
  omega

theorem attach_advances_serial (h : Host) (s : St) : s.serial < (attach h s).serial := by
  simp [attach]

/-- Detached-only operation sequences never request a registration. -/
inductive Step | attachD | update (ok : Bool) | detach

def stepD : St → Step → St
  | s, .attachD => attach Host.detached s
  | s, .update ok => update ok s
  | s, .detach => detach s

theorem stepD_regs (s : St) (x : Step) : (stepD s x).regs = s.regs := by
  cases x with
  | attachD => simp [stepD, attach]
  | update ok => cases ok <;> simp [stepD, update]
  | detach => simp [stepD, detach]

theorem detached_run_never_registers (l : List Step) (s : St) : (l.foldl stepD s).regs = s.regs := by
  induction l generalizing s with
  | nil => rfl
  | cons x xs ih => rw [List.foldl_cons, ih, stepD_regs]

end Gekko.DetachedStatus
