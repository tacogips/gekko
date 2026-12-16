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

end Gekko.PixelBuffer.PassLifetime
