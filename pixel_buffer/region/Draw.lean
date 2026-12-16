namespace Gekko.PixelBuffer.RegionDraw

structure Input where
  active : Nat
  generation : Nat
  phase : Nat
  owner : Nat
  issued : Nat
  slot : Nat
  preflight : Nat
  encoder : Nat

def fault : Nat → Nat
  | 0 => 0
  | 1 => 4
  | 2 => 14
  | 3 => 19
  | 4 => 20
  | _ => 18

def gate (i : Input) : Nat :=
  if i.active = 0 then 2
  else if i.owner ≠ i.active then 1
  else if i.slot ≠ 0 ∨ i.issued = 0 ∨ i.issued ≠ i.generation then 16
  else if i.phase = 0 then 17
  else if i.phase ≠ 1 then 18
  else fault i.preflight

def eligible (i : Input) : Prop :=
  i.active ≠ 0 ∧ i.owner = i.active ∧ i.slot = 0 ∧ i.issued ≠ 0 ∧
  i.issued = i.generation ∧ i.phase = 1 ∧ i.preflight = 0

theorem fault_ok (n : Nat) : fault n = 0 ↔ n = 0 := by
  cases n with
  | zero => decide
  | succ k =>
    cases k with
    | zero => decide
    | succ k =>
      cases k with
      | zero => decide
      | succ k =>
        cases k with
        | zero => decide
        | succ k => cases k <;> simp [fault]

theorem gate_ok (i : Input) : gate i = 0 ↔ eligible i := by
  unfold gate eligible
  repeat' first | split | rw [fault_ok] | omega

structure Outcome where
  status : Nat
  phase : Nat
  commands : Nat
  deriving DecidableEq

def finish (i : Input) (geometry : Nat) (visible : Bool) : Outcome :=
  if gate i ≠ 0 then ⟨gate i, i.phase, 0⟩
  else if geometry ≠ 0 ∨ !visible then ⟨geometry, i.phase, 0⟩
  else if fault i.encoder ≠ 0 then ⟨fault i.encoder, i.phase, 0⟩
  else ⟨0, 2, 1⟩

theorem success (i : Input) (g : Nat) (v : Bool) :
    finish i g v = ⟨0, 2, 1⟩ ↔ eligible i ∧ g = 0 ∧ v = true ∧ i.encoder = 0 := by
  rw [← gate_ok, ← fault_ok i.encoder]
  cases v <;> by_cases h : gate i = 0 <;> by_cases k : g = 0 <;>
    by_cases e : fault i.encoder = 0 <;> simp [finish, h, k, e]

theorem rollback (i : Input) (g : Nat) (v : Bool) (h : finish i g v ≠ ⟨0, 2, 1⟩) :
    (finish i g v).phase = i.phase ∧ (finish i g v).commands = 0 := by
  unfold finish at *
  split <;> simp_all
  split <;> simp_all

theorem stale_first (i : Input) (g : Nat) (v : Bool)
    (a : i.active ≠ 0) (b : i.owner = i.active) (c : i.issued ≠ i.generation) :
    finish i g v = ⟨16, i.phase, 0⟩ := by
  simp [finish, gate, a, b, c]

theorem encoder_rollback (i : Input) (a : eligible i) (b : i.encoder ≠ 0) :
    finish i 0 true = ⟨fault i.encoder, i.phase, 0⟩ := by
  simp [finish, (gate_ok i).mpr a, fault_ok, b]

end Gekko.PixelBuffer.RegionDraw
