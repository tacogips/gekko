namespace Picking

-- n = (q-a) · (b-a), d = |b-a|² after common positive scaling.
def clampNum (n d : Int) : Int := if n ≤ 0 then 0 else if d ≤ n then d else n

theorem projection (n d u : Int) (hd : 0 < d) (hu : 0 ≤ u) (hv : u ≤ d) :
    0 ≤ clampNum n d ∧ clampNum n d ≤ d ∧
    (n ≤ 0 → clampNum n d = 0) ∧ (d ≤ n → clampNum n d = d) ∧
    (0 < n → n < d → clampNum n d = n) ∧
    (clampNum n d - n) * (clampNum n d - n) ≤ (u - n) * (u - n) := by
  have h : (u - n) * (u - n) - (clampNum n d - n) * (clampNum n d - n) =
      (u - clampNum n d) * (u + clampNum n d - 2 * n) := by grind
  have hpos : 0 ≤ (u - clampNum n d) * (u + clampNum n d - 2 * n) := by
    unfold clampNum
    split
    · exact Int.mul_nonneg (by omega) (by omega)
    · split
      · exact Int.mul_nonneg_of_nonpos_of_nonpos (by omega) (by omega)
      · by_cases hle : u ≤ n
        · exact Int.mul_nonneg_of_nonpos_of_nonpos (by omega) (by omega)
        · exact Int.mul_nonneg (by omega) (by omega)
  have hs := Int.sub_nonneg.mp (h.symm ▸ hpos : 0 ≤ (u - n) * (u - n) -
    (clampNum n d - n) * (clampNum n d - n))
  refine ⟨?_, ?_, ?_, ?_, ?_, hs⟩ <;> unfold clampNum <;> split <;> try split
  all_goals omega

-- Left argument is the earlier prefix winner. Entries are (index, squared distance).
def choose (a b : Nat × Nat) := if b.2 < a.2 then b else a

theorem stable (a b : Nat × Nat) (order : a.1 < b.1) :
    (choose a b).2 = min a.2 b.2 ∧
    (a.2 = b.2 → (choose a b).1 = min a.1 b.1) ∧
    (b.2 < a.2 → choose a b = b) ∧ (a.2 ≤ b.2 → choose a b = a) := by
  unfold choose
  split <;> simp <;> omega

end Picking
