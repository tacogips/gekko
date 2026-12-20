namespace Window

-- The host may finish input transactions at detach. GPU storage remains
-- owned until all submitted work reports completion.
structure Shutdown where
  stopping : Bool
  detached : Bool
  entered : Bool
  loop : Bool
  depth : Nat
  outstanding : Nat

def ready (s : Shutdown) : Bool :=
  s.stopping && !s.detached && !s.loop && s.depth == 0

def notify (s : Shutdown) : Bool := ready s && s.entered

def detach (s : Shutdown) : Shutdown :=
  if ready s then {s with detached := true, stopping := false} else s

def canRelease (s : Shutdown) : Bool :=
  s.detached && s.depth == 0 && s.outstanding == 0

theorem noCallbackOverlap (s : Shutdown) (h : notify s = true) :
    s.depth = 0 ∧ s.loop = false ∧ s.entered = true := by
  simp [notify, ready] at h
  exact ⟨h.1.2, h.1.1.2, h.2⟩

theorem once (s : Shutdown) : notify (detach s) = false := by
  unfold detach
  split
  · simp [notify, ready]
  · rename_i h
    simp [notify, h]

theorem independent (s : Shutdown) (n : Nat) :
    notify {s with outstanding := n} = notify s := rfl

theorem pin (s : Shutdown) (h : s.outstanding > 0) :
    canRelease (detach s) = false := by
  have ne : s.outstanding ≠ 0 := by omega
  unfold detach
  split <;> simp [canRelease, ne]

end Window
