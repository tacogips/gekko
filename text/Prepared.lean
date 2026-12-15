namespace Gekko.Text

-- validate_prepared bounds each half-open axis before conversion to NSUInteger.
theorem clip_axis (lo hi extent : Int)
    (h : 0 ≤ lo ∧ lo < hi ∧ hi ≤ extent ∧ extent ≤ 2147483647) :
    0 ≤ lo ∧ 0 < hi - lo ∧ hi - lo ≤ 2147483647 ∧
    lo + (hi - lo) = hi ∧ lo + (hi - lo) ≤ extent := by
  omega

theorem reject_empty_or_outside (lo hi extent : Int)
    (h : lo < 0 ∨ hi ≤ lo ∨ extent < hi) :
    ¬ (0 ≤ lo ∧ lo < hi ∧ hi ≤ extent) := by
  omega

-- Each four-vertex strip reads only its own 32-byte record in the current upload.
theorem prepared_batch_bounds (n index corner : Nat)
    (h : index < n) (cap : n ≤ 127) (vertex : corner < 4) :
    0 < 32 * n ∧ 32 * n < 4096 ∧ 32 * index + 32 ≤ 32 * n ∧
    (4 * index + corner) / 4 = index ∧ (4 * index + corner) % 4 = corner := by
  omega

end Gekko.Text
