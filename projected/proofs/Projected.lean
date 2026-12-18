namespace Projected

-- Signed machine counts lifted before arithmetic. Zero means reject.
def bytes (p c cap : Int) : Int :=
  if 0 ≤ p ∧ 0 ≤ c ∧ 0 < cap ∧ cap ≤ 65536 ∧ 0 < p+c ∧ p+c ≤ cap
  then 128 * (p+c) else 0

theorem write_bounds (p c cap i : Int) (ok : bytes p c cap ≠ 0)
    (lo : 0 ≤ i) (hi : i < p+c) :
    0 ≤ 128*i ∧ 128*i+127 < bytes p c cap ∧
    bytes p c cap ≤ 128*cap ∧ 128*cap ≤ 8388608 := by
  unfold bytes at *
  split <;> omega

theorem split_ranges (p c cap j : Int) (ok : bytes p c cap ≠ 0)
    (lo : 0 ≤ j) (hi : j < c) :
    128*p ≤ 128*(p+j) ∧ 128*(p+j)+127 < bytes p c cap := by
  unfold bytes at *
  split <;> omega

def axis (a b size : Int) : Int :=
  max 0 (min b size - max a 0)

theorem scissor (a b size : Int) (h : 0 < axis a b size) :
    0 ≤ max a 0 ∧ max a 0 + axis a b size ≤ size ∧
    ∀ x : Int, (max a 0 ≤ x ∧ x < max a 0 + axis a b size) ↔
      (a ≤ x ∧ x < b ∧ 0 ≤ x ∧ x < size) := by
  unfold axis at *
  constructor
  · omega
  constructor
  · omega
  intro x
  omega

-- Phases 0 idle, 1 reserved, 2 encoded, 3 submitted, 4 discard.
-- Operations 0 acquire, 1 encode, 2 cancel, 3 submit, 4 poll, 5 partial.
-- owner/index checked by dispatch. "observed" is op-specific native evidence.
def nextPhase (ph gen op token observed : Nat) : Nat :=
  if op = 0 then
    if ph = 0 ∧ gen < 18446744073709551615 ∧ observed = 1 then 1 else ph
  else if token ≠ gen ∨ token = 0 then ph
  else if op = 1 ∧ ph = 1 then 2
  else if op = 5 ∧ ph = 1 then 4
  else if op = 2 ∧ (ph = 1 ∨ ph = 2 ∨ ph = 4) ∧ observed = 1 then 0
  else if op = 3 ∧ ph = 2 ∧ observed = 1 then 3
  else if op = 4 ∧ ph = 3 ∧ (observed = 1 ∨ observed = 2) then 0
  else ph

def nextGen (ph gen op token observed : Nat) : Nat :=
  if ph = 0 ∧ nextPhase ph gen op token observed = 1 then gen+1 else gen

theorem acquire_fresh (gen op token obs : Nat)
    (h : nextPhase 0 gen op token obs = 1) :
    op = 0 ∧ gen < nextGen 0 gen op token obs ∧
    nextGen 0 gen op token obs ≤ 18446744073709551615 := by
  unfold nextGen
  rw [h]
  simp only [and_self, ite_true]
  unfold nextPhase at h
  repeat
    first | omega | split at h

-- No evidence of irrevocable abandonment. Even a current token cannot
-- release recorded work, including a partially encoded command.
theorem cancel_refused (ph gen token : Nat) :
    nextPhase ph gen 2 token 0 = ph ∧ nextGen ph gen 2 token 0 = gen := by
  have same : nextPhase ph gen 2 token 0 = ph := by
    unfold nextPhase
    repeat
      first | omega | split
  refine ⟨same, ?_⟩
  unfold nextGen
  rw [same]
  split <;> omega

theorem retirement (gen op token obs : Nat) :
    nextGen 3 gen op token obs = gen ∧
    (nextPhase 3 gen op token obs =
      if op = 4 ∧ token = gen ∧ token ≠ 0 ∧ (obs = 1 ∨ obs = 2) then 0 else 3) := by
  constructor
  · simp [nextGen]
  unfold nextPhase
  simp [Nat.reduceEqDiff]
  repeat
    first | omega | split

-- An arbitrary suffix of stale, nonterminal or unrelated events cannot unpin.
def protectedTrace (gen : Nat) : List (Nat × Nat × Nat) → Prop
  | [] => True
  | (op,t,o)::xs =>
    (op ≠ 4 ∨ t ≠ gen ∨ (o ≠ 1 ∧ o ≠ 2)) ∧ protectedTrace gen xs

def execute (ph gen : Nat) : List (Nat × Nat × Nat) → Nat × Nat
  | [] => (ph,gen)
  | (op,t,o)::xs => execute (nextPhase ph gen op t o) (nextGen ph gen op t o) xs

theorem pinned (gen : Nat) (xs : List (Nat × Nat × Nat))
    (h : protectedTrace gen xs) : execute 3 gen xs = (3,gen) := by
  induction xs with
  | nil => rfl
  | cons a xs ih =>
    rcases a with ⟨op,t,o⟩
    change (_ ∧ protectedTrace gen xs) at h
    have no : ¬ (op = 4 ∧ t = gen ∧ t ≠ 0 ∧ (o = 1 ∨ o = 2)) := by
      omega
    rw [execute, (retirement gen op t o).1, (retirement gen op t o).2, ite_eq_right no]
    exact ih h.2

-- Executable oracle. Controls append #eval Projected.vectors to a scratch copy.
def vectors : List Int :=
  [bytes 0 0 1, bytes 1 2 3, bytes 65535 1 65536, bytes 65536 1 65536,
   bytes 9223372036854775807 1 2, bytes (-1) 2 2,
   axis (-2147483648) 2147483647 8192, axis 12 15 10, axis (-2) 3 10,
   Int.ofNat (nextGen 0 7 0 0 1), Int.ofNat (nextPhase 0 18446744073709551615 0 0 1),
   Int.ofNat (nextPhase 3 8 4 7 1), Int.ofNat (nextPhase 3 8 4 8 0),
   Int.ofNat (nextPhase 3 8 4 8 2), Int.ofNat (nextPhase 4 8 3 8 1),
   Int.ofNat (execute 0 0 [(0,0,1),(1,1,1),(3,1,1),(4,1,1),(0,0,1),(4,1,1)]).1]

theorem vector_values :
    vectors = [0,384,8388608,0,0,0,8192,0,3,8,0,3,3,0,4,1] := by decide

end Projected
