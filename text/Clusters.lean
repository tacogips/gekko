/- At a bidirectional run boundary Core Text provides two candidate offsets.
   The model uses signed fixed-point units. Font metrics and floating-point
   precision are checked separately against real shaped lines. -/
namespace Gekko.Text.Clusters

def choose (edge primary secondary : Int) : Int :=
  if (edge - secondary).natAbs < (edge - primary).natAbs then secondary else primary

theorem primary_on_tie (edge primary secondary : Int)
    (h : (edge - primary).natAbs = (edge - secondary).natAbs) :
    choose edge primary secondary = primary := by
  unfold choose
  split <;> omega

-- If the two candidates differ by more than twice the measurement
-- uncertainty, the correct edge wins regardless of its affinity.
theorem unique_edge (edge target other : Int) (error : Nat)
    (near : (edge - target).natAbs ≤ error)
    (separated : 2 * error < (other - target).natAbs) :
    choose edge target other = target ∧ choose edge other target = target := by
  have closer : (edge - target).natAbs < (edge - other).natAbs := by omega
  unfold choose
  constructor <;> split <;> omega

theorem reversed_cluster (leading trailing x : Int) (rtl : trailing < leading) :
    (min leading trailing ≤ x ∧ x < max leading trailing) ↔
    (trailing ≤ x ∧ x < leading) := by omega

end Gekko.Text.Clusters
