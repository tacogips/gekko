/-
  Executable decisions and proofs behind the image painter (images/upload.odin, plan.odin,
  painter.odin). The same definitions that carry the theorems print the test vectors
  (`lean --run images/Decisions.lean`): `images/check.py` compares those rows with the
  decisions of the production Odin guards and planner, so neither side is a hand port.

  Error codes: 0 None, 1 Bad_Input, 2 Not_Ready, 3 Device_Mismatch, 4 Unsupported, 5 Metal.

  Proved here (exact integer arithmetic):
    * upload layout guards, the quotient decision, row containment and overflow bounds;
    * zero and negative clip extents and the precedence of invalid metadata;
    * first-pixel edge rule, center membership, clamping, adjacent-edge partition, empty
      iff uncovered, positive in-range scissor on hits, exact dyadic sampling scaling and
      independence of the sampling box from the clip.
  Not proved (direct test obligations): IEEE rounding, Metal precision, shader output,
  compiler output, object lifetime and the driver.

  The real-valued step from the Odin rule `E(e) = clamp(ceil((e / L) * N - 0.5), 0, N)` to
  the integer test `2 e N <= (2 i + 1) L` is `ceil(x - 1/2) <= i  <->  x - 1/2 <= i` for
  integral i, with x = eN/L; the integer form is the definition used below.
-/
namespace Gekko.Images

def errName : Nat → String
  | 0 => "None"
  | 1 => "Bad_Input"
  | 2 => "Not_Ready"
  | 3 => "Device_Mismatch"
  | 4 => "Unsupported"
  | _ => "Metal"

/-! ## Checked upload layout (`upload_layout`) -/

/-- Same ordered guards as `upload_layout`. `ptr` is 1 when readable storage exists. -/
def uploadErr (w h s n ptr : Int) : Nat :=
  if w ≤ 0 ∨ h ≤ 0 ∨ n < 0 then 1
  else if 16384 < w ∨ 16384 < h then 4
  else if s < 4 * w ∨ s % 4 ≠ 0 then 1
  else if 65536 < s then 4
  else if ptr ≤ 0 ∨ n < 4 * w then 1
  else if (n - 4 * w) / s < h - 1 then 1
  else 0

/-- Exact number of bytes an accepted upload may read. -/
def uploadReq (w h s : Int) : Int := (h - 1) * s + 4 * w

/-- Acceptance implies every shape guard and the product form of the length bound. The
    product is never formed by the production code: it uses the quotient. -/
theorem upload_ok_imp (w h s n ptr : Int) (h0 : uploadErr w h s n ptr = 0) :
    0 < w ∧ 0 < h ∧ 0 ≤ n ∧ w ≤ 16384 ∧ h ≤ 16384 ∧ 4 * w ≤ s ∧ s % 4 = 0 ∧
      s ≤ 65536 ∧ 0 < ptr ∧ 4 * w ≤ n ∧ uploadReq w h s ≤ n := by
  unfold uploadErr at h0
  unfold uploadReq
  repeat' split at h0
  all_goals
    first
      | omega
      | (have hq := (Int.le_ediv_iff_mul_le (by omega : 0 < s)).mp (by omega : h - 1 ≤ (n - 4 * w) / s); omega)

/-- The shape guards plus the product bound give acceptance. -/
theorem upload_ok_of (w h s n ptr : Int) (_h1 : 0 < w) (_h2 : 0 < h) (_h3 : 0 ≤ n)
    (_h4 : w ≤ 16384) (_h5 : h ≤ 16384) (_h6 : 4 * w ≤ s) (_h7 : s % 4 = 0)
    (_h8 : s ≤ 65536) (_h9 : 0 < ptr) (_h10 : 4 * w ≤ n) (h11 : uploadReq w h s ≤ n) :
    uploadErr w h s n ptr = 0 := by
  unfold uploadReq at h11
  have hq : h - 1 ≤ (n - 4 * w) / s :=
    (Int.le_ediv_iff_mul_le (by omega : 0 < s)).mpr (by omega)
  unfold uploadErr
  repeat' split
  all_goals omega

/-- Natural-number form of the quotient test used by the production guard. -/
theorem quotient_iff (hm row stride len : Nat) (hs : 0 < stride) (_hrow : row ≤ len) :
    hm ≤ (len - row) / stride ↔ hm * stride + row ≤ len := by
  rw [Nat.le_div_iff_mul_le hs]
  omega

/-- A non-positive dimension or negative length is Bad_Input even beside an oversized
    other dimension. -/
theorem upload_nonpositive_first (w h s n ptr : Int) (h0 : w ≤ 0 ∨ h ≤ 0 ∨ n < 0) :
    uploadErr w h s n ptr = 1 := by
  unfold uploadErr
  rw [ite_eq_left h0]

/-- Either dimension above the cap is Unsupported once the positive guards pass. -/
theorem upload_cap_unsupported (w h s n ptr : Int) (_h1 : 0 < w) (_h2 : 0 < h) (_h3 : 0 ≤ n)
    (h4 : 16384 < w ∨ 16384 < h) : uploadErr w h s n ptr = 4 := by
  unfold uploadErr
  have hn : ¬ (w ≤ 0 ∨ h ≤ 0 ∨ n < 0) := by omega
  rw [ite_eq_right hn, ite_eq_left h4]

/-- Every accepted row lies inside the slice. Row r occupies [r*s, r*s+row). -/
theorem row_inside (r h s row n : Int) (_hr0 : 0 ≤ r) (hr : r ≤ h - 1) (hs : 0 ≤ s)
    (hreq : (h - 1) * s + row ≤ n) : r * s + row ≤ n := by
  have hm : r * s ≤ (h - 1) * s := Int.mul_le_mul_of_nonneg_right hr hs
  omega

/-- Rows do not overlap when the stride is at least one row. -/
theorem rows_disjoint (r s row : Int) (hrow : row ≤ s) : r * s + row ≤ (r + 1) * s := by
  have hm : (r + 1) * s = r * s + 1 * s := Int.add_mul r 1 s
  omega

/-- Height one needs exactly one row: no stride, no padding. -/
theorem height_one_exact (w s n : Int) : uploadReq w 1 s ≤ n ↔ 4 * w ≤ n := by
  unfold uploadReq
  omega

/-- The required length is not `stride * height`: a padded 3x1 image with stride 64 and
    exactly 12 readable bytes is accepted although 64 * 1 > 12. -/
theorem not_stride_times_height : uploadErr 3 1 64 12 1 = 0 ∧ ¬ (64 * 1 ≤ (12 : Int)) :=
  ⟨upload_ok_of 3 1 64 12 1 (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega) (by omega) (by omega) (by omega) (by unfold uploadReq; omega), by omega⟩

/-- Accepted layouts stay far below the signed 64-bit and `NS.UInteger` ranges, so the
    last row offset, endpoint and pitch conversions cannot overflow. -/
theorem required_small (w h s : Int) (_h1 : 0 < w) (_h2 : 0 < h) (_h4 : w ≤ 16384)
    (_h5 : h ≤ 16384) (_h6 : 4 * w ≤ s) (_h8 : s ≤ 65536) :
    uploadReq w h s ≤ 1073741824 := by
  unfold uploadReq
  have hm : (h - 1) * s ≤ 16383 * 65536 :=
    Int.mul_le_mul (by omega) (by omega) (by omega) (by omega)
  omega

/-! ## Planner flags and clip decisions (`plan_draw`) -/

/-- First error for one draw after texture checks. `flag`: 0 none, 1 invalid alpha tag,
    2 invalid bounds metadata, 3 invalid clip metadata, 4 or 5 unrepresentable sampling
    conversion (overflow or zero/subnormal extent). bw, bh are the bounds extents and
    cw, ch the clip extents. -/
def geoErr (flag : Nat) (bw bh cw ch : Int) : Nat :=
  if flag = 1 then 1
  else if flag = 2 ∨ bw ≤ 0 ∨ bh ≤ 0 then 1
  else if flag = 3 ∨ cw < 0 ∨ ch < 0 then 1
  else if 4 ≤ flag then 1
  else 0

theorem geo_ok_iff (flag : Nat) (bw bh cw ch : Int) :
    geoErr flag bw bh cw ch = 0 ↔ flag = 0 ∧ 0 < bw ∧ 0 < bh ∧ 0 ≤ cw ∧ 0 ≤ ch := by
  unfold geoErr
  repeat' split
  all_goals omega

/-- A negative clip extent rejects once earlier guards pass. -/
theorem negative_clip_rejects (flag : Nat) (bw bh cw ch : Int) (_hf : flag = 0)
    (_hb : 0 < bw ∧ 0 < bh) (_hc : cw < 0 ∨ ch < 0) : geoErr flag bw bh cw ch = 1 := by
  unfold geoErr
  repeat' split
  all_goals omega

/-- A zero clip extent beside a nonnegative other one is None (a miss). -/
theorem zero_clip_none (bw bh cw ch : Int) (_hb : 0 < bw ∧ 0 < bh) (_hc : 0 ≤ cw ∧ 0 ≤ ch)
    (_hz : cw = 0 ∨ ch = 0) : geoErr 0 bw bh cw ch = 0 := by
  unfold geoErr
  repeat' split
  all_goals omega

/-- Invalid metadata or failed sampling conversion still rejects behind a zero clip. -/
theorem zero_clip_precedence (flag : Nat) (bw bh ch : Int) (_hf : 1 ≤ flag ∧ flag ≤ 5) :
    geoErr flag bw bh 0 ch = 1 := by
  unfold geoErr
  repeat' split
  all_goals omega

/-! ## First pixel of a half-open center rule (`quad_pixel_box` edge rule) -/

/-- First index at or after `i` (within `fuel` steps) that satisfies `P`, else `i + fuel`. -/
def firstFrom (P : Nat → Bool) : Nat → Nat → Nat
  | 0, i => i
  | fuel + 1, i => if P i then i else firstFrom P fuel (i + 1)

theorem firstFrom_succ (P : Nat → Bool) (n i : Nat) :
    firstFrom P (n + 1) i = if P i then i else firstFrom P n (i + 1) := rfl

theorem firstFrom_ge (P : Nat → Bool) : ∀ fuel i : Nat, i ≤ firstFrom P fuel i := by
  intro fuel
  induction fuel with
  | zero => intro i; simp [firstFrom]
  | succ n ih =>
    intro i
    rw [firstFrom_succ]
    by_cases h : P i = true
    · rw [ite_eq_left h]; omega
    · rw [ite_eq_right h]; have := ih (i + 1); omega

theorem firstFrom_le (P : Nat → Bool) : ∀ fuel i : Nat, firstFrom P fuel i ≤ i + fuel := by
  intro fuel
  induction fuel with
  | zero => intro i; simp [firstFrom]
  | succ n ih =>
    intro i
    rw [firstFrom_succ]
    by_cases h : P i = true
    · rw [ite_eq_left h]; omega
    · rw [ite_eq_right h]; have := ih (i + 1); omega

/-- For a predicate that is monotone in the index, "the first index is at most p" is exactly
    "the predicate holds at p", for every p inside the scanned window. -/
theorem firstFrom_le_iff (P : Nat → Bool)
    (mono : ∀ a b : Nat, a ≤ b → P a = true → P b = true) :
    ∀ fuel i p : Nat, i ≤ p → p < i + fuel → (firstFrom P fuel i ≤ p ↔ P p = true) := by
  intro fuel
  induction fuel with
  | zero =>
    intro i p hip hp
    exact absurd hp (by omega)
  | succ n ih =>
    intro i p hip hp
    rw [firstFrom_succ]
    by_cases h : P i = true
    · rw [ite_eq_left h]
      exact ⟨fun _ => mono i p hip h, fun _ => hip⟩
    · rw [ite_eq_right h]
      by_cases hpi : p = i
      · have h1 := firstFrom_ge P n (i + 1)
        constructor
        · intro hle
          omega
        · intro hp'
          rw [hpi] at hp'
          exact absurd hp' h
      · exact ih (i + 1) p (by omega) (by omega)

/-- Center test of pixel `i` against the logical edge numerator `e` over the common
    denominator: `2 e N <= (2 i + 1) L` (L is the positive logical length numerator). -/
def ctrle (e L : Int) (N : Nat) (i : Nat) : Bool :=
  decide (2 * e * (N : Int) ≤ (2 * (i : Int) + 1) * L)

/-- Pixel edge: the first index in [0, N] whose center is not left of the edge (N if none). -/
def edgeIdx (e L : Int) (N : Nat) : Nat := firstFrom (ctrle e L N) N 0

theorem ctrle_mono (e L : Int) (N : Nat) (hL : 0 < L) (a b : Nat) (hab : a ≤ b)
    (h : ctrle e L N a = true) : ctrle e L N b = true := by
  unfold ctrle at h ⊢
  have h' := of_decide_eq_true h
  apply decide_eq_true
  have hm : (2 * (a : Int) + 1) * L ≤ (2 * (b : Int) + 1) * L :=
    Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
  omega

/-- For every pixel p < N: E(e) <= p iff 2 e N <= (2 p + 1) L. -/
theorem edge_iff (e L : Int) (N : Nat) (hL : 0 < L) (p : Nat) (hp : p < N) :
    edgeIdx e L N ≤ p ↔ 2 * e * (N : Int) ≤ (2 * (p : Int) + 1) * L := by
  have key := firstFrom_le_iff (ctrle e L N)
    (fun a b hab h => ctrle_mono e L N hL a b hab h) N 0 p (by omega) (by omega)
  unfold edgeIdx
  refine key.trans ?_
  unfold ctrle
  exact ⟨fun h => of_decide_eq_true h, fun h => decide_eq_true h⟩

/-- Clamping: the edge is always inside [0, N]. -/
theorem edgeIdx_le (e L : Int) (N : Nat) : edgeIdx e L N ≤ N := by
  have key := firstFrom_le (ctrle e L N) N 0
  unfold edgeIdx
  omega

/-- A larger logical edge never gives a smaller pixel edge. -/
theorem edge_mono (e f L : Int) (N : Nat) (hL : 0 < L) (_hef : e ≤ f) :
    edgeIdx e L N ≤ edgeIdx f L N := by
  by_cases hc : edgeIdx f L N < N
  · have h2 := (edge_iff f L N hL (edgeIdx f L N) hc).mp (Nat.le_refl _)
    have hN : (0 : Int) ≤ (N : Int) := by omega
    have h3 : 2 * e * (N : Int) ≤ 2 * f * (N : Int) :=
      Int.mul_le_mul_of_nonneg_right (by omega) hN
    exact (edge_iff e L N hL (edgeIdx f L N) hc).mpr (by omega)
  · have := edgeIdx_le e L N
    omega

/-- Half-open center membership: pixel p is covered by [lo, hi) exactly when its center
    lies in the interval, for p inside the target. -/
theorem center_iff (lo hi L : Int) (N : Nat) (hL : 0 < L) (p : Nat) (hp : p < N) :
    (edgeIdx lo L N ≤ p ∧ p < edgeIdx hi L N) ↔
      (2 * lo * (N : Int) ≤ (2 * (p : Int) + 1) * L ∧
        (2 * (p : Int) + 1) * L < 2 * hi * (N : Int)) := by
  have h1 := edge_iff lo L N hL p hp
  have h2 := edge_iff hi L N hL p hp
  omega

/-- Adjacent spans sharing an edge partition their union. -/
theorem adjacent_partition (e1 e2 e3 L : Int) (N : Nat) (hL : 0 < L) (h12 : e1 ≤ e2)
    (h23 : e2 ≤ e3) (p : Nat) :
    (edgeIdx e1 L N ≤ p ∧ p < edgeIdx e3 L N) ↔
      ((edgeIdx e1 L N ≤ p ∧ p < edgeIdx e2 L N) ∨ (edgeIdx e2 L N ≤ p ∧ p < edgeIdx e3 L N)) := by
  have a := edge_mono e1 e2 L N hL h12
  have b := edge_mono e2 e3 L N hL h23
  omega

/-- Adjacent spans sharing an edge never both contain a pixel (no double blend). -/
theorem adjacent_disjoint (e1 e2 e3 L : Int) (N : Nat) (p : Nat) :
    ¬ ((edgeIdx e1 L N ≤ p ∧ p < edgeIdx e2 L N) ∧ (edgeIdx e2 L N ≤ p ∧ p < edgeIdx e3 L N)) := by
  omega

/-- Empty iff uncovered: some pixel is covered exactly when the edges are strictly ordered. -/
theorem covered_iff (lo hi L : Int) (N : Nat) :
    (∃ p : Nat, p < N ∧ edgeIdx lo L N ≤ p ∧ p < edgeIdx hi L N) ↔
      edgeIdx lo L N < edgeIdx hi L N := by
  have hb := edgeIdx_le hi L N
  constructor
  · intro ⟨p, _, h1, h2⟩
    omega
  · intro h
    exact ⟨edgeIdx lo L N, by omega, Nat.le_refl _, h⟩

/-! ## Axes, dyadic vectors and sampling -/

structure Axis where
  k : Nat
  N : Nat
  bx : Int
  bw : Int
  cx : Int
  cw : Int
  deriving Inhabited

/-- Logical length numerator in sixteenths: L = 2^k points. -/
def Axis.L16 (a : Axis) : Int := 16 * (2 : Int) ^ a.k
def Axis.lo (a : Axis) : Int := max a.bx (max a.cx 0)
def Axis.hi (a : Axis) : Int := min (a.bx + a.bw) (min (a.cx + a.cw) a.L16)
def Axis.eLo (a : Axis) : Nat := edgeIdx a.lo a.L16 a.N
def Axis.eHi (a : Axis) : Nat := edgeIdx a.hi a.L16 a.N

/-- Sampling value in units of 1/4096 target pixels of a value v given in sixteenths of a
    logical point: v * N * 2^(8 - k). Depends on k, N and v only, never on the clip. -/
def Axis.sample (a : Axis) (v : Int) : Int := v * (a.N : Int) * ((2 ^ (8 - a.k) : Nat) : Int)

theorem pow_split : ∀ k : Nat, k < 9 → 2 ^ (8 - k) * 2 ^ k = 256 := by
  decide

/-- The scaling identity: sample * 2^k = v * N * 256, i.e. v/16 * (N / 2^k) * 4096. -/
theorem sample_scaling (k N : Nat) (v : Int) (hk : k < 9) :
    v * (N : Int) * ((2 ^ (8 - k) : Nat) : Int) * ((2 ^ k : Nat) : Int) = v * (N : Int) * 256 := by
  have h := pow_split k hk
  have h2 : ((2 ^ (8 - k) : Nat) : Int) * ((2 ^ k : Nat) : Int) = 256 := by
    rw [← Int.natCast_mul, h]
    rfl
  calc v * (N : Int) * ((2 ^ (8 - k) : Nat) : Int) * ((2 ^ k : Nat) : Int)
      = v * (N : Int) * (((2 ^ (8 - k) : Nat) : Int) * ((2 ^ k : Nat) : Int)) :=
        Int.mul_assoc (v * (N : Int)) _ _
    _ = v * (N : Int) * 256 := by rw [h2]

/-- Changing only the clip leaves the sampling box unchanged. -/
theorem sample_clip_indep (a : Axis) (cx cw : Int) (v : Int) :
    ({ a with cx := cx, cw := cw } : Axis).sample v = a.sample v := rfl

/-- Numerator and divisor of the UV at pixel p's center, in 1/4096 pixel units. -/
def Axis.uvNum (a : Axis) (p : Nat) : Int := (2 * (p : Int) + 1) * 2048 - a.sample a.bx
def Axis.uvDen (a : Axis) : Int := a.sample a.bw

theorem uv_clip_indep (a : Axis) (cx cw : Int) (p : Nat) :
    ({ a with cx := cx, cw := cw } : Axis).uvNum p = a.uvNum p ∧
      ({ a with cx := cx, cw := cw } : Axis).uvDen = a.uvDen := ⟨rfl, rfl⟩

/-- Hit decision: positive clip extents, nonempty logical intersection and nonempty pixel
    spans on both axes. -/
def geoHit (ax ay : Axis) : Bool :=
  decide (0 < ax.cw ∧ 0 < ay.cw ∧ ax.lo < ax.hi ∧ ay.lo < ay.hi ∧
    ax.eLo < ax.eHi ∧ ay.eLo < ay.eHi)

/-- A zero clip extent never hits. -/
theorem zero_clip_miss (ax ay : Axis) (_h : ax.cw = 0 ∨ ay.cw = 0) : geoHit ax ay = false := by
  unfold geoHit
  exact decide_eq_false (fun hh => by omega)

/-- On a hit the scissor is a positive in-range box on both axes. -/
theorem hit_scissor (ax ay : Axis) (h : geoHit ax ay = true) :
    0 < ax.eHi - ax.eLo ∧ ax.eHi ≤ ax.N ∧ 0 < ay.eHi - ay.eLo ∧ ay.eHi ≤ ay.N := by
  unfold geoHit at h
  have hh := of_decide_eq_true h
  have hx : ax.eHi ≤ ax.N := edgeIdx_le ax.hi ax.L16 ax.N
  have hy : ay.eHi ≤ ay.N := edgeIdx_le ay.hi ay.L16 ay.N
  omega

/-! ## Vector emission (the same definitions as the proofs) -/

def flagFor (i : Nat) : Nat :=
  if i % 37 = 0 then 1
  else if i % 41 = 1 then 2
  else if i % 43 = 2 then 3
  else if i % 47 = 3 then 4
  else if i % 53 = 4 then 5
  else 0

def identityErr (s pr sd pd : Int) : Nat :=
  if s = 0 ∨ pr = 0 ∨ s = pr ∨ sd = 0 ∨ pd = 0 then 2
  else if sd ≠ pd then 3
  else 0

def deviceErr (chk enc tgt reference ed td : Int) : Nat :=
  if (chk ≠ 0 ∧ enc = 0) ∨ tgt = 0 then 1
  else if chk ≠ 0 ∧ ed ≠ reference then 3
  else if td ≠ reference then 3
  else 0

def dimErr (w h : Nat) : Nat :=
  if 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 then 0 else 4

def uploadRow (key : String) (w h s n ptr : Int) : IO Unit := do
  IO.println s!"IN\tU\t{key}\t{w}\t{h}\t{s}\t{n}\t{ptr}"
  let e := uploadErr w h s n ptr
  if e = 0 then
    IO.println s!"OUT\t{key}\t{errName e}\t{uploadReq w h s}"
  else
    IO.println s!"OUT\t{key}\t{errName e}"

def identityRow (key : String) (s pr sd pd : Int) : IO Unit := do
  IO.println s!"IN\tP\t{key}\t{s}\t{pr}\t{sd}\t{pd}"
  IO.println s!"OUT\t{key}\t{errName (identityErr s pr sd pd)}"

def deviceRow (key : String) (chk enc tgt reference ed td : Int) : IO Unit := do
  IO.println s!"IN\tD\t{key}\t{chk}\t{enc}\t{tgt}\t{reference}\t{ed}\t{td}"
  IO.println s!"OUT\t{key}\t{errName (deviceErr chk enc tgt reference ed td)}"

def dimRow (key : String) (w h : Nat) : IO Unit := do
  IO.println s!"IN\tT\t{key}\t{w}\t{h}"
  IO.println s!"OUT\t{key}\t{errName (dimErr w h)}"

def geoRow (key : String) (flag : Nat) (ax ay : Axis) : IO Unit := do
  IO.println s!"IN\tG\t{key}\t{flag}\t{ax.k}\t{ax.N}\t{ax.bx}\t{ax.bw}\t{ax.cx}\t{ax.cw}\t{ay.k}\t{ay.N}\t{ay.bx}\t{ay.bw}\t{ay.cx}\t{ay.cw}"
  let e := geoErr flag ax.bw ay.bw ax.cw ay.cw
  if e = 0 then
    let hit := geoHit ax ay
    let hv : Nat := if hit then 1 else 0
    let l : Nat := if hit then ax.eLo else 0
    let t : Nat := if hit then ay.eLo else 0
    let r : Nat := if hit then ax.eHi else 0
    let b : Nat := if hit then ay.eHi else 0
    IO.println s!"OUT\t{key}\t{errName e}\t{hv}\t{l}\t{t}\t{r}\t{b}\t{ax.sample ax.bx}\t{ay.sample ay.bx}\t{ax.sample ax.bw}\t{ay.sample ay.bw}"
  else
    IO.println s!"OUT\t{key}\t{errName e}"

def bxs : List Int := [-20, -8, -1, 0, 4, 12, 16, 60]
def bws : List Int := [-8, 0, 1, 5, 16, 48]
def cxs : List Int := [-16, 0, 3, 8, 13, 36]
def cws : List Int := [-4, 0, 2, 9, 32, 128]

def scenarios (k N : Nat) : Array Axis := Id.run do
  let mut out : Array Axis := #[]
  for bx in bxs do
    for bw in bws do
      for cx in cxs do
        for cw in cws do
          out := out.push { k := k, N := N, bx := bx, bw := bw, cx := cx, cw := cw }
  return out

def configs : List (Nat × Nat) :=
  [(0, 1), (0, 4), (1, 3), (2, 8), (3, 5), (4, 16), (8, 64)]

def uploadWidths : List Int := [-1, 0, 1, 3, 5, 16384, 16385]
def uploadHeights : List Int := [-1, 0, 1, 2, 16384, 16385]
def uploadStrides : List Int := [-4, 0, 3, 4, 12, 20, 64, 65536, 65537, 65540]
def uploadLengths : List Int :=
  [-1, 0, 11, 12, 13, 64, 75, 76, 128, 4611686018427387904, 9223372036854775807]
def zeroOne : List Int := [0, 1]
def idsA : List Int := [0, 1, 2]
def idsB : List Int := [0, 7, 8]
def idsC : List Int := [0, 7, 9]
def idsD : List Int := [0, 5]
def idsE : List Int := [0, 6]
def dims : List Nat := [0, 1, 16384, 16385, 4294967296, 18446744073709551615]
def flags : List Nat := [0, 1, 2, 3, 4, 5]

def vectors : IO Unit := do
  let mut n := 0
  -- Upload guards: signed extrema, cap neighbors, alignment, exact and extra lengths.
  for w in uploadWidths do
    for h in uploadHeights do
      for s in uploadStrides do
        for len in uploadLengths do
          for ptr in zeroOne do
            uploadRow s!"u{n}" w h s len ptr
            n := n + 1
  uploadRow s!"u{n}" 16384 16384 65536 1073741824 1
  n := n + 1
  uploadRow s!"u{n}" 16384 16384 65536 1073741823 1
  n := n + 1
  uploadRow s!"u{n}" 16384 16384 65536 9223372036854775807 1
  n := n + 1
  -- Opaque identity guards.
  for s in idsA do
    for pr in idsA do
      for sd in idsB do
        for pd in idsB do
          identityRow s!"p{n}" s pr sd pd
          n := n + 1
  for chk in zeroOne do
    for enc in idsD do
      for tgt in idsE do
        for ed in idsC do
          for td in idsC do
            deviceRow s!"d{n}" chk enc tgt 7 ed td
            n := n + 1
  -- Native dimension guard extremes (NS.UInteger is 64 bits).
  for w in dims do
    for h in dims do
      dimRow s!"t{n}" w h
      n := n + 1
  -- Geometry: dyadic scenarios paired across configurations.
  let cfgs := configs.toArray
  for ci in [0:cfgs.size] do
    let (kx, nx) := cfgs[ci]!
    let (ky, ny) := cfgs[(ci + 2) % cfgs.size]!
    let xs := scenarios kx nx
    let ys := scenarios ky ny
    for i in [0:xs.size] do
      let ax := xs[i]!
      -- i / 6 breaks the mod-6 phase lock between the cw indices of both axes.
      let ay := ys[(i * 7 + 3 + i / 6) % ys.size]!
      let f0 := flagFor i
      let flag := if (f0 = 4 ∨ f0 = 5) ∧ (ax.bw ≤ 0 ∨ ay.bw ≤ 0) then 0 else f0
      geoRow s!"g{n}" flag ax ay
      n := n + 1
  -- Hit-rich sweep: positive spans for every ordered config pair, including the
  -- fractional scales (1, 3) = 1.5x and (3, 5) = 0.625x, with negative origins,
  -- all clip sides, exact ties and one-off-tie positions from bxs / cxs / cws.
  for (kx, nx) in configs do
    for (ky, ny) in configs do
      let xs := (scenarios kx nx).filter (fun a => a.bw > 0 ∧ a.cw > 0)
      let ys := (scenarios ky ny).filter (fun a => a.bw > 0 ∧ a.cw > 0)
      for i in [0:xs.size] do
        if i % 1 = 0 then
          let ax := xs[i]!
          let ay := ys[(i * 5 + i / 4 + 1) % ys.size]!
          geoRow s!"h{n}" 0 ax ay
          n := n + 1
  -- Scale-relative sweep: box and clip positions are derived from each axis's logical
  -- length L16 = 16 * 2^k so spans genuinely overlap the target for every config, with
  -- negative origins, one-sixteenth and one-pixel spans, clips touching either edge, and
  -- full-length spans (1.5x and 0.625x included).
  for (kx, nx) in configs do
    for (ky, ny) in configs do
      let rel (k N : Nat) : Array Axis := Id.run do
        let L : Int := 16 * (2 : Int) ^ k
        let bxs' : List Int := [-L / 2, -1, 0, 1, L / 8 + 1, L / 4, L / 2]
        let bws' : List Int := [1, 5, L / 4, L / 2, L, 2 * L]
        let cxs' : List Int := [-3, 0, 1, L / 8, L / 4, L / 2, L - 1]
        let cws' : List Int := [1, 3, L / 4, L / 2, L, 2 * L]
        let mut out : Array Axis := #[]
        for bx in bxs' do
          for bw in bws' do
            for cx in cxs' do
              for cw in cws' do
                out := out.push { k := k, N := N, bx := bx, bw := bw, cx := cx, cw := cw }
        return out
      let xs := rel kx nx
      let ys := rel ky ny
      for i in [0:xs.size] do
        -- Stride 5 is coprime to 6 and 7, so every cw/cx index of x is visited. A stride
        -- of 6 would pin the x cw index to 0 (cw = 1) because i = ((bx*6+bw)*7+cx)*6+cw.
        if i % 5 = 0 then
          let ax := xs[i]!
          let ay := ys[(i * 11 + i / 7 + 5) % ys.size]!
          geoRow s!"s{n}" 0 ax ay
          n := n + 1
  -- Independently vary each side of the image and scissor about a central
  -- pixel. Endpoints are in sixteenths, so even a one-point logical target
  -- exercises distinct partially clipped and overhanging rectangles.
  let centered (k N i : Nat) : Axis :=
    let L : Int := 16 * (2 : Int) ^ k
    let bx := if i % 2 = 0 then -(L / 4) else L / 8
    let cx := if i / 2 % 2 = 0 then -(L / 8) else L / 4
    let hi := if i / 4 % 2 = 0 then 7 * L / 8 else 5 * L / 4
    let stop := if i / 8 = 0 then 3 * L / 4 else 9 * L / 8
    { k := k, N := N, bx := bx, bw := hi - bx, cx := cx, cw := stop - cx }
  for (kx, nx) in configs do
    for (ky, ny) in configs do
      for i in [0:16] do
        for j in [0:16] do
          geoRow s!"center{n}" 0 (centered kx nx i) (centered ky ny j)
          n := n + 1
  -- Invalid metadata or failed conversion behind a zero clip, and a hit beside it.
  for flag in flags do
    let ax : Axis := { k := 2, N := 8, bx := 4, bw := 16, cx := 0, cw := 0 }
    let ay : Axis := { k := 2, N := 8, bx := 4, bw := 16, cx := 0, cw := 64 }
    geoRow s!"z{n}" flag ax ay
    n := n + 1
    geoRow s!"z{n}" flag ay ax
    n := n + 1
    let hx : Axis := { ax with cw := 64 }
    geoRow s!"z{n}" flag hx ay
    n := n + 1

end Gekko.Images

def main : IO Unit := Gekko.Images.vectors
