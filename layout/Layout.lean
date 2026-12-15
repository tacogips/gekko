/-
  Allocation and bounds decisions of the Gekko layout package (layout/design.md, "Measurement
  and placement" and "Proof and replay correspondence"; layout/layout.odin).

  Scope. The pure integer decisions the production code takes in ticks of 1/256 point:
    clamp_t                    -> clampT
    fit (`place_main`)         -> breaks, lineNos, placeX
    water-filling              -> earlyFits, fits, search, levelOf, shares, growLine
                                  (`level_fits`, `distribute`)
    snap_edge                  -> snap
    cross-axis alignment       -> alignOff, alignCase
  The Odin tests run manifest rows through the public `update` and compare the canonical JSON
  rows with layout/LayoutDriver.lean field by field. These theorems do NOT cover floating point
  validation, the tree walk, memory safety, publication or the compiler. Lean integers are
  mathematical; Odin ranges (2^32 ticks, 2^24 pixels) are guarded by separate evidence.

  Proved here: clamp bounds; nonnegative inner span; inclusive exact fit and strict break only
  on occupied lines; ordered adjacent intervals on a line and containment when the line's
  reservation fits; early exit equals the full sum comparison (`fits_iff`) for the production
  `terms`/`fits`; monotone spend; bisection maximality, greatest-fitting and the bracket
  `S(u/D) <= T < S((u+1)/D)` on the production `search`; breakpoint separation (`65025 < 65536`);
  saturation with ties; fixed and saturated children (zero and capacity) on the production
  `assign`; the spending identity and the exact total `T` on the production `shares`
  (`assign_sum`, `shares_total`), and residual slack when nothing is unsaturated; the
  prefix-difference telescoping; signed snapping monotonicity (both scales), nonnegative spans,
  equal shared endpoints and disjoint half-open membership; alignment offset bounds.

  Also proved, on the production `levelOf`/`shares`/`growLine`: for valid inputs (capacities
  and weights nonnegative, weights at most 255, `0 < t < total capacity`, `t < 2^32`) the chosen
  level `p/q` satisfies `LevelOK` (`levelOf_ok`): `satCap <= t` (zero deficit spending),
  `0 < restW` (which discharges `shares_total`), exact saturated-set selection with ties
  (`c.1 * W <= R * c.2` for saturated, `R * c.2 < c.1 * W` otherwise, with `R = t - satCap`,
  `W = restW`), the level equation `(terms R W).sum = W * t` (`level_equation`) and the exact
  total of `shares` (`shares_total_ok`); every share lies in `[0, cap]` (`shares_capped`,
  `div_step`); `growLine` has the exact spend `min (max 0 (inner - reservation)) capacity`
  (`growLine_total`), never spends beyond the free span (`growLine_no_deficit`,
  `growLine_reservation`), spends nothing on shortage or overflow (`growLine_shortage`), spends
  the full capacity on slack (`growLine_slack`) and keeps every child within its capacity
  (`growLine_capped`). Hypotheses, not a trusted assumption, bound the ranges: Odin enforces
  them with separate evidence (design.md, numerical limits).

  This file is pure: no main, IO, partial, unsafe or external implementation.
-/
namespace Gekko.Layout

/-! ## Clamp -/

def clampMax (v mn mx : Int) : Int :=
  if mx < v then (if mx < mn then mn else mx) else (if v < mn then mn else v)

def clampMin (v mn : Int) : Int := if v < mn then mn else v

/-- Production `clamp_t`: cap at the maximum when present, then raise to the minimum. -/
def clampT (v mn mx : Int) (hasMax : Bool) : Int :=
  if hasMax then clampMax v mn mx else clampMin v mn

theorem clampMax_ge_min (v mn mx : Int) : mn ≤ clampMax v mn mx := by
  unfold clampMax
  split <;> split <;> omega

theorem clampMax_le_max (v mn mx : Int) (h : mn ≤ mx) : clampMax v mn mx ≤ mx := by
  unfold clampMax
  split <;> split <;> omega

theorem clampMin_ge_min (v mn : Int) : mn ≤ clampMin v mn := by
  unfold clampMin
  split <;> omega

/-- The production `clamp_t` never returns less than the minimum, with or without a maximum. -/
theorem clampT_ge_min (v mn mx : Int) (hasMax : Bool) : mn ≤ clampT v mn mx hasMax := by
  cases hasMax
  · exact clampMin_ge_min v mn
  · exact clampMax_ge_min v mn mx

/-- With a maximum (and a minimum not above it) the result never exceeds the maximum. -/
theorem clampT_le_max (v mn mx : Int) (h : mn ≤ mx) : clampT v mn mx true ≤ mx :=
  clampMax_le_max v mn mx h

/-! ## Fit and cursor -/

/-- Start a new line exactly when wrapping is on, the line is occupied and the next child
strictly exceeds the inner span. -/
def breaks (wrap : Bool) (count used gap base inner : Int) : Bool :=
  wrap && decide (0 < count) && decide (inner < used + gap + base)

theorem fit_inclusive (count used gap base inner : Int) (h : used + gap + base ≤ inner) :
    breaks true count used gap base inner = false := by
  unfold breaks
  have : ¬ (inner < used + gap + base) := by omega
  simp [this]

theorem break_only_when_occupied (used gap base inner : Int) :
    breaks true 0 used gap base inner = false := by
  unfold breaks
  simp

theorem break_iff (count used gap base inner : Int) :
    breaks true count used gap base inner = true ↔ (0 < count ∧ inner < used + gap + base) := by
  unfold breaks
  simp

theorem no_break_without_wrap (count used gap base inner : Int) :
    breaks false count used gap base inner = false := by
  unfold breaks
  simp

/-- Line numbers of consecutive children given their bases. -/
def lineNos (wrap : Bool) (gap inner : Int) : List Int → Nat → Int → Int → List Nat
  | [], _, _, _ => []
  | b :: bs, line, count, used =>
      if breaks wrap count used gap b inner then
        (line + 1) :: lineNos wrap gap inner bs (line + 1) 1 b
      else
        let used' := if count = 0 then b else used + gap + b
        line :: lineNos wrap gap inner bs line (count + 1) used'

/-- Line start origins relative to the inner start. -/
def placeX (gap : Int) : List Int → List Nat → Nat → Int → List Int
  | b :: bs, l :: ls, prev, cursor =>
      let start := if l = prev then cursor else 0
      start :: placeX gap bs ls l (start + b + gap)
  | _, _, _, _ => []

theorem lineNos_length (wrap : Bool) (gap inner : Int) (bs : List Int) (line : Nat)
    (count used : Int) : (lineNos wrap gap inner bs line count used).length = bs.length := by
  induction bs generalizing line count used with
  | nil => simp [lineNos]
  | cons b bs ih =>
      unfold lineNos
      split
      · simp [ih]
      · simp [ih]

/-! ## Inner span, ordered adjacent intervals and containment -/

/-- Inner span of a container along one axis: extent minus both insets, never negative. -/
def innerSpan (extent insetStart insetEnd : Int) : Int := max 0 (extent - insetStart - insetEnd)

theorem innerSpan_nonneg (e a b : Int) : 0 ≤ innerSpan e a b := by
  unfold innerSpan
  omega

/-- End edges of consecutive children of one line, the first starting at `c`. -/
def lineEnds (gap : Int) : List Int → Int → List Int
  | [], _ => []
  | b :: bs, c => (c + b) :: lineEnds gap bs (c + b + gap)

/-- Used extent of one line: the bases plus one gap between neighbours. -/
def lineExtent (gap : Int) : List Int → Int
  | [] => 0
  | b :: bs => b + (if bs = [] then 0 else gap + lineExtent gap bs)

theorem lineEnds_cons (gap b c : Int) (bs : List Int) :
    lineEnds gap (b :: bs) c = (c + b) :: lineEnds gap bs (c + b + gap) := rfl

theorem lineExtent_cons (gap b : Int) (bs : List Int) :
    lineExtent gap (b :: bs) = b + (if bs = [] then 0 else gap + lineExtent gap bs) := rfl

/-- Two neighbours on one line: the second starts exactly one gap after the first ends, so with a
nonnegative gap the intervals are ordered and never overlap. -/
theorem placeX_adjacent (gap b c : Int) (bs : List Int) (l prev : Nat) (ls : List Nat)
    (cursor : Int) :
    placeX gap (b :: c :: bs) (l :: l :: ls) prev cursor =
      (if l = prev then cursor else 0) :: ((if l = prev then cursor else 0) + b + gap) ::
        placeX gap bs ls l ((if l = prev then cursor else 0) + b + gap + c + gap) := by
  simp [placeX]

theorem placeX_ordered (gap b c : Int) (bs : List Int) (l prev : Nat) (ls : List Nat)
    (cursor : Int) (hg : 0 ≤ gap) :
    ∃ s t : Int, ∃ rest : List Int,
      placeX gap (b :: c :: bs) (l :: l :: ls) prev cursor = s :: t :: rest ∧ s + b ≤ t := by
  refine ⟨_, _, _, placeX_adjacent gap b c bs l prev ls cursor, ?_⟩
  omega

theorem lineExtent_nonneg (gap : Int) (hg : 0 ≤ gap) :
    ∀ bs : List Int, (∀ b ∈ bs, 0 ≤ b) → 0 ≤ lineExtent gap bs := by
  intro bs
  induction bs with
  | nil =>
      intro _
      simp [lineExtent]
  | cons b bs ih =>
      intro h
      have hb : 0 ≤ b := h b (by simp)
      have ih' := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
      rw [lineExtent_cons]
      by_cases he : bs = []
      · rw [ite_eq_left he]
        omega
      · rw [ite_eq_right he]
        omega

/-- Every end edge of a line lies within its start plus the line's used extent. -/
theorem lineEnds_le (gap : Int) (hg : 0 ≤ gap) (bs : List Int) :
    (∀ b ∈ bs, 0 ≤ b) → ∀ (c e : Int), e ∈ lineEnds gap bs c → e ≤ c + lineExtent gap bs := by
  induction bs with
  | nil =>
      intro _ c e he
      simp [lineEnds] at he
  | cons b bs ih =>
      intro h c e he
      have hb : 0 ≤ b := h b (by simp)
      have hall : ∀ x ∈ bs, 0 ≤ x := fun x hx => h x (List.mem_cons_of_mem _ hx)
      have hext := lineExtent_nonneg gap hg bs hall
      rw [lineEnds_cons, List.mem_cons] at he
      rw [lineExtent_cons]
      by_cases hbs : bs = []
      · subst hbs
        rcases he with he | he
        · rw [ite_eq_left (rfl : ([] : List Int) = [])]
          omega
        · simp [lineEnds] at he
      · rw [ite_eq_right hbs]
        rcases he with he | he
        · omega
        · have := ih hall (c + b + gap) e he
          omega

/-- Conditional containment: when the line's reservation fits the inner span, every child ends
inside it. -/
theorem line_contained (gap : Int) (hg : 0 ≤ gap) (bs : List Int) (hb : ∀ b ∈ bs, 0 ≤ b)
    (inner : Int) (hfit : lineExtent gap bs ≤ inner) : ∀ e ∈ lineEnds gap bs 0, e ≤ inner := by
  intro e he
  have := lineEnds_le gap hg bs hb 0 e he
  omega

/-! ## Early exit -/

/-- Running comparison with early exit, as `level_fits`. -/
def earlyFits (limit : Int) : Int → List Int → Bool
  | _, [] => true
  | acc, x :: xs => if limit < acc + x then false else earlyFits limit (acc + x) xs

theorem sum_nonneg_list (xs : List Int) (h : ∀ x ∈ xs, 0 ≤ x) : 0 ≤ xs.sum := by
  induction xs with
  | nil => simp
  | cons y ys ih =>
      have hy : 0 ≤ y := h y (by simp)
      have hys : 0 ≤ ys.sum := ih (fun z hz => h z (by simp [hz]))
      simp only [List.sum_cons]
      omega

/-- The early exit equals the full comparison for nonnegative terms. -/
theorem earlyFits_iff (limit : Int) (xs : List Int) :
    ∀ acc : Int, acc ≤ limit → (∀ x ∈ xs, 0 ≤ x) →
      (earlyFits limit acc xs = true ↔ acc + xs.sum ≤ limit) := by
  induction xs with
  | nil =>
      intro acc hacc _
      simpa [earlyFits] using hacc
  | cons x xs ih =>
      intro acc hacc hnn
      have hx : 0 ≤ x := hnn x (by simp)
      have hxs : ∀ y ∈ xs, 0 ≤ y := fun y hy => hnn y (by simp [hy])
      have hs : 0 ≤ xs.sum := sum_nonneg_list xs hxs
      simp only [earlyFits, List.sum_cons]
      by_cases hlt : limit < acc + x
      · simp [hlt]
        omega
      · simp [hlt]
        have h2 := ih (acc + x) (by omega) hxs
        rw [h2]
        omega

/-! ## Prefix differences -/

/-- Shares of residual `r` over weights with preceding weight `p`, as the production loop. -/
def prefixShares (r w : Int) : Int → List Int → List Int
  | _, [] => []
  | p, x :: xs => (r * (p + x) / w - r * p / w) :: prefixShares r w (p + x) xs

/-- The shares telescope: their sum is exactly the first prefix quotient difference, so with
the total weight it is the whole residual. -/
theorem prefixShares_sum (r w : Int) (xs : List Int) :
    ∀ p : Int, (prefixShares r w p xs).sum = r * (p + xs.sum) / w - r * p / w := by
  induction xs with
  | nil =>
      intro p
      simp [prefixShares]
  | cons x xs ih =>
      intro p
      unfold prefixShares
      simp only [List.sum_cons]
      rw [ih (p + x)]
      have e : p + x + xs.sum = p + (x + xs.sum) := by omega
      rw [e]
      omega

theorem prefixShares_total (r w : Int) (xs : List Int) (hw : xs.sum = w) (hpos : 0 < w) :
    (prefixShares r w 0 xs).sum = r := by
  rw [prefixShares_sum]
  subst hw
  simp only [Int.zero_add, Int.mul_zero]
  have : r * xs.sum / xs.sum = r := Int.mul_ediv_cancel r (by omega)
  rw [this]
  simp

/-! ## Water level search, saturation and shares -/

/-- Spend at level `p / q`: each valid (capacity, weight) pair takes `min (q*cap) (p*weight)`. -/
def terms (p q : Int) : List (Int × Int) → List Int
  | [] => []
  | c :: cs => if 0 < c.1 ∧ 0 < c.2 then min (q * c.1) (p * c.2) :: terms p q cs else terms p q cs

theorem terms_cons (p q : Int) (c : Int × Int) (cs : List (Int × Int)) :
    terms p q (c :: cs) =
      if 0 < c.1 ∧ 0 < c.2 then min (q * c.1) (p * c.2) :: terms p q cs else terms p q cs := rfl

def fits (p q t : Int) (cw : List (Int × Int)) : Bool :=
  earlyFits (q * t) 0 (terms p q cw)

/-- Greatest `u` in `[0, hi]` with `fits u`, by upper-mid bisection. -/
def search (cw : List (Int × Int)) (t : Int) : Nat → Int → Int → Int
  | 0, lo, _ => lo
  | fuel + 1, lo, hi =>
      if lo < hi then
        let mid := lo + (hi - lo + 1) / 2
        if fits mid 65536 t cw then search cw t fuel mid hi else search cw t fuel lo (mid - 1)
      else lo

/-- A valid child whose breakpoint `cap / weight` lies strictly inside the open grid cell
`(u / 65536, (u + 1) / 65536)`. -/
def inCell (u : Int) (c : Int × Int) : Bool :=
  decide (0 < c.1 ∧ 0 < c.2 ∧ u * c.2 < c.1 * 65536 ∧ c.1 * 65536 < (u + 1) * c.2)

/-- Choice between the grid level `u / 65536` and the located breakpoint. -/
def pick (u t : Int) (cw : List (Int × Int)) : Option (Int × Int) → Int × Int
  | some c => if fits c.1 c.2 t cw then (c.1, c.2) else (u, 65536)
  | none => (u, 65536)

/-- The level `p / q` for the grid result `u`: the grid level, or the single breakpoint inside
the open grid cell when the water level reaches it. -/
def levelAt (cw : List (Int × Int)) (t u : Int) : Int × Int :=
  if u = 65536 * t then (u, 65536) else pick u t cw (cw.find? (inCell u))

/-- The level `p / q`, as `level_of` of the production code. -/
def levelOf (cw : List (Int × Int)) (t : Int) : Int × Int :=
  levelAt cw t (search cw t 64 0 (65536 * t))

/-! ### Search: early exit equivalence, monotonicity, maximality and bracket -/

theorem terms_nonneg (p q : Int) (hp : 0 ≤ p) (hq : 0 ≤ q) :
    ∀ cw : List (Int × Int), ∀ x ∈ terms p q cw, 0 ≤ x := by
  intro cw
  induction cw with
  | nil =>
      intro x hx
      simp [terms] at hx
  | cons c cs ih =>
      intro x hx
      rw [terms_cons] at hx
      by_cases hc : 0 < c.1 ∧ 0 < c.2
      · rw [ite_eq_left hc, List.mem_cons] at hx
        rcases hx with hx | hx
        · have h1 : 0 ≤ q * c.1 := Int.mul_nonneg hq (Int.le_of_lt hc.1)
          have h2 : 0 ≤ p * c.2 := Int.mul_nonneg hp (Int.le_of_lt hc.2)
          omega
        · exact ih x hx
      · rw [ite_eq_right hc] at hx
        exact ih x hx

/-- The early exit of `level_fits` equals the full comparison of the spend with `q * t`. -/
theorem fits_iff (p q t : Int) (hp : 0 ≤ p) (hq : 0 ≤ q) (ht : 0 ≤ t)
    (cw : List (Int × Int)) :
    fits p q t cw = true ↔ (terms p q cw).sum ≤ q * t := by
  unfold fits
  have h := earlyFits_iff (q * t) (terms p q cw) 0 (Int.mul_nonneg hq ht)
    (terms_nonneg p q hp hq cw)
  simpa using h

/-- The spend is monotone in the level. -/
theorem terms_sum_mono (q a b : Int) (hab : a ≤ b) :
    ∀ cw : List (Int × Int), (terms a q cw).sum ≤ (terms b q cw).sum := by
  intro cw
  induction cw with
  | nil => simp [terms]
  | cons c cs ih =>
      rw [terms_cons, terms_cons]
      by_cases hc : 0 < c.1 ∧ 0 < c.2
      · rw [ite_eq_left hc, ite_eq_left hc, List.sum_cons, List.sum_cons]
        have h : a * c.2 ≤ b * c.2 := Int.mul_le_mul_of_nonneg_right hab (Int.le_of_lt hc.2)
        omega
      · rw [ite_eq_right hc, ite_eq_right hc]
        exact ih

theorem fits_mono (q t : Int) (hq : 0 ≤ q) (ht : 0 ≤ t) (cw : List (Int × Int))
    (a b : Int) (ha : 0 ≤ a) (hab : a ≤ b) :
    fits b q t cw = true → fits a q t cw = true := by
  intro h
  have hb : 0 ≤ b := by omega
  rw [fits_iff b q t hb hq ht] at h
  rw [fits_iff a q t ha hq ht]
  have := terms_sum_mono q a b hab cw
  omega

/-- The bisection ends on a boundary: the result fits and is either the upper limit or the next
level does not fit. The fuel hypothesis (`hi - lo < 2^fuel`) is the halving bound. -/
theorem search_max (cw : List (Int × Int)) (t : Int) :
    ∀ (fuel : Nat) (lo hi : Int), lo ≤ hi → fits lo 65536 t cw = true → hi - lo < 2 ^ fuel →
      lo ≤ search cw t fuel lo hi ∧ search cw t fuel lo hi ≤ hi ∧
      fits (search cw t fuel lo hi) 65536 t cw = true ∧
      (search cw t fuel lo hi = hi ∨ fits (search cw t fuel lo hi + 1) 65536 t cw = false) := by
  intro fuel
  induction fuel with
  | zero =>
      intro lo hi hle hf hd
      have h1 : hi - lo < 1 := by simpa using hd
      have e : search cw t 0 lo hi = lo := by simp [search]
      rw [e]
      exact ⟨by omega, hle, hf, Or.inl (by omega)⟩
  | succ fuel ih =>
      intro lo hi hle hf hd
      have hpow : (2 : Int) ^ (fuel + 1) = 2 * 2 ^ fuel := by
        rw [Int.pow_succ]
        omega
      have hd' : hi - lo < 2 * 2 ^ fuel := by
        rw [← hpow]
        exact hd
      by_cases hlt : lo < hi
      · have hmid_gt : lo < lo + (hi - lo + 1) / 2 := by omega
        have hmid_le : lo + (hi - lo + 1) / 2 ≤ hi := by omega
        by_cases hm : fits (lo + (hi - lo + 1) / 2) 65536 t cw = true
        · have e : search cw t (fuel + 1) lo hi =
              search cw t fuel (lo + (hi - lo + 1) / 2) hi := by
            simp [search, hlt, hm]
          rw [e]
          obtain ⟨a, b, c, d⟩ := ih (lo + (hi - lo + 1) / 2) hi hmid_le hm (by omega)
          exact ⟨by omega, b, c, d⟩
        · have e : search cw t (fuel + 1) lo hi =
              search cw t fuel lo (lo + (hi - lo + 1) / 2 - 1) := by
            simp [search, hlt, hm]
          rw [e]
          have hmf : fits (lo + (hi - lo + 1) / 2) 65536 t cw = false := by simpa using hm
          obtain ⟨a, b, c, d⟩ := ih lo (lo + (hi - lo + 1) / 2 - 1) (by omega) hf (by omega)
          refine ⟨a, by omega, c, ?_⟩
          right
          rcases d with d | d
          · have e2 : search cw t fuel lo (lo + (hi - lo + 1) / 2 - 1) + 1 =
                lo + (hi - lo + 1) / 2 := by omega
            rw [e2]
            exact hmf
          · exact d
      · have e : search cw t (fuel + 1) lo hi = lo := by simp [search, hlt]
        rw [e]
        exact ⟨by omega, hle, hf, Or.inl (by omega)⟩

/-- Maximality: with the monotone spend, no level above the result up to the limit fits. -/
theorem search_greatest (cw : List (Int × Int)) (t : Int) (ht : 0 ≤ t) (fuel : Nat)
    (lo hi : Int) (hlo : 0 ≤ lo) (hle : lo ≤ hi) (hf : fits lo 65536 t cw = true)
    (hd : hi - lo < 2 ^ fuel) :
    ∀ u : Int, search cw t fuel lo hi < u → u ≤ hi → fits u 65536 t cw = false := by
  intro u hu huh
  obtain ⟨h0, h1, _h2, h3⟩ := search_max cw t fuel lo hi hle hf hd
  by_cases hu1 : fits u 65536 t cw = true
  · exfalso
    have hm := fits_mono 65536 t (by omega) ht cw (search cw t fuel lo hi + 1) u (by omega)
      (by omega) hu1
    rcases h3 with h3 | h3
    · omega
    · rw [h3] at hm
      simp at hm
  · simpa using hu1

/-- Bracket: the spend at the result is within the target and, unless the result is the upper
limit, the spend one grid step higher exceeds it: `S(u/D) <= T < S((u+1)/D)` with `D = 65536`. -/
theorem search_bracket (cw : List (Int × Int)) (t : Int) (ht : 0 ≤ t) (fuel : Nat)
    (lo hi : Int) (hlo : 0 ≤ lo) (hle : lo ≤ hi) (hf : fits lo 65536 t cw = true)
    (hd : hi - lo < 2 ^ fuel) :
    (terms (search cw t fuel lo hi) 65536 cw).sum ≤ 65536 * t ∧
    (search cw t fuel lo hi = hi ∨
      65536 * t < (terms (search cw t fuel lo hi + 1) 65536 cw).sum) := by
  obtain ⟨h0, _h1, h2, h3⟩ := search_max cw t fuel lo hi hle hf hd
  refine ⟨(fits_iff _ 65536 t (by omega) (by omega) ht cw).1 h2, ?_⟩
  rcases h3 with h3 | h3
  · exact Or.inl h3
  · right
    have hn : ¬ (terms (search cw t fuel lo hi + 1) 65536 cw).sum ≤ 65536 * t := by
      intro hle2
      have h4 := (fits_iff (search cw t fuel lo hi + 1) 65536 t (by omega) (by omega) ht cw).2 hle2
      rw [h3] at h4
      simp at h4
    omega

/-! ### Breakpoint separation -/

/-- Weights are at most 255, so two breakpoints `a/b` and `c/d` closer than one grid step
`1/65536` must be equal, because distinct fractions differ by at least `1/(b*d) >= 1/65025`
and `65025 < 65536`. Stated on cross products: both lying strictly inside the same open grid cell
forces `a*d = c*b`. -/
theorem breakpoints_separated (u a b c d : Int) (hb : 0 < b) (hb' : b ≤ 255) (hd : 0 < d)
    (hd' : d ≤ 255) (h1 : u * b < a * 65536) (h2 : a * 65536 < (u + 1) * b)
    (h3 : u * d < c * 65536) (h4 : c * 65536 < (u + 1) * d) : a * d = c * b := by
  have x1 := Int.mul_lt_mul_of_pos_right h2 hd
  have x2 := Int.mul_lt_mul_of_pos_right h3 hb
  have x3 := Int.mul_lt_mul_of_pos_right h4 hb
  have x4 := Int.mul_lt_mul_of_pos_right h1 hd
  have e1 : a * 65536 * d = a * d * 65536 := Int.mul_right_comm a 65536 d
  have e2 : (u + 1) * b * d = u * (b * d) + b * d := by
    rw [Int.add_mul, Int.add_mul, Int.one_mul, Int.mul_assoc]
  have e3 : u * d * b = u * (b * d) := by
    rw [Int.mul_assoc, Int.mul_comm d b]
  have e4 : c * 65536 * b = c * b * 65536 := Int.mul_right_comm c 65536 b
  have e5 : (u + 1) * d * b = u * (b * d) + b * d := by
    rw [Int.add_mul, Int.add_mul, Int.one_mul, Int.mul_assoc, Int.mul_comm d b]
  have e6 : u * b * d = u * (b * d) := Int.mul_assoc u b d
  have hz : b * d ≤ 255 * 255 := Int.mul_le_mul hb' hd' (Int.le_of_lt hd) (by omega)
  omega

/-! ### Saturation, assignment, spending -/

def isSat (p q : Int) (c : Int × Int) : Bool :=
  decide (0 < c.1 ∧ 0 < c.2 ∧ c.1 * q ≤ p * c.2)

theorem isSat_iff (p q : Int) (c : Int × Int) :
    isSat p q c = true ↔ (0 < c.1 ∧ 0 < c.2 ∧ c.1 * q ≤ p * c.2) := by
  unfold isSat
  simp

/-- Exact saturated-set selection, including ties: a valid child saturates exactly when its
breakpoint `cap/weight` is at or below the level `p/q`. -/
theorem isSat_tie (p q : Int) (c : Int × Int) (h1 : 0 < c.1) (h2 : 0 < c.2)
    (h : c.1 * q = p * c.2) : isSat p q c = true :=
  (isSat_iff p q c).2 ⟨h1, h2, by omega⟩

theorem isSat_false_of_lt (p q : Int) (c : Int × Int) (h : p * c.2 < c.1 * q) :
    isSat p q c = false := by
  by_cases hs : isSat p q c = true
  · have := (isSat_iff p q c).1 hs
    exfalso
    omega
  · simpa using hs

def assign (p q r w : Int) : List (Int × Int) → Int → List Int
  | [], _ => []
  | c :: cs, pre =>
      if decide (0 < c.1 ∧ 0 < c.2) then
        if isSat p q c then c.1 :: assign p q r w cs pre
        else (r * (pre + c.2) / w - r * pre / w) :: assign p q r w cs (pre + c.2)
      else 0 :: assign p q r w cs pre

/-- Capacities of saturated children. -/
def satCap (p q : Int) : List (Int × Int) → Int
  | [] => 0
  | c :: cs => (if isSat p q c then c.1 else 0) + satCap p q cs

/-- Weights of valid children that are not saturated. -/
def restW (p q : Int) : List (Int × Int) → Int
  | [] => 0
  | c :: cs => (if decide (0 < c.1 ∧ 0 < c.2) && !isSat p q c then c.2 else 0) + restW p q cs

theorem assign_cons (p q r w : Int) (c : Int × Int) (cs : List (Int × Int)) (pre : Int) :
    assign p q r w (c :: cs) pre =
      if decide (0 < c.1 ∧ 0 < c.2) then
        if isSat p q c then c.1 :: assign p q r w cs pre
        else (r * (pre + c.2) / w - r * pre / w) :: assign p q r w cs (pre + c.2)
      else 0 :: assign p q r w cs pre := rfl

theorem satCap_cons (p q : Int) (c : Int × Int) (cs : List (Int × Int)) :
    satCap p q (c :: cs) = (if isSat p q c then c.1 else 0) + satCap p q cs := rfl

theorem restW_cons (p q : Int) (c : Int × Int) (cs : List (Int × Int)) :
    restW p q (c :: cs) =
      (if decide (0 < c.1 ∧ 0 < c.2) && !isSat p q c then c.2 else 0) + restW p q cs := rfl

/-- A child with zero weight or zero capacity is fixed at zero. -/
theorem assign_fixed_zero (p q r w : Int) (c : Int × Int) (cs : List (Int × Int)) (pre : Int)
    (hv : ¬ (0 < c.1 ∧ 0 < c.2)) :
    assign p q r w (c :: cs) pre = 0 :: assign p q r w cs pre := by
  rw [assign_cons, decide_eq_false hv]
  simp

/-- A saturated child receives exactly its capacity, never more. -/
theorem assign_sat_cap (p q r w : Int) (c : Int × Int) (cs : List (Int × Int)) (pre : Int)
    (hs : isSat p q c = true) :
    assign p q r w (c :: cs) pre = c.1 :: assign p q r w cs pre := by
  have h := (isSat_iff p q c).1 hs
  have hv : 0 < c.1 ∧ 0 < c.2 := ⟨h.1, h.2.1⟩
  rw [assign_cons, decide_eq_true hv]
  simp [hs]

theorem assign_length (p q r w : Int) (cw : List (Int × Int)) :
    ∀ pre : Int, (assign p q r w cw pre).length = cw.length := by
  induction cw with
  | nil =>
      intro pre
      simp [assign]
  | cons c cs ih =>
      intro pre
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · rw [assign_cons, decide_eq_true hv]
        by_cases hs : isSat p q c = true
        · simp [hs, ih]
        · simp [hs, ih]
      · rw [assign_fixed_zero p q r w c cs pre hv]
        simp [ih]

/-- Spending: the assigned shares sum to the saturated capacities plus the telescoped prefix
difference over the remaining weights. -/
theorem assign_sum (p q r w : Int) (cw : List (Int × Int)) :
    ∀ pre : Int, (assign p q r w cw pre).sum =
      satCap p q cw + (r * (pre + restW p q cw) / w - r * pre / w) := by
  induction cw with
  | nil =>
      intro pre
      simp [assign, satCap, restW]
  | cons c cs ih =>
      intro pre
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have hd : decide (0 < c.1 ∧ 0 < c.2) = true := decide_eq_true hv
        by_cases hs : isSat p q c = true
        · have h1 : assign p q r w (c :: cs) pre = c.1 :: assign p q r w cs pre :=
            assign_sat_cap p q r w c cs pre hs
          have h2 : satCap p q (c :: cs) = c.1 + satCap p q cs := by
            rw [satCap_cons, hs]
            simp
          have h3 : restW p q (c :: cs) = restW p q cs := by
            rw [restW_cons, hd, hs]
            simp
          rw [h1, h2, h3, List.sum_cons, ih pre]
          omega
        · have hs' : isSat p q c = false := by simpa using hs
          have h1 : assign p q r w (c :: cs) pre =
              (r * (pre + c.2) / w - r * pre / w) :: assign p q r w cs (pre + c.2) := by
            rw [assign_cons, hd]
            simp [hs]
          have h2 : satCap p q (c :: cs) = satCap p q cs := by
            rw [satCap_cons, hs']
            simp
          have h3 : restW p q (c :: cs) = c.2 + restW p q cs := by
            rw [restW_cons, hd, hs']
            simp
          have e : pre + c.2 + restW p q cs = pre + (c.2 + restW p q cs) := by omega
          rw [h1, h2, h3, List.sum_cons, ih (pre + c.2), e]
          omega
      · have h1 := assign_fixed_zero p q r w c cs pre hv
        have hd : decide (0 < c.1 ∧ 0 < c.2) = false := decide_eq_false hv
        have hs' : isSat p q c = false := by
          by_cases hs : isSat p q c = true
          · have h := (isSat_iff p q c).1 hs
            exact absurd ⟨h.1, h.2.1⟩ hv
          · simpa using hs
        have h2 : satCap p q (c :: cs) = satCap p q cs := by
          rw [satCap_cons, hs']
          simp
        have h3 : restW p q (c :: cs) = restW p q cs := by
          rw [restW_cons, hd, hs']
          simp
        rw [h1, h2, h3, List.sum_cons, ih pre]
        omega

/-- Zero deficit spending: when some weight is unsaturated and the residual is the target minus
the saturated capacities, the shares sum to the target exactly. -/
theorem assign_total (p q t : Int) (cw : List (Int × Int)) (hW : 0 < restW p q cw) :
    (assign p q (t - satCap p q cw) (restW p q cw) cw 0).sum = t := by
  rw [assign_sum]
  have h := Int.mul_ediv_cancel (t - satCap p q cw) (by omega : restW p q cw ≠ 0)
  have h0 : (t - satCap p q cw) * (0 + restW p q cw) / restW p q cw = t - satCap p q cw := by
    rw [Int.zero_add]
    exact h
  have h1 : (t - satCap p q cw) * 0 / restW p q cw = 0 := by simp
  omega

/-- With no unsaturated weight only the saturated capacities are spent (residual slack). -/
theorem assign_total_zero (p q r : Int) (cw : List (Int × Int)) (hW : restW p q cw = 0) :
    (assign p q r (restW p q cw) cw 0).sum = satCap p q cw := by
  rw [assign_sum, hW]
  simp

/-- Shares of `t` ticks over (capacity, weight) pairs, `0 < t < sum of capacities`. -/
def shares (cw : List (Int × Int)) (t : Int) : List Int :=
  let lv := levelOf cw t
  assign lv.1 lv.2 (t - satCap lv.1 lv.2 cw) (restW lv.1 lv.2 cw) cw 0

/-- The telescoping total on the production `shares` definition. -/
theorem shares_total (cw : List (Int × Int)) (t : Int)
    (hW : 0 < restW (levelOf cw t).1 (levelOf cw t).2 cw) : (shares cw t).sum = t :=
  assign_total (levelOf cw t).1 (levelOf cw t).2 t cw hW

theorem shares_length (cw : List (Int × Int)) (t : Int) : (shares cw t).length = cw.length := by
  unfold shares
  exact assign_length _ _ _ _ cw 0

/-! ## Water-filling level: exact saturated-set selection, level equation, bounds -/

section LevelProofs

-- Most hypotheses below are consumed by `omega` through the proof term; the unused-variable
-- linter cannot always see that, so it is switched off for this section only.
set_option linter.unusedVariables false

/-- Ring identities between products of integer variables. -/
macro "mulac" : tactic =>
  `(tactic| first | grind | (simp only [Int.mul_comm, Int.mul_assoc, Int.mul_left_comm]; done))

/-- Core Lean has no `by_contra`; this is the classical equivalent. -/
macro "by_contra " h:ident : tactic =>
  `(tactic| refine Classical.byContradiction fun $h => ?_)

theorem mul_lt_cancel (k a b : Int) (hk : 0 < k) (h : k * a < k * b) : a < b := by
  by_contra hn
  have h1 : k * b ≤ k * a := Int.mul_le_mul_of_nonneg_left (by omega) (Int.le_of_lt hk)
  omega

theorem mul_le_cancel (k a b : Int) (hk : 0 < k) (h : k * a ≤ k * b) : a ≤ b := by
  by_contra hn
  have h1 : k * b < k * a := Int.mul_lt_mul_of_pos_left (by omega) hk
  omega

/-- Total capacity of the valid children. -/
def totalCap : List (Int × Int) → Int
  | [] => 0
  | c :: cs => (if 0 < c.1 ∧ 0 < c.2 then c.1 else 0) + totalCap cs

theorem totalCap_valid (c : Int × Int) (cs : List (Int × Int)) (hv : 0 < c.1 ∧ 0 < c.2) :
    totalCap (c :: cs) = c.1 + totalCap cs := by
  show (if 0 < c.1 ∧ 0 < c.2 then c.1 else 0) + totalCap cs = c.1 + totalCap cs
  rw [ite_eq_left hv]

theorem totalCap_invalid (c : Int × Int) (cs : List (Int × Int)) (hv : ¬ (0 < c.1 ∧ 0 < c.2)) :
    totalCap (c :: cs) = totalCap cs := by
  show (if 0 < c.1 ∧ 0 < c.2 then c.1 else 0) + totalCap cs = totalCap cs
  rw [ite_eq_right hv, Int.zero_add]

theorem totalCap_nonneg : ∀ cw : List (Int × Int), 0 ≤ totalCap cw := by
  intro cw
  induction cw with
  | nil => simp [totalCap]
  | cons c cs ih =>
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have := totalCap_valid c cs hv
        omega
      · have := totalCap_invalid c cs hv
        omega

/-! ### Saturation bookkeeping -/

theorem isSat_false_of_invalid (p q : Int) (c : Int × Int) (hv : ¬ (0 < c.1 ∧ 0 < c.2)) :
    isSat p q c = false := by
  by_cases hs : isSat p q c = true
  · have h := (isSat_iff p q c).1 hs
    exact absurd ⟨h.1, h.2.1⟩ hv
  · simpa using hs

/-- A valid child that is not saturated lies strictly above the level. -/
theorem isSat_false_lt (p q : Int) (c : Int × Int) (h1 : 0 < c.1) (h2 : 0 < c.2)
    (hs : isSat p q c = false) : p * c.2 < c.1 * q := by
  by_contra hn
  have h : isSat p q c = true := (isSat_iff p q c).2 ⟨h1, h2, by omega⟩
  rw [hs] at h
  simp at h

theorem satCap_sat (p q : Int) (c : Int × Int) (cs : List (Int × Int))
    (hs : isSat p q c = true) : satCap p q (c :: cs) = c.1 + satCap p q cs := by
  rw [satCap_cons, hs]
  simp

theorem satCap_nosat (p q : Int) (c : Int × Int) (cs : List (Int × Int))
    (hs : isSat p q c = false) : satCap p q (c :: cs) = satCap p q cs := by
  rw [satCap_cons, hs]
  simp

theorem restW_sat (p q : Int) (c : Int × Int) (cs : List (Int × Int)) (hv : 0 < c.1 ∧ 0 < c.2)
    (hs : isSat p q c = true) : restW p q (c :: cs) = restW p q cs := by
  rw [restW_cons, decide_eq_true hv, hs]
  simp

theorem restW_unsat (p q : Int) (c : Int × Int) (cs : List (Int × Int)) (hv : 0 < c.1 ∧ 0 < c.2)
    (hs : isSat p q c = false) : restW p q (c :: cs) = c.2 + restW p q cs := by
  rw [restW_cons, decide_eq_true hv, hs]
  simp

theorem restW_invalid (p q : Int) (c : Int × Int) (cs : List (Int × Int))
    (hv : ¬ (0 < c.1 ∧ 0 < c.2)) (hs : isSat p q c = false) :
    restW p q (c :: cs) = restW p q cs := by
  rw [restW_cons, decide_eq_false hv, hs]
  simp

theorem restW_nonneg (p q : Int) : ∀ cw : List (Int × Int), 0 ≤ restW p q cw := by
  intro cw
  induction cw with
  | nil => simp [restW]
  | cons c cs ih =>
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · by_cases hs : isSat p q c = true
        · have := restW_sat p q c cs hv hs
          omega
        · have hs' : isSat p q c = false := by simpa using hs
          have := restW_unsat p q c cs hv hs'
          have := hv.2
          omega
      · have := restW_invalid p q c cs hv (isSat_false_of_invalid p q c hv)
        omega

/-- Without unsaturated weight every valid child is saturated, so the saturated capacities are
the whole capacity. -/
theorem restW_zero_total (p q : Int) :
    ∀ cw : List (Int × Int), restW p q cw = 0 → satCap p q cw = totalCap cw := by
  intro cw
  induction cw with
  | nil =>
      intro _
      simp [satCap, totalCap]
  | cons c cs ih =>
      intro h
      have hnn := restW_nonneg p q cs
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · by_cases hs : isSat p q c = true
        · have e1 := restW_sat p q c cs hv hs
          have e2 := satCap_sat p q c cs hs
          have e3 := totalCap_valid c cs hv
          have := ih (by omega)
          omega
        · have hs' : isSat p q c = false := by simpa using hs
          have e1 := restW_unsat p q c cs hv hs'
          have := hv.2
          omega
      · have hs' := isSat_false_of_invalid p q c hv
        have e1 := restW_invalid p q c cs hv hs'
        have e2 := satCap_nosat p q c cs hs'
        have e3 := totalCap_invalid c cs hv
        have := ih (by omega)
        omega

/-! ### Spend identity at an arbitrary level -/

/-- At a level `pH / qH` that classifies every valid child as the level `p / q` does (saturated
children at or below it, the others at or above it), the spend splits into the saturated
capacities and the unsaturated weights of `p / q`. -/
theorem terms_sum_split (p q pH qH : Int) :
    ∀ cw : List (Int × Int),
      (∀ c ∈ cw, 0 < c.1 → 0 < c.2 →
        (isSat p q c = true → c.1 * qH ≤ pH * c.2) ∧
        (isSat p q c = false → pH * c.2 ≤ c.1 * qH)) →
      (terms pH qH cw).sum = qH * satCap p q cw + pH * restW p q cw := by
  intro cw
  induction cw with
  | nil =>
      intro _
      simp [terms, satCap, restW]
  | cons c cs ih =>
      intro h
      have ih' := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have hc := h c (by simp) hv.1 hv.2
        have e : (terms pH qH (c :: cs)).sum =
            min (qH * c.1) (pH * c.2) + (terms pH qH cs).sum := by
          rw [terms_cons, ite_eq_left hv, List.sum_cons]
        have m2 : qH * c.1 = c.1 * qH := Int.mul_comm _ _
        by_cases hs : isSat p q c = true
        · have h1 := hc.1 hs
          have e1 := satCap_sat p q c cs hs
          have e2 := restW_sat p q c cs hv hs
          have m1 : qH * (c.1 + satCap p q cs) = qH * c.1 + qH * satCap p q cs :=
            Int.mul_add _ _ _
          rw [e, ih', e1, e2, m1]
          omega
        · have hs' : isSat p q c = false := by simpa using hs
          have h1 := hc.2 hs'
          have e1 := satCap_nosat p q c cs hs'
          have e2 := restW_unsat p q c cs hv hs'
          have m1 : pH * (c.2 + restW p q cs) = pH * c.2 + pH * restW p q cs :=
            Int.mul_add _ _ _
          rw [e, ih', e1, e2, m1]
          omega
      · have hs' := isSat_false_of_invalid p q c hv
        have e : (terms pH qH (c :: cs)).sum = (terms pH qH cs).sum := by
          rw [terms_cons, ite_eq_right hv]
        have e1 := satCap_nosat p q c cs hs'
        have e2 := restW_invalid p q c cs hv hs'
        rw [e, ih', e1, e2]

theorem sat_cond_self (p q : Int) (cw : List (Int × Int)) :
    ∀ c ∈ cw, 0 < c.1 → 0 < c.2 →
      (isSat p q c = true → c.1 * q ≤ p * c.2) ∧ (isSat p q c = false → p * c.2 ≤ c.1 * q) := by
  intro c _ h1 h2
  exact ⟨fun hs => ((isSat_iff p q c).1 hs).2.2,
    fun hs => Int.le_of_lt (isSat_false_lt p q c h1 h2 hs)⟩

theorem terms_zero_sum (q : Int) (hq : 0 ≤ q) :
    ∀ cw : List (Int × Int), (terms 0 q cw).sum = 0 := by
  intro cw
  induction cw with
  | nil => simp [terms]
  | cons c cs ih =>
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have e : (terms 0 q (c :: cs)).sum = min (q * c.1) (0 * c.2) + (terms 0 q cs).sum := by
          rw [terms_cons, ite_eq_left hv, List.sum_cons]
        have h2 : 0 ≤ q * c.1 := Int.mul_nonneg hq (Int.le_of_lt hv.1)
        omega
      · have e : (terms 0 q (c :: cs)).sum = (terms 0 q cs).sum := by
          rw [terms_cons, ite_eq_right hv]
        omega

/-- At level `t` (`D = 65536`) the spend reaches `D * t` whenever `t` is within the capacity: each
valid term is at least `D * min cap t` because every weight is at least one. -/
theorem terms_sum_lower (D t : Int) (hD : 0 < D) (ht : 0 ≤ t) :
    ∀ (cw : List (Int × Int)) (M : Int), M ≤ totalCap cw → M ≤ t →
      D * M ≤ (terms (D * t) D cw).sum := by
  intro cw
  induction cw with
  | nil =>
      intro M hM _
      have h0 : totalCap [] = 0 := rfl
      have h1 : (terms (D * t) D []).sum = 0 := by simp [terms]
      have h2 : D * M ≤ D * 0 := Int.mul_le_mul_of_nonneg_left (by omega) (Int.le_of_lt hD)
      have h3 : D * 0 = 0 := Int.mul_zero D
      omega
  | cons c cs ih =>
      intro M hM hMt
      have hnn : 0 ≤ (terms (D * t) D cs).sum :=
        sum_nonneg_list _
          (terms_nonneg (D * t) D (Int.mul_nonneg (Int.le_of_lt hD) ht) (Int.le_of_lt hD) cs)
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have e : (terms (D * t) D (c :: cs)).sum =
            min (D * c.1) (D * t * c.2) + (terms (D * t) D cs).sum := by
          rw [terms_cons, ite_eq_left hv, List.sum_cons]
        have hT : totalCap (c :: cs) = c.1 + totalCap cs := totalCap_valid c cs hv
        have ih' := ih (M - c.1) (by omega) (by omega)
        have m1 : D * (M - c.1) = D * M - D * c.1 := Int.mul_sub D M c.1
        have m2 : D * M ≤ D * t := Int.mul_le_mul_of_nonneg_left hMt (Int.le_of_lt hD)
        have m3 : D * t * 1 ≤ D * t * c.2 :=
          Int.mul_le_mul_of_nonneg_left (by omega) (Int.mul_nonneg (Int.le_of_lt hD) ht)
        have m4 : D * t * 1 = D * t := Int.mul_one _
        omega
      · have e : (terms (D * t) D (c :: cs)).sum = (terms (D * t) D cs).sum := by
          rw [terms_cons, ite_eq_right hv]
        have hT : totalCap (c :: cs) = totalCap cs := totalCap_invalid c cs hv
        have := ih M (by omega) hMt
        omega

/-! ### The level equation and the saturated-set selection -/

/-- What the chosen level `p / q` guarantees, with `R = t - satCap` and `W = restW`:
nonnegative residual, positive unsaturated weight and exact saturated-set selection with ties
(`cap / weight <= R / W` exactly for saturated children, `R / W < cap / weight` for the others). -/
def LevelOK (cw : List (Int × Int)) (t p q : Int) : Prop :=
  0 ≤ p ∧ 0 < q ∧ (terms p q cw).sum ≤ q * t ∧ satCap p q cw ≤ t ∧ 0 < restW p q cw ∧
  ∀ c ∈ cw, 0 < c.1 → 0 < c.2 →
    (isSat p q c = true → c.1 * restW p q cw ≤ (t - satCap p q cw) * c.2) ∧
    (isSat p q c = false → (t - satCap p q cw) * c.2 < c.1 * restW p q cw)

theorem level_arith (p q pH qH t X W : Int) (hq : 0 < q) (hqH : 0 < qH) (hp : 0 ≤ p)
    (hW0 : 0 ≤ W) (h1 : q * X + p * W ≤ q * t) (h2 : qH * t < qH * X + pH * W) :
    X ≤ t ∧ 0 < W ∧ p * W ≤ q * (t - X) ∧ qH * (t - X) < pH * W := by
  have e1 : q * (t - X) = q * t - q * X := Int.mul_sub q t X
  have e2 : qH * (t - X) = qH * t - qH * X := Int.mul_sub qH t X
  have hpW : 0 ≤ p * W := Int.mul_nonneg hp hW0
  have hX : X ≤ t := by
    by_contra hn
    have h3 : q * t < q * X := Int.mul_lt_mul_of_pos_left (by omega) hq
    omega
  have hR : 0 ≤ qH * (t - X) := Int.mul_nonneg (Int.le_of_lt hqH) (by omega)
  have hWp : 0 < W := by
    by_contra hn
    have hW : W = 0 := by omega
    subst hW
    have h4 : pH * 0 = 0 := Int.mul_zero pH
    omega
  exact ⟨hX, hWp, by omega, by omega⟩

theorem child_sat (p q c1 c2 R W : Int) (hq : 0 < q) (hc2 : 0 < c2) (hW : 0 ≤ W)
    (hsat : c1 * q ≤ p * c2) (hl : p * W ≤ q * R) : c1 * W ≤ R * c2 := by
  have A : c1 * q * W ≤ p * c2 * W := Int.mul_le_mul_of_nonneg_right hsat hW
  have B : c2 * (p * W) ≤ c2 * (q * R) := Int.mul_le_mul_of_nonneg_left hl (Int.le_of_lt hc2)
  have e1 : q * (c1 * W) = c1 * q * W := by mulac
  have e2 : p * c2 * W = c2 * (p * W) := by mulac
  have e3 : c2 * (q * R) = q * (R * c2) := by mulac
  exact mul_le_cancel q _ _ hq (by omega)

theorem child_unsat (pH qH c1 c2 R W : Int) (hW : 0 < W) (hc2 : 0 < c2) (hqH : 0 < qH)
    (hu : pH * c2 ≤ c1 * qH) (hlt : qH * R < pH * W) : R * c2 < c1 * W := by
  have A : c2 * (qH * R) < c2 * (pH * W) := Int.mul_lt_mul_of_pos_left hlt hc2
  have B : W * (pH * c2) ≤ W * (c1 * qH) :=
    Int.mul_le_mul_of_nonneg_left hu (Int.le_of_lt hW)
  have e1 : qH * (R * c2) = c2 * (qH * R) := by mulac
  have e2 : c2 * (pH * W) = W * (pH * c2) := by mulac
  have e3 : W * (c1 * qH) = qH * (c1 * W) := by mulac
  exact mul_lt_cancel qH _ _ hqH (by omega)

/-- Moving a saturated child's breakpoint test from level `p / q` up to `pH / qH`. -/
theorem sat_up (p q pH qH c1 c2 : Int) (hq : 0 < q) (hqH : 0 < qH) (hc2 : 0 < c2)
    (hord : p * qH ≤ pH * q) (hsat : c1 * q ≤ p * c2) : c1 * qH ≤ pH * c2 := by
  have A : c1 * q * qH ≤ p * c2 * qH := Int.mul_le_mul_of_nonneg_right hsat (Int.le_of_lt hqH)
  have B : c2 * (p * qH) ≤ c2 * (pH * q) := Int.mul_le_mul_of_nonneg_left hord (Int.le_of_lt hc2)
  have e1 : q * (c1 * qH) = c1 * q * qH := by mulac
  have e2 : p * c2 * qH = c2 * (p * qH) := by mulac
  have e3 : c2 * (pH * q) = q * (pH * c2) := by mulac
  exact mul_le_cancel q _ _ hq (by omega)

/-- Core argument. The level `p / q` fits the target, the next level `pH / qH` does not, and no
breakpoint lies strictly between them. Then the saturated set at `p / q` is exact, the residual
is nonnegative, some weight is unsaturated and the level equation holds. -/
theorem level_core (cw : List (Int × Int)) (t p q pH qH : Int) (hq : 0 < q) (hqH : 0 < qH)
    (hp : 0 ≤ p) (hpH : 0 ≤ pH) (ht : 0 ≤ t) (hord : p * qH ≤ pH * q)
    (ha : (terms p q cw).sum ≤ q * t) (hb : qH * t < (terms pH qH cw).sum)
    (hc : ∀ c ∈ cw, 0 < c.1 → 0 < c.2 → ¬ (p * c.2 < c.1 * q ∧ c.1 * qH < pH * c.2)) :
    LevelOK cw t p q := by
  have hs1 : (terms p q cw).sum = q * satCap p q cw + p * restW p q cw :=
    terms_sum_split p q p q cw (sat_cond_self p q cw)
  have hs2 : (terms pH qH cw).sum = qH * satCap p q cw + pH * restW p q cw := by
    apply terms_sum_split p q pH qH cw
    intro c hcm h1 h2
    constructor
    · intro hs
      exact sat_up p q pH qH c.1 c.2 hq hqH h2 hord ((isSat_iff p q c).1 hs).2.2
    · intro hs
      have hl := isSat_false_lt p q c h1 h2 hs
      have hn := hc c hcm h1 h2
      omega
  have hW0 : 0 ≤ restW p q cw := restW_nonneg p q cw
  obtain ⟨hX, hWp, hl, hu⟩ :=
    level_arith p q pH qH t (satCap p q cw) (restW p q cw) hq hqH hp hW0 (by omega) (by omega)
  refine ⟨hp, hq, ha, hX, hWp, ?_⟩
  intro c hcm h1 h2
  constructor
  · intro hs
    exact child_sat p q c.1 c.2 _ _ hq h2 (Int.le_of_lt hWp) ((isSat_iff p q c).1 hs).2.2 hl
  · intro hs
    have hl2 := isSat_false_lt p q c h1 h2 hs
    have hn := hc c hcm h1 h2
    exact child_unsat pH qH c.1 c.2 _ _ hWp h2 hqH (by omega) hu

/-- The level `D * t / D` itself: the spend is exactly `D * t`, which forces `R = t * W`. -/
theorem level_exact (cw : List (Int × Int)) (t : Int) (ht : 0 < t) (htT : t < totalCap cw)
    (hs : (terms (65536 * t) 65536 cw).sum ≤ 65536 * t) :
    LevelOK cw t (65536 * t) 65536 := by
  have hlow := terms_sum_lower 65536 t (by omega) (Int.le_of_lt ht) cw t (by omega) (Int.le_refl t)
  have hS : (terms (65536 * t) 65536 cw).sum = 65536 * t := by omega
  have hsplit : (terms (65536 * t) 65536 cw).sum =
      65536 * satCap (65536 * t) 65536 cw + 65536 * t * restW (65536 * t) 65536 cw :=
    terms_sum_split (65536 * t) 65536 (65536 * t) 65536 cw (sat_cond_self (65536 * t) 65536 cw)
  have hW0 : 0 ≤ restW (65536 * t) 65536 cw := restW_nonneg (65536 * t) 65536 cw
  have ea : 65536 * t * restW (65536 * t) 65536 cw = 65536 * (t * restW (65536 * t) 65536 cw) :=
    Int.mul_assoc _ _ _
  have hWpos : 0 < restW (65536 * t) 65536 cw := by
    by_contra hn
    have h0 : restW (65536 * t) 65536 cw = 0 := by omega
    have hX := restW_zero_total (65536 * t) 65536 cw h0
    have e : 65536 * t * restW (65536 * t) 65536 cw = 0 := by rw [h0, Int.mul_zero]
    omega
  have htW : 0 ≤ t * restW (65536 * t) 65536 cw := Int.mul_nonneg (Int.le_of_lt ht) hW0
  have hRW : t - satCap (65536 * t) 65536 cw = t * restW (65536 * t) 65536 cw := by omega
  refine ⟨by omega, by omega, hs, by omega, hWpos, ?_⟩
  intro c hcm h1 h2
  constructor
  · intro hsat
    have hc := ((isSat_iff _ _ c).1 hsat).2.2
    have e1 : 65536 * t * c.2 = 65536 * (t * c.2) := Int.mul_assoc _ _ _
    have hc' : c.1 ≤ t * c.2 := by omega
    have A := Int.mul_le_mul_of_nonneg_right hc' (Int.le_of_lt hWpos)
    have e2 : t * c.2 * restW (65536 * t) 65536 cw = t * restW (65536 * t) 65536 cw * c.2 := by
      mulac
    rw [hRW]
    omega
  · intro hsat
    have hc := isSat_false_lt _ _ c h1 h2 hsat
    have e1 : 65536 * t * c.2 = 65536 * (t * c.2) := Int.mul_assoc _ _ _
    have hc' : t * c.2 < c.1 := by omega
    have A := Int.mul_lt_mul_of_pos_right hc' hWpos
    have e2 : t * c.2 * restW (65536 * t) 65536 cw = t * restW (65536 * t) 65536 cw * c.2 := by
      mulac
    rw [hRW]
    omega

/-! ### Locating the level -/

theorem inCell_iff (u : Int) (c : Int × Int) :
    inCell u c = true ↔
      (0 < c.1 ∧ 0 < c.2 ∧ u * c.2 < c.1 * 65536 ∧ c.1 * 65536 < (u + 1) * c.2) := by
  unfold inCell
  simp

theorem pick_none (u t : Int) (cw : List (Int × Int)) : pick u t cw none = (u, 65536) := rfl

theorem pick_fit (u t : Int) (cw : List (Int × Int)) (c : Int × Int)
    (h : fits c.1 c.2 t cw = true) : pick u t cw (some c) = (c.1, c.2) := by
  show (if fits c.1 c.2 t cw = true then (c.1, c.2) else (u, 65536)) = (c.1, c.2)
  rw [ite_eq_left h]

theorem pick_nofit (u t : Int) (cw : List (Int × Int)) (c : Int × Int)
    (h : fits c.1 c.2 t cw = false) : pick u t cw (some c) = (u, 65536) := by
  have hn : ¬ (fits c.1 c.2 t cw = true) := by simp [h]
  show (if fits c.1 c.2 t cw = true then (c.1, c.2) else (u, 65536)) = (u, 65536)
  rw [ite_eq_right hn]

theorem levelAt_exact (cw : List (Int × Int)) (t u : Int) (h : u = 65536 * t) :
    levelAt cw t u = (u, 65536) := by
  unfold levelAt
  rw [ite_eq_left h]

theorem levelAt_ne (cw : List (Int × Int)) (t u : Int) (h : ¬ u = 65536 * t) :
    levelAt cw t u = pick u t cw (cw.find? (inCell u)) := by
  unfold levelAt
  rw [ite_eq_right h]

/-- A breakpoint above a located one stays above the lower grid line. -/
theorem cell_lower (u D a b c d : Int) (hD : 0 < D) (hb : 0 < b) (hd : 0 < d)
    (hl : u * b < a * D) (x : a * d < c * b) : u * d < c * D := by
  have m1 : u * b * d < a * D * d := Int.mul_lt_mul_of_pos_right hl hd
  have m2 : a * d * D < c * b * D := Int.mul_lt_mul_of_pos_right x hD
  have e1 : u * b * d = b * (u * d) := by mulac
  have e2 : a * D * d = a * d * D := by mulac
  have e3 : c * b * D = b * (c * D) := by mulac
  exact mul_lt_cancel b _ _ hb (by omega)

/-- A breakpoint below a located one stays below the upper grid line. -/
theorem cell_upper (u D a b c d : Int) (hD : 0 < D) (hb : 0 < b) (hd : 0 < d)
    (hh : a * D < (u + 1) * b) (y : c * b < a * d) : c * D < (u + 1) * d := by
  have m1 : c * b * D < a * d * D := Int.mul_lt_mul_of_pos_right y hD
  have m2 : d * (a * D) < d * ((u + 1) * b) := Int.mul_lt_mul_of_pos_left hh hd
  have e1 : c * b * D = b * (c * D) := by mulac
  have e2 : a * d * D = d * (a * D) := by mulac
  have e3 : d * ((u + 1) * b) = b * ((u + 1) * d) := by mulac
  exact mul_lt_cancel b _ _ hb (by omega)

/-- The chosen level is exact for any grid result `u` satisfying the bisection bracket. -/
theorem levelAt_ok (cw : List (Int × Int)) (t u : Int)
    (hcw : ∀ c ∈ cw, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) (ht0 : 0 < t) (htT : t < totalCap cw)
    (hu0 : 0 ≤ u) (hs : (terms u 65536 cw).sum ≤ 65536 * t)
    (hbr : u = 65536 * t ∨ 65536 * t < (terms (u + 1) 65536 cw).sum) :
    LevelOK cw t (levelAt cw t u).1 (levelAt cw t u).2 := by
  by_cases hA : u = 65536 * t
  · rw [levelAt_exact cw t u hA]
    subst hA
    exact level_exact cw t ht0 htT hs
  · have hb2 : 65536 * t < (terms (u + 1) 65536 cw).sum := by
      rcases hbr with h | h
      · exact absurd h hA
      · exact h
    rw [levelAt_ne cw t u hA]
    cases hfo : cw.find? (inCell u) with
    | none =>
        have hnone := List.find?_eq_none.1 hfo
        rw [pick_none u t cw]
        refine level_core cw t u 65536 (u + 1) 65536 (by omega) (by omega) hu0 (by omega)
          (Int.le_of_lt ht0) (by omega) hs hb2 ?_
        intro c hcm h1 h2 hn
        exact hnone c hcm ((inCell_iff u c).2 ⟨h1, h2, hn.1, hn.2⟩)
    | some c =>
        have hcin := List.mem_of_find?_eq_some hfo
        have hcell := (inCell_iff u c).1 (List.find?_some hfo)
        obtain ⟨hc1, hc2, hcl, hch⟩ := hcell
        obtain ⟨_, _, hc255⟩ := hcw c hcin
        by_cases hfit : fits c.1 c.2 t cw = true
        · rw [pick_fit u t cw c hfit]
          have hsum := (fits_iff c.1 c.2 t (Int.le_of_lt hc1) (Int.le_of_lt hc2)
            (Int.le_of_lt ht0) cw).1 hfit
          refine level_core cw t c.1 c.2 (u + 1) 65536 hc2 (by omega) (Int.le_of_lt hc1)
            (by omega) (Int.le_of_lt ht0) (by omega) hsum hb2 ?_
          intro d hd h1 h2 hn
          obtain ⟨x, y⟩ := hn
          obtain ⟨_, _, hd255⟩ := hcw d hd
          have h3 := cell_lower u 65536 c.1 c.2 d.1 d.2 (by omega) hc2 h2 hcl x
          have := breakpoints_separated u c.1 c.2 d.1 d.2 hc2 hc255 h2 hd255 hcl hch h3 y
          omega
        · have hfit' : fits c.1 c.2 t cw = false := by simpa using hfit
          rw [pick_nofit u t cw c hfit']
          have hnot : ¬ (terms c.1 c.2 cw).sum ≤ c.2 * t := by
            intro hle
            exact hfit ((fits_iff c.1 c.2 t (Int.le_of_lt hc1) (Int.le_of_lt hc2)
              (Int.le_of_lt ht0) cw).2 hle)
          refine level_core cw t u 65536 c.1 c.2 (by omega) hc2 hu0 (Int.le_of_lt hc1)
            (Int.le_of_lt ht0) (by omega) hs (by omega) ?_
          intro d hd h1 h2 hn
          obtain ⟨x, y⟩ := hn
          obtain ⟨_, _, hd255⟩ := hcw d hd
          have h4 := cell_upper u 65536 c.1 c.2 d.1 d.2 (by omega) hc2 h2 hch y
          have := breakpoints_separated u c.1 c.2 d.1 d.2 hc2 hc255 h2 hd255 hcl hch x h4
          omega

/-- The production level of `shares` (bisection plus breakpoint) is exact for every valid
non-saturating request: `0 < t < total capacity`, weights in `[0, 255]` and `t < 2^32` ticks. -/
theorem levelOf_ok (cw : List (Int × Int)) (t : Int)
    (hcw : ∀ c ∈ cw, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) (ht0 : 0 < t) (htT : t < totalCap cw)
    (ht32 : t < 4294967296) :
    LevelOK cw t (levelOf cw t).1 (levelOf cw t).2 := by
  have h64 : (2 : Int) ^ 64 = 18446744073709551616 := by first | decide | rfl | simp
  have hd : 65536 * t - 0 < 2 ^ 64 := by omega
  have hf0 : fits 0 65536 t cw = true := by
    rw [fits_iff 0 65536 t (Int.le_refl 0) (by omega) (Int.le_of_lt ht0) cw,
      terms_zero_sum 65536 (by omega) cw]
    omega
  obtain ⟨h0, _, _, _⟩ := search_max cw t 64 0 (65536 * t) (by omega) hf0 hd
  have hbr := search_bracket cw t (Int.le_of_lt ht0) 64 0 (65536 * t) (Int.le_refl 0)
    (by omega) hf0 hd
  exact levelAt_ok cw t (search cw t 64 0 (65536 * t)) hcw ht0 htT h0 hbr.1 hbr.2

/-- The unconditional total: `shares` spends exactly the target. -/
theorem shares_total_ok (cw : List (Int × Int)) (t : Int)
    (hcw : ∀ c ∈ cw, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) (ht0 : 0 < t) (htT : t < totalCap cw)
    (ht32 : t < 4294967296) : (shares cw t).sum = t := by
  obtain ⟨_, _, _, _, hW, _⟩ := levelOf_ok cw t hcw ht0 htT ht32
  exact shares_total cw t hW

theorem level_eq_arith (t X W : Int) : W * X + (t - X) * W = W * t := by
  have e1 := Int.sub_mul t X W
  have e2 := Int.mul_comm W X
  have e3 := Int.mul_comm W t
  omega

/-- The level equation `S(R / W) = T`: with the residual `R = t - satCap` and the unsaturated
weight `W`, the spend at level `R / W` is exactly `W * t` (the target at denominator `W`). -/
theorem level_equation (cw : List (Int × Int)) (t : Int)
    (hcw : ∀ c ∈ cw, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) (ht0 : 0 < t) (htT : t < totalCap cw)
    (ht32 : t < 4294967296) :
    (terms (t - satCap (levelOf cw t).1 (levelOf cw t).2 cw)
      (restW (levelOf cw t).1 (levelOf cw t).2 cw) cw).sum =
      restW (levelOf cw t).1 (levelOf cw t).2 cw * t := by
  obtain ⟨_, _, _, _, _, hch⟩ := levelOf_ok cw t hcw ht0 htT ht32
  have hs := terms_sum_split (levelOf cw t).1 (levelOf cw t).2
    (t - satCap (levelOf cw t).1 (levelOf cw t).2 cw)
    (restW (levelOf cw t).1 (levelOf cw t).2 cw) cw
    (fun c hc h1 h2 => ⟨fun hs => (hch c hc h1 h2).1 hs,
      fun hs => Int.le_of_lt ((hch c hc h1 h2).2 hs)⟩)
  rw [hs]
  exact level_eq_arith t _ _

/-! ### Per-child bounds of the shares -/

/-- Floor division of a nondecreasing numerator: the difference is nonnegative and at most the
cap when the numerator step is below `cap * W`. -/
theorem div_step (A B W c : Int) (hW : 0 < W) (hAB : A ≤ B) (hc : B - A < c * W) :
    0 ≤ B / W - A / W ∧ B / W - A / W ≤ c := by
  have hA := Int.emod_def A W
  have hB := Int.emod_def B W
  have hA0 := Int.emod_nonneg A (by omega : W ≠ 0)
  have hB0 := Int.emod_nonneg B (by omega : W ≠ 0)
  have hA1 := Int.emod_lt_of_pos A hW
  have hB1 := Int.emod_lt_of_pos B hW
  have hcw : c * W = W * c := Int.mul_comm c W
  constructor
  · by_contra hn
    have hlt : B / W + 1 ≤ A / W := by omega
    have m := Int.mul_le_mul_of_nonneg_left hlt (Int.le_of_lt hW)
    have e : W * (B / W + 1) = W * (B / W) + W := by rw [Int.mul_add, Int.mul_one]
    omega
  · by_contra hn
    have hlt : A / W + c + 1 ≤ B / W := by omega
    have m := Int.mul_le_mul_of_nonneg_left hlt (Int.le_of_lt hW)
    have e : W * (A / W + c + 1) = W * (A / W) + W * c + W := by
      rw [Int.mul_add, Int.mul_add, Int.mul_one]
    omega

/-- Share `i` is between zero and the capacity of child `i`. -/
def capped : List Int → List (Int × Int) → Prop
  | [], [] => True
  | s :: ss, c :: cs => 0 ≤ s ∧ s ≤ c.1 ∧ capped ss cs
  | _, _ => False

theorem capped_cons (s : Int) (ss : List Int) (c : Int × Int) (cs : List (Int × Int)) :
    capped (s :: ss) (c :: cs) = (0 ≤ s ∧ s ≤ c.1 ∧ capped ss cs) := rfl

theorem assign_capped (p q R W : Int) (hR : 0 ≤ R) (hW : 0 < W) :
    ∀ cw : List (Int × Int), (∀ c ∈ cw, 0 ≤ c.1) →
      (∀ c ∈ cw, 0 < c.1 → 0 < c.2 → isSat p q c = false → R * c.2 < c.1 * W) →
      ∀ pre : Int, capped (assign p q R W cw pre) cw := by
  intro cw
  induction cw with
  | nil =>
      intro _ _ _
      exact True.intro
  | cons c cs ih =>
      intro hnn hu pre
      have hc0 : 0 ≤ c.1 := hnn c (by simp)
      have ih' := ih (fun x hx => hnn x (List.mem_cons_of_mem _ hx))
        (fun x hx => hu x (List.mem_cons_of_mem _ hx))
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have hd : decide (0 < c.1 ∧ 0 < c.2) = true := decide_eq_true hv
        by_cases hs : isSat p q c = true
        · rw [assign_sat_cap p q R W c cs pre hs, capped_cons]
          exact ⟨hc0, Int.le_refl _, ih' pre⟩
        · have hs' : isSat p q c = false := by simpa using hs
          have h1 : assign p q R W (c :: cs) pre =
              (R * (pre + c.2) / W - R * pre / W) :: assign p q R W cs (pre + c.2) := by
            rw [assign_cons, hd]
            simp [hs]
          have hlt := hu c (by simp) hv.1 hv.2 hs'
          have m := Int.mul_add R pre c.2
          have hnn2 : 0 ≤ R * c.2 := Int.mul_nonneg hR (Int.le_of_lt hv.2)
          have hdiv := div_step (R * pre) (R * (pre + c.2)) W c.1 hW (by omega) (by omega)
          rw [h1, capped_cons]
          exact ⟨hdiv.1, hdiv.2, ih' (pre + c.2)⟩
      · rw [assign_fixed_zero p q R W c cs pre hv, capped_cons]
        exact ⟨Int.le_refl 0, hc0, ih' pre⟩

theorem shares_capped (cw : List (Int × Int)) (t : Int)
    (hcw : ∀ c ∈ cw, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) (ht0 : 0 < t) (htT : t < totalCap cw)
    (ht32 : t < 4294967296) : capped (shares cw t) cw := by
  obtain ⟨_, _, _, hX, hW, hch⟩ := levelOf_ok cw t hcw ht0 htT ht32
  exact assign_capped (levelOf cw t).1 (levelOf cw t).2
    (t - satCap (levelOf cw t).1 (levelOf cw t).2 cw) (restW (levelOf cw t).1 (levelOf cw t).2 cw)
    (by omega) hW cw (fun c hc => (hcw c hc).1)
    (fun c hc h1 h2 hs => (hch c hc h1 h2).2 hs) 0

end LevelProofs

/-! ## One growing line: reservation, spend and residual -/

/-- Capacity of a growing line: the sum of the child capacities. -/
def capSum (cw : List (Int × Int)) : Int := (cw.map (·.1)).foldl (· + ·) 0

/-- (capacity, weight) per child; a capacity counts only together with a positive weight. -/
def capsOf (ch : List (Int × Int × Int)) : List (Int × Int) :=
  ch.map fun c => (if 0 < c.2.2 then c.2.1 else 0, c.2.2)

/-- Reservation: the bases plus one gap between neighbours. -/
def reserveOf (gap : Int) (ch : List (Int × Int × Int)) : Int :=
  (ch.map (·.1)).foldl (· + ·) 0 +
    (if (ch.length : Int) = 0 then 0 else gap * ((ch.length : Int) - 1))

/-- Ticks handed out to the growing children: the free span, at most the capacity. -/
def spendOf (gap inner : Int) (ch : List (Int × Int × Int)) : Int :=
  min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch))

/-- One growing line. `ch` holds (base, capacity, weight); capacity counts only with weight. -/
def growLine (gap inner : Int) (ch : List (Int × Int × Int)) : List Int :=
  if spendOf gap inner ch = 0 then ch.map (fun _ => 0)
  else if spendOf gap inner ch = capSum (capsOf ch) then (capsOf ch).map (·.1)
  else shares (capsOf ch) (spendOf gap inner ch)

section GrowProofs

set_option linter.unusedVariables false

theorem foldl_add (xs : List Int) : ∀ a : Int, xs.foldl (· + ·) a = a + xs.sum := by
  induction xs with
  | nil =>
      intro a
      simp
  | cons x xs ih =>
      intro a
      have e : (x :: xs).foldl (· + ·) a = xs.foldl (· + ·) (a + x) := rfl
      have e2 : (x :: xs).sum = x + xs.sum := by rw [List.sum_cons]
      have := ih (a + x)
      omega

theorem capSum_eq_sum (cw : List (Int × Int)) : capSum cw = (cw.map (·.1)).sum := by
  have h := foldl_add (cw.map (·.1)) 0
  unfold capSum
  omega

theorem sum_caps_totalCap : ∀ cw : List (Int × Int),
    (∀ c ∈ cw, c.1 = 0 ∨ (0 < c.1 ∧ 0 < c.2)) → (cw.map (·.1)).sum = totalCap cw := by
  intro cw
  induction cw with
  | nil =>
      intro _
      simp [totalCap]
  | cons c cs ih =>
      intro h
      have ih' := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
      have hc := h c (by simp)
      have e : ((c :: cs).map (·.1)).sum = c.1 + (cs.map (·.1)).sum := by simp
      by_cases hv : 0 < c.1 ∧ 0 < c.2
      · have := totalCap_valid c cs hv
        omega
      · have := totalCap_invalid c cs hv
        omega

theorem capsOf_props : ∀ ch : List (Int × Int × Int),
    (∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255) →
    ∀ c ∈ capsOf ch, (0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) ∧ (c.1 = 0 ∨ (0 < c.1 ∧ 0 < c.2)) := by
  intro ch
  induction ch with
  | nil =>
      intro _ c hc
      simp [capsOf] at hc
  | cons a as ih =>
      intro h c hc
      have hcons : capsOf (a :: as) = (if 0 < a.2.2 then a.2.1 else 0, a.2.2) :: capsOf as := rfl
      rw [hcons, List.mem_cons] at hc
      rcases hc with hc | hc
      · have ha := h a (by simp)
        subst hc
        show (0 ≤ (if 0 < a.2.2 then a.2.1 else 0) ∧ 0 ≤ a.2.2 ∧ a.2.2 ≤ 255) ∧
          ((if 0 < a.2.2 then a.2.1 else 0) = 0 ∨
            (0 < (if 0 < a.2.2 then a.2.1 else 0) ∧ 0 < a.2.2))
        by_cases hw : 0 < a.2.2
        · rw [ite_eq_left hw]
          omega
        · rw [ite_eq_right hw]
          omega
      · exact ih (fun x hx => h x (List.mem_cons_of_mem _ hx)) c hc

theorem sum_map_zero {α : Type} (xs : List α) : (xs.map (fun _ => (0 : Int))).sum = 0 := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
      have e : (List.map (fun _ => (0 : Int)) (x :: xs)).sum =
          0 + (List.map (fun _ => (0 : Int)) xs).sum := rfl
      omega

theorem growLine_zero (gap inner : Int) (ch : List (Int × Int × Int))
    (h : spendOf gap inner ch = 0) : growLine gap inner ch = ch.map (fun _ => 0) := by
  unfold growLine
  rw [ite_eq_left h]

theorem growLine_full (gap inner : Int) (ch : List (Int × Int × Int))
    (h0 : ¬ spendOf gap inner ch = 0) (h : spendOf gap inner ch = capSum (capsOf ch)) :
    growLine gap inner ch = (capsOf ch).map (·.1) := by
  unfold growLine
  rw [ite_eq_right h0, ite_eq_left h]

theorem growLine_share (gap inner : Int) (ch : List (Int × Int × Int))
    (h0 : ¬ spendOf gap inner ch = 0) (h : ¬ spendOf gap inner ch = capSum (capsOf ch)) :
    growLine gap inner ch = shares (capsOf ch) (spendOf gap inner ch) := by
  unfold growLine
  rw [ite_eq_right h0, ite_eq_right h]

theorem growLine_length (gap inner : Int) (ch : List (Int × Int × Int)) :
    (growLine gap inner ch).length = ch.length := by
  by_cases h0 : spendOf gap inner ch = 0
  · rw [growLine_zero gap inner ch h0]
    simp
  · by_cases hf : spendOf gap inner ch = capSum (capsOf ch)
    · rw [growLine_full gap inner ch h0 hf]
      simp [capsOf]
    · rw [growLine_share gap inner ch h0 hf, shares_length]
      simp [capsOf]

/-- Facts shared by the growth theorems. -/
theorem grow_facts (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255) :
    capSum (capsOf ch) = totalCap (capsOf ch) ∧ 0 ≤ totalCap (capsOf ch) ∧
      (∀ c ∈ capsOf ch, 0 ≤ c.1 ∧ 0 ≤ c.2 ∧ c.2 ≤ 255) := by
  have hp := capsOf_props ch hch
  have h1 := capSum_eq_sum (capsOf ch)
  have h2 := sum_caps_totalCap (capsOf ch) (fun c hc => (hp c hc).2)
  exact ⟨by omega, totalCap_nonneg _, fun c hc => (hp c hc).1⟩

/-- Total spend: the children receive exactly the free span, at most the capacity. -/
theorem growLine_total (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (hres : 0 ≤ reserveOf gap ch) (hin : inner < 4294967296) :
    (growLine gap inner ch).sum = spendOf gap inner ch := by
  obtain ⟨hcap, hnn, hcw⟩ := grow_facts gap inner ch hch
  have hsp : spendOf gap inner ch = min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch)) :=
    rfl
  by_cases h0 : spendOf gap inner ch = 0
  · rw [growLine_zero gap inner ch h0, sum_map_zero]
    omega
  · by_cases hf : spendOf gap inner ch = capSum (capsOf ch)
    · rw [growLine_full gap inner ch h0 hf]
      have := capSum_eq_sum (capsOf ch)
      omega
    · rw [growLine_share gap inner ch h0 hf]
      exact shares_total_ok (capsOf ch) (spendOf gap inner ch) hcw (by omega) (by omega)
        (by omega)

/-- Zero deficit spending: nothing is handed out beyond the free span. -/
theorem growLine_no_deficit (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (hres : 0 ≤ reserveOf gap ch) (hin : inner < 4294967296) :
    (growLine gap inner ch).sum ≤ max 0 (inner - reserveOf gap ch) := by
  have h := growLine_total gap inner ch hch hres hin
  have hsp : spendOf gap inner ch = min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch)) :=
    rfl
  omega

/-- Reservation: bases and gaps are never reduced; spend plus reservation stays within the
larger of the inner span and the reservation itself. -/
theorem growLine_reservation (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (hres : 0 ≤ reserveOf gap ch) (hin : inner < 4294967296) :
    (growLine gap inner ch).sum + reserveOf gap ch ≤ max inner (reserveOf gap ch) := by
  have := growLine_no_deficit gap inner ch hch hres hin
  omega

/-- Shortage and overflow: when the reservation alone reaches the inner span nothing grows. -/
theorem growLine_shortage (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (h : inner ≤ reserveOf gap ch) : growLine gap inner ch = ch.map (fun _ => 0) := by
  obtain ⟨hcap, hnn, _⟩ := grow_facts gap inner ch hch
  have hsp : spendOf gap inner ch = min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch)) :=
    rfl
  exact growLine_zero gap inner ch (by omega)

/-- Residual slack: when the free span covers every capacity the whole capacity is spent. -/
theorem growLine_slack (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (hres : 0 ≤ reserveOf gap ch) (hin : inner < 4294967296)
    (h : capSum (capsOf ch) ≤ inner - reserveOf gap ch) :
    (growLine gap inner ch).sum = capSum (capsOf ch) := by
  have ht := growLine_total gap inner ch hch hres hin
  have hsp : spendOf gap inner ch = min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch)) :=
    rfl
  omega

theorem capped_zero : ∀ ch : List (Int × Int × Int), (∀ c ∈ capsOf ch, 0 ≤ c.1) →
    capped (ch.map (fun _ => 0)) (capsOf ch) := by
  intro ch
  induction ch with
  | nil =>
      intro _
      exact True.intro
  | cons a as ih =>
      intro h
      have hcons : capsOf (a :: as) = (if 0 < a.2.2 then a.2.1 else 0, a.2.2) :: capsOf as := rfl
      rw [hcons] at h
      have h1 := h (if 0 < a.2.2 then a.2.1 else 0, a.2.2) (by simp)
      have ih' := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
      rw [List.map_cons, hcons, capped_cons]
      exact ⟨Int.le_refl _, h1, ih'⟩

theorem capped_caps : ∀ cw : List (Int × Int), (∀ c ∈ cw, 0 ≤ c.1) →
    capped (cw.map (·.1)) cw := by
  intro cw
  induction cw with
  | nil =>
      intro _
      exact True.intro
  | cons c cs ih =>
      intro h
      have ih' := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
      rw [List.map_cons, capped_cons]
      exact ⟨h c (by simp), Int.le_refl _, ih'⟩

/-- Every child receives between zero and its own capacity. -/
theorem growLine_capped (gap inner : Int) (ch : List (Int × Int × Int))
    (hch : ∀ c ∈ ch, 0 ≤ c.2.1 ∧ 0 ≤ c.2.2 ∧ c.2.2 ≤ 255)
    (hres : 0 ≤ reserveOf gap ch) (hin : inner < 4294967296) :
    capped (growLine gap inner ch) (capsOf ch) := by
  obtain ⟨hcap, hnn, hcw⟩ := grow_facts gap inner ch hch
  have hsp : spendOf gap inner ch = min (max 0 (inner - reserveOf gap ch)) (capSum (capsOf ch)) :=
    rfl
  by_cases h0 : spendOf gap inner ch = 0
  · rw [growLine_zero gap inner ch h0]
    exact capped_zero ch (fun c hc => (hcw c hc).1)
  · by_cases hf : spendOf gap inner ch = capSum (capsOf ch)
    · rw [growLine_full gap inner ch h0 hf]
      exact capped_caps (capsOf ch) (fun c hc => (hcw c hc).1)
    · rw [growLine_share gap inner ch h0 hf]
      exact shares_capped (capsOf ch) (spendOf gap inner ch) hcw (by omega) (by omega)
        (by omega)

end GrowProofs

/-! ## Signed snapping and half-open bounds -/

/-- Floor of `(scale * t + 128) / 256`: `Int.ediv` floors for a positive divisor. -/
def snap (s t : Int) : Int := Int.ediv (s * t + 128) 256

theorem snap_is_floor_div (s t : Int) : snap s t = (s * t + 128) / 256 := rfl

theorem snap_mono_1 (t u : Int) (h : t ≤ u) : snap 1 t ≤ snap 1 u := by
  simp only [snap_is_floor_div]
  omega

theorem snap_mono_2 (t u : Int) (h : t ≤ u) : snap 2 t ≤ snap 2 u := by
  simp only [snap_is_floor_div]
  omega

theorem span_nonneg_1 (l w : Int) (h : 0 ≤ w) : 0 ≤ snap 1 (l + w) - snap 1 l := by
  have := snap_mono_1 l (l + w) (by omega)
  omega

theorem span_nonneg_2 (l w : Int) (h : 0 ≤ w) : 0 ≤ snap 2 (l + w) - snap 2 l := by
  have := snap_mono_2 l (l + w) (by omega)
  omega

/-- Adjacent boxes share one snapped edge, so snapped spans add up exactly. -/
theorem adjacent_share_edge (s l a b : Int) :
    (snap s (l + a) - snap s l) + (snap s (l + a + b) - snap s (l + a)) =
      snap s (l + a + b) - snap s l := by
  omega

/-- Equal logical edges snap to equal pixels, trivially, and ordered edges cannot reverse. -/
theorem equal_edges_equal (s t u : Int) (h : t = u) : snap s t = snap s u := by
  subst h
  rfl

/-- Half-open pixel membership: a point is in at most one of two adjacent boxes. -/
theorem halfopen_disjoint (a b c x : Int) : ¬ (a ≤ x ∧ x < b ∧ b ≤ x ∧ x < c) := by
  omega

theorem halfopen_far_edge_excluded (a b : Int) : ¬ (a ≤ b ∧ b < b) := by
  omega

theorem snap_neg_ties_1 :
    snap 1 (-129) = -1 ∧ snap 1 (-128) = 0 ∧ snap 1 (-127) = 0 := by
  simp only [snap_is_floor_div]
  omega

theorem snap_neg_ties_2 :
    snap 2 (-65) = -1 ∧ snap 2 (-64) = 0 ∧ snap 2 (-63) = 0 := by
  simp only [snap_is_floor_div]
  omega

/-! ## Alignment -/

/-- Offset of a child in positive slack: 0 Start, 1 Center, 2 End; Stretch anchors at start. -/
def alignOff (mode slack : Int) : Int :=
  if mode = 1 then slack / 2 else if mode = 2 then slack else 0

theorem alignOff_bounds (mode slack : Int) (h : 0 ≤ slack) :
    0 ≤ alignOff mode slack ∧ alignOff mode slack ≤ slack := by
  unfold alignOff
  repeat' split
  all_goals omega

theorem alignOff_center_floor (slack : Int) (_h : 0 ≤ slack) :
    2 * alignOff 1 slack ≤ slack ∧ slack ≤ 2 * alignOff 1 slack + 1 := by
  have e : alignOff 1 slack = slack / 2 := by
    unfold alignOff
    simp
  rw [e]
  omega

/-- Offset and width of one child across an inner span. A stretched auto child fills it. -/
def alignCase (mode inner size : Int) : Int × Int :=
  if mode = 3 then (0, inner) else (alignOff mode (max 0 (inner - size)), size)

theorem alignCase_contained (mode inner size : Int) (hm : mode ≠ 3) (hfit : size ≤ inner) :
    0 ≤ (alignCase mode inner size).1 ∧
      (alignCase mode inner size).1 + (alignCase mode inner size).2 ≤ inner := by
  have hmx : max 0 (inner - size) = inner - size := by omega
  have b := alignOff_bounds mode (inner - size) (by omega)
  unfold alignCase
  simp only [hm, ↓reduceIte, hmx]
  omega

end Gekko.Layout
