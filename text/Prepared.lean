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

end Gekko.Text
