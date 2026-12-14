/-
  List invariant behind `bridge.project` (bridge/bridge.odin, bridge/design.md).

  Commands carry unique source indices, so repeated identical colors and geometry
  stay distinguishable. `f : α → Option β` is the pure `command_quad` helper, `emit`
  tags its result with the source index, and `write` is the forward writer used by
  the second scan: it appends each survivor to the prefix `acc`. `count` is the
  first scan. Lean core only: no Mathlib, no sorry, no axioms beyond core.

  This file covers list behavior and span intersection. Numerical conversion,
  memory safety and native delivery are covered by the Odin tests.
-/
namespace Gekko.Bridge

variable {α β : Type}

/-- A surviving fill paired with the index of the command that produced it. -/
def emit (f : α → Option β) (x : Nat × α) : Option (Nat × β) :=
  (f x.2).map fun q => (x.1, q)

/-- Forward writer: the second scan of `project`. -/
def write (f : α → Option β) : List (Nat × β) → List (Nat × α) → List (Nat × β)
  | acc, [] => acc
  | acc, x :: xs =>
    match f x.2 with
    | none => write f acc xs
    | some q => write f (acc ++ [(x.1, q)]) xs

/-- Counting scan: the first scan of `project`. -/
def count (f : α → Option β) : Nat → List (Nat × α) → Nat
  | n, [] => n
  | n, x :: xs =>
    match f x.2 with
    | none => count f n xs
    | some _ => count f (n + 1) xs

/-- The writer with prefix `acc` yields `acc` followed by exactly the survivors,
in order. Nothing is dropped, duplicated or reordered. -/
theorem write_eq (f : α → Option β) (xs : List (Nat × α)) :
    ∀ acc : List (Nat × β), write f acc xs = acc ++ xs.filterMap (emit f) := by
  induction xs with
  | nil => intro acc; simp [write]
  | cons x xs ih =>
    intro acc
    cases h : f x.2 with
    | none =>
      first
        | simp [write, h, emit, ih]
        | simp_all [write, emit]
    | some q =>
      first
        | simp [write, h, emit, ih]
        | simp_all [write, emit]

/-- Survivor indices form a sublist of the source indices. -/
theorem indices_sublist (f : α → Option β) (xs : List (Nat × α)) :
    ((xs.filterMap (emit f)).map Prod.fst).Sublist (xs.map Prod.fst) := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    cases h : f x.2 with
    | none =>
      have e : (x :: xs).filterMap (emit f) = xs.filterMap (emit f) := by
        simp [emit, h]
      rw [e, List.map_cons]
      exact List.Sublist.cons _ ih
    | some q =>
      have e : (x :: xs).filterMap (emit f) = (x.1, q) :: xs.filterMap (emit f) := by
        simp [emit, h]
      rw [e, List.map_cons, List.map_cons]
      exact List.Sublist.cons_cons _ ih

/-- Strictly increasing source indices stay strictly increasing in the output. -/
theorem output_strictly_increasing (f : α → Option β) (xs : List (Nat × α))
    (h : (xs.map Prod.fst).Pairwise (· < ·)) :
    ((write f [] xs).map Prod.fst).Pairwise (· < ·) := by
  rw [write_eq]
  have s := indices_sublist f xs
  simpa using List.Pairwise.sublist s h

/-- The written count never exceeds the number of commands. -/
theorem written_le (f : α → Option β) (xs : List (Nat × α)) :
    (write f [] xs).length ≤ xs.length := by
  rw [write_eq]
  have s := (indices_sublist f xs).length_le
  simpa using s

/-- The counting scan with accumulator `n` is `n` plus the survivor count. -/
theorem count_eq (f : α → Option β) (xs : List (Nat × α)) :
    ∀ n : Nat, count f n xs = n + (xs.filterMap (emit f)).length := by
  induction xs with
  | nil => intro n; simp [count]
  | cons x xs ih =>
    intro n
    cases h : f x.2 with
    | none => simp [count, h, ih, emit]
    | some q =>
      simp [count, h, ih, emit] <;> omega

/-- The two scans agree: the count is exactly the number of slots written, so a
destination of that size never overflows and `Short_Output` reports it exactly. -/
theorem count_matches_write (f : α → Option β) (xs : List (Nat × α)) :
    count f 0 xs = (write f [] xs).length := by
  rw [count_eq, write_eq]
  simp

/-- A short destination is rejected before any write: only `count` runs. -/
theorem short_needs_count (f : α → Option β) (xs : List (Nat × α)) (cap : Nat)
    (h : cap < count f 0 xs) : cap < (write f [] xs).length := by
  rw [← count_matches_write]; exact h

/-! ### Endpoint clipping as an interval invariant -/

def InSpan (lo hi p : Nat) : Prop := lo ≤ p ∧ p < hi

/-- Clipping a command span by its clip span is membership in both. -/
theorem clip_membership (a b c d p : Nat) :
    InSpan (max a c) (min b d) p ↔ InSpan a b p ∧ InSpan c d p := by
  unfold InSpan; omega

/-- Storing the preclipped span as both bounds and clip changes nothing. -/
theorem clip_idempotent (lo hi p : Nat) :
    InSpan (max lo lo) (min hi hi) p ↔ InSpan lo hi p := by
  unfold InSpan; omega

/-- Intersecting with the nonnegative view origin and nested ancestors commutes
with intersecting the clip first, so the saved effective clip suffices. -/
theorem nested_clip (a b c d e f p : Nat) :
    InSpan (max a (max c e)) (min b (min d f)) p ↔
      InSpan a b p ∧ InSpan c d p ∧ InSpan e f p := by
  unfold InSpan; omega

end Gekko.Bridge
