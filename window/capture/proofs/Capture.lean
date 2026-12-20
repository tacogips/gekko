namespace Capture

inductive Slot where
  | empty | staged (id : Nat) | submitted (id : Nat) | ready (id : Nat) | failed (id : Nat)
  deriving DecidableEq

inductive Event where
  | stage (id : Nat) | commit (id : Nat) | abandon (id : Nat)
  | publish (id : Nat) (success : Bool) | take (id : Nat) | release (id : Nat)

def step (s : Slot) (e : Event) : Slot :=
  match s, e with
  | .empty, .stage id => .staged id
  | .staged id, .commit j => if id = j then .submitted id else s
  | .staged id, .abandon j => if id = j then .empty else s
  | .submitted id, .publish j ok => if id = j then (if ok then .ready id else .failed id) else s
  | .ready id, .take j => if id = j then .empty else s
  | .ready id, .release j => if id = j then .empty else s
  | .failed id, .release j => if id = j then .empty else s
  | _, _ => s

theorem abandon_submitted (id j : Nat) : step (.submitted id) (.abandon j) = .submitted id := by rfl
theorem abandon_ready (id j : Nat) : step (.ready id) (.abandon j) = .ready id := by rfl
theorem abandon_failed (id j : Nat) : step (.failed id) (.abandon j) = .failed id := by rfl
theorem take_once (id : Nat) : step (step (.ready id) (.take id)) (.take id) = .empty := by simp [step]
theorem publish_requires_commit (id : Nat) (ok : Bool) :
    step (.staged id) (.publish id ok) = .staged id := by rfl

theorem unrelated_abandon_staged (id other : Nat) (h : id ≠ other) :
    step (.staged id) (.abandon other) = .staged id := by simp [step, h]

theorem publish_preserves_acquisition (id : Nat) (ok : Bool) :
    step (.submitted id) (.publish id ok) = (if ok then .ready id else .failed id) := by
  simp [step]

theorem reuse_has_new_acquisition (old fresh : Nat) (h : old ≠ fresh) :
    step (step (.ready old) (.take old)) (.stage fresh) = .staged fresh ∧ old ≠ fresh := by
  simp [step, h]

def Valid (s : Slot) : Prop := match s with
  | .empty => True
  | .staged id | .submitted id | .ready id | .failed id => id > 0

theorem preservation (s : Slot) (e : Event) (h : Valid s)
    (fresh : ∀ id, e = .stage id → id > 0) : Valid (step s e) := by
  cases s <;> cases e <;> simp only [step] <;> (repeat' split) <;> simp_all [Valid]

end Capture
