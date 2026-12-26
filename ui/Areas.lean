/- Half-open rectangles over the integers. -/
namespace Gekko.Areas

structure Box where
  x0 : Int
  y0 : Int
  x1 : Int
  y1 : Int

def has (b : Box) (x y : Int) : Prop := b.x0 ≤ x ∧ x < b.x1 ∧ b.y0 ≤ y ∧ y < b.y1
def some (b : Box) : Prop := b.x0 < b.x1 ∧ b.y0 < b.y1
def meet (a b : Box) : Box := ⟨max a.x0 b.x0, max a.y0 b.y0, min a.x1 b.x1, min a.y1 b.y1⟩

theorem meet_exact (a b : Box) (x y : Int) : has (meet a b) x y ↔ has a x y ∧ has b x y := by
  simp only [has, meet]; omega

theorem empty_iff (b : Box) : ¬ some b ↔ ∀ x y, ¬ has b x y := by
  constructor
  · intro h x y; simp only [some, has] at *; omega
  · intro h s; exact h b.x0 b.y0 (by simp only [some, has] at *; omega)

def above (c h : Box) : Box := ⟨c.x0, c.y0, c.x1, h.y0⟩
def below (c h : Box) : Box := ⟨c.x0, h.y1, c.x1, c.y1⟩
def left (c h : Box) : Box := ⟨c.x0, h.y0, h.x0, h.y1⟩
def right (c h : Box) : Box := ⟨h.x1, h.y0, c.x1, h.y1⟩

theorem cover (c k : Box) (s : some (meet c k)) (x y : Int) :
    (has c x y ∧ ¬ has k x y) ↔
      has (above c (meet c k)) x y ∨ has (below c (meet c k)) x y ∨
      has (left c (meet c k)) x y ∨ has (right c (meet c k)) x y := by
  simp only [some, has, meet, above, below, left, right] at *; omega

theorem disjoint (c k : Box) (s : some (meet c k)) (x y : Int) :
    ¬ (has (above c (meet c k)) x y ∧ has (below c (meet c k)) x y) ∧
    ¬ (has (above c (meet c k)) x y ∧ has (left c (meet c k)) x y) ∧
    ¬ (has (above c (meet c k)) x y ∧ has (right c (meet c k)) x y) ∧
    ¬ (has (below c (meet c k)) x y ∧ has (left c (meet c k)) x y) ∧
    ¬ (has (below c (meet c k)) x y ∧ has (right c (meet c k)) x y) ∧
    ¬ (has (left c (meet c k)) x y ∧ has (right c (meet c k)) x y) := by
  simp only [some, has, meet, above, below, left, right] at *; omega

instance (b : Box) (x y : Int) : Decidable (has b x y) := by unfold has; exact inferInstance
instance (b : Box) : Decidable (some b) := by unfold some; exact inferInstance

/-- The production split of one piece by one hole: above, below, left, right, empty ones left out. -/
def split (c k : Box) : List Box :=
  if some c then
    if some (meet c k) then
      [above c (meet c k), below c (meet c k), left c (meet c k), right c (meet c k)].filter (fun b => decide (some b))
    else [c]
  else []

/-- `area_outside_all`: the holes applied in order. -/
def splitMany (c : Box) : List Box → List Box
  | [] => if some c then [c] else []
  | k :: ks => (split c k).flatMap (fun p => splitMany p ks)

/-- How many boxes of a list hold the point. -/
def covers (l : List Box) (x y : Int) : Nat := l.countP (fun b => decide (has b x y))

theorem some_of_has (b : Box) (x y : Int) (h : has b x y) : some b := by
  simp only [some, has] at *; omega

theorem covers_filter (l : List Box) (x y : Int) :
    covers (l.filter (fun b => decide (some b))) x y = covers l x y := by
  induction l with
  | nil => rfl
  | cons a l ih =>
    by_cases h : some a
    · simp only [covers] at *; simp [List.countP_cons, h, ih]
    · have n : ¬ has a x y := fun g => h (some_of_has a x y g)
      simp only [covers] at *; simp [h, n, ih]

theorem split_count (c k : Box) (x y : Int) :
    covers (split c k) x y = if has c x y ∧ ¬ has k x y then 1 else 0 := by
  unfold split
  by_cases hc : some c
  · rw [ite_eq_left hc]
    by_cases hm : some (meet c k)
    · rw [ite_eq_left hm, covers_filter]
      have cv := cover c k hm x y
      have dj := disjoint c k hm x y
      simp only [covers, List.countP_cons, List.countP_nil, decide_eq_true_eq]
      by_cases a : has (above c (meet c k)) x y <;>
      by_cases b : has (below c (meet c k)) x y <;>
      by_cases l : has (left c (meet c k)) x y <;>
      by_cases r : has (right c (meet c k)) x y <;>
      simp_all
    · rw [ite_eq_right hm]
      have nk : has c x y → ¬ has k x y := by
        intro h g
        exact hm (some_of_has _ x y ((meet_exact c k x y).2 ⟨h, g⟩))
      simp only [covers, List.countP_cons, List.countP_nil, decide_eq_true_eq]
      by_cases h : has c x y
      · simp [h, nk h]
      · simp [h]
  · rw [ite_eq_right hc]
    have n : ¬ has c x y := fun g => hc (some_of_has c x y g)
    simp [covers, n]

theorem covers_flatMap (l : List Box) (f : Box → List Box) (Q : Prop) [Decidable Q] (x y : Int)
    (h : ∀ p, covers (f p) x y = if has p x y ∧ Q then 1 else 0) :
    covers (l.flatMap f) x y = if Q then covers l x y else 0 := by
  induction l with
  | nil => simp [covers]
  | cons a l ih =>
    have ha := h a
    simp only [covers] at *
    rw [List.flatMap_cons, List.countP_append, ha, ih, List.countP_cons]
    by_cases q : Q <;> by_cases p : has a x y <;> simp [q, p] <;> omega

/-- Ordered splitting covers each point of the area outside every hole exactly once. -/
theorem splitMany_count (ks : List Box) (c : Box) (x y : Int) :
    covers (splitMany c ks) x y = if has c x y ∧ (∀ k ∈ ks, ¬ has k x y) then 1 else 0 := by
  induction ks generalizing c with
  | nil =>
    simp only [splitMany]
    by_cases h : some c
    · simp [covers, h, List.countP_cons]
    · have n : ¬ has c x y := fun g => h (some_of_has c x y g)
      simp [covers, h, n]
  | cons k ks ih =>
    simp only [splitMany]
    rw [covers_flatMap (split c k) _ (∀ j ∈ ks, ¬ has j x y) x y (fun p => ih p), split_count]
    by_cases q : ∀ j ∈ ks, ¬ has j x y <;> by_cases p : has c x y <;> by_cases r : has k x y <;>
      simp [q, p, r]

theorem split_length (c k : Box) : (split c k).length ≤ 4 := by
  unfold split
  split
  · split
    · exact Nat.le_trans (List.length_filter_le _ _) (by simp)
    · simp
  · simp

theorem flatMap_length (l : List Box) (f : Box → List Box) (n : Nat) (h : ∀ p, (f p).length ≤ n) :
    (l.flatMap f).length ≤ l.length * n := by
  induction l with
  | nil => simp
  | cons a l ih =>
    rw [List.flatMap_cons, List.length_append, List.length_cons, Nat.succ_mul]
    have := h a
    omega

theorem two_holes_bound (c k j : Box) : (splitMany c [k, j]).length ≤ 16 := by
  have last : ∀ p, (splitMany p []).length ≤ 1 := by
    intro p; simp only [splitMany]; split <;> simp
  have one : ∀ p, (splitMany p [j]).length ≤ 4 := by
    intro p
    have h := flatMap_length (split p j) (fun q => splitMany q []) 1 last
    have s := split_length p j
    show ((split p j).flatMap (fun q => splitMany q [])).length ≤ 4
    omega
  have h := flatMap_length (split c k) (fun p => splitMany p [j]) 4 one
  have s := split_length c k
  show ((split c k).flatMap (fun p => splitMany p [j])).length ≤ 16
  omega

/-- Seven entries do not suffice: this ordered pair of holes leaves nine pieces. -/
theorem two_holes_nine : (splitMany ⟨0, 0, 6, 6⟩ [⟨3, 2, 5, 4⟩, ⟨1, 1, 2, 5⟩]).length = 9 := by decide

/-- `area_inset` with the returned type's conversion `conv` applied to the moved edges. -/
def inset (conv : Int → Int) (b : Box) (d : Int) : Option Box :=
  let e : Box := ⟨b.x0 + d, b.y0 + d, b.x1 - d, b.y1 - d⟩
  let r : Box := ⟨conv e.x0, conv e.y0, conv e.x1, conv e.y1⟩
  if some b ∧ some e ∧ some r then Option.some r else Option.none

theorem inset_ok_implies_nonempty (conv : Int → Int) (b r : Box) (d : Int)
    (h : inset conv b d = Option.some r) : some r := by
  simp only [inset] at h
  split at h
  next g => cases h; exact g.2.2
  next => cases h

/-- In half units, rounding to the nearest multiple of 4 (the f32 spacing 2 at 2^24, shifted to
small numbers) collapses the nonempty inset 35..37, and the result is refused. -/
theorem inset_collapse_refused :
    inset (fun v => (v + 2) / 4 * 4) ⟨32, 0, 40, 16⟩ 3 = Option.none := by decide

/-! Stroke sample ownership, in quarter pixels: the center of pixel `x` is at `4 * x + 2`. -/

/-- `ceil(v - 1/2)` in pixels for a coordinate `v` in quarter pixels, as `add_segment` rounds. -/
def firstCentered (v : Int) : Int := (v + 1) / 4

/-- The pixels `add_segment` samples for the half-open interval `lo`..`hi`. -/
def sampled (lo hi x : Int) : Prop := firstCentered lo ≤ x ∧ x < firstCentered hi

theorem sampled_iff_center (lo hi x : Int) : sampled lo hi x ↔ lo ≤ 4 * x + 2 ∧ 4 * x + 2 < hi := by
  simp only [sampled, firstCentered]; omega

/-- Two adjacent collinear intervals sample every pixel of their union exactly once. -/
theorem sample_partition (lo j hi x : Int) (a : lo ≤ j) (b : j ≤ hi) :
    (sampled lo hi x ↔ sampled lo j x ∨ sampled j hi x) ∧ ¬ (sampled lo j x ∧ sampled j hi x) := by
  simp only [sampled_iff_center]; omega

/-- A joint on the center of pixel 2 (10 quarters) gives that pixel to the second interval. -/
theorem joint_center_belongs_to_second : ¬ sampled 0 10 2 ∧ sampled 10 20 2 := by
  simp only [sampled_iff_center]; omega

end Gekko.Areas
