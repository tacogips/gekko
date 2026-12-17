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

-- Visual runs tile from the line's left origin; a zero advance is allowed.
def runEnd (left advance : Int) : Int := left + advance

def runBoundary (left advance : Int) (rtl leading : Bool) : Int :=
  if rtl == leading then runEnd left advance else left

theorem adjacent_runs (left advance nextAdvance : Int) :
    runEnd left advance = (runEnd left advance + nextAdvance) - nextAdvance := by
  simp [runEnd]

theorem zero_advance_boundary (left : Int) (rtl leading : Bool) :
    runBoundary left 0 rtl leading = left := by
  simp [runBoundary, runEnd]

-- Native run ownership must establish that target is the appropriate endpoint.
-- The measured cumulative endpoint must then satisfy the stated error bound.
theorem run_boundary_selects (left advance measured other : Int) (rtl leading : Bool)
    (error : Nat)
    (near : (measured - runBoundary left advance rtl leading).natAbs ≤ error)
    (separated : 2 * error < (other - runBoundary left advance rtl leading).natAbs) :
    choose measured (runBoundary left advance rtl leading) other = runBoundary left advance rtl leading ∧
    choose measured other (runBoundary left advance rtl leading) = runBoundary left advance rtl leading :=
  unique_edge measured (runBoundary left advance rtl leading) other error near separated

theorem reversed_cluster (leading trailing x : Int) (rtl : trailing < leading) :
    (min leading trailing ≤ x ∧ x < max leading trailing) ↔
    (trailing ≤ x ∧ x < leading) := by omega

end Gekko.Text.Clusters
