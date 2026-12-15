/- Integer model of the indexed shape draw. The native guard checks first
   before subtracting it. Upload caps the number of initialized records at
   UInt32.max, even on a 64-bit host. Inst has a checked 96 byte ABI. -/
namespace Gekko.Shapes

def valid (n first count : Int) : Prop :=
  0 ≤ first ∧ 0 < count ∧ first ≤ n ∧ count ≤ n - first

theorem exact_span (n first count : Int) :
    valid n first count ↔ 0 ≤ first ∧ 0 < count ∧ first + count ≤ n := by
  unfold valid
  omega

theorem instance_address (n first count iid : Int)
    (uploaded : n ≤ 4294967295) (span : valid n first count)
    (inside : 0 ≤ iid ∧ iid < count) :
    0 ≤ first + iid ∧ first + iid < n ∧ first + iid < 4294967296 ∧
    (first + iid) * 96 + 96 ≤ n * 96 ∧ n * 96 ≤ 9223372036854775807 := by
  unfold valid at span
  omega

def growth (required old limit : Nat) :=
  min limit (max 4096 (max required (min old 4611686018427387903 * 2)))

theorem safe_growth (required old limit : Nat) (fits : required ≤ limit)
    (native : limit ≤ 9223372036854775807) :
    required ≤ growth required old limit ∧ growth required old limit ≤ limit ∧
    growth required old limit ≤ 9223372036854775807 ∧
    min old 4611686018427387903 * 2 ≤ 9223372036854775807 := by
  unfold growth
  omega

end Gekko.Shapes
