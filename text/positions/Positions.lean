namespace Gekko.Text.Positions

-- Parent indices are checked before unsigned conversion. Limit is inclusive.
def project (base size i : Nat) (leading : Bool) : Option Nat :=
  if base ≤ i ∧ i < base + size then
    some (if leading then i - base else i - base + 1)
  else none

variable {b n i u limit : Nat}

theorem leading_at (h : u < n) :
    project b n (b + u) true = some u := by
  simp [project, h]

theorem trailing_at (lo : 0 < u) (hi : u ≤ n) :
    project b n (b + u - 1) false = some u := by
  unfold project
  split <;> simp <;> omega

theorem projected_safe {d : Bool} (bound : b + n ≤ limit)
    (h : project b n i d = some u) :
    b ≤ i ∧ i < b + n ∧ u ≤ n ∧ b + u ≤ limit ∧
    b + u = (if d then i else i + 1) := by
  cases d <;> simp [project] at * <;> omega

-- Tokens represent exact finite doubles. No arithmetic or rounding on tokens.
abbrev X := Nat
abbrev Pair := X × X
structure Edge where
  index : Nat
  leading : Bool
  x : X

def hits (base size key : Nat) (side : Bool) (es : List Edge) : List X :=
  (es.filter fun e => e.leading == side &&
    project base size e.index e.leading == some key).map Edge.x

theorem hit_iff {es : List Edge} {d : Bool} {x : X} :
    x ∈ hits b n u d es ↔ ∃ e ∈ es, e.leading = d ∧
      project b n e.index d = some u ∧ e.x = x := by
  simp [hits]
  constructor
  · rintro ⟨e, ⟨he, hd, hp⟩, hx⟩
    exact ⟨e, he, hd, hd ▸ hp, hx⟩
  · rintro ⟨e, he, hd, hp, hx⟩
    exact ⟨e, ⟨he, hd, by rw [hd]; exact hp⟩, hx⟩

def covered (b n u : Nat) (es : List Edge) (x : X) : Prop :=
  0 < u ∧ u < n ∧ hits b n u true es = [x] ∧ hits b n u false es = [x]

def candidate (b n u : Nat) (es : List Edge) : Option X :=
  if 0 < u ∧ u < n then
    match hits b n u true es, hits b n u false es with
    | [x], [y] => if x = y then some x else none
    | _, _ => none
  else none

variable {es : List Edge} {x : X}

theorem coverage : candidate b n u es = some x ↔ covered b n u es x := by
  unfold candidate covered
  split
  · rename_i range
    simp only [range.1, range.2, true_and]
    split
    · grind
    · grind
  · simp_all
    <;> grind

theorem reordered {fs : List Edge} (p : es.Perm fs) :
    candidate b n u es = candidate b n u fs := by
  have singleton (d : Bool) (v : X) :
      hits b n u d es = [v] ↔ hits b n u d fs = [v] := by
    have q : (hits b n u d es).Perm (hits b n u d fs) :=
      (p.filter _).map _
    constructor
    · intro h
      rw [h] at q
      exact List.perm_singleton.mp q.symm
    · intro h
      rw [h] at q
      exact List.perm_singleton.mp q
  apply Option.ext
  intro v
  simp only [coverage, covered, singleton]

-- Direct lookup uses the parent key and can fail. The caller discards the
-- whole private batch if any row fails.
abbrev Lookup := Nat → Option Pair
def resolve (b n u : Nat) (es : List Edge) (direct : Lookup) : Option Pair :=
  match candidate b n u es with
  | some v => some (v, v)
  | none => direct (b + u)

theorem fallback (direct : Lookup) (missing : ¬ ∃ v, covered b n u es v) :
    resolve b n u es direct = direct (b + u) := by
  unfold resolve
  split
  · rename_i v h
    exact False.elim (missing ⟨v, coverage.mp h⟩)
  · rfl

-- Local platform hypotheses. Each emitted edge at this boundary has the
-- logical side's coordinate. The scalar API reports the two incident
-- coordinates in either order. Neither hypothesis selects the primary.
structure Incident (b n u : Nat) (es : List Edge) (direct : Lookup)
    (left right : X) : Prop where
  sound : ∀ e ∈ es, project b n e.index e.leading = some u →
    e.x = (if e.leading then right else left)
  pair : direct (b + u) = some (left, right) ∨ direct (b + u) = some (right, left)

theorem accepted {direct : Lookup} {l r : X}
    (h : Incident b n u es direct l r) (ok : candidate b n u es = some x) :
    direct (b + u) = some (x, x) := by
  obtain ⟨_, _, a, z⟩ := coverage.mp ok
  have side (d : Bool) (one : hits b n u d es = [x]) :
      x = (if d then r else l) := by
    obtain ⟨e, he, hd, hp, hx⟩ := hit_iff.mp (show x ∈ hits b n u d es by simp [one])
    subst d
    exact hx.symm.trans (h.sound e he hp)
  have hr : x = r := side true a
  have hl : x = l := side false z
  simpa [← hr, ← hl] using h.pair

structure Key where
  unit : Nat
  byte : Nat

def rows (b n : Nat) (es : List Edge) (direct : Lookup) (ks : List Key) :=
  ks.map fun k => (k, resolve b n k.unit es direct)

theorem order (direct : Lookup) (ks : List Key) :
    (rows b n es direct ks).map Prod.fst = ks := by
  simp [rows, Function.comp_def]

theorem correspondence (direct : Lookup) (ks : List Key)
    (platform : ∀ k ∈ ks, (∃ x, covered b n k.unit es x) →
      ∃ l r, Incident b n k.unit es direct l r) :
    rows b n es direct ks = ks.map (fun k => (k, direct (b + k.unit))) := by
  apply List.map_congr_left
  intro k hk
  simp only [resolve]
  split
  · rename_i v hv
    obtain ⟨l, r, h⟩ := platform k hk ⟨v, coverage.mp hv⟩
    rw [accepted h hv]
  · rfl

def publish (rs : List (Key × Option Pair)) : Option (List (Key × Pair)) :=
  if rs.any (fun row => row.2.isNone) then none
  else some (rs.filterMap fun row => row.2.map (fun p => (row.1, p)))

theorem atomic_failure {rs : List (Key × Option Pair)} :
    publish rs = none ↔ ∃ k, (k, none) ∈ rs := by
  simp [publish, List.any_eq_true]

theorem published_order {rs : List (Key × Option Pair)} {out : List (Key × Pair)}
    (ok : publish rs = some out) : out.map Prod.fst = rs.map Prod.fst := by
  induction rs generalizing out with
  | nil => simp [publish] at ok; simp [← ok]
  | cons row rs ih =>
    obtain ⟨k, _ | p⟩ := row
    · simp [publish] at ok
    · cases h : rs.any (fun row => row.2.isNone) with
      | true => simp [publish, h] at ok
      | false =>
        simp [publish, h] at ok
        subst out
        simp only [List.map_cons]
        congr 1
        apply ih
        simp [publish, h]

end Gekko.Text.Positions
