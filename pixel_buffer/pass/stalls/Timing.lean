namespace CopyStalls

structure Span where
  lo : Nat
  hi : Nat

def Span.ns (s : Span) := s.hi - s.lo

def Inside (s outer : Span) : Prop :=
  outer.lo ≤ s.lo ∧ s.lo ≤ s.hi ∧ s.hi ≤ outer.hi

structure Copy where
  acq : Span
  resource : Span
  lock : Span
  upload : Span
  unlock : Span

namespace Copy

def Ordered (c : Copy) : Prop :=
  c.acq.lo ≤ c.resource.lo ∧ c.resource.lo ≤ c.resource.hi ∧
  c.resource.hi ≤ c.lock.lo ∧ c.lock.lo ≤ c.lock.hi ∧
  c.lock.hi ≤ c.upload.lo ∧ c.upload.lo ≤ c.upload.hi ∧
  c.upload.hi ≤ c.unlock.lo ∧ c.unlock.lo ≤ c.unlock.hi ∧
  c.unlock.hi ≤ c.acq.hi

def charged (c : Copy) :=
  c.resource.ns + c.lock.ns + c.upload.ns + c.unlock.ns

def gaps (c : Copy) :=
  (c.resource.lo - c.acq.lo) + (c.lock.lo - c.resource.hi) +
  (c.upload.lo - c.lock.hi) + (c.unlock.lo - c.upload.hi) +
  (c.acq.hi - c.unlock.hi)

def residual (c : Copy) := c.acq.ns - c.charged

variable {c : Copy}

theorem containment (h : c.Ordered) {s : Span}
    (hs : s ∈ [c.resource, c.lock, c.upload, c.unlock]) :
    Inside s c.acq ∧ s.ns ≤ c.acq.ns := by
  simp at hs
  unfold Ordered at h
  unfold Inside Span.ns
  rcases hs with rfl | rfl | rfl | rfl <;> omega

theorem partition (h : c.Ordered) : c.charged + c.gaps = c.acq.ns := by
  unfold Ordered at h
  unfold charged gaps Span.ns
  omega

theorem accounting (h : c.Ordered) :
    c.charged ≤ c.acq.ns ∧ c.residual = c.gaps ∧
    c.charged + c.residual = c.acq.ns := by
  have := partition h
  unfold residual
  omega

theorem audit (h : c.Ordered) (reported : Nat) :
    c.charged + reported = c.acq.ns ↔ reported = c.residual := by
  have := accounting h
  omega

end Copy

theorem frame_budget {frame acq wait : Span}
    (ha : Inside acq frame) (hw : Inside wait frame) (h : acq.hi ≤ wait.lo) :
    acq.ns + wait.ns ≤ frame.ns := by
  unfold Inside at ha hw
  unfold Span.ns
  omega

-- Sort complete records from one audited cohort, breaking ties by frame ID.
variable {α : Type} (metric idOf : α → Nat)

def Before (a b : α) : Prop :=
  metric a < metric b ∨ (metric a = metric b ∧ idOf a ≤ idOf b)

def cmp (a b : α) : Bool :=
  decide (metric a < metric b ∨ (metric a = metric b ∧ idOf a ≤ idOf b))

def ranked (xs : List α) := xs.mergeSort (cmp metric idOf)

theorem same_rows (xs : List α) : (ranked metric idOf xs).Perm xs :=
  List.mergeSort_perm _ _

theorem sorted (xs : List α) :
    (ranked metric idOf xs).Pairwise (Before metric idOf) := by
  have trans : ∀ a b c, cmp metric idOf a b → cmp metric idOf b c →
      cmp metric idOf a c := by
    simp only [cmp, decide_eq_true_eq]
    intros
    omega
  have total : ∀ a b, (cmp metric idOf a b || cmp metric idOf b a) = true := by
    simp only [cmp, Bool.or_eq_true, decide_eq_true_eq]
    intros
    omega
  unfold Before
  simpa [ranked, cmp] using List.pairwise_mergeSort trans total xs

-- Zero-based index of the first one-based rank reaching p percent.
def index (n p : Nat) := (n * p + 99) / 100 - 1

theorem nearest_rank {n p : Nat} (hn : 0 < n) (hp : 0 < p) (hb : p ≤ 100) :
    index n p < n ∧ index n p * 100 < n * p ∧
    n * p ≤ (index n p + 1) * 100 := by
  have := Nat.mul_pos hn hp
  have := Nat.mul_le_mul_left n hb
  unfold index
  omega

variable (xs : List α)

def select (i : Nat) (hi : i < xs.length) : α :=
  (ranked metric idOf xs)[i]'(by rw [(same_rows metric idOf xs).length_eq]; exact hi)

theorem selected_member (i : Nat) (hi : i < xs.length) :
    select metric idOf xs i hi ∈ xs :=
  (same_rows metric idOf xs).mem_iff.mp (List.getElem_mem ..)

theorem rank_order {i j : Nat} (hi : i < xs.length) (hj : j < xs.length)
    (h : i ≤ j) :
    Before metric idOf (select metric idOf xs i hi) (select metric idOf xs j hj) := by
  rcases Nat.eq_or_lt_of_le h with rfl | lt
  · exact Or.inr ⟨rfl, Nat.le_refl _⟩
  · exact List.pairwise_iff_getElem.mp (sorted metric idOf xs) i j _ _ lt

theorem percentile {p : Nat} (hn : 0 < xs.length) (hp : 0 < p) (hb : p ≤ 100) :
    let k := index xs.length p
    let row := select metric idOf xs k (nearest_rank hn hp hb).1
    row ∈ xs ∧
    (∀ i (hi : i < xs.length), i ≤ k → Before metric idOf (select metric idOf xs i hi) row) ∧
    (∀ i (hi : i < xs.length), k ≤ i → Before metric idOf row (select metric idOf xs i hi)) :=
  ⟨selected_member _ _ _ _ _, fun _ _ h => rank_order _ _ _ _ _ h,
    fun _ _ h => rank_order _ _ _ _ _ h⟩

theorem worst (hn : 0 < xs.length) :
    let row := select metric idOf xs (xs.length - 1) (by omega)
    row ∈ xs ∧ ∀ a ∈ xs, Before metric idOf a row := by
  refine ⟨selected_member _ _ _ _ _, ?_⟩
  intro a ha
  obtain ⟨i, hi, rfl⟩ := List.mem_iff_getElem.mp ((same_rows metric idOf xs).mem_iff.mpr ha)
  rw [(same_rows metric idOf xs).length_eq] at hi
  exact rank_order metric idOf xs hi (by omega) (by omega)

end CopyStalls
