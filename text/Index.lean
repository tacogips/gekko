/-
  UTF-8 <-> UTF-16 index conversion invariants behind text_index/index.odin.

  A scalar is modelled by its (UTF-8 bytes, UTF-16 units) widths: (1,1), (2,1), (3,1) or
  (4,2). A string is a list of such pairs. `pre f i ws` is the sum of component `f` over
  the first `i` scalars (a prefix table entry), and `rank f ws v` is the predecessor rank:
  the number of leading scalars that fit entirely within `v`. Odin clamps negative inputs
  to 0 before entering this model. The proof says nothing about Core Foundation
  segmentation, font behavior or GPU output.

  Only `omega`, `simp`, `rfl`, `decide` and plain induction are used. No sorry, no axioms
  beyond the core ones.
-/
namespace Gekko.Text

abbrev Widths := List (Nat × Nat)

/-- Every scalar is one of the four UTF-8 shapes. -/
def Valid (ws : Widths) : Prop :=
  ∀ p, p ∈ ws → p = (1, 1) ∨ p = (2, 1) ∨ p = (3, 1) ∨ p = (4, 2)

/-- Prefix sum of component `f` over the first `i` scalars. -/
def pre (f : Nat × Nat → Nat) : Nat → Widths → Nat
  | 0, _ => 0
  | _ + 1, [] => 0
  | i + 1, x :: xs => f x + pre f i xs

/-- Predecessor rank: leading scalars that fit completely within `v`. -/
def rank (f : Nat × Nat → Nat) : Widths → Nat → Nat
  | [], _ => 0
  | x :: xs, v => if f x ≤ v then 1 + rank f xs (v - f x) else 0

def B (ws : Widths) (i : Nat) : Nat := pre Prod.fst i ws
def U (ws : Widths) (i : Nat) : Nat := pre Prod.snd i ws
def rB (ws : Widths) (v : Nat) : Nat := rank Prod.fst ws v
def rU (ws : Widths) (v : Nat) : Nat := rank Prod.snd ws v

/-- byte offset to UTF-16 offset -/
def F (ws : Widths) (b : Nat) : Nat := U ws (rB ws b)
/-- UTF-16 offset to byte offset -/
def G (ws : Widths) (u : Nat) : Nat := B ws (rU ws u)

/-! ### Prefix sums -/

theorem pre_zero (f : Nat × Nat → Nat) (ws : Widths) : pre f 0 ws = 0 := by
  first | rfl | simp [pre]

theorem pre_nil (f : Nat × Nat → Nat) (i : Nat) : pre f i [] = 0 := by
  cases i <;> first | rfl | simp [pre]

theorem pre_cons (f : Nat × Nat → Nat) (x : Nat × Nat) (xs : Widths) (i : Nat) :
    pre f (i + 1) (x :: xs) = f x + pre f i xs := by
  first | rfl | simp [pre]

theorem pre_mono (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (i j : Nat), i ≤ j → pre f i ws ≤ pre f j ws := by
  intro ws
  induction ws with
  | nil =>
    intro i j _
    have e1 := pre_nil f i
    have e2 := pre_nil f j
    omega
  | cons x xs ih =>
    intro i j h
    cases i with
    | zero =>
      have e0 := pre_zero f (x :: xs)
      omega
    | succ i' =>
      cases j with
      | zero => omega
      | succ j' =>
        have e1 := pre_cons f x xs i'
        have e2 := pre_cons f x xs j'
        have ih' := ih i' j' (by omega)
        omega

/-- Positive widths give strictly increasing prefixes on `0 .. length`. -/
theorem pre_strict (f : Nat × Nat → Nat) :
    ∀ (ws : Widths), (∀ p, p ∈ ws → 0 < f p) →
      ∀ i, i < ws.length → pre f i ws < pre f (i + 1) ws := by
  intro ws
  induction ws with
  | nil =>
    intro _ i hi
    have hl : ([] : Widths).length = 0 := rfl
    omega
  | cons x xs ih =>
    intro hpos i hi
    have hx : 0 < f x := hpos x (by simp)
    have hl : (x :: xs).length = xs.length + 1 := rfl
    cases i with
    | zero =>
      have e0 := pre_zero f (x :: xs)
      have e1 := pre_cons f x xs 0
      have e2 := pre_zero f xs
      omega
    | succ j =>
      have e1 := pre_cons f x xs j
      have e2 := pre_cons f x xs (j + 1)
      have hpos' : ∀ p, p ∈ xs → 0 < f p := fun p hp => hpos p (by simp [hp])
      have ih' := ih hpos' j (by omega)
      omega

/-! ### Ranks -/

theorem rank_le (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v : Nat), rank f ws v ≤ ws.length := by
  intro ws
  induction ws with
  | nil =>
    intro v
    have hl : ([] : Widths).length = 0 := rfl
    have hr : rank f [] v = 0 := by simp [rank]
    omega
  | cons x xs ih =>
    intro v
    have hl : (x :: xs).length = xs.length + 1 := rfl
    by_cases h : f x ≤ v
    · have hr : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
      have ih' := ih (v - f x)
      omega
    · have hr : rank f (x :: xs) v = 0 := by simp [rank, h]
      omega

/-- The rank's prefix is within the input. -/
theorem pre_rank_le (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v : Nat), pre f (rank f ws v) ws ≤ v := by
  intro ws
  induction ws with
  | nil =>
    intro v
    have hr : rank f [] v = 0 := by simp [rank]
    rw [hr]
    have e := pre_nil f 0
    omega
  | cons x xs ih =>
    intro v
    by_cases h : f x ≤ v
    · have hr : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
      have e2 : 1 + rank f xs (v - f x) = rank f xs (v - f x) + 1 := by omega
      have e := pre_cons f x xs (rank f xs (v - f x))
      have ih' := ih (v - f x)
      rw [hr, e2, e]
      omega
    · have hr : rank f (x :: xs) v = 0 := by simp [rank, h]
      rw [hr]
      have e0 := pre_zero f (x :: xs)
      omega

/-- Either the rank is the whole string or the next prefix exceeds the input. -/
theorem rank_next (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v : Nat), rank f ws v = ws.length ∨ v < pre f (rank f ws v + 1) ws := by
  intro ws
  induction ws with
  | nil =>
    intro v
    left
    have hl : ([] : Widths).length = 0 := rfl
    have hr : rank f [] v = 0 := by simp [rank]
    omega
  | cons x xs ih =>
    intro v
    have hl : (x :: xs).length = xs.length + 1 := rfl
    by_cases h : f x ≤ v
    · have hr : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
      rcases ih (v - f x) with h1 | h1
      · left
        omega
      · right
        have e2 : 1 + rank f xs (v - f x) + 1 = (rank f xs (v - f x) + 1) + 1 := by omega
        have e := pre_cons f x xs (rank f xs (v - f x) + 1)
        rw [hr, e2, e]
        omega
    · right
      have hr : rank f (x :: xs) v = 0 := by simp [rank, h]
      have e := pre_cons f x xs 0
      have e0 := pre_zero f xs
      rw [hr]
      omega

theorem rank_mono (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v w : Nat), v ≤ w → rank f ws v ≤ rank f ws w := by
  intro ws
  induction ws with
  | nil =>
    intro v w _
    have hr1 : rank f [] v = 0 := by simp [rank]
    have hr2 : rank f [] w = 0 := by simp [rank]
    omega
  | cons x xs ih =>
    intro v w hvw
    by_cases h : f x ≤ v
    · have h2 : f x ≤ w := by omega
      have hr1 : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
      have hr2 : rank f (x :: xs) w = 1 + rank f xs (w - f x) := by simp [rank, h2]
      have ih' := ih (v - f x) (w - f x) (by omega)
      omega
    · have hr1 : rank f (x :: xs) v = 0 := by simp [rank, h]
      omega

/-- Positive widths: nothing fits in zero. -/
theorem rank_zero (f : Nat × Nat → Nat) (ws : Widths) (hpos : ∀ p, p ∈ ws → 0 < f p) :
    rank f ws 0 = 0 := by
  cases ws with
  | nil => simp [rank]
  | cons x xs =>
    have hx : 0 < f x := hpos x (by simp)
    have h : ¬ f x ≤ 0 := by omega
    first
      | simp [rank, h]
      | (show (if f x ≤ 0 then 1 + rank f xs (0 - f x) else 0) = 0
         rw [if_neg h])

/-- Saturation: once the whole string fits, the rank is its length. -/
theorem rank_sat (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v : Nat), pre f ws.length ws ≤ v → rank f ws v = ws.length := by
  intro ws
  induction ws with
  | nil =>
    intro v _
    have hl : ([] : Widths).length = 0 := rfl
    have hr : rank f [] v = 0 := by simp [rank]
    omega
  | cons x xs ih =>
    intro v hv
    have hl : (x :: xs).length = xs.length + 1 := rfl
    rw [hl] at hv
    have e := pre_cons f x xs xs.length
    have h : f x ≤ v := by omega
    have hr : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
    have ih' := ih (v - f x) (by omega)
    omega

/-- Uniqueness: a rank `k` in range whose prefix is within `v` and which is either the
    whole string or followed by a prefix exceeding `v` is the predecessor rank. -/
theorem rank_unique (f : Nat × Nat → Nat) :
    ∀ (ws : Widths) (v k : Nat), k ≤ ws.length → pre f k ws ≤ v →
      (k = ws.length ∨ v < pre f (k + 1) ws) → rank f ws v = k := by
  intro ws
  induction ws with
  | nil =>
    intro v k hk _ _
    have hl : ([] : Widths).length = 0 := rfl
    have hr : rank f [] v = 0 := by simp [rank]
    omega
  | cons x xs ih =>
    intro v k hk hpre hnext
    have hl : (x :: xs).length = xs.length + 1 := rfl
    cases k with
    | zero =>
      have e := pre_cons f x xs 0
      have e0 := pre_zero f xs
      have hn : v < f x := by
        rcases hnext with h1 | h1
        · omega
        · omega
      have h : ¬ f x ≤ v := by omega
      simp [rank, h]
    | succ j =>
      have e := pre_cons f x xs j
      have e2 := pre_cons f x xs (j + 1)
      have h : f x ≤ v := by omega
      have hr : rank f (x :: xs) v = 1 + rank f xs (v - f x) := by simp [rank, h]
      have h3 : j = xs.length ∨ v - f x < pre f (j + 1) xs := by
        rcases hnext with h1 | h1
        · left
          omega
        · right
          omega
      have ih' := ih (v - f x) j (by omega) (by omega) h3
      omega

/-- Prefixes are fixed points of the rank: rank (prefix i) = i for i in range. -/
theorem rank_pre (f : Nat × Nat → Nat) :
    ∀ (ws : Widths), (∀ p, p ∈ ws → 0 < f p) →
      ∀ i, i ≤ ws.length → rank f ws (pre f i ws) = i := by
  intro ws
  induction ws with
  | nil =>
    intro _ i hi
    have hl : ([] : Widths).length = 0 := rfl
    have hi0 : i = 0 := by omega
    subst hi0
    simp [rank]
  | cons x xs ih =>
    intro hpos i hi
    have hx : 0 < f x := hpos x (by simp)
    have hl : (x :: xs).length = xs.length + 1 := rfl
    cases i with
    | zero =>
      have e0 := pre_zero f (x :: xs)
      rw [e0]
      exact rank_zero f (x :: xs) hpos
    | succ j =>
      have e := pre_cons f x xs j
      have h : f x ≤ pre f (j + 1) (x :: xs) := by omega
      have hr : rank f (x :: xs) (pre f (j + 1) (x :: xs)) =
          1 + rank f xs (pre f (j + 1) (x :: xs) - f x) := by simp [rank, h]
      have e3 : pre f (j + 1) (x :: xs) - f x = pre f j xs := by omega
      have hpos' : ∀ p, p ∈ xs → 0 < f p := fun p hp => hpos p (by simp [hp])
      have ih' := ih hpos' j (by omega)
      rw [hr, e3, ih']
      omega

/-! ### Facts about the tables, from the four scalar shapes -/

theorem valid_pos (ws : Widths) (h : Valid ws) :
    (∀ p, p ∈ ws → 0 < p.1) ∧ (∀ p, p ∈ ws → 0 < p.2) := by
  constructor
  · intro p hp
    rcases h p hp with h1 | h1 | h1 | h1 <;> subst h1 <;> decide
  · intro p hp
    rcases h p hp with h1 | h1 | h1 | h1 <;> subst h1 <;> decide

/-- Strict growth of the byte table on `0 .. n`. -/
theorem B_strict (ws : Widths) (h : Valid ws) (i : Nat) (hi : i < ws.length) :
    B ws i < B ws (i + 1) :=
  pre_strict Prod.fst ws (valid_pos ws h).1 i hi

/-- Strict growth of the UTF-16 table on `0 .. n`. -/
theorem U_strict (ws : Widths) (h : Valid ws) (i : Nat) (hi : i < ws.length) :
    U ws i < U ws (i + 1) :=
  pre_strict Prod.snd ws (valid_pos ws h).2 i hi

theorem B_mono (ws : Widths) (i j : Nat) (h : i ≤ j) : B ws i ≤ B ws j :=
  pre_mono Prod.fst ws i j h

theorem U_mono (ws : Widths) (i j : Nat) (h : i ≤ j) : U ws i ≤ U ws j :=
  pre_mono Prod.snd ws i j h

/-! ### Ranks of the two tables -/

theorem rB_le (ws : Widths) (b : Nat) : rB ws b ≤ ws.length := rank_le Prod.fst ws b
theorem rU_le (ws : Widths) (u : Nat) : rU ws u ≤ ws.length := rank_le Prod.snd ws u

theorem rB_prefix (ws : Widths) (b : Nat) : B ws (rB ws b) ≤ b := pre_rank_le Prod.fst ws b
theorem rU_prefix (ws : Widths) (u : Nat) : U ws (rU ws u) ≤ u := pre_rank_le Prod.snd ws u

theorem rB_next (ws : Widths) (b : Nat) :
    rB ws b = ws.length ∨ b < B ws (rB ws b + 1) := rank_next Prod.fst ws b

theorem rU_next (ws : Widths) (u : Nat) :
    rU ws u = ws.length ∨ u < U ws (rU ws u + 1) := rank_next Prod.snd ws u

theorem rB_mono (ws : Widths) (b c : Nat) (h : b ≤ c) : rB ws b ≤ rB ws c :=
  rank_mono Prod.fst ws b c h

theorem rU_mono (ws : Widths) (u v : Nat) (h : u ≤ v) : rU ws u ≤ rU ws v :=
  rank_mono Prod.snd ws u v h

theorem rB_zero (ws : Widths) (h : Valid ws) : rB ws 0 = 0 :=
  rank_zero Prod.fst ws (valid_pos ws h).1

theorem rU_zero (ws : Widths) (h : Valid ws) : rU ws 0 = 0 :=
  rank_zero Prod.snd ws (valid_pos ws h).2

theorem rB_sat (ws : Widths) (b : Nat) (h : B ws ws.length ≤ b) : rB ws b = ws.length :=
  rank_sat Prod.fst ws b h

theorem rU_sat (ws : Widths) (u : Nat) (h : U ws ws.length ≤ u) : rU ws u = ws.length :=
  rank_sat Prod.snd ws u h

theorem rB_unique (ws : Widths) (b k : Nat) (hk : k ≤ ws.length) (hp : B ws k ≤ b)
    (hn : k = ws.length ∨ b < B ws (k + 1)) : rB ws b = k :=
  rank_unique Prod.fst ws b k hk hp hn

theorem rU_unique (ws : Widths) (u k : Nat) (hk : k ≤ ws.length) (hp : U ws k ≤ u)
    (hn : k = ws.length ∨ u < U ws (k + 1)) : rU ws u = k :=
  rank_unique Prod.snd ws u k hk hp hn

theorem rB_B (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    rB ws (B ws i) = i :=
  rank_pre Prod.fst ws (valid_pos ws h).1 i hi

theorem rU_U (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    rU ws (U ws i) = i :=
  rank_pre Prod.snd ws (valid_pos ws h).2 i hi

/-! ### The conversions -/

/-- Outputs never exceed the totals. -/
theorem F_le (ws : Widths) (b : Nat) : F ws b ≤ U ws ws.length :=
  U_mono ws (rB ws b) ws.length (rB_le ws b)

theorem G_le (ws : Widths) (u : Nat) : G ws u ≤ B ws ws.length :=
  B_mono ws (rU ws u) ws.length (rU_le ws u)

/-- Zero maps to zero. -/
theorem F_zero (ws : Widths) (h : Valid ws) : F ws 0 = 0 :=
  (congrArg (U ws) (rB_zero ws h)).trans (pre_zero Prod.snd ws)

theorem G_zero (ws : Widths) (h : Valid ws) : G ws 0 = 0 :=
  (congrArg (B ws) (rU_zero ws h)).trans (pre_zero Prod.fst ws)

/-- Saturation: any input at or past the end maps to the other total. -/
theorem F_sat (ws : Widths) (b : Nat) (h : B ws ws.length ≤ b) : F ws b = U ws ws.length := by
  show U ws (rB ws b) = U ws ws.length
  rw [rB_sat ws b h]

theorem G_sat (ws : Widths) (u : Nat) (h : U ws ws.length ≤ u) : G ws u = B ws ws.length := by
  show B ws (rU ws u) = B ws ws.length
  rw [rU_sat ws u h]

/-- Monotone, so ordered range endpoints stay ordered. -/
theorem F_mono (ws : Widths) (b c : Nat) (h : b ≤ c) : F ws b ≤ F ws c :=
  U_mono ws (rB ws b) (rB ws c) (rB_mono ws b c h)

theorem G_mono (ws : Widths) (u v : Nat) (h : u ≤ v) : G ws u ≤ G ws v :=
  B_mono ws (rU ws u) (rU ws v) (rU_mono ws u v h)

/-- Exact on scalar boundaries: F (B i) = U i. -/
theorem F_B (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    F ws (B ws i) = U ws i := by
  show U ws (rB ws (B ws i)) = U ws i
  rw [rB_B ws h i hi]

/-- Exact on scalar boundaries: G (U i) = B i. -/
theorem G_U (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    G ws (U ws i) = B ws i := by
  show B ws (rU ws (U ws i)) = B ws i
  rw [rU_U ws h i hi]

/-- Round trip byte -> UTF-16 -> byte floors to the scalar start. -/
theorem G_F (ws : Widths) (h : Valid ws) (b : Nat) : G ws (F ws b) = B ws (rB ws b) := by
  show B ws (rU ws (U ws (rB ws b))) = B ws (rB ws b)
  rw [rU_U ws h (rB ws b) (rB_le ws b)]

/-- Round trip UTF-16 -> byte -> UTF-16 floors to the scalar start. -/
theorem F_G (ws : Widths) (h : Valid ws) (u : Nat) : F ws (G ws u) = U ws (rU ws u) := by
  show U ws (rB ws (B ws (rU ws u))) = U ws (rU ws u)
  rw [rB_B ws h (rU ws u) (rU_le ws u)]

/-- The byte projection b ↦ G (F b) is idempotent. -/
theorem proj_idem_bytes (ws : Widths) (h : Valid ws) (b : Nat) :
    G ws (F ws (G ws (F ws b))) = G ws (F ws b) := by
  have h1 := G_F ws h b
  rw [h1]
  rw [F_B ws h (rB ws b) (rB_le ws b)]
  rw [G_U ws h (rB ws b) (rB_le ws b)]

/-- The UTF-16 projection u ↦ F (G u) is idempotent. -/
theorem proj_idem_units (ws : Widths) (h : Valid ws) (u : Nat) :
    F ws (G ws (F ws (G ws u))) = F ws (G ws u) := by
  have h1 := F_G ws h u
  rw [h1]
  rw [G_U ws h (rU ws u) (rU_le ws u)]
  rw [F_B ws h (rU ws u) (rU_le ws u)]

/-! ### Concrete cases -/

-- The empty string: everything is zero.
example (b : Nat) : F [] b = 0 := by
  first | rfl | simp [F, U, rB, rank, pre]

example (u : Nat) : G [] u = 0 := by
  first | rfl | simp [G, B, rU, rank, pre]

-- "a😀b" is [(1,1), (4,2), (1,1)]: bytes 1..5 are UTF-16 units 1..3.
example : F [(1, 1), (4, 2), (1, 1)] 1 = 1 := by first | rfl | decide
example : F [(1, 1), (4, 2), (1, 1)] 5 = 3 := by first | rfl | decide
-- Interior surrogate case: byte 3 and unit 2 both floor to scalar start 1.
example : F [(1, 1), (4, 2), (1, 1)] 3 = 1 := by first | rfl | decide
example : G [(1, 1), (4, 2), (1, 1)] 2 = 1 := by first | rfl | decide
example : G [(1, 1), (4, 2), (1, 1)] 3 = 5 := by first | rfl | decide

-- "𠮷野 Lean" begins [(4,2), (3,1), (1,1), (1,1)]: the L is at byte 8 and unit 4.
example : F [(4, 2), (3, 1), (1, 1), (1, 1)] 8 = 4 := by first | rfl | decide
example : G [(4, 2), (3, 1), (1, 1), (1, 1)] 4 = 8 := by first | rfl | decide

end Gekko.Text
