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

end Gekko.TextField
