/-
  Checked arithmetic of the Gekko persistent quad store (quad_store/design.md, "Checked storage
  and emission" and "Arithmetic and lifecycle correspondence"; quad_store/checks.odin).

  Scope. The pure decisions the production code calls directly:
    clamp_limit -> clampLimit        sat_double  -> satDouble
    size_check  -> sizeCode          grow_plan   -> growCode / growWant
    range_plan  -> rangeCode         box_ok      -> boxCode
  and the upload transition `stepCode / stepCap / stepLive` that `upload` follows. The Odin tests
  run the same numbered vectors through the private production helpers and compare with
  quad_store/BoundsDriver.lean row by row (QUAD_STORE_CASES / QUAD_STORE_ORACLE). These theorems
  do NOT cover Metal, floating point, native object lifetime, the 127-record immediate batch of
  the renderer, GPU rasterization or caller synchronization, and they do not verify the compiler.

  Encoding. Error codes are the package order
    0 None, 8 Invalid_Range, 9 Overflow, 10 Device_Limit, 12 Mapping.
  Odin bools are Nat 0/1. All quantities are Lean `Int`, so extreme machine values need no special
  case. The Odin domains are: host int (i64), unsigned device limit (u64) clamped to i64.
  Numerals are written inline so `omega` needs no unfolding:
    9223372036854775807 = 2^63 - 1 (I64_MAX), -9223372036854775808 = -(2^63) (I64_MIN),
    4611686018427387903 = I64_MAX / 2, 4294967295 = 2^32 - 1 (U32_MAX and MAX_RECORDS),
    18446744073709551615 = 2^64 - 1, 137438953440 = 32 * (2^32 - 1), stride 32, alignment 8.
  This file is pure: no main, IO, partial, unsafe or external implementation.
-/
namespace Gekko.QuadStore

/-! ## Saturating doubling and the unsigned device limit -/

def satDouble (c : Int) : Int :=
  if c ≤ 0 then 0 else if 4611686018427387903 < c then 9223372036854775807 else 2 * c

def imin (a b : Int) : Int := if a ≤ b then a else b
def imax (a b : Int) : Int := if a ≤ b then b else a

theorem satDouble_range (c : Int) :
    0 ≤ satDouble c ∧ satDouble c ≤ 9223372036854775807 := by
  unfold satDouble
  repeat' split
  all_goals omega

/-- Doubling is evaluated only on `0 < c ≤ I64_MAX / 2`, where `2 * c` fits. -/
theorem satDouble_mul_safe (c : Int) (h0 : ¬ c ≤ 0) (h1 : ¬ 4611686018427387903 < c) :
    0 < 2 * c ∧ 2 * c ≤ 9223372036854775806 := by
  omega

theorem satDouble_exact (c : Int) (h0 : 0 < c) (h1 : c ≤ 4611686018427387903) :
    satDouble c = 2 * c := by
  unfold satDouble
  repeat' split
  all_goals omega

/-- Saturation never lowers a representable positive value. -/
theorem satDouble_ge (c : Int) (h0 : 0 < c) (h1 : c ≤ 9223372036854775807) :
    c ≤ satDouble c := by
  unfold satDouble
  repeat' split
  all_goals omega

/-- The unsigned device limit, clamped to the signed range before narrowing. -/
def clampLimit (raw : Int) : Int :=
  if 9223372036854775807 < raw then 9223372036854775807 else raw

theorem clampLimit_range (raw : Int) (h0 : 0 ≤ raw) (h1 : raw ≤ 18446744073709551615) :
    0 ≤ clampLimit raw ∧ clampLimit raw ≤ 9223372036854775807 ∧
      (raw ≤ 9223372036854775807 → clampLimit raw = raw) := by
  unfold clampLimit
  repeat' split
  all_goals omega

/-! ## Sizing -/

def sizeCode (n limit : Int) : Nat :=
  if limit < 0 ∨ n < 0 ∨ 4294967295 < n then 9 else if limit < 32 * n then 10 else 0

def sizeBytes (n limit : Int) : Int :=
  if limit < 0 ∨ n < 0 ∨ 4294967295 < n then 0 else if limit < 32 * n then 0 else 32 * n

theorem size_ok_iff (n limit : Int) :
    sizeCode n limit = 0 ↔ (0 ≤ limit ∧ 0 ≤ n ∧ n ≤ 4294967295 ∧ 32 * n ≤ limit) := by
  unfold sizeCode
  repeat' split
  all_goals omega

/-- The product is formed only for `0 ≤ n ≤ MAX_RECORDS`, where it is at most 32 * (2^32 - 1). -/
theorem size_mul_safe (n limit : Int) (h : ¬ (limit < 0 ∨ n < 0 ∨ 4294967295 < n)) :
    0 ≤ 32 * n ∧ 32 * n ≤ 137438953440 := by
  omega

theorem size_bytes_exact (n limit : Int) (h : sizeCode n limit = 0) : sizeBytes n limit = 32 * n := by
  have e := (size_ok_iff n limit).mp h
  unfold sizeBytes
  repeat' split
  all_goals omega

/-! ## Growth -/

def growCode (cap limit n : Int) : Nat :=
  if cap < 0 ∨ limit < 0 then 9
  else if limit < cap then 10
  else if n < 0 ∨ 4294967295 < n then 9
  else if limit < 32 * n then 10
  else 0

def growWant (cap limit n : Int) : Int :=
  if cap < 0 ∨ limit < 0 ∨ limit < cap ∨ n < 0 ∨ 4294967295 < n ∨ limit < 32 * n then 0
  else if 32 * n ≤ cap then cap
  else imin limit (imax 4096 (imax (32 * n) (satDouble cap)))

def growBytes (cap limit n : Int) : Int :=
  if cap < 0 ∨ limit < 0 ∨ limit < cap ∨ n < 0 ∨ 4294967295 < n ∨ limit < 32 * n then 0 else 32 * n

theorem grow_ok_iff (cap limit n : Int) :
    growCode cap limit n = 0 ↔
      (0 ≤ cap ∧ cap ≤ limit ∧ 0 ≤ n ∧ n ≤ 4294967295 ∧ 32 * n ≤ limit) := by
  unfold growCode
  repeat' split
  all_goals omega

theorem grow_covers (cap limit n : Int) (h : growCode cap limit n = 0) :
    32 * n ≤ growWant cap limit n := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant imin imax satDouble
  repeat' split
  all_goals omega

/-- Never rounds beyond the limit. -/
theorem grow_cap (cap limit n : Int) (h : growCode cap limit n = 0) :
    growWant cap limit n ≤ limit := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant imin imax satDouble
  repeat' split
  all_goals omega

/-- Sufficient capacity is returned unchanged. -/
theorem grow_keeps (cap limit n : Int) (h : growCode cap limit n = 0) (hs : 32 * n ≤ cap) :
    growWant cap limit n = cap := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant
  repeat' split
  all_goals omega

/-- Capacity never shrinks. -/
theorem grow_monotone (cap limit n : Int) (h : growCode cap limit n = 0) :
    cap ≤ growWant cap limit n := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant imin imax satDouble
  repeat' split
  all_goals omega

/-- A growth at least doubles, up to the limit and saturation. -/
theorem grow_geometric (cap limit n : Int) (h : growCode cap limit n = 0) (hg : cap < 32 * n) :
    imin limit (satDouble cap) ≤ growWant cap limit n := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant imin imax satDouble
  repeat' split
  all_goals omega

/-- A growth never requests less than the 4096 byte floor unless the limit is smaller. -/
theorem grow_floor (cap limit n : Int) (h : growCode cap limit n = 0) (hg : cap < 32 * n) :
    imin limit 4096 ≤ growWant cap limit n := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growWant imin imax satDouble
  repeat' split
  all_goals omega

theorem grow_bytes_exact (cap limit n : Int) (h : growCode cap limit n = 0) :
    growBytes cap limit n = 32 * n := by
  have e := (grow_ok_iff cap limit n).mp h
  unfold growBytes
  repeat' split
  all_goals omega

/-! ## Upload transition: (capacity, live) -> (capacity', live') -/

def stepCap (cap limit n : Int) : Int :=
  if growCode cap limit n = 0 then growWant cap limit n else cap

def stepLive (cap limit n : Int) : Int :=
  if growCode cap limit n = 0 then n else 0

/-- Invariant of a store: capacity within the limit and the live prefix inside the allocation. -/
theorem step_inv (cap live limit n : Int)
    (h : 0 ≤ cap ∧ cap ≤ limit ∧ 0 ≤ live ∧ 32 * live ≤ cap) :
    0 ≤ stepCap cap limit n ∧ stepCap cap limit n ≤ limit ∧ 0 ≤ stepLive cap limit n ∧
      32 * stepLive cap limit n ≤ stepCap cap limit n := by
  have e := grow_ok_iff cap limit n
  have a : growCode cap limit n = 0 → 32 * n ≤ growWant cap limit n := grow_covers cap limit n
  have b : growCode cap limit n = 0 → growWant cap limit n ≤ limit := grow_cap cap limit n
  have c : growCode cap limit n = 0 → cap ≤ growWant cap limit n := grow_monotone cap limit n
  unfold stepCap stepLive
  repeat' split
  all_goals omega

/-- A failed replacement clears the live prefix and keeps the old allocation for retry. -/
theorem step_failure (cap limit n : Int) (h : growCode cap limit n ≠ 0) :
    stepCap cap limit n = cap ∧ stepLive cap limit n = 0 := by
  unfold stepCap stepLive
  repeat' split
  all_goals omega

/-- A successful replacement publishes exactly n records. -/
theorem step_success (cap limit n : Int) (h : growCode cap limit n = 0) :
    stepLive cap limit n = n ∧ stepCap cap limit n = growWant cap limit n := by
  unfold stepCap stepLive
  repeat' split
  all_goals omega

/-- An empty replacement keeps the capacity and leaves no drawable record. -/
theorem step_empty (cap limit : Int) (h : growCode cap limit 0 = 0) :
    stepCap cap limit 0 = cap ∧ stepLive cap limit 0 = 0 := by
  have e := (grow_ok_iff cap limit 0).mp h
  have k := grow_keeps cap limit 0 h (by omega)
  unfold stepCap stepLive
  repeat' split
  all_goals omega

/-! ## Range plan shared by validate_range and encode -/

def rangeCode (cap limit live first count : Int) (present : Nat) : Nat :=
  if cap < 0 ∨ limit < 0 then 9
  else if limit < cap then 10
  else if live < 0 ∨ 4294967295 < live then 9
  else if limit < 32 * live then 10
  else if cap < 32 * live then 8
  else if first < 0 ∨ live < first ∨ first % 8 ≠ 0 ∨ count ≤ 0 ∨ live - first < count then 8
  else if present = 0 then 12
  else if cap < 32 * first then 8
  else if cap - 32 * first < 32 * count then 8
  else 0

theorem range_ok_iff (cap limit live first count : Int) (present : Nat) :
    rangeCode cap limit live first count present = 0 ↔
      (0 ≤ cap ∧ cap ≤ limit ∧ 0 ≤ live ∧ live ≤ 4294967295 ∧ 32 * live ≤ cap ∧
        0 ≤ first ∧ first ≤ live ∧ first % 8 = 0 ∧ 0 < count ∧ count ≤ live - first ∧
        present ≠ 0 ∧ 32 * first ≤ cap ∧ 32 * count ≤ cap - 32 * first) := by
  unfold rangeCode
  repeat' split
  all_goals omega

/-- With no live record every range is Invalid_Range, whatever the allocation state. -/
theorem range_empty_invalid (cap limit first count : Int) (present : Nat)
    (h0 : 0 ≤ cap) (h1 : cap ≤ limit) :
    rangeCode cap limit 0 first count present = 8 := by
  unfold rangeCode
  repeat' split
  all_goals omega

/-- Each draw lies inside the live prefix and the allocation, and the offset is 256-aligned. -/
theorem range_contained (cap limit live first count : Int) (present : Nat)
    (hl : limit ≤ 9223372036854775807)
    (h : rangeCode cap limit live first count present = 0) :
    32 * first ≤ 32 * live ∧ 32 * first + 32 * count ≤ 32 * live ∧ 32 * live ≤ cap ∧
      32 * first + 32 * count ≤ cap ∧ cap ≤ 9223372036854775807 ∧ (32 * first) % 256 = 0 ∧
      first + count ≤ live ∧ live ≤ 4294967295 := by
  have e := (range_ok_iff cap limit live first count present).mp h
  omega

/-- Every evaluated intermediate of an accepted range is a signed 64-bit value. -/
theorem range_intermediates (cap limit live first count : Int) (present : Nat)
    (hl : limit ≤ 9223372036854775807)
    (h : rangeCode cap limit live first count present = 0) :
    (-9223372036854775808 ≤ 32 * live ∧ 32 * live ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ live - first ∧ live - first ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ 32 * first ∧ 32 * first ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ 32 * count ∧ 32 * count ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ cap - 32 * first ∧ cap - 32 * first ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ first + count ∧ first + count ≤ 9223372036854775807) ∧
      (-9223372036854775808 ≤ 32 * first + 32 * count ∧
        32 * first + 32 * count ≤ 9223372036854775807) := by
  have e := (range_ok_iff cap limit live first count present).mp h
  omega

/-- Operand safety on rejection paths: each operation is evaluated only after the guard that
bounds it, for every signed input. -/
theorem range_live_mul_safe (cap limit live : Int)
    (_g1 : ¬ (cap < 0 ∨ limit < 0)) (_g2 : ¬ limit < cap) (g3 : ¬ (live < 0 ∨ 4294967295 < live)) :
    0 ≤ 32 * live ∧ 32 * live ≤ 137438953440 := by
  omega

theorem range_diff_safe (live first : Int) (hlive : 0 ≤ live ∧ live ≤ 4294967295)
    (g : 0 ≤ first ∧ first ≤ live) : 0 ≤ live - first ∧ live - first ≤ 4294967295 := by
  omega

theorem range_first_mul_safe (live first : Int) (hlive : 0 ≤ live ∧ live ≤ 4294967295)
    (g : 0 ≤ first ∧ first ≤ live) : 0 ≤ 32 * first ∧ 32 * first ≤ 137438953440 := by
  omega

theorem range_count_mul_safe (live first count : Int) (hlive : 0 ≤ live ∧ live ≤ 4294967295)
    (g : 0 ≤ first ∧ first ≤ live) (gc : 0 < count ∧ count ≤ live - first) :
    0 < 32 * count ∧ 32 * count ≤ 137438953440 := by
  omega

theorem range_sub_safe (cap off : Int) (_g0 : 0 ≤ cap) (g : off ≤ cap) (g1 : 0 ≤ off) :
    0 ≤ cap - off ∧ cap - off ≤ cap := by
  omega

/-- Shader indices. The draw binds the buffer at `32 * first` with base instance zero, so
instance `iid` reads record `first + iid`. For 0 ≤ iid < count both fit UInt32, the record is
live and its 32 bytes end inside the live prefix and the allocation. -/
theorem draw_index_bounds (cap limit live first count iid : Int) (present : Nat)
    (_hl :limit ≤ 9223372036854775807)
    (h : rangeCode cap limit live first count present = 0) (h0 : 0 ≤ iid) (h1 : iid < count) :
    0 ≤ iid ∧ iid ≤ 4294967295 ∧ 0 ≤ first ∧ first ≤ 4294967295 ∧ count ≤ 4294967295 ∧
      0 ≤ first + iid ∧ first + iid ≤ 4294967295 ∧ first + iid < live ∧ iid + 1 ≤ count ∧
      32 * (iid + 1) ≤ 32 * count ∧ 32 * first + 32 * (iid + 1) ≤ 32 * live ∧ 32 * live ≤ cap := by
  have e := (range_ok_iff cap limit live first count present).mp h
  omega

/-- A valid range exists only when a live record exists. -/
theorem range_needs_live (cap limit live first count : Int) (present : Nat)
    (h : rangeCode cap limit live first count present = 0) : 0 < live := by
  have e := (range_ok_iff cap limit live first count present).mp h
  omega

/-- A well-formed span without a published buffer and mapping is Mapping, never Invalid_Range. -/
theorem range_mapping (cap limit live first count : Int)
    (h : 0 ≤ cap ∧ cap ≤ limit ∧ 0 ≤ live ∧ live ≤ 4294967295 ∧ 32 * live ≤ cap ∧
      0 ≤ first ∧ first ≤ live ∧ first % 8 = 0 ∧ 0 < count ∧ count ≤ live - first) :
    rangeCode cap limit live first count 0 = 12 := by
  unfold rangeCode
  repeat' split
  all_goals omega

/-! ## Pixel box acceptance (integer containment before NDC conversion) -/

def boxCode (l t r b w h : Int) : Nat :=
  if w ≤ 0 ∨ h ≤ 0 ∨ l < 0 ∨ r ≤ l ∨ w < r ∨ t < 0 ∨ b ≤ t ∨ h < b then 0 else 1

theorem box_ok_iff (l t r b w h : Int) :
    boxCode l t r b w h = 1 ↔
      (0 < w ∧ 0 < h ∧ 0 ≤ l ∧ l < r ∧ r ≤ w ∧ 0 ≤ t ∧ t < b ∧ b ≤ h) := by
  unfold boxCode
  repeat' split
  all_goals omega

/-- Accepted edges are exact integers inside the target, so no clamp or second rounding applies,
and both extents are positive and at most the target extent. -/
theorem box_contained (l t r b w h : Int) (hc : boxCode l t r b w h = 1) :
    0 ≤ l ∧ 1 ≤ r - l ∧ r - l ≤ w ∧ 0 ≤ t ∧ 1 ≤ b - t ∧ b - t ≤ h := by
  have e := (box_ok_iff l t r b w h).mp hc
  omega

/-! ## Alignment -/

theorem offset_aligned (first : Int) (h : first % 8 = 0) : (32 * first) % 256 = 0 := by
  omega

end Gekko.QuadStore
