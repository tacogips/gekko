/-! Undo arithmetic for text_field/history.odin over byte lists. -/
namespace Gekko.TextField

/-- Replace `n` bytes at `a` by `new`. -/
def splice (d : List α) (a n : Nat) (new : List α) : List α :=
  d.take a ++ new ++ d.drop (a + n)

/-- Undoing an applied replacement restores the document. -/
theorem undo_apply (p old s new : List α) :
    splice (splice (p ++ old ++ s) p.length old.length new) p.length new.length old
      = p ++ old ++ s := by
  have h1 : List.drop (p.length + new.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h2 : List.drop (p.length + old.length) p = [] := List.drop_eq_nil_of_le (by omega)
  simp [splice, List.append_assoc, List.drop_append, h1, h2]

/-- Typing right after an entry equals one entry with both insertions. -/
theorem join_apply (p old s x y : List α) :
    splice (splice (p ++ old ++ s) p.length old.length x) (p.length + x.length) 0 y
      = splice (p ++ old ++ s) p.length old.length (x ++ y) := by
  have h1 : List.drop (p.length + x.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h2 : List.drop (p.length + old.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h3 : List.take (p.length + x.length) p = p := List.take_of_length_le (by omega)
  simp [splice, List.append_assoc, List.drop_append, List.take_append, h1, h2, h3]

/-- Growth past the limit is refused; shrinking an oversized document is allowed. -/
def admits (limit old new : Nat) : Bool := new ≤ limit || new ≤ old

theorem admits_bound (h : admits limit old new = true) : new ≤ max limit old := by
  simp [admits] at h; omega

theorem admits_keeps_limit (ho : old ≤ limit) (h : admits limit old new = true) : new ≤ limit := by
  simp [admits] at h; omega

/-- Drop oldest costs until the rest and the new cost fit. -/
def evict (budget new : Nat) : List Nat → List Nat
  | [] => []
  | c :: cs => if (c :: cs).sum + new ≤ budget then c :: cs else evict budget new cs

theorem evict_fits (h : new ≤ budget) (cs : List Nat) : (evict budget new cs).sum + new ≤ budget := by
  induction cs with
  | nil => simpa [evict]
  | cons c cs ih => simp only [evict]; split <;> assumption

/-- Eviction keeps a suffix, so the newest entries survive in order. -/
theorem evict_suffix (budget new : Nat) (cs : List Nat) : evict budget new cs <:+ cs := by
  induction cs with
  | nil => simp [evict]
  | cons c cs ih =>
    simp only [evict]; split
    · exact List.suffix_refl _
    · exact ih.trans (List.suffix_cons c cs)

/-- One edit removes at most `limit` and inserts at most `limit`. -/
theorem single_edit_fits (hr : removed ≤ limit) (hi : inserted ≤ limit) (hb : 2 * limit ≤ budget) :
    removed + inserted ≤ budget := by omega

/-! `diff_span`: the common prefix and bounded suffix scans and their retreats. Bytes are naturals
below 256. A scalar boundary is the end or a byte that is not a continuation byte, which in valid
UTF-8 is exactly the start of a scalar. -/

/-- A UTF-8 continuation byte: `b & 0xC0 == 0x80`. -/
def cont (b : Nat) : Bool := b / 64 == 2

def contAt (d : List Nat) (i : Nat) : Bool := match d[i]? with | some x => cont x | none => false

/-- Position `p` of `d` splits no scalar. -/
def boundary (d : List Nat) (p : Nat) : Prop := p ≤ d.length ∧ contAt d p = false

/-- The part of UTF-8 validity the retreats rely on: the text does not start inside a scalar. -/
def startsScalar (d : List Nat) : Prop := contAt d 0 = false

/-- `for n < fuel && x[n] == y[n]`. -/
def scan : Nat → List Nat → List Nat → Nat
  | n + 1, a :: x, b :: y => if a = b then scan n x y + 1 else 0
  | _, _, _ => 0

/-- `for p > 0 && bad p: p -= 1`. -/
def retreat (bad : Nat → Bool) : Nat → Nat
  | 0 => 0
  | p + 1 => if bad (p + 1) then retreat bad p else p + 1

def badPrefix (before after : List Nat) (p : Nat) : Bool := contAt before p || contAt after p

def badSuffix (before : List Nat) (s : Nat) : Bool := contAt before (before.length - s)

def prefixLen (before after : List Nat) : Nat :=
  retreat (badPrefix before after) (scan (min before.length after.length) before after)

def suffixLen (before after : List Nat) : Nat :=
  retreat (badSuffix before)
    (scan (min before.length after.length - prefixLen before after) before.reverse after.reverse)

/-- `(at, removed, inserted)` as `diff_span` returns them. -/
def diffSpan (before after : List Nat) : Nat × Nat × Nat :=
  let p := prefixLen before after
  let s := suffixLen before after
  (p, before.length - s - p, after.length - s - p)

theorem scan_le (n : Nat) (x y : List Nat) : scan n x y ≤ n ∧ scan n x y ≤ x.length ∧ scan n x y ≤ y.length := by
  induction n generalizing x y with
  | zero => simp [scan]
  | succ n ih =>
    cases x with
    | nil => simp [scan]
    | cons a x =>
      cases y with
      | nil => simp [scan]
      | cons b y =>
        have h := ih x y
        simp only [scan, List.length_cons]
        split <;> omega

theorem scan_take (n : Nat) (x y : List Nat) : x.take (scan n x y) = y.take (scan n x y) := by
  induction n generalizing x y with
  | zero => simp [scan]
  | succ n ih =>
    cases x with
    | nil => simp [scan]
    | cons a x =>
      cases y with
      | nil => simp [scan]
      | cons b y =>
        by_cases h : a = b
        · simp [scan, h, ih x y]
        · simp [scan, h]

theorem retreat_le (bad : Nat → Bool) (p : Nat) : retreat bad p ≤ p := by
  induction p with
  | zero => simp [retreat]
  | succ p ih =>
    simp only [retreat]
    split <;> omega

theorem retreat_stops (bad : Nat → Bool) (p : Nat) : retreat bad p = 0 ∨ bad (retreat bad p) = false := by
  induction p with
  | zero => simp [retreat]
  | succ p ih =>
    simp only [retreat]
    split
    · exact ih
    · next h => right; simpa using h

theorem take_eq_of_le {x y : List Nat} {m n : Nat} (h : x.take n = y.take n) (le : m ≤ n) :
    x.take m = y.take m := by
  have e := congrArg (List.take m) h
  rwa [List.take_take, List.take_take, Nat.min_eq_left le] at e

theorem spans_in_bounds (b a : List Nat) :
    prefixLen b a + suffixLen b a ≤ b.length ∧ prefixLen b a + suffixLen b a ≤ a.length := by
  have p1 : prefixLen b a ≤ min b.length a.length :=
    Nat.le_trans (retreat_le _ _) (scan_le _ _ _).1
  have s1 : suffixLen b a ≤ min b.length a.length - prefixLen b a :=
    Nat.le_trans (retreat_le _ _) (scan_le _ _ _).1
  omega

theorem common_prefix (b a : List Nat) : b.take (prefixLen b a) = a.take (prefixLen b a) :=
  take_eq_of_le (scan_take _ _ _) (retreat_le _ _)

theorem common_suffix (b a : List Nat) :
    b.drop (b.length - suffixLen b a) = a.drop (a.length - suffixLen b a) := by
  have h : b.reverse.take (suffixLen b a) = a.reverse.take (suffixLen b a) :=
    take_eq_of_le (scan_take _ _ _) (retreat_le _ _)
  rw [List.take_reverse, List.take_reverse] at h
  exact List.reverse_inj.mp h

theorem prefix_boundary (b a : List Nat) (hb : startsScalar b) (ha : startsScalar a) :
    boundary b (prefixLen b a) ∧ boundary a (prefixLen b a) := by
  have bound := spans_in_bounds b a
  have h : contAt b (prefixLen b a) = false ∧ contAt a (prefixLen b a) = false := by
    rcases retreat_stops (badPrefix b a) (scan (min b.length a.length) b a) with z | g
    · have z' : prefixLen b a = 0 := z
      rw [z']; exact ⟨hb, ha⟩
    · have g' : badPrefix b a (prefixLen b a) = false := g
      simpa [badPrefix] using g'
  exact ⟨⟨by omega, h.1⟩, ⟨by omega, h.2⟩⟩

theorem contAt_end (d : List Nat) : contAt d d.length = false := by simp [contAt]

theorem suffix_boundary (b a : List Nat) :
    boundary b (b.length - suffixLen b a) ∧ boundary a (a.length - suffixLen b a) := by
  have bound := spans_in_bounds b a
  have hb : contAt b (b.length - suffixLen b a) = false := by
    rcases retreat_stops (badSuffix b) (scan (min b.length a.length - prefixLen b a) b.reverse a.reverse) with z | g
    · have z' : suffixLen b a = 0 := z
      rw [z', Nat.sub_zero]; exact contAt_end b
    · exact g
  have same : contAt a (a.length - suffixLen b a) = contAt b (b.length - suffixLen b a) := by
    have e := congrArg (fun l => l[0]?) (common_suffix b a)
    simp only [List.getElem?_drop, Nat.add_zero] at e
    simp only [contAt, e]
  exact ⟨⟨by omega, hb⟩, ⟨by omega, same ▸ hb⟩⟩

/-- Every endpoint of the two ranges is in bounds and splits no scalar. -/
theorem diff_span_valid (b a : List Nat) (hb : startsScalar b) (ha : startsScalar a) :
    let r := diffSpan b a
    boundary b r.1 ∧ boundary b (r.1 + r.2.1) ∧ boundary a r.1 ∧ boundary a (r.1 + r.2.2) := by
  intro r
  have bound := spans_in_bounds b a
  have p := prefix_boundary b a hb ha
  have s := suffix_boundary b a
  have eb : r.1 + r.2.1 = b.length - suffixLen b a := by simp only [r, diffSpan]; omega
  have ea : r.1 + r.2.2 = a.length - suffixLen b a := by simp only [r, diffSpan]; omega
  exact ⟨p.1, eb ▸ s.1, p.2, ea ▸ s.2⟩

/-- A text is its prefix, the changed middle and the common suffix. -/
theorem split_at_span (d : List Nat) (p s : Nat) (h : p + s ≤ d.length) :
    d = d.take p ++ (d.drop p).take (d.length - s - p) ++ d.drop (d.length - s) := by
  have e : d.drop (d.length - s) = (d.drop p).drop (d.length - s - p) := by
    rw [List.drop_drop]; congr 1; omega
  rw [e, List.append_assoc, List.take_append_drop, List.take_append_drop]

/-- Splicing the after slice into before yields after, and undoing it restores before. -/
theorem diff_span_splice (b a : List Nat) :
    let r := diffSpan b a
    let removed := (b.drop r.1).take r.2.1
    let inserted := (a.drop r.1).take r.2.2
    splice b r.1 r.2.1 inserted = a ∧ splice (splice b r.1 r.2.1 inserted) r.1 inserted.length removed = b := by
  intro r removed inserted
  have bound := spans_in_bounds b a
  have hb := split_at_span b (prefixLen b a) (suffixLen b a) bound.1
  have ha := split_at_span a (prefixLen b a) (suffixLen b a) bound.2
  have rp : r.1 = prefixLen b a := rfl
  have rm : removed = (b.drop (prefixLen b a)).take (b.length - suffixLen b a - prefixLen b a) := rfl
  have im : inserted = (a.drop (prefixLen b a)).take (a.length - suffixLen b a - prefixLen b a) := rfl
  have lp : (b.take (prefixLen b a)).length = prefixLen b a := by simp; omega
  have lr : removed.length = r.2.1 := by
    show removed.length = b.length - suffixLen b a - prefixLen b a
    rw [rm]; simp; omega
  have pre : a.take (prefixLen b a) = b.take (prefixLen b a) := (common_prefix b a).symm
  have suf : a.drop (a.length - suffixLen b a) = b.drop (b.length - suffixLen b a) := (common_suffix b a).symm
  rw [pre, suf, ← im] at ha
  rw [← rm] at hb
  have shape : b.take (prefixLen b a) ++ removed ++ b.drop (b.length - suffixLen b a) = b := hb.symm
  have u := undo_apply (b.take (prefixLen b a)) removed (b.drop (b.length - suffixLen b a)) inserted
  rw [shape, lp, lr, ← rp] at u
  refine ⟨?_, u⟩
  have d : b.drop (prefixLen b a + r.2.1) = b.drop (b.length - suffixLen b a) := by
    congr 1; show prefixLen b a + (b.length - suffixLen b a - prefixLen b a) = _; omega
  unfold splice
  rw [rp, d]
  exact ha.symm

/-! Vectors shared with `tests/text_field`: é = C3 A9, ê = C3 AA, © = C2 A9, € = E2 82 AC,
₭ = E2 82 AD. -/

theorem vector_shared_lead : diffSpan [0xC3, 0xA9] [0xC3, 0xAA] = (0, 2, 2) := by decide
theorem vector_shared_trail : diffSpan [0xC3, 0xA9] [0xC2, 0xA9] = (0, 2, 2) := by decide
theorem vector_three_bytes : diffSpan [0xE2, 0x82, 0xAC, 0x78] [0xE2, 0x82, 0xAD, 0x78] = (0, 3, 3) := by decide
theorem vector_unequal_trail : diffSpan [0xC3, 0xA9] [0x78, 0xC2, 0xA9] = (0, 2, 3) := by decide
theorem vector_unequal_lead : diffSpan [0xC3, 0xA9] [0xC3, 0xAA, 0x78] = (0, 2, 3) := by decide
theorem vector_repeated : diffSpan [0x61, 0x61, 0x61] [0x61, 0x61, 0x61, 0x61] = (3, 0, 1) := by decide
theorem vector_repeated_shorter : diffSpan [0x61, 0x62, 0x61, 0x62] [0x61, 0x62] = (2, 2, 0) := by decide

end Gekko.TextField
