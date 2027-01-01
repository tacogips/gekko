/-
  Range safety for the text-input adapter (ime/session.odin).

  Scalars are modelled by their (UTF-8 bytes, UTF-16 units) widths: (1,1), (2,1), (3,1)
  or (4,2), exactly as in text/Index.lean, whose prefix-sum definitions and basic lemmas
  are repeated here so that this file stands alone. `U ws i` and `B ws i` are the UTF-16
  and UTF-8 offsets of scalar `i`, and `lookup ws u` is the exact lookup of a unit offset:
  it succeeds exactly when `u` equals a prefix, so a surrogate interior never matches.

  What is proved (Nat arithmetic over the model, no admitted lemmas, no axioms beyond the
  core ones):
    * exact lookup is sound, unique and round-trips, including the terminal prefix;
    * a unit offset strictly inside a surrogate pair has no matching prefix;
    * the subtraction guard `loc ≤ total ∧ len ≤ total - loc` is equivalent to a bounded
      sum, and ordered exact unit endpoints give ordered byte endpoints within [0, D];
    * splicing a payload over a scalar span: the new length is `D - (b - a) + P`, it is
      bounded by the cap under the Odin guard, and the translated relative selection
      boundaries are prefixes of the new text with
      `a ≤ a + i ≤ a + j ≤ a + P ≤ newLength`; commit collapses at `a + P`, and an empty
      payload leaves a prefix at `a`; the result is a valid scalar list;
    * a rejected request leaves the semantic state unchanged, cancel restores the original
      snapshot even after any number of updates, and every transition preserves the
      invariant.

  What is not proved: that Odin decodes strings and builds tables as modelled, ABI
  details, allocation behavior and Odin/model correspondence. Those are covered by the
  native and unit tests and by the Quint replay.
-/
namespace Gekko.Ime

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

/-- Sum of component `f` over a whole list. -/
def sumw (f : Nat × Nat → Nat) : Widths → Nat
  | [] => 0
  | x :: xs => f x + sumw f xs

def B (ws : Widths) (i : Nat) : Nat := pre Prod.fst i ws
def U (ws : Widths) (i : Nat) : Nat := pre Prod.snd i ws
def rU (ws : Widths) (v : Nat) : Nat := rank Prod.snd ws v

/-! ### Prefix sums (as in text/Index.lean) -/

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
         rw [ite_eq_right h])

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

theorem valid_pos (ws : Widths) (h : Valid ws) :
    (∀ p, p ∈ ws → 0 < p.1) ∧ (∀ p, p ∈ ws → 0 < p.2) := by
  constructor
  · intro p hp
    rcases h p hp with h1 | h1 | h1 | h1 <;> subst h1 <;> decide
  · intro p hp
    rcases h p hp with h1 | h1 | h1 | h1 <;> subst h1 <;> decide

theorem U_strict (ws : Widths) (h : Valid ws) (i : Nat) (hi : i < ws.length) :
    U ws i < U ws (i + 1) :=
  pre_strict Prod.snd ws (valid_pos ws h).2 i hi

theorem U_mono (ws : Widths) (i j : Nat) (h : i ≤ j) : U ws i ≤ U ws j :=
  pre_mono Prod.snd ws i j h

theorem B_mono (ws : Widths) (i j : Nat) (h : i ≤ j) : B ws i ≤ B ws j :=
  pre_mono Prod.fst ws i j h

theorem rU_le (ws : Widths) (u : Nat) : rU ws u ≤ ws.length := rank_le Prod.snd ws u

theorem rU_U (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    rU ws (U ws i) = i :=
  rank_pre Prod.snd ws (valid_pos ws h).2 i hi

/-! ### Exact lookup of a UTF-16 offset -/

/-- Strict growth across any two indices in range. -/
theorem U_lt (ws : Widths) (h : Valid ws) (i j : Nat) (hij : i < j) (hj : j ≤ ws.length) :
    U ws i < U ws j := by
  have hs := U_strict ws h i (by omega)
  have hm := U_mono ws (i + 1) j (by omega)
  omega

/-- Distinct scalar indices in range have distinct unit offsets. -/
theorem U_inj (ws : Widths) (h : Valid ws) (i j : Nat) (hi : i ≤ ws.length)
    (hj : j ≤ ws.length) (e : U ws i = U ws j) : i = j := by
  by_cases hij : i < j
  · have := U_lt ws h i j hij hj
    omega
  · by_cases hji : j < i
    · have := U_lt ws h j i hji hi
      omega
    · omega

/-- Ordered unit offsets come from ordered scalar indices. -/
theorem idx_le_of_U_le (ws : Widths) (h : Valid ws) (i j : Nat) (hi : i ≤ ws.length)
    (_hj : j ≤ ws.length) (e : U ws i ≤ U ws j) : i ≤ j := by
  by_cases hji : j < i
  · have := U_lt ws h j i hji hi
    omega
  · omega

/-- The exact lookup: the scalar whose unit offset is `u`, or none. -/
def lookup (ws : Widths) (u : Nat) : Option Nat :=
  if U ws (rU ws u) = u then some (rU ws u) else none

/-- Soundness: a hit is an in-range scalar index with exactly that prefix. -/
theorem lookup_sound (ws : Widths) (u i : Nat) (h : lookup ws u = some i) :
    i ≤ ws.length ∧ U ws i = u := by
  unfold lookup at h
  by_cases e : U ws (rU ws u) = u
  · rw [ite_eq_left e] at h
    have hi : rU ws u = i := Option.some.inj h
    subst hi
    exact ⟨rU_le ws u, e⟩
  · rw [ite_eq_right e] at h
    cases h

/-- Round trip, including the terminal prefix (i = length). -/
theorem lookup_U (ws : Widths) (h : Valid ws) (i : Nat) (hi : i ≤ ws.length) :
    lookup ws (U ws i) = some i := by
  have hr : rU ws (U ws i) = i := rU_U ws h i hi
  unfold lookup
  simp [hr]

theorem lookup_terminal (ws : Widths) (h : Valid ws) :
    lookup ws (U ws ws.length) = some ws.length :=
  lookup_U ws h ws.length (Nat.le_refl _)

/-- Uniqueness: an in-range index with prefix `u` is the lookup result. -/
theorem lookup_unique (ws : Widths) (h : Valid ws) (u i : Nat) (hi : i ≤ ws.length)
    (hu : U ws i = u) : lookup ws u = some i := by
  subst hu
  exact lookup_U ws h i hi

/-- No matching prefix means no result. -/
theorem lookup_none (ws : Widths) (u : Nat)
    (hno : ∀ i, i ≤ ws.length → U ws i ≠ u) : lookup ws u = none := by
  unfold lookup
  by_cases e : U ws (rU ws u) = u
  · exact absurd e (hno _ (rU_le ws u))
  · rw [ite_eq_right e]

/-- A unit offset one past the start of a two-unit scalar has no matching prefix. -/
theorem surrogate_interior_no_prefix (ws : Widths) (k : Nat)
    (hw : U ws (k + 1) = U ws k + 2) :
    ∀ i, i ≤ ws.length → U ws i ≠ U ws k + 1 := by
  intro i _ e
  by_cases hik : i ≤ k
  · have := U_mono ws i k hik
    omega
  · have := U_mono ws (k + 1) i (by omega)
    omega

theorem surrogate_interior_rejected (ws : Widths) (k : Nat)
    (hw : U ws (k + 1) = U ws k + 2) : lookup ws (U ws k + 1) = none :=
  lookup_none ws _ (surrogate_interior_no_prefix ws k hw)

/-! ### The range guard and byte endpoints -/

/-- The unsigned guard `loc ≤ total` then `len ≤ total - loc` bounds the sum. -/
theorem range_guard (loc len total : Nat) (h1 : loc ≤ total) (h2 : len ≤ total - loc) :
    loc + len ≤ total := by
  omega

theorem range_guard_complete (loc len total : Nat) (h : loc + len ≤ total) :
    loc ≤ total ∧ len ≤ total - loc := by
  omega

/-- Ordered exact unit endpoints give ordered byte endpoints within [0, D]. -/
theorem endpoints_ordered (ws : Widths) (h : Valid ws) (i j : Nat) (hi : i ≤ ws.length)
    (hj : j ≤ ws.length) (e : U ws i ≤ U ws j) :
    i ≤ j ∧ B ws i ≤ B ws j ∧ B ws j ≤ B ws ws.length := by
  have hle := idx_le_of_U_le ws h i j hi hj e
  exact ⟨hle, B_mono ws i j hle, B_mono ws j ws.length hj⟩

/-- Resolving (loc, len) with two successful exact lookups. -/
theorem resolve_bytes (ws : Widths) (h : Valid ws) (loc len i j : Nat)
    (hl1 : lookup ws loc = some i) (hl2 : lookup ws (loc + len) = some j) :
    B ws i ≤ B ws j ∧ B ws j ≤ B ws ws.length := by
  have s1 := lookup_sound ws loc i hl1
  have s2 := lookup_sound ws (loc + len) j hl2
  have e : U ws i ≤ U ws j := by omega
  have r := endpoints_ordered ws h i j s1.1 s2.1 e
  exact ⟨r.2.1, r.2.2⟩

/-! ### Sums and appended lists -/

theorem sumw_append (f : Nat × Nat → Nat) :
    ∀ (a b : Widths), sumw f (a ++ b) = sumw f a + sumw f b := by
  intro a
  induction a with
  | nil =>
    intro b
    have h1 : ([] : Widths) ++ b = b := rfl
    have h2 : sumw f ([] : Widths) = 0 := rfl
    rw [h1, h2]
    omega
  | cons x xs ih =>
    intro b
    have h1 : (x :: xs) ++ b = x :: (xs ++ b) := rfl
    have h2 : sumw f (x :: (xs ++ b)) = f x + sumw f (xs ++ b) := rfl
    have h3 : sumw f (x :: xs) = f x + sumw f xs := rfl
    have ih' := ih b
    rw [h1]
    omega

theorem pre_len (f : Nat × Nat → Nat) : ∀ (l : Widths), pre f l.length l = sumw f l := by
  intro l
  induction l with
  | nil =>
    have hl : ([] : Widths).length = 0 := rfl
    have h2 : sumw f ([] : Widths) = 0 := rfl
    have e := pre_zero f ([] : Widths)
    rw [hl]
    omega
  | cons x xs ih =>
    have hl : (x :: xs).length = xs.length + 1 := rfl
    have e := pre_cons f x xs xs.length
    have h3 : sumw f (x :: xs) = f x + sumw f xs := rfl
    rw [hl]
    omega

theorem pre_append_left (f : Nat × Nat → Nat) :
    ∀ (a b : Widths) (i : Nat), i ≤ a.length → pre f i (a ++ b) = pre f i a := by
  intro a
  induction a with
  | nil =>
    intro b i hi
    have hl : ([] : Widths).length = 0 := rfl
    have h0 : i = 0 := by omega
    subst h0
    have e1 := pre_zero f (([] : Widths) ++ b)
    have e2 := pre_zero f ([] : Widths)
    omega
  | cons x xs ih =>
    intro b i hi
    have hl : (x :: xs).length = xs.length + 1 := rfl
    have h2 : (x :: xs) ++ b = x :: (xs ++ b) := rfl
    cases i with
    | zero =>
      have e1 := pre_zero f ((x :: xs) ++ b)
      have e2 := pre_zero f (x :: xs)
      omega
    | succ j =>
      have e1 := pre_cons f x (xs ++ b) j
      have e2 := pre_cons f x xs j
      have ih' := ih b j (by omega)
      rw [h2]
      omega

theorem pre_append_right (f : Nat × Nat → Nat) :
    ∀ (a b : Widths) (j : Nat), pre f (a.length + j) (a ++ b) = sumw f a + pre f j b := by
  intro a
  induction a with
  | nil =>
    intro b j
    have hl : ([] : Widths).length = 0 := rfl
    have h0 : ([] : Widths).length + j = j := by omega
    have hn : ([] : Widths) ++ b = b := rfl
    have h3 : sumw f ([] : Widths) = 0 := rfl
    rw [h0, hn]
    omega
  | cons x xs ih =>
    intro b j
    have hl : (x :: xs).length = xs.length + 1 := rfl
    have h1 : (x :: xs).length + j = (xs.length + j) + 1 := by omega
    have h2 : (x :: xs) ++ b = x :: (xs ++ b) := rfl
    have e1 := pre_cons f x (xs ++ b) (xs.length + j)
    have ih' := ih b j
    have e3 : sumw f (x :: xs) = f x + sumw f xs := rfl
    rw [h1, h2]
    omega

theorem valid_append (a b : Widths) (ha : Valid a) (hb : Valid b) : Valid (a ++ b) := by
  intro p hp
  rcases List.mem_append.mp hp with h | h
  · exact ha p h
  · exact hb p h

/-! ### Splicing a payload over a scalar span

  The old text is `pfx ++ (mid ++ sfx)`, where `pfx.length` and `pfx.length + mid.length`
  are the scalar indices of the accepted endpoints a and b. The new text replaces `mid`
  with the payload scalars `pay`. -/

/-- Lengths: new + removed = old + payload, for bytes (f = Prod.fst) or units. -/
theorem splice_total (f : Nat × Nat → Nat) (pfx mid pay sfx : Widths) :
    sumw f (pfx ++ (pay ++ sfx)) + sumw f mid = sumw f (pfx ++ (mid ++ sfx)) + sumw f pay := by
  have h1 := sumw_append f pfx (pay ++ sfx)
  have h2 := sumw_append f pay sfx
  have h3 := sumw_append f pfx (mid ++ sfx)
  have h4 := sumw_append f mid sfx
  omega

/-- The removed span fits inside the old text. -/
theorem splice_removed_le (f : Nat × Nat → Nat) (pfx mid sfx : Widths) :
    sumw f mid ≤ sumw f (pfx ++ (mid ++ sfx)) := by
  have h3 := sumw_append f pfx (mid ++ sfx)
  have h4 := sumw_append f mid sfx
  omega

/-- New length = D - (b - a) + P, with D the old length, b - a the removed bytes and P
    the payload bytes. -/
theorem splice_length (pfx mid pay sfx : Widths) :
    sumw Prod.fst (pfx ++ (pay ++ sfx)) =
      sumw Prod.fst (pfx ++ (mid ++ sfx)) - sumw Prod.fst mid + sumw Prod.fst pay := by
  have t := splice_total Prod.fst pfx mid pay sfx
  have r := splice_removed_le Prod.fst pfx mid sfx
  omega

/-- The Odin guard `P ≤ cap - (D - (b - a))` keeps the new length within the cap. -/
theorem splice_cap (pfx mid pay sfx : Widths) (cap : Nat)
    (hD : sumw Prod.fst (pfx ++ (mid ++ sfx)) ≤ cap)
    (hguard : sumw Prod.fst pay ≤ cap - (sumw Prod.fst (pfx ++ (mid ++ sfx)) - sumw Prod.fst mid)) :
    sumw Prod.fst (pfx ++ (pay ++ sfx)) ≤ cap := by
  have t := splice_total Prod.fst pfx mid pay sfx
  have r := splice_removed_le Prod.fst pfx mid sfx
  omega

/-- A payload boundary `p` is a prefix of the new text at index `pfx.length + p`, at
    offset `a + (prefix of the payload)`. Holds for both widths. -/
theorem splice_boundary (f : Nat × Nat → Nat) (pfx pay sfx : Widths) (p : Nat)
    (hp : p ≤ pay.length) :
    pre f (pfx.length + p) (pfx ++ (pay ++ sfx)) = sumw f pfx + pre f p pay := by
  have h1 := pre_append_right f pfx (pay ++ sfx) p
  have h2 := pre_append_left f pay sfx p hp
  omega

/-- Ordering of the translated relative selection:
    a ≤ a + i ≤ a + j ≤ a + P ≤ newLength. -/
theorem splice_relative_order (pfx pay sfx : Widths) (i j : Nat) (hij : i ≤ j)
    (hj : j ≤ pay.length) :
    sumw Prod.fst pfx ≤ sumw Prod.fst pfx + pre Prod.fst i pay ∧
    sumw Prod.fst pfx + pre Prod.fst i pay ≤ sumw Prod.fst pfx + pre Prod.fst j pay ∧
    sumw Prod.fst pfx + pre Prod.fst j pay ≤ sumw Prod.fst pfx + sumw Prod.fst pay ∧
    sumw Prod.fst pfx + sumw Prod.fst pay ≤ sumw Prod.fst (pfx ++ (pay ++ sfx)) := by
  have m1 := pre_mono Prod.fst pay i j hij
  have m2 := pre_mono Prod.fst pay j pay.length hj
  have hl := pre_len Prod.fst pay
  have h1 := sumw_append Prod.fst pfx (pay ++ sfx)
  have h2 := sumw_append Prod.fst pay sfx
  omega

/-- Commit collapses at a + P, which is a prefix of the new text (the end boundary of the
    payload). -/
theorem splice_commit_caret (f : Nat × Nat → Nat) (pfx pay sfx : Widths) :
    pre f (pfx.length + pay.length) (pfx ++ (pay ++ sfx)) = sumw f pfx + sumw f pay := by
  have h := splice_boundary f pfx pay sfx pay.length (Nat.le_refl _)
  have hl := pre_len f pay
  omega

/-- An empty payload leaves a prefix at a. -/
theorem splice_empty_boundary (f : Nat × Nat → Nat) (pfx sfx : Widths) :
    pre f pfx.length (pfx ++ (([] : Widths) ++ sfx)) = sumw f pfx := by
  have h := splice_boundary f pfx [] sfx 0 (Nat.le_refl _)
  have hl : ([] : Widths).length = 0 := rfl
  have e := pre_zero f ([] : Widths)
  have h0 : pfx.length + 0 = pfx.length := rfl
  rw [h0] at h
  omega

theorem splice_valid (pfx pay sfx : Widths) (hp : Valid pfx) (hy : Valid pay)
    (hs : Valid sfx) : Valid (pfx ++ (pay ++ sfx)) :=
  valid_append _ _ hp (valid_append _ _ hy hs)

/-! ### Semantic state, rejection and rollback

  Snapshots are scalar lists with a selection given by scalar indices. A session is idle
  or composing; a composing session always carries the original snapshot, so a mark
  exists exactly when rollback storage does. -/

structure Snap where
  ws : Widths
  lo : Nat
  hi : Nat

def SnapOk (s : Snap) : Prop := Valid s.ws ∧ s.lo ≤ s.hi ∧ s.hi ≤ s.ws.length

inductive Sess where
  | idle (live : Snap)
  | composing (live : Snap) (mark : Nat × Nat) (orig : Snap)

/-- The mark is nonempty, inside the text, and contains the selection. -/
def Inv : Sess → Prop
  | .idle l => SnapOk l
  | .composing l m o =>
      SnapOk l ∧ SnapOk o ∧ m.1 < m.2 ∧ m.2 ≤ l.ws.length ∧ m.1 ≤ l.lo ∧ l.hi ≤ m.2

def original : Sess → Snap
  | .idle l => l
  | .composing _ _ o => o

/-- Accepting a mark: the first one saves the idle snapshot, later ones keep it. -/
def update : Sess → Snap → Nat × Nat → Sess
  | .idle l, n, m => .composing n m l
  | .composing _ _ o, n, m => .composing n m o

def cancel : Sess → Sess
  | .idle l => .idle l
  | .composing _ _ o => .idle o

def unmark : Sess → Sess
  | .idle l => .idle l
  | .composing l _ _ => .idle l

/-- Commit or empty mark: the new snapshot, idle, rollback discarded. -/
def finish (_ : Sess) (n : Snap) : Sess := .idle n

/-- A request either yields a new state or is rejected; a rejection changes nothing. -/
def step (s : Sess) : Option Sess → Sess
  | none => s
  | some s' => s'

theorem reject_identity (s : Sess) : step s none = s := rfl

theorem accept_result (s s' : Sess) : step s (some s') = s' := rfl

theorem cancel_restores (l : Snap) (m : Nat × Nat) (o : Snap) :
    cancel (.composing l m o) = .idle o := rfl

theorem unmark_keeps (l : Snap) (m : Nat × Nat) (o : Snap) :
    unmark (.composing l m o) = .idle l := rfl

theorem idle_endings_noop (l : Snap) : cancel (.idle l) = .idle l ∧ unmark (.idle l) = .idle l :=
  ⟨rfl, rfl⟩

/-- However many updates happen, cancel returns the snapshot from before the first. -/
theorem rollback_survives (s : Sess) (n1 : Snap) (m1 : Nat × Nat) (n2 : Snap) (m2 : Nat × Nat) :
    cancel (update (update s n1 m1) n2 m2) = .idle (original s) := by
  cases s with
  | idle l => rfl
  | composing l m o => rfl

theorem original_update (s : Sess) (n : Snap) (m : Nat × Nat) :
    original (update s n m) = original s := by
  cases s with
  | idle l => rfl
  | composing l m' o => rfl

theorem cancel_inv (s : Sess) (h : Inv s) : Inv (cancel s) := by
  cases s with
  | idle l => exact h
  | composing l m o =>
    simp only [Inv] at h
    simp only [cancel, Inv]
    exact h.2.1

theorem unmark_inv (s : Sess) (h : Inv s) : Inv (unmark s) := by
  cases s with
  | idle l => exact h
  | composing l m o =>
    simp only [Inv] at h
    simp only [unmark, Inv]
    exact h.1

theorem finish_inv (s : Sess) (n : Snap) (hn : SnapOk n) : Inv (finish s n) := by
  simp only [finish, Inv]
  exact hn

theorem update_inv (s : Sess) (n : Snap) (m : Nat × Nat) (h : Inv s) (hn : SnapOk n)
    (hm : m.1 < m.2 ∧ m.2 ≤ n.ws.length ∧ m.1 ≤ n.lo ∧ n.hi ≤ m.2) :
    Inv (update s n m) := by
  cases s with
  | idle l =>
    simp only [Inv] at h
    simp only [update, Inv]
    exact ⟨hn, h, hm⟩
  | composing l m' o =>
    simp only [Inv] at h
    simp only [update, Inv]
    exact ⟨hn, h.2.1, hm⟩

theorem step_inv (s : Sess) (r : Option Sess) (h : Inv s) (hr : ∀ s', r = some s' → Inv s') :
    Inv (step s r) := by
  cases r with
  | none => exact h
  | some s' => exact hr s' rfl

/-- The snapshot produced by splicing is well formed when its parts are. -/
theorem splice_snap_ok (pfx pay sfx : Widths) (hp : Valid pfx) (hy : Valid pay)
    (hs : Valid sfx) (i j : Nat) (hij : i ≤ j) (hj : j ≤ pay.length) :
    SnapOk ⟨pfx ++ (pay ++ sfx), pfx.length + i, pfx.length + j⟩ := by
  unfold SnapOk
  dsimp only
  refine ⟨splice_valid pfx pay sfx hp hy hs, by omega, ?_⟩
  simp only [List.length_append]
  omega

/-! ### Algebraic range arguments

  `RangeArg` mirrors the Odin range argument: `missing` is the `NSNotFound` sentinel and
  `explicit loc len` an ordinary request. Resolution works on scalar indices of the
  scalar list the argument is resolved against: the document for a replacement target,
  the payload for a relative selection. -/

inductive RangeArg where
  | missing
  | explicit (loc len : Nat)

/-- Both lookups must succeed. -/
def pairOf : Option Nat → Option Nat → Option (Nat × Nat)
  | some i, some j => some (i, j)
  | _, _ => none

theorem pairOf_some (a b : Option Nat) (i j : Nat) (h : pairOf a b = some (i, j)) :
    a = some i ∧ b = some j := by
  cases a with
  | none => first | (simp [pairOf] at h; done) | (exact absurd h (by intro hh; cases hh))
  | some x =>
    cases b with
    | none => first | (simp [pairOf] at h; done) | (exact absurd h (by intro hh; cases hh))
    | some y =>
      simp only [pairOf, Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨hx, hy⟩ := h
      subst hx
      subst hy
      exact ⟨rfl, rfl⟩

/-- Concrete request: the unsigned guard first, then two exact lookups. `missing` never
resolves here; its meaning is supplied by `target` and `relSel`. -/
def resolveIdx (ws : Widths) : RangeArg → Option (Nat × Nat)
  | .missing => none
  | .explicit loc len =>
    if loc ≤ U ws ws.length ∧ len ≤ U ws ws.length - loc then
      pairOf (lookup ws loc) (lookup ws (loc + len))
    else none

theorem resolveIdx_missing (ws : Widths) : resolveIdx ws RangeArg.missing = none := rfl

/-- A failed guard rejects the request. -/
theorem resolveIdx_guard_fails (ws : Widths) (loc len : Nat)
    (g : ¬ (loc ≤ U ws ws.length ∧ len ≤ U ws ws.length - loc)) :
    resolveIdx ws (RangeArg.explicit loc len) = none := by
  simp only [resolveIdx]
  rw [ite_eq_right g]

/-- An accepted request is ordered, in bounds, and both endpoints are exact prefixes. -/
theorem resolveIdx_sound (ws : Widths) (h : Valid ws) (loc len i j : Nat)
    (hr : resolveIdx ws (RangeArg.explicit loc len) = some (i, j)) :
    loc + len ≤ U ws ws.length ∧ i ≤ j ∧ j ≤ ws.length ∧ U ws i = loc ∧
      U ws j = loc + len := by
  simp only [resolveIdx] at hr
  by_cases g : loc ≤ U ws ws.length ∧ len ≤ U ws ws.length - loc
  · rw [ite_eq_left g] at hr
    have p := pairOf_some _ _ i j hr
    have s1 := lookup_sound ws loc i p.1
    have s2 := lookup_sound ws (loc + len) j p.2
    have e : U ws i ≤ U ws j := by omega
    have o := endpoints_ordered ws h i j s1.1 s2.1 e
    have hg := range_guard loc len (U ws ws.length) g.1 g.2
    exact ⟨hg, o.1, s2.1, s1.2, s2.2⟩
  · rw [ite_eq_right g] at hr
    cases hr

/-- The span a missing replacement stands for: the mark if present, else the selection. -/
def pick (mark : Option (Nat × Nat)) (sel : Nat × Nat) : Nat × Nat :=
  match mark with
  | some m => m
  | none => sel

/-- Replacement target against the document. -/
def target (ws : Widths) (mark : Option (Nat × Nat)) (sel : Nat × Nat) (r : RangeArg) :
    Option (Nat × Nat) :=
  match r with
  | .missing => some (pick mark sel)
  | .explicit loc len => resolveIdx ws (RangeArg.explicit loc len)

theorem target_missing_mark (ws : Widths) (m sel : Nat × Nat) :
    target ws (some m) sel RangeArg.missing = some m := rfl

theorem target_missing_selection (ws : Widths) (sel : Nat × Nat) :
    target ws none sel RangeArg.missing = some sel := rfl

/-- Any resolved target is an ordered span inside the document. -/
theorem target_bounded (ws : Widths) (h : Valid ws) (mark : Option (Nat × Nat))
    (sel : Nat × Nat) (hm : ∀ m, mark = some m → m.1 ≤ m.2 ∧ m.2 ≤ ws.length)
    (hs : sel.1 ≤ sel.2 ∧ sel.2 ≤ ws.length) (r : RangeArg) (a b : Nat)
    (ht : target ws mark sel r = some (a, b)) : a ≤ b ∧ b ≤ ws.length := by
  cases r with
  | missing =>
    have ht' : some (pick mark sel) = some (a, b) := ht
    have hp : pick mark sel = (a, b) := Option.some.inj ht'
    cases mark with
    | none =>
      have hp' : sel = (a, b) := hp
      subst hp'
      exact hs
    | some m =>
      have hp' : m = (a, b) := hp
      subst hp'
      exact hm _ rfl
  | explicit loc len =>
    have ht' : resolveIdx ws (RangeArg.explicit loc len) = some (a, b) := ht
    have s := resolveIdx_sound ws h loc len a b ht'
    exact ⟨s.2.1, s.2.2.1⟩

/-- Relative selection against the payload; missing is the caret at the payload end. -/
def relSel (pay : Widths) (r : RangeArg) : Option (Nat × Nat) :=
  match r with
  | .missing => some (pay.length, pay.length)
  | .explicit loc len => resolveIdx pay (RangeArg.explicit loc len)

theorem relSel_missing (pay : Widths) :
    relSel pay RangeArg.missing = some (pay.length, pay.length) := rfl

/-- Any resolved relative selection is ordered and inside the payload, so it feeds
`splice_relative_order` and `splice_snap_ok` directly. -/
theorem relSel_bounded (pay : Widths) (h : Valid pay) (r : RangeArg) (i j : Nat)
    (hr : relSel pay r = some (i, j)) : i ≤ j ∧ j ≤ pay.length := by
  cases r with
  | missing =>
    have hr' : some (pay.length, pay.length) = some (i, j) := hr
    have e := Prod.mk.inj (Option.some.inj hr')
    omega
  | explicit loc len =>
    have hr' : resolveIdx pay (RangeArg.explicit loc len) = some (i, j) := hr
    have s := resolveIdx_sound pay h loc len i j hr'
    exact ⟨s.2.1, s.2.2.1⟩

/-! ### Concrete cases -/

-- "a😀b" with explicit ranges: (1,2) spans the emoji, (2,0) is inside it, (1,9) fails the guard.
example : resolveIdx [(1, 1), (4, 2), (1, 1)] (RangeArg.explicit 1 2) = some (1, 2) := by
  first | rfl | decide
example : resolveIdx [(1, 1), (4, 2), (1, 1)] (RangeArg.explicit 2 0) = none := by
  first | rfl | decide
example : resolveIdx [(1, 1), (4, 2), (1, 1)] (RangeArg.explicit 1 9) = none := by
  first | rfl | decide

-- "a😀b" is [(1,1), (4,2), (1,1)]: unit 2 is inside the emoji, unit 1 and 3 are not.
example : lookup [(1, 1), (4, 2), (1, 1)] 1 = some 1 := by first | rfl | decide
example : lookup [(1, 1), (4, 2), (1, 1)] 3 = some 2 := by first | rfl | decide
example : lookup [(1, 1), (4, 2), (1, 1)] 4 = some 3 := by first | rfl | decide
example : lookup [(1, 1), (4, 2), (1, 1)] 2 = none := by first | rfl | decide
example : lookup [(1, 1), (4, 2), (1, 1)] 5 = none := by first | rfl | decide

/-! ### Query clipping to scalar boundaries -/

def clipEnd (loc len total : Nat) : Nat := loc + min len (total - loc)

theorem clipEnd_le (loc len total : Nat) (h : loc ≤ total) :
    clipEnd loc len total ≤ total := by
  have := Nat.min_le_right len (total - loc)
  unfold clipEnd
  omega

theorem clipEnd_no_wrap (loc len total limit : Nat) (h : loc ≤ total) (ht : total ≤ limit) :
    clipEnd loc len total ≤ limit :=
  Nat.le_trans (clipEnd_le loc len total h) ht

def clipLo (ws : Widths) (u : Nat) : Nat := rU ws u
def clipHi (ws : Widths) (u : Nat) : Nat :=
  if U ws (rU ws u) = u then rU ws u else rU ws u + 1

private theorem floor_bounds (ws : Widths) (v : Nat) (h : Valid ws) :
    U ws (rU ws v) ≤ v ∧
    (rU ws v < ws.length → v < U ws (rU ws v + 1) ∧ U ws (rU ws v + 1) ≤ U ws (rU ws v) + 2) := by
  induction ws generalizing v with
  | nil => simp [U, rU, rank, pre]
  | cons x xs ih =>
    have hx := h x (by simp)
    have hw : x.2 ≤ 2 := by
      rcases hx with e | e | e | e <;> subst x <;> decide
    have ht : Valid xs := fun p hp => h p (by simp [hp])
    by_cases fits : x.2 ≤ v
    · have tail := ih (v - x.2) ht
      simp only [rU, rank, fits, ite_true, U, pre, List.length_cons, Nat.add_comm 1] at tail ⊢
      refine ⟨by omega, ?_⟩
      intro internal
      have bounds := tail.2 (by omega)
      omega
    · simp [rU, rank, fits, U, pre]
      omega

private theorem ceiling_bounds (ws : Widths) (v : Nat) (h : Valid ws)
    (hv : v ≤ U ws ws.length) :
    clipHi ws v ≤ ws.length ∧ v ≤ U ws (clipHi ws v) ∧ U ws (clipHi ws v) ≤ v + 1 := by
  unfold clipHi
  split
  · next eq => exact ⟨rU_le ws v, by omega, by omega⟩
  · next ne =>
      have le := rU_le ws v
      have bounds := floor_bounds ws v h
      have lt : rU ws v < ws.length := by
        apply Classical.byContradiction
        intro ge
        have eq : rU ws v = ws.length := by omega
        rw [eq] at ne bounds
        omega
      have near := bounds.2 lt
      exact ⟨by omega, by omega, by omega⟩

theorem clip_contains (ws : Widths) (loc e : Nat) (h : Valid ws)
    (he : e ≤ U ws ws.length) :
    U ws (clipLo ws loc) ≤ loc ∧ e ≤ U ws (clipHi ws e) :=
  ⟨(floor_bounds ws loc h).1, (ceiling_bounds ws e h he).2.1⟩

theorem clip_bounded (ws : Widths) (loc e : Nat) (h : Valid ws)
    (hle : loc < e) (he : e ≤ U ws ws.length) :
    clipLo ws loc < clipHi ws e ∧ clipHi ws e ≤ ws.length := by
  have ends := clip_contains ws loc e h he
  refine ⟨?_, (ceiling_bounds ws e h he).1⟩
  apply Classical.byContradiction
  intro ge
  have := U_mono ws (clipHi ws e) (clipLo ws loc) (by omega)
  omega

theorem clip_tight (ws : Widths) (loc e : Nat) (h : Valid ws)
    (hle : loc < e) (he : e ≤ U ws ws.length) :
    loc ≤ U ws (clipLo ws loc) + 1 ∧ U ws (clipHi ws e) ≤ e + 1 := by
  have bounds := clip_bounded ws loc e h hle he
  have near := (floor_bounds ws loc h).2 (show rU ws loc < ws.length from by
    unfold clipLo at bounds
    omega)
  exact ⟨by unfold clipLo; omega, (ceiling_bounds ws e h he).2.2⟩

theorem clip_exact (ws : Widths) (loc e i j : Nat) (h : Valid ws)
    (hl : lookup ws loc = some i) (hr : lookup ws e = some j) :
    clipLo ws loc = i ∧ clipHi ws e = j := by
  obtain ⟨ri, ui⟩ := lookup_sound ws loc i hl
  obtain ⟨rj, uj⟩ := lookup_sound ws e j hr
  have il : rU ws loc = i := by rw [← ui, rU_U ws h i ri]
  have ir : rU ws e = j := by rw [← uj, rU_U ws h j rj]
  exact ⟨il, by simp [clipHi, ir, uj]⟩

end Gekko.Ime
