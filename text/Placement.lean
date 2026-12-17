import metal.Batch

/- A successful preflight assigns each input either a stable placement
   or none (clipped). Cache the first k visible draws in order. On
   overflow resume at the raw input immediately after the last saved
   placement. The model excludes failed preflight, which must emit nothing.
   Metal tests check that independent obligation. -/
namespace Gekko.Text.Placement
open Gekko.Metal.Batch

variable {α : Type}

/-- The initialized prefix of the local array, and its raw-input cursor.
    The cursor is meaningful only when there is an overflow. -/
def plan : Nat → List (Option α) → List α × Nat
  | 0, _ => ([], 0)
  | _ + 1, [] => ([], 0)
  | n + 1, none :: xs =>
    let t := plan (n + 1) xs
    (t.1, t.2 + 1)
  | n + 1, some x :: xs =>
    let t := plan n xs
    (x :: t.1, t.2 + 1)

theorem prefix_and_cursor (xs : List (Option α)) (n : Nat) :
    (plan n xs).1 = (vis xs).take n ∧
    (plan n xs).2 ≤ xs.length ∧
    vis (xs.drop (plan n xs).2) = (vis xs).drop n := by
  induction xs generalizing n with
  | nil => cases n <;> simp [plan, vis]
  | cons a xs ih =>
    cases n with
    | zero => simp [plan]
    | succ n =>
      cases a with
      | none =>
        obtain ⟨hp, hc, hs⟩ := ih (n + 1)
        simp [plan, vis, hp, hc, hs]
      | some x =>
        obtain ⟨hp, hc, hs⟩ := ih n
        simp [plan, vis, hp, hc, hs]

def emit (n : Nat) (xs : List (Option α)) : List α :=
  let t := plan n xs
  if t.1.length < (vis xs).length then t.1 ++ vis (xs.drop t.2) else t.1

theorem capacity (xs : List (Option α)) (n : Nat) :
    (plan n xs).1.length = min n (vis xs).length := by
  rw [(prefix_and_cursor xs n).1, List.length_take]

theorem exact_trace (xs : List (Option α)) (n : Nat) : emit n xs = vis xs := by
  obtain ⟨hp, _, hs⟩ := prefix_and_cursor xs n
  simp only [emit, hp, hs, List.length_take]
  split
  · exact List.take_append_drop _ _
  · exact List.take_of_length_le (by omega)

theorem ordered_blend {β : Type} (step : β → α → β) (clear : β)
    (xs : List (Option α)) (n : Nat) :
    (emit n xs).foldl step clear = (vis xs).foldl step clear := by
  rw [exact_trace]

/-- Emission uses one upload for the initialized prefix (if nonempty),
    then batches only the still-unread inputs. -/
def batches (xs : List (Option α)) : List (List α) :=
  let t := plan 127 xs
  let rest := if t.1.length < (vis xs).length then xs.drop t.2 else []
  (if t.1.isEmpty then [] else [t.1]) ++ finish (run State.empty rest)

theorem uploaded_trace (xs : List (Option α)) :
    flat (batches xs) = vis xs := by
  let t := plan 127 xs
  let rest := if t.1.length < (vis xs).length then xs.drop t.2 else []
  have h : t.1 ++ vis rest = vis xs := by
    have he := exact_trace xs 127
    unfold emit at he
    change (if t.1.length < (vis xs).length then t.1 ++ vis (xs.drop t.2) else t.1) = vis xs at he
    unfold rest
    split <;> rename_i cond <;> simp [cond, vis] at he ⊢ <;> exact he
  change flat ((if t.1.isEmpty then [] else [t.1]) ++ finish (run State.empty rest)) = vis xs
  rw [← (batching_correct rest).1] at h
  cases ht : t.1 <;> simp [flat, ht] at h ⊢ <;> exact h

theorem upload_bounds (xs : List (Option α)) (b : List α) (hb : b ∈ batches xs) :
    1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096 := by
  unfold batches at hb
  rcases List.mem_append.mp hb with h | h
  · split at h
    · simp at h
    · rename_i hn
      simp only [List.mem_singleton] at h
      subst b
      have hp := capacity xs 127
      have hne : 0 < (plan 127 xs).1.length := by
        cases he : (plan 127 xs).1 <;> simp [he] at hn ⊢
      omega
  · exact (batching_correct _).2.1 b h

/-- For the four consecutive vertices of a strip, the shader selects
    one initialized constant record and each corner in turn. -/
theorem vertex_record (n i corner : Nat) (hn : n ≤ 127) (hi : i < n) (hc : corner < 4) :
    (4*i + corner) / 4 = i ∧ (4*i + corner) % 4 = corner ∧
    (i+1) * 32 ≤ n * 32 ∧ n * 32 < 4096 := by
  omega

/-- In 1/1024-pixel units, snapping each local offset relative to the
    common integer pen and retaining its phase preserves the full origin.
    This covers negative offsets too. The native tests check raster output. -/
theorem fractional_pen (pen delta : Int) :
    let shift := (delta + 512) / 1024
    let phase := delta - 1024 * shift
    (-512 : Int) ≤ phase ∧ phase < 512 ∧
      1024 * (pen + shift) + phase = 1024 * pen + delta := by
  dsimp
  omega

/-- Scaled integer bounds model floor/ceiling of the phase-shifted ink.
    One pixel of padding remains, and the bitmap origin cancels on placement. -/
theorem shifted_bounds_and_origin (lo hi phase floorLo ceilHi pen left : Int)
    (hlo : 1024 * floorLo ≤ lo + phase)
    (hhi : hi + phase ≤ 1024 * ceilHi) :
    1024 * (floorLo - 1) + 1024 ≤ lo + phase ∧
    hi + phase + 1024 ≤ 1024 * (ceilHi + 1) ∧
    1024 * (pen + left) + (-1024 * left + phase) = 1024 * pen + phase := by
  omega

end Gekko.Text.Placement
