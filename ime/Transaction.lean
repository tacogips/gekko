/-! Transaction publication and observable mutation receipts for the IME.

Publication (the live document and saved composition change) is separate from delivery (the
`changed` hook is called). `lean --run ime/Transaction.lean` prints the concrete receipts that
`tests/ime_multiline` matches against real session operations. -/
namespace Gekko.IME.Transaction

/-- A snapshot includes both the live document and the saved composition state.
    The type parameters also carry their tables, selections, mark and binding. -/
structure State (Live Saved Context : Type) where
  live : Live
  saved : Saved
  context : Context
  notifications : Nat

/-- A staged proposal contains all state to be published after approval. -/
structure Proposal (Live Saved Context : Type) where
  live : Live
  saved : Saved
  context : Context

inductive Decision where
  | stagingFailure
  | denied
  | approved
  deriving DecidableEq

/-- The receipt records the actual state on each side of the mutation, the
    proposed state, and the number of notifications actually delivered. -/
structure Receipt (Live Saved Context : Type) where
  old : State Live Saved Context
  proposed : Proposal Live Saved Context
  decision : Decision
  actual : State Live Saved Context
  notificationsDelivered : Nat

/-- Only an approved effective change publishes. -/
def publishes : Decision → Bool → Bool
  | .approved, effective => effective
  | .stagingFailure, _ | .denied, _ => false

/-- Delivery needs a publication and an installed `changed` hook. -/
def delivers (decision : Decision) (effective installed : Bool) : Bool :=
  publishes decision effective && installed

def transact (old : State L S C) (proposed : Proposal L S C)
    (decision : Decision) (effective installed : Bool) : Receipt L S C :=
  let delivered := if delivers decision effective installed then 1 else 0
  let actual :=
    if publishes decision effective then
      ⟨proposed.live, proposed.saved, proposed.context, old.notifications + delivered⟩
    else old
  ⟨old, proposed, decision, actual, delivered⟩

theorem staging_failure_preserves (old : State L S C) (p : Proposal L S C) (e i : Bool) :
    (transact old p .stagingFailure e i).actual = old ∧
    (transact old p .stagingFailure e i).notificationsDelivered = 0 := by
  exact ⟨rfl, rfl⟩

theorem denial_preserves_and_rolls_back (old : State L S C) (p : Proposal L S C)
    (e i : Bool) :
    (transact old p .denied e i).actual.live = old.live ∧
    (transact old p .denied e i).actual.saved = old.saved ∧
    (transact old p .denied e i).actual.context = old.context ∧
    (transact old p .denied e i).actual.notifications = old.notifications ∧
    (transact old p .denied e i).notificationsDelivered = 0 := by
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem ineffective_change_preserves (old : State L S C) (p : Proposal L S C)
    (d : Decision) (i : Bool) :
    (transact old p d false i).actual = old ∧
    (transact old p d false i).notificationsDelivered = 0 := by
  cases d <;> exact ⟨rfl, rfl⟩

theorem approval_publishes (old : State L S C) (p : Proposal L S C) (i : Bool) :
    (transact old p .approved true i).actual.live = p.live ∧
    (transact old p .approved true i).actual.saved = p.saved ∧
    (transact old p .approved true i).actual.context = p.context := by
  exact ⟨rfl, rfl, rfl⟩

/-- Exactly one delivery iff an effective change is approved with `changed` installed. -/
theorem delivers_once_iff (old : State L S C) (p : Proposal L S C)
    (d : Decision) (e i : Bool) :
    (transact old p d e i).notificationsDelivered = 1 ↔
      d = .approved ∧ e = true ∧ i = true := by
  cases d <;> cases e <;> cases i <;> simp [transact, delivers, publishes]

theorem delivery_at_most_once (old : State L S C) (p : Proposal L S C)
    (d : Decision) (e i : Bool) :
    (transact old p d e i).notificationsDelivered ≤ 1 := by
  cases d <;> cases e <;> cases i <;> simp [transact, delivers, publishes]

theorem absent_observer_publishes_silently (old : State L S C) (p : Proposal L S C) :
    (transact old p .approved true false).actual.live = p.live ∧
    (transact old p .approved true false).notificationsDelivered = 0 := by
  exact ⟨rfl, rfl⟩

theorem receipt_notification_count (old : State L S C) (p : Proposal L S C)
    (d : Decision) (e i : Bool) :
    (transact old p d e i).actual.notifications =
      old.notifications + (transact old p d e i).notificationsDelivered := by
  cases d <;> cases e <;> cases i <;> simp [transact, delivers, publishes]

/-- The concrete mark of `x` at the caret of the idle document `a`. -/
def markReceipt (installed : Bool) (decision : Decision) :
    Receipt String (Option String) Unit :=
  transact ⟨"a", none, (), 0⟩ ⟨"ax", some "a", ()⟩ decision true installed

def Decision.label : Decision → String
  | .stagingFailure => "staging"
  | .denied => "denied"
  | .approved => "approved"

/-- `observer decision live saved calls`, with `-` for no saved document. -/
def row (installed : Bool) (decision : Decision) : String :=
  let r := markReceipt installed decision
  s!"{if installed then 1 else 0} {decision.label} {r.actual.live} " ++
    s!"{r.actual.saved.getD "-"} {r.notificationsDelivered}"

def rows : List String :=
  [true, false].flatMap fun installed =>
    [Decision.approved, Decision.denied, Decision.stagingFailure].map (row installed)

end Gekko.IME.Transaction

def main : IO Unit := Gekko.IME.Transaction.rows.forM IO.println
