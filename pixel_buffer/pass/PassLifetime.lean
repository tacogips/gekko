/- Scalar projection of decisions/pass_capability. An end event is the adapter's
   obligation to call endEncoding. Native discharge is checked separately. -/
namespace Gekko.PixelBuffer.PassLifetime

inductive Phase where
  | idle | opening | body | painting | drawing | closing
  deriving DecidableEq

structure State where
  phase : Phase
  last : Nat
  active : Nat
  first : Nat
  owed : Bool

def limit : Nat := 18446744073709551615

def reserve (s : State) : State × Nat :=
  if s.phase ≠ .idle then (s, 3)
  else if s.last = limit then (s, 11)
  else (⟨.opening, s.last + 1, s.last + 1, 0, false⟩, 0)

def latch (first next : Nat) := if first = 0 then next else first
def normalize (raw : Nat) := if raw > 22 then 4 else raw

theorem normalized_status_bounded (raw : Nat) : normalize raw ≤ 22 := by
  unfold normalize
  split <;> omega

theorem normalized_status_preserved (raw : Nat) (valid : raw ≤ 22) :
    normalize raw = raw := by
  simp [normalize, Nat.not_lt.mpr valid]

theorem normalized_status_invalid (raw : Nat) (invalid : raw > 22) :
    normalize raw = 4 := by
  simp [normalize, invalid]

def opened (s : State) (created : Bool) (result : Nat) : State :=
  if s.phase ≠ .opening then s
  else if result ≠ 0 ∨ created = false then
    { s with phase := .closing, active := 0, owed := created, first := latch s.first (if result = 0 then 20 else result) }
  else { s with phase := .body, owed := created }

def leave (s : State) (cell renderer : Bool) (raw : Nat) : State :=
  if s.phase ≠ .body then s
  else
    let a := if cell then s.first else latch s.first 16
    let b := if renderer then a else latch a 1
    { s with phase := .closing, active := 0, first := latch b (normalize raw) }

def takeEnd (s : State) : State × Bool :=
  if s.phase = .closing ∧ s.owed = true then ({ s with owed := false }, true)
  else (s, false)

def finish (s : State) : State :=
  if s.phase ≠ .closing ∨ s.owed = true then s
  else { s with phase := .idle, active := 0 }

theorem fresh (s : State) (bound : s.last ≤ limit) (ok : (reserve s).2 = 0) :
    s.phase = .idle ∧ (reserve s).1.phase = .opening ∧
    s.last < (reserve s).1.active ∧ (reserve s).1.active = (reserve s).1.last ∧
    (reserve s).1.last ≤ limit := by
  unfold reserve at *
  split <;> simp_all
  split <;> simp_all <;> omega

theorem exhausted (s : State) (h : s.phase = .idle) (maxed : s.last = limit) :
    reserve s = (s, 11) := by simp [reserve, h, maxed]

theorem cannot_overlap (s : State) (h : s.phase ≠ .idle) :
    reserve s = (s, 3) := by simp [reserve, h]

theorem sticky (s : State) (c r : Bool) (raw : Nat) (bad : s.first ≠ 0) :
    (leave s c r raw).first = s.first := by
  cases c <;> cases r <;> unfold leave <;> split <;> simp [latch, bad]

theorem illegal_steps (s : State) (c r : Bool) (n : Nat)
    (a : s.phase ≠ .opening) (b : s.phase ≠ .body) (d : s.phase ≠ .closing) :
    opened s c n = s ∧ leave s c r n = s ∧ takeEnd s = (s, false) ∧ finish s = s := by
  simp [opened, leave, takeEnd, finish, a, b, d]

theorem cannot_bypass_end (s : State) (owed : s.owed = true) :
    finish s = s := by simp [finish, owed]

theorem no_double_end (s : State) :
    (takeEnd (takeEnd s).1).2 = false := by
  by_cases h : s.phase = .closing ∧ s.owed = true
  · simp [takeEnd, h]
  · simp [takeEnd, h]

/-- Covers missing encoders, late opening failures with an encoder, and
    arbitrary body results, including early returns and damaged identities. -/
theorem balanced (s : State) (h : s.phase = .opening) (made c r : Bool) (status raw : Nat) :
    let closing := leave (opened s made status) c r raw
    let event := takeEnd closing
    let done := finish event.1
    closing.phase = .closing ∧ closing.active = 0 ∧ event.2 = made ∧
    done.phase = .idle ∧ done.active = 0 ∧ done.last = s.last ∧
    done.first = closing.first ∧ done.owed = false := by
  cases made <;> by_cases ok : status = 0 <;>
    simp [opened, leave, takeEnd, finish, h, ok]

structure Probe where
  main : Bool
  cell : Bool
  serial : Bool
  intact : Bool
  owner : Bool
  snapshot : Bool

/-- Return the observed status and the resulting first error separately. -/
def admit (s : State) (p : Probe) : Nat × Nat :=
  if !p.main then (1, s.first)
  else if s.phase = .idle then (2, s.first)
  else if s.phase ≠ .body then (3, s.first)
  else if !p.cell then (1, s.first)
  else if !p.serial then (16, s.first)
  else if !p.intact then (16, latch s.first 16)
  else if !p.owner then (1, s.first)
  else if !p.snapshot then (1, latch s.first 1)
  else (s.first, s.first)

theorem admitted_iff (s : State) (p : Probe) :
    (admit s p).1 = 0 ↔ s.phase = .body ∧ p.main ∧ p.cell ∧ p.serial ∧
      p.intact ∧ p.owner ∧ p.snapshot ∧ s.first = 0 := by
  unfold admit
  (repeat' split) <;> simp_all

theorem no_admission_after_close (s : State) (p : Probe) (closed : s.phase = .closing) :
    (admit (finish s) p).1 ≠ 0 := by
  intro h
  have phase := ((admitted_iff _ _).mp h).1
  unfold finish at phase
  split at phase <;> simp_all

theorem stale_probe (s : State) (p : Probe) (body : s.phase = .body)
    (main : p.main) (cell : p.cell) (stale : p.serial = false) :
    admit s p = (16, s.first) := by simp [admit, body, main, cell, stale]

theorem foreign_probe (s : State) (p : Probe) (body : s.phase = .body)
    (main : p.main) (cell : p.cell) (idOk : p.serial) (intact : p.intact)
    (foreignOwner : p.owner = false) :
    admit s p = (1, s.first) := by
  simp [admit, body, main, cell, idOk, intact, foreignOwner]

theorem damaged_cell_latches (s : State) (p : Probe) (body : s.phase = .body)
    (main : p.main) (cell : p.cell) (idOk : p.serial) (damaged : p.intact = false) :
    admit s p = (16, latch s.first 16) := by
  simp [admit, body, main, cell, idOk, damaged]

theorem damaged_renderer_latches (s : State) (p : Probe) (body : s.phase = .body)
    (main : p.main) (cell : p.cell) (idOk : p.serial) (intact : p.intact)
    (owner : p.owner) (damaged : p.snapshot = false) :
    admit s p = (1, latch s.first 1) := by
  simp [admit, body, main, cell, idOk, intact, owner, damaged]

theorem admission_sticky (s : State) (p : Probe) (bad : s.first ≠ 0) :
    (admit s p).2 = s.first := by
  unfold admit
  (repeat' split) <;> simp [latch, bad]

/-- Child entry first performs admission, including integrity latching. -/
def enterChild (s : State) (p : Probe) (kind : Phase) : State × Nat :=
  let observed := admit s p
  let checked := { s with first := observed.2 }
  if observed.1 ≠ 0 then (checked, observed.1)
  else if kind ≠ .painting ∧ kind ≠ .drawing then (checked, 4)
  else ({ checked with phase := kind }, 0)

def exitChild (s : State) (raw : Nat) : State × Nat :=
  if s.phase ≠ .painting ∧ s.phase ≠ .drawing then (s, 3)
  else
    let next := { s with phase := .body, first := latch s.first (normalize raw) }
    (next, next.first)

theorem child_entry_preserves_serial_and_end (s : State) (p : Probe) (kind : Phase) :
    (enterChild s p kind).1.active = s.active ∧
    (enterChild s p kind).1.last = s.last ∧
    (enterChild s p kind).1.owed = s.owed := by
  simp only [enterChild]
  split <;> simp_all
  split <;> simp_all

theorem child_exit_preserves_serial_and_end (s : State) (raw : Nat) :
    (exitChild s raw).1.active = s.active ∧
    (exitChild s raw).1.last = s.last ∧
    (exitChild s raw).1.owed = s.owed := by
  unfold exitChild
  split <;> simp_all

theorem child_exit_returns_to_body (s : State) (raw : Nat)
    (child : s.phase = .painting ∨ s.phase = .drawing) :
    (exitChild s raw).1.phase = .body := by
  rcases child with h | h <;> simp [exitChild, h]

theorem child_exit_sticky (s : State) (raw : Nat) (bad : s.first ≠ 0) :
    (exitChild s raw).1.first = s.first := by
  unfold exitChild
  split <;> simp_all [latch]

/-- Scalar paint preflight: the result carries status, invocation, and latch. -/
def preparePaint (s : State) (painter command parent : Bool) : Nat × Bool × Nat :=
  if s.phase ≠ .painting then (3, false, s.first)
  else if !painter then (4, false, latch s.first 4)
  else if !command then (18, false, latch s.first 18)
  else (0, parent, s.first)

theorem paint_empty_precedence (s : State) (painter command : Bool)
    (h : s.phase = .painting) :
    (preparePaint s painter command false).1 =
      (if !painter then 4 else if !command then 18 else 0) ∧
    (preparePaint s painter command false).2.1 = false := by
  cases painter <;> cases command <;> simp [preparePaint, h]

theorem paint_failure_sticky (s : State) (painter command parent : Bool)
    (bad : s.first ≠ 0) :
    (preparePaint s painter command parent).2.2 = s.first := by
  unfold preparePaint
  (repeat' split) <;> simp [latch, bad]

/-- Native observations are collected in the same precedence order. -/
def openingObservation (device command target : Bool) : Nat :=
  if !device then 14 else if !command then 18 else if !target then 19 else 0

theorem opening_observation_precedence (device command target : Bool) :
    openingObservation device command target = 0 ↔ device ∧ command ∧ target := by
  cases device <;> cases command <;> cases target <;> simp [openingObservation]

end Gekko.PixelBuffer.PassLifetime
