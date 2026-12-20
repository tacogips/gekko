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

-- Decoded grid coordinates are bounded before any conversion or subtraction.
theorem grid_difference (a b : Int)
    (ha : -262144 ≤ a ∧ a ≤ 262144) (hb : -262144 ≤ b ∧ b ≤ 262144) :
    -524288 ≤ b - a ∧ b - a ≤ 524288 := by
  omega

-- Products of signed differences, used by dot, cross and squared offsets.
theorem signed_difference_product (a b : Int)
    (ha : -524288 ≤ a ∧ a ≤ 524288)
    (hb : -524288 ≤ b ∧ b ≤ 524288) :
    -(2^38) ≤ a*b ∧ a*b ≤ 2^38 := by
  constructor
  · have h₁ := Int.mul_nonneg (show 0 ≤ a + 524288 by omega) (show 0 ≤ b + 524288 by omega)
    have h₂ := Int.mul_nonneg (show 0 ≤ 524288 - a by omega) (show 0 ≤ 524288 - b by omega)
    grind
  · have h₁ := Int.mul_nonneg (show 0 ≤ a + 524288 by omega) (show 0 ≤ 524288 - b by omega)
    have h₂ := Int.mul_nonneg (show 0 ≤ 524288 - a by omega) (show 0 ≤ b + 524288 by omega)
    grind

theorem geometry_sums (a b c d : Int)
    (ha : -2^38 ≤ a ∧ a ≤ 2^38) (hb : -2^38 ≤ b ∧ b ≤ 2^38)
    (hc : -2^38 ≤ c ∧ c ≤ 2^38) (hd : -2^38 ≤ d ∧ d ≤ 2^38) :
    -2^39 ≤ a+b ∧ a+b ≤ 2^39 ∧ -2^39 ≤ c-d ∧ c-d ≤ 2^39 := by
  omega

-- Bounds for products after grid decoding. These lemmas use inclusive
-- bounds, matching the endpoints accepted by the native decoder.
theorem bounded_product (a b A B : Nat) (ha : a ≤ A) (hb : b ≤ B) :
    a * b ≤ A * B := by
  exact Nat.mul_le_mul ha hb

theorem score_products (N D R : Nat)
    (hn : N ≤ 2^78) (hd : D ≤ 2^39) (hr : R ≤ 2^18) :
    N * D ≤ 2^117 ∧ R * R * D ≤ 2^75 := by
  constructor
  · have h := Nat.mul_le_mul hn hd
    exact h
  · have h := Nat.mul_le_mul (Nat.mul_le_mul hr hr) hd
    exact h

-- The squared length and endpoint scores are sums of two squared differences.
theorem square_sum_bound (x y : Nat) (hx : x ≤ 2^19) (hy : y ≤ 2^19) :
    x*x + y*y ≤ 2^39 := by
  have h1 := Nat.mul_le_mul hx hx
  have h2 := Nat.mul_le_mul hy hy
  omega

theorem cross_square_bound (c : Nat) (hc : c ≤ 2^39) :
    c*c ≤ 2^78 := by
  have h := Nat.mul_le_mul hc hc
  exact h

-- Each weight in an interior projection is positive and at most d.
theorem interior_weights (n d : Nat) (hn : 0 < n) (hd : n < d) :
    0 < d ∧ 0 < d-n ∧ n ≤ d ∧ d-n ≤ d := by omega

theorem weighted_product_bound (w a : Nat) (hw : w ≤ 2^39)
    (ha : a ≤ 2^18) : w*a ≤ 2^57 := by
  have h := Nat.mul_le_mul hw ha
  exact h

-- Convex reconstruction: the nonnegative weights sum to d, so even
-- opposite-signed endpoint products and their sum stay within d * 2^18.
theorem signed_reconstruction (a b n d : Int)
    (ha : -262144 ≤ a ∧ a ≤ 262144)
    (hb : -262144 ≤ b ∧ b ≤ 262144)
    (hn : 0 < n ∧ n < d) (hd : d ≤ 549755813888) :
    -(2^57) ≤ (d-n)*a ∧ (d-n)*a ≤ 2^57 ∧
    -(2^57) ≤ n*b ∧ n*b ≤ 2^57 ∧
    -(2^57) ≤ (d-n)*a+n*b ∧ (d-n)*a+n*b ≤ 2^57 := by
  have h1 := Int.mul_nonneg (show 0 ≤ d-n by omega) (show 0 ≤ a+262144 by omega)
  have h2 := Int.mul_nonneg (show 0 ≤ d-n by omega) (show 0 ≤ 262144-a by omega)
  have h3 := Int.mul_nonneg (show 0 ≤ n by omega) (show 0 ≤ b+262144 by omega)
  have h4 := Int.mul_nonneg (show 0 ≤ n by omega) (show 0 ≤ 262144-b by omega)
  grind

theorem rounding_remainder (U V q r : Nat)
    (hr : r < V) (hu : U = q * V + r) :
    q * V ≤ U ∧ 2 * r < 2 * V := by
  constructor <;> omega

theorem rounded_carry (q : Nat) (hq : q < 2^53) :
    q + 1 ≤ 2^53 := by omega

theorem normal_exponent (g k carry : Int)
    (hg : -39 ≤ g ∧ g ≤ 78) (hk : -8 ≤ k ∧ k ≤ 0)
    (hc : 0 ≤ carry ∧ carry ≤ 1) :
    -47 ≤ g + k + carry ∧ g + k + carry ≤ 79 := by omega

-- The correction bit doubles the smaller aligned operand when needed.
theorem grid_exponent (A B L : Nat)
    (hA : L ≤ A ∧ A < 2 * L) (hB : L ≤ B ∧ B < 2 * L) :
    B ≤ A * 2^(if A < B then 1 else 0) ∧
      A * 2^(if A < B then 1 else 0) < 2 * B := by
  by_cases h : A < B
  · simp only [h, ite_true, Nat.pow_one]
    omega
  · simp only [h, ite_false, Nat.pow_zero, Nat.mul_one]
    omega

-- Cancelling a positive power preserves the normalized interval.
theorem cancel_pow2_interval (u v k : Nat)
    (h : (2^52 * v) * 2^k ≤ u * 2^k ∧
      u * 2^k < (2^53 * v) * 2^k) :
    2^52 * v ≤ u ∧ u < 2^53 * v := by
  exact ⟨Nat.le_of_mul_le_mul_right h.1 (Nat.pow_pos (by omega)),
    Nat.lt_of_mul_lt_mul_right h.2⟩

-- The shifted operands, multiplied back by the cancelled power.
theorem shifted_pow2_identity (p a k : Nat) (h : a ≤ k) :
    (p * 2^(k-a)) * 2^a = p * 2^k := by
  rw [Nat.mul_assoc, ← Nat.pow_add]
  congr 2
  omega

-- Native alignment cancels the common power before comparing operands.
-- Both shift counts and the aligned operand fit their native representation.
theorem native_alignment (P D a b : Nat)
    (hp : 2^a ≤ P ∧ P < 2 * 2^a)
    (hd : 2^b ≤ D ∧ D < 2 * 2^b)
    (ha : a ≤ 78) (hb : b ≤ 39) (hD : D ≤ 2^39) :
    (a ≥ b → a-b ≤ 78 ∧ D * 2^(a-b) < 2^79 ∧
      (P < D * 2^(a-b) ↔ P * 2^b < D * 2^a)) ∧
    (a < b → b-a ≤ 39 ∧ P * 2^(b-a) < 2^79 ∧
      (P * 2^(b-a) < D ↔ P * 2^b < D * 2^a)) ∧
    (let c := if P * 2^b < D * 2^a then 1 else 0
     let k := b+c+52
     k-a ≤ 91 ∧ a-k ≤ 91) := by
  have powbound : ∀ n : Nat, n ≤ 78 → 2 * 2^n ≤ 2^79 := by
    intro n hn
    have h := Nat.pow_le_pow_right (by omega : 0 < 2) hn
    calc
      2 * 2^n ≤ 2 * 2^78 := Nat.mul_le_mul_left 2 h
      _ = 2^79 := by decide
  constructor
  · intro h
    have ident := shifted_pow2_identity D b a h
    have upper := Nat.mul_lt_mul_of_pos_right hd.2 (show 0 < 2^(a-b) from Nat.pow_pos (by omega))
    have bound : D * 2^(a-b) < 2 * 2^a := by
      calc
        D * 2^(a-b) < (2 * 2^b) * 2^(a-b) := upper
        _ = 2 * 2^a := by rw [Nat.mul_assoc, ← Nat.pow_add]; congr 2; omega
    refine ⟨by omega, Nat.lt_of_lt_of_le bound (powbound a ha), ?_⟩
    rw [← ident]
    exact (Nat.mul_lt_mul_right (Nat.pow_pos (by omega))).symm
  constructor
  · intro h
    have ident := shifted_pow2_identity P a b (by omega)
    have upper := Nat.mul_lt_mul_of_pos_right hp.2 (show 0 < 2^(b-a) from Nat.pow_pos (by omega))
    have bound : P * 2^(b-a) < 2 * 2^b := by
      calc
        P * 2^(b-a) < (2 * 2^a) * 2^(b-a) := upper
        _ = 2 * 2^b := by rw [Nat.mul_assoc, ← Nat.pow_add]; congr 2; omega
    refine ⟨by omega, Nat.lt_of_lt_of_le bound (powbound b (by omega)), ?_⟩
    rw [← ident]
    exact (Nat.mul_lt_mul_right (Nat.pow_pos (by omega))).symm
  · dsimp
    split
    · have de : b = 39 → D = 2^39 := by intro h; rw [h] at hd; omega
      have pe : a = 0 → 1 ≤ P := by intro h; rw [h] at hp; simp at hp; omega
      have exc : b = 39 → a = 0 → ¬ P * 2^b < D * 2^a := by
        intro h j
        have hD := de h
        have hP := pe j
        rw [h, j, hD]
        simp
        omega
      rename_i hc
      have := exc
      omega
    · omega

-- Shift the numerator or denominator according to the signed exponent.
-- The bit-length inequalities are the defining bounds for a and b.
theorem grid_shift_bounds (P D a b : Nat)
    (hp : 2^a ≤ P ∧ P < 2 * 2^a)
    (hd : 2^b ≤ D ∧ D < 2 * 2^b)
    (hP : P ≤ 2^78) (hD : D ≤ 2^39) :
    let A := P * 2^b
    let B := D * 2^a
    let c := if A < B then 1 else 0
    let k := b + c + 52
    let U := if a ≤ k then P * 2^(k-a) else P
    let V := if a ≤ k then D else D * 2^(a-k)
    2^52 * V ≤ U ∧ U < 2^53 * V ∧ U < 2^128 ∧ V < 2^128 := by
  dsimp
  let A := P * 2^b
  let B := D * 2^a
  let c := if A < B then 1 else 0
  let k := b + c + 52
  have ha : 2^(a+b) ≤ A ∧ A < 2 * 2^(a+b) := by
    dsimp [A]
    rw [Nat.pow_add]
    constructor
    · exact Nat.mul_le_mul_right _ hp.1
    · have h := Nat.mul_lt_mul_of_pos_right hp.2 (show 0 < 2^b from Nat.pow_pos (by omega))
      simpa [Nat.mul_assoc] using h
  have hb : 2^(a+b) ≤ B ∧ B < 2 * 2^(a+b) := by
    dsimp [B]
    rw [Nat.pow_add, Nat.mul_comm (2^a) (2^b)]
    constructor
    · exact Nat.mul_le_mul_right _ hd.1
    · have h := Nat.mul_lt_mul_of_pos_right hd.2 (show 0 < 2^a from Nat.pow_pos (by omega))
      simpa [Nat.mul_assoc] using h
  have hn : B ≤ A * 2^c ∧ A * 2^c < 2*B := grid_exponent A B (2^(a+b)) ha hb
  have heq : P * 2^k = (A * 2^c) * 2^52 := by
    dsimp [A, k]
    rw [Nat.pow_add, Nat.pow_add]
    simp [Nat.mul_assoc]
  have heqB : (2^52 * D) * 2^a = B * 2^52 := by
    dsimp [B]
    ac_rfl
  have heqB' : (2^53 * D) * 2^a = (2*B) * 2^52 := by
    change (2^53 * D) * 2^a = (2*(D*2^a))*2^52
    have hpow : 2^53 = 2 * 2^52 := by decide
    rw [hpow]
    ac_rfl
  by_cases h : a ≤ k
  · have hi := shifted_pow2_identity P a k h
    have hlo := Nat.mul_le_mul_right (2^52) hn.1
    have hhi := Nat.mul_lt_mul_of_pos_right hn.2 (by decide : 0 < 2^52)
    have interval : 2^52*D ≤ P*2^(k-a) ∧ P*2^(k-a) < 2^53*D := by
      apply cancel_pow2_interval _ _ a
      rw [hi, heq, heqB, heqB']
      exact ⟨hlo, hhi⟩
    change 2^52 * (if a ≤ k then D else D * 2^(a-k)) ≤ (if a ≤ k then P*2^(k-a) else P) ∧ (if a ≤ k then P*2^(k-a) else P) < 2^53*(if a ≤ k then D else D*2^(a-k)) ∧ (if a ≤ k then P*2^(k-a) else P) < 2^128 ∧ (if a ≤ k then D else D*2^(a-k)) < 2^128
    simp only [h, ite_true]
    have bound := Nat.mul_le_mul_left (2^53) hD
    constructor
    · exact interval.1
    constructor
    · exact interval.2
    constructor <;> omega
  · have hk : k ≤ a := by omega
    have hi := shifted_pow2_identity D k a hk
    have hlo := Nat.mul_le_mul_right (2^52) hn.1
    have hhi := Nat.mul_lt_mul_of_pos_right hn.2 (by decide : 0 < 2^52)
    have interval : 2^52*(D*2^(a-k)) ≤ P ∧ P < 2^53*(D*2^(a-k)) := by
      apply cancel_pow2_interval _ _ k
      constructor
      · calc
          (2^52 * (D*2^(a-k))) * 2^k = B * 2^52 := by rw [Nat.mul_assoc, hi, ← Nat.mul_assoc, heqB]
          _ ≤ P * 2^k := by rw [heq]; exact hlo
      · calc
          P * 2^k = (A*2^c)*2^52 := heq
          _ < (2*B)*2^52 := hhi
          _ = (2^53 * (D*2^(a-k))) * 2^k := by
            symm
            rw [Nat.mul_assoc, hi, ← Nat.mul_assoc, heqB']
    change 2^52 * (if a ≤ k then D else D * 2^(a-k)) ≤ (if a ≤ k then P*2^(k-a) else P) ∧ (if a ≤ k then P*2^(k-a) else P) < 2^53*(if a ≤ k then D else D*2^(a-k)) ∧ (if a ≤ k then P*2^(k-a) else P) < 2^128 ∧ (if a ≤ k then D else D*2^(a-k)) < 2^128
    simp only [h, ite_false]
    constructor
    · exact interval.1
    constructor
    · exact interval.2
    constructor <;> omega

-- Once division has produced a normalized quotient, rounding either keeps it
-- in range or carries the sole overflow bit into the exponent.
theorem normalized_rounding (q increment : Nat)
    (hq : 2^52 ≤ q ∧ q < 2^53) (hi : increment ≤ 1) :
    let rounded := q + increment
    let significand := if rounded = 2^53 then rounded / 2 else rounded
    2^52 ≤ significand ∧ significand < 2^53 := by
  dsimp
  split <;> omega

-- The division remainder is strictly below the actual normalized divisor.
theorem normalized_double_remainder (r v : Nat)
    (hr : r < v) (hv : v ≤ 2^92) : 2*r < 2^93 := by
  omega

-- Division of the normalized operands yields the actual significand and remainder.
theorem grid_division (U V : Nat) (hv : 0 < V)
    (hlo : 2^52 * V ≤ U) (hhi : U < 2^53 * V) :
    2^52 ≤ U / V ∧ U / V < 2^53 ∧ U % V < V := by
  refine ⟨(Nat.le_div_iff_mul_le hv).2 hlo, ?_, Nat.mod_lt U hv⟩
  exact (Nat.div_lt_iff_lt_mul hv).2 hhi

-- The actual division and rounding values for the specified grid scaling.
theorem grid_round_bounds (P D : Nat) (hp : 0 < P ∧ P ≤ 2^78)
    (hd : 0 < D ∧ D ≤ 2^39) :
    let a := P.log2
    let b := D.log2
    let c := if P * 2^b < D * 2^a then 1 else 0
    let k := b + c + 52
    let U := if a ≤ k then P * 2^(k-a) else P
    let V := if a ≤ k then D else D * 2^(a-k)
    let q := U / V
    let r := U % V
    let inc := if 2*r > V ∨ (2*r = V ∧ q % 2 = 1) then 1 else 0
    let rounded := q + inc
    let carry := if rounded = 2^53 then 1 else 0
    let significand := if rounded = 2^53 then rounded / 2 else rounded
    let exponent : Int := (a : Int) - (b : Int) - (c : Int) - 8 + (carry : Int)
    0 < V ∧ U < 2^128 ∧ V < 2^128 ∧
    2^52 ≤ q ∧ q < 2^53 ∧ r < V ∧ 2*r < 2^93 ∧
    2^52 ≤ significand ∧ significand < 2^53 ∧
    -47 ≤ exponent ∧ exponent ≤ 79 := by
  dsimp
  let a := P.log2
  let b := D.log2
  let c := if P * 2^b < D * 2^a then 1 else 0
  let k := b + c + 52
  let U := if a ≤ k then P * 2^(k-a) else P
  let V := if a ≤ k then D else D * 2^(a-k)
  have ha : 2^a ≤ P ∧ P < 2 * 2^a := by
    constructor
    · exact Nat.log2_self_le (by omega)
    · simpa [a, Nat.pow_succ, Nat.mul_comm] using (Nat.lt_log2_self (n := P))
  have hb : 2^b ≤ D ∧ D < 2 * 2^b := by
    constructor
    · exact Nat.log2_self_le (by omega)
    · simpa [b, Nat.pow_succ, Nat.mul_comm] using (Nat.lt_log2_self (n := D))
  have ab : a ≤ 78 := by
    have h : P < 2^79 := by omega
    have := (Nat.log2_lt (n := P) (k := 79) (by omega)).2 h
    omega
  have bb : b ≤ 39 := by
    have h : D < 2^40 := by omega
    have := (Nat.log2_lt (n := D) (k := 40) (by omega)).2 h
    omega
  have cb : c ≤ 1 := by dsimp [c]; split <;> omega
  have exceptional : b = 39 → a = 0 → c = 0 := by
    intro be ae
    have de : D = 2^39 := by rw [be] at hb; omega
    dsimp [c]
    rw [be, ae, de]
    simp only [Nat.pow_zero, Nat.mul_one]
    split <;> omega
  have gb : -39 ≤ (a : Int) - (b : Int) - (c : Int) ∧
      (a : Int) - (b : Int) - (c : Int) ≤ 78 := by
    have ex := exceptional
    omega
  have bounds : 2^52 * V ≤ U ∧ U < 2^53 * V ∧ U < 2^128 ∧ V < 2^128 :=
    grid_shift_bounds P D a b ha hb hp.2 hd.2
  have vp : 0 < V := by
    dsimp [V]; split
    · exact hd.1
    · exact Nat.mul_pos hd.1 (Nat.pow_pos (by omega))
  have div := grid_division U V vp bounds.1 bounds.2.1
  have vb : V ≤ 2^92 := by
    dsimp [V, U] at bounds ⊢
    by_cases h : a ≤ k <;> simp only [h, ite_true, ite_false] at bounds ⊢ <;> omega
  have dr := normalized_double_remainder (U % V) V div.2.2 vb
  have ib : (if 2*(U%V) > V ∨ (2*(U%V) = V ∧ U/V%2 = 1) then 1 else 0) ≤ 1 := by split <;> omega
  have nr := normalized_rounding (U/V) _ ⟨div.1, div.2.1⟩ ib
  have carryb : (if U / V + (if 2 * (U % V) > V ∨ 2 * (U % V) = V ∧ U / V % 2 = 1 then 1 else 0) = 2^53 then 1 else 0 : Nat) ≤ 1 := by
    by_cases h : U / V + (if 2 * (U % V) > V ∨ 2 * (U % V) = V ∧ U / V % 2 = 1 then 1 else 0) = 2^53 <;> simp [h]
  dsimp at nr
  dsimp [a, b, c, k, U, V] at *
  omega

end Picking
