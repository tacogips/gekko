/-! Transaction publication and observable mutation receipts for the IME. -/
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

/-- Staging failure and veto do not publish; approval publishes once. -/
def transact (old : State L S C) (proposed : Proposal L S C)
    (decision : Decision) : Receipt L S C :=
  match decision with
  | .stagingFailure | .denied => ⟨old, proposed, decision, old, 0⟩
  | .approved =>
    ⟨old, proposed, decision,
      ⟨proposed.live, proposed.saved, proposed.context, old.notifications + 1⟩, 1⟩

theorem staging_failure_preserves (old : State L S C) (p : Proposal L S C) :
    (transact old p .stagingFailure).actual = old ∧
    (transact old p .stagingFailure).notificationsDelivered = 0 := by
  exact ⟨rfl, rfl⟩

theorem denial_preserves_and_rolls_back (old : State L S C) (p : Proposal L S C) :
    (transact old p .denied).actual.live = old.live ∧
    (transact old p .denied).actual.saved = old.saved ∧
    (transact old p .denied).actual.context = old.context ∧
    (transact old p .denied).actual.notifications = old.notifications ∧
    (transact old p .denied).notificationsDelivered = 0 := by
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem approval_publishes_and_notifies (old : State L S C) (p : Proposal L S C) :
    (transact old p .approved).actual.live = p.live ∧
    (transact old p .approved).actual.saved = p.saved ∧
    (transact old p .approved).actual.context = p.context ∧
    (transact old p .approved).actual.notifications = old.notifications + 1 ∧
    (transact old p .approved).notificationsDelivered = 1 := by
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem receipt_notification_count (old : State L S C) (p : Proposal L S C)
    (d : Decision) :
    (transact old p d).actual.notifications =
      old.notifications + (transact old p d).notificationsDelivered := by
  cases d <;> simp [transact]

end Gekko.IME.Transaction
