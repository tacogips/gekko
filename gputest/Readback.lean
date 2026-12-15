/-
  Executable decisions and proofs behind the gputest readback plan (gputest/readback.odin).
  The same definitions that carry the theorems print the vector rows
  (`lean --run gputest/Readback.lean`). `gputest/check.py` feeds identical keys to the
  production Odin helpers (`gputest/vectors`) and to an independent arbitrary-precision
  Python generator, so neither side is a hand port of the other.

  Evaluation order of `plan_readback` (signed 64-bit `int`, `limit` constrained to
  255 <= limit <= M with M = 2^63 - 1; production always passes M):

      reject w <= 0 or h <= 0                       -- decision 0 (invalid)
      reject w > (limit - 255) / 4                  -- decision 1 (add)
      row    = 4 * w
      stride = ((row + 255) / 256) * 256
      reject h > limit / stride                     -- decision 2 (height)
      staged = stride * h ; packed = row * h        -- decision 3 (ok)

  Proved here (exact integer arithmetic): acceptance iff positive dimensions, the safe
  rounded addition and the rounded total within the limit; every intermediate is
  representable; the stride is the minimal positive multiple of 256 covering the row; packed
  <= staged; both exclusive row ends and every pixel offset lie inside their capacities;
  compaction preserves row, column and channel and copies no padding; exact-alignment, last
  byte, width-1, limit-256 and width-64 cases; and the composed 1..16384 axis predicate
  always yields an accepted plan under M.

  Not proved (direct test obligations): driver behavior, Metal copy semantics, the Odin
  compiler and memory. This is differential correspondence with the production helper, not
  machine verification of Odin.

  Vector columns (TSV, keyed by (limit, w, h); booleans 0/1, absent fields -1):
    ROW limit w h axis_ok decision row stride staged packed last_staged last_packed
        staged_fit_exact staged_fit_short packed_fit_exact packed_fit_short
  `last_staged = (h-1)*stride + 4*(w-1)` and `last_packed = (h-1)*row + 4*(w-1)` are the
  byte offsets of the first channel of the last pixel. A fit column is 1 when the capacity
  (exactly `staged`/`packed`, or one byte short) covers the layout.
-/
namespace Gekko.Gputest

/-- Largest signed 64-bit value, written as a literal so every proof stays linear. -/
def maxI : Int := 9223372036854775807

/-- Rounded-up staging pitch. -/
def stride (w : Int) : Int := (4 * w + 255) / 256 * 256

def staged (w h : Int) : Int := h * stride w

def packed (w h : Int) : Int := h * (4 * w)

/-- 0 invalid, 1 add, 2 height, 3 ok. The first conjunct states the limit contract. -/
def decision (limit w h : Int) : Nat :=
  if limit < 255 ∨ maxI < limit ∨ w ≤ 0 ∨ h ≤ 0 then 0
  else if (limit - 255) / 4 < w then 1
  else if limit / stride w < h then 2
  else 3

/-- The composed texture-axis predicate used at every texture boundary. -/
def axisOk (w h : Int) : Prop := 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384

instance (w h : Int) : Decidable (axisOk w h) :=
  inferInstanceAs (Decidable (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384))

theorem maxI_value : maxI = 9223372036854775807 := rfl

/-! ## Stride -/

theorem stride_props (w : Int) (_hw : 0 < w) :
    0 < stride w ∧ stride w % 256 = 0 ∧ 4 * w ≤ stride w ∧ stride w < 4 * w + 256 := by
  unfold stride
  omega

/-- The stride is the minimal multiple of 256 covering the row. -/
theorem stride_minimal (w m : Int) (_hw : 0 < w) (_hm : m % 256 = 0) (_hr : 4 * w ≤ m) :
    stride w ≤ m := by
  unfold stride
  omega

theorem stride_exact_aligned (w : Int) (_hw : 0 < w) (_h64 : w % 64 = 0) : stride w = 4 * w := by
  unfold stride
  omega

theorem stride_width_one : stride 1 = 256 := by
  unfold stride
  omega

/-! ## Acceptance -/

theorem ok_imp (limit w h : Int) (h0 : decision limit w h = 3) :
    255 ≤ limit ∧ limit ≤ maxI ∧ 0 < w ∧ 0 < h ∧ 4 * w + 255 ≤ limit ∧ h * stride w ≤ limit := by
  unfold decision at h0
  repeat' split at h0
  all_goals
    first
      | omega
      | (have hs : 0 < stride w := by unfold stride; omega
         have hq := (Int.le_ediv_iff_mul_le hs).mp (by omega : h ≤ limit / stride w)
         omega)

theorem ok_of (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w) (_h4 : 0 < h)
    (_h5 : 4 * w + 255 ≤ limit) (h6 : h * stride w ≤ limit) : decision limit w h = 3 := by
  have hs : 0 < stride w := by unfold stride; omega
  have hq : h ≤ limit / stride w := (Int.le_ediv_iff_mul_le hs).mpr h6
  unfold decision
  repeat' split
  all_goals omega

theorem ok_iff (limit w h : Int) :
    decision limit w h = 3 ↔
      (255 ≤ limit ∧ limit ≤ maxI ∧ 0 < w ∧ 0 < h ∧ 4 * w + 255 ≤ limit ∧ h * stride w ≤ limit) :=
  ⟨ok_imp limit w h, fun ⟨a, b, c, d, e, f⟩ => ok_of limit w h a b c d e f⟩

/-- Each guard rejects with its own decision, in order. -/
theorem invalid_first (limit w h : Int) (h0 : limit < 255 ∨ maxI < limit ∨ w ≤ 0 ∨ h ≤ 0) :
    decision limit w h = 0 := by
  unfold decision
  repeat' split
  all_goals omega

theorem add_rejects (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w)
    (_h4 : 0 < h) (_h5 : limit < 4 * w + 255) : decision limit w h = 1 := by
  unfold decision
  repeat' split
  all_goals omega

theorem height_rejects (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w)
    (_h4 : 0 < h) (_h5 : 4 * w + 255 ≤ limit) (h6 : limit < h * stride w) :
    decision limit w h = 2 := by
  have hs : 0 < stride w := by unfold stride; omega
  have hq : limit / stride w < h := by
    by_cases hc : h ≤ limit / stride w
    · have hm := (Int.le_ediv_iff_mul_le hs).mp hc
      omega
    · omega
  unfold decision
  repeat' split
  all_goals omega

/-! ## Every intermediate is representable and ordered -/

theorem plan_bounds (limit w h : Int) (h0 : decision limit w h = 3) :
    4 * w + 255 ≤ maxI ∧ 4 * w ≤ stride w ∧ stride w ≤ limit ∧ staged w h ≤ limit ∧
      staged w h ≤ maxI ∧ packed w h ≤ staged w h ∧ 0 < packed w h := by
  obtain ⟨_, _, c, d, _, _⟩ := ok_imp limit w h h0
  have hp := stride_props w c
  have hm : h * (4 * w) ≤ h * stride w := Int.mul_le_mul_of_nonneg_left (by omega) (by omega)
  have hpos : 0 < h * (4 * w) := Int.mul_pos d (by omega)
  unfold staged packed
  omega

/-! ## Row and pixel containment -/

theorem staged_row_end (limit w h y : Int) (h0 : decision limit w h = 3) (_hy0 : 0 ≤ y) (_hy : y < h) :
    y * stride w + 4 * w ≤ staged w h := by
  have hi := ok_imp limit w h h0
  have hp := stride_props w hi.2.2.1
  have hm : (y + 1) * stride w ≤ h * stride w :=
    Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
  have hexp : (y + 1) * stride w = y * stride w + 1 * stride w := Int.add_mul y 1 (stride w)
  unfold staged
  omega

theorem packed_row_end (limit w h y : Int) (h0 : decision limit w h = 3) (_hy0 : 0 ≤ y) (_hy : y < h) :
    y * (4 * w) + 4 * w ≤ packed w h := by
  have hi := ok_imp limit w h h0
  have hm : (y + 1) * (4 * w) ≤ h * (4 * w) :=
    Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
  have hexp : (y + 1) * (4 * w) = y * (4 * w) + 1 * (4 * w) := Int.add_mul y 1 (4 * w)
  unfold packed
  omega

/-- A pixel channel lies inside its row, hence inside both layouts. -/
theorem pixel_in_row (w x c : Int) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    0 ≤ 4 * x + c ∧ 4 * x + c < 4 * w := by
  omega

theorem staged_pixel_in_range (limit w h x y c : Int) (h0 : decision limit w h = 3) (hy0 : 0 ≤ y)
    (hy : y < h) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    y * stride w + (4 * x + c) < staged w h := by
  have hrow := staged_row_end limit w h y h0 hy0 hy
  omega

theorem packed_pixel_in_range (limit w h x y c : Int) (h0 : decision limit w h = 3) (hy0 : 0 ≤ y)
    (hy : y < h) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    y * (4 * w) + (4 * x + c) < packed w h := by
  have hrow := packed_row_end limit w h y h0 hy0 hy
  omega

/-- Compaction copies source offset y*stride+i to destination offset y*row+i for i < row. The
    pixel (x, c) with i = 4x+c keeps its row y, column and channel at both offsets, and the
    padding offsets i >= row are never copied. -/
theorem compact_preserves (w x c i : Int) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4)
    (_hi : i = 4 * x + c) : i < 4 * w ∧ i / 4 = x ∧ i % 4 = c := by
  omega

/-- Distinct (y, i) with i < row map to distinct destination offsets: rows tile packed. -/
theorem packed_rows_tile (w y : Int) (_hw : 0 < w) :
    (y + 1) * (4 * w) = y * (4 * w) + 4 * w := by
  have h1 := Int.add_mul y 1 (4 * w)
  omega

theorem staged_rows_disjoint (w y : Int) (hw : 0 < w) :
    y * stride w + 4 * w ≤ (y + 1) * stride w := by
  have hp := stride_props w hw
  have h1 := Int.add_mul y 1 (stride w)
  omega

/-- The last byte of the last pixel is the final byte of the last row, inside both layouts. -/
theorem last_byte_staged (limit w h : Int) (h0 : decision limit w h = 3) :
    (h - 1) * stride w + 4 * (w - 1) + 3 + 1 ≤ staged w h := by
  have hi := ok_imp limit w h h0
  have hp := stride_props w hi.2.2.1
  have h1 := Int.sub_mul h 1 (stride w)
  unfold staged
  omega

theorem last_byte_packed (limit w h : Int) (_h0 : decision limit w h = 3) :
    (h - 1) * (4 * w) + 4 * (w - 1) + 3 + 1 = packed w h := by
  have h1 := Int.sub_mul h 1 (4 * w)
  unfold packed
  omega

/-- With exact alignment (w a multiple of 64) staging adds no padding at all. -/
theorem aligned_no_padding (w h : Int) (hw : 0 < w) (h64 : w % 64 = 0) : staged w h = packed w h := by
  have h1 := stride_exact_aligned w hw h64
  unfold staged packed
  rw [h1]

/-! ## Small limits and boundary cases -/

/-- At limit 256 even widths 1..64 fail the safe addition although a 256-byte stride exists. -/
theorem limit256_rejects (w h : Int) (hw : 0 < w) (hh : 0 < h) : decision 256 w h = 1 :=
  add_rejects 256 w h (by omega) (by have hM := maxI_value; omega) hw hh (by omega)

/-- Width 64 first fits at limit 511 for height 1, and not at 510. -/
theorem width64_first_fit : decision 511 64 1 = 3 ∧ decision 510 64 1 = 1 := by
  constructor
  · exact ok_of 511 64 1 (by omega) (by have hM := maxI_value; omega) (by omega) (by omega)
      (by omega) (by unfold stride; omega)
  · exact add_rejects 510 64 1 (by omega) (by have hM := maxI_value; omega) (by omega) (by omega)
      (by omega)

/-- Width 1 needs exactly one 256-byte stride row per image row. -/
theorem width_one_staged (h : Int) : staged 1 h = h * 256 := by
  unfold staged
  rw [stride_width_one]

/-- The composed 1..=16384 axis predicate always yields an accepted plan under M. -/
theorem axis_plan_ok (w h : Int) (ha : axisOk w h) : decision maxI w h = 3 := by
  unfold axisOk at ha
  obtain ⟨_, _, _, d⟩ := ha
  have hM := maxI_value
  have hs : stride w ≤ 65536 := by unfold stride; omega
  have hs0 : 0 ≤ stride w := by unfold stride; omega
  have hm : h * stride w ≤ 16384 * 65536 := Int.mul_le_mul d hs hs0 (by omega)
  apply ok_of
  all_goals omega

/-! ## Vectors -/

def b2i (b : Bool) : Int := if b then 1 else 0

def opt (present : Bool) (v : Int) : String := if present then toString v else "-1"

def fit (cap need : Int) : Int := if need ≤ cap then 1 else 0

def fmtRow (limit w h : Int) : String :=
  let d := decision limit w h
  let name := match d with
    | 0 => "invalid"
    | 1 => "add"
    | 2 => "height"
    | _ => "ok"
  let hasRow := decide (2 ≤ d)
  let isOk := decide (d = 3)
  let s := stride w
  let st := staged w h
  let pk := packed w h
  let cells : List String := [
    toString limit, toString w, toString h,
    toString (b2i (decide (axisOk w h))), name,
    opt hasRow (4 * w), opt hasRow s,
    opt isOk st, opt isOk pk,
    opt isOk ((h - 1) * s + 4 * (w - 1)), opt isOk ((h - 1) * (4 * w) + 4 * (w - 1)),
    opt isOk (fit st st), opt isOk (fit (st - 1) st),
    opt isOk (fit pk pk), opt isOk (fit (pk - 1) pk)]
  "ROW\t" ++ String.intercalate "\t" cells

def smallLimits : List Int := [255, 256, 258, 259, 510, 511, 767, 1023]

def axisSet : List Int :=
  [-9223372036854775808, -1, 0, 1, 2, 63, 64, 65, 127, 128, 129, 16383, 16384, 16385, maxI]

def widthNeighbors : List Int :=
  let b := (maxI - 255) / 4
  [b - 1, b, b + 1]

/-- Heights around floor(M / stride) for every positive addition-safe width of the M set. -/
def heightNeighbors (w : Int) : List Int :=
  let q := maxI / stride w
  [q - 1, q, q + 1]

def keyEq (a b : Int × Int) : Bool := a.1 == b.1 && a.2 == b.2

/-- Deduplicated (w, h) keys of the M group, in first-seen order. -/
def maxKeys : List (Int × Int) :=
  let grid := axisSet.flatMap fun w => axisSet.map fun h => (w, h)
  let edge := widthNeighbors.map fun w => (w, (1 : Int))
  let safe := axisSet.filter fun w => decide (0 < w ∧ 4 * w + 255 ≤ maxI)
  let tall := safe.flatMap fun w => (heightNeighbors w).map fun h => (w, h)
  (grid ++ edge ++ tall).foldl
    (fun acc k => if acc.any (keyEq k) then acc else acc ++ [k]) []

def vectors : IO Unit := do
  for limit in smallLimits do
    for wi in [0:195] do
      for hi in [0:7] do
        IO.println (fmtRow limit ((wi : Int) - 1) ((hi : Int) - 1))
  for (w, h) in maxKeys do
    IO.println (fmtRow maxI w h)

end Gekko.Gputest

def main : IO Unit := Gekko.Gputest.vectors
