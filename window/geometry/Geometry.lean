namespace Geometry

inductive Phase where
  | front | sample | initialResize | ready | renderer | drawable | abandoning | resize | draw | attach
  deriving DecidableEq, BEq, ReflBEq, LawfulBEq

-- Positive tuple ids represent valid metrics, compared for exact equality.
structure State where
  phase : Phase := .front
  live : Bool := true
  exhausted : Bool := false
  failed : Bool := false
  gen : Nat := 1
  confirmed : Nat := 0
  cached : Nat := 0
  revision : Nat := 0
  stale : Bool := false
  dirty : Bool := false
  verifying : Nat := 0
  token : Nat := 0
  staged : Option (Nat × Nat) := none
  submitted : Nat := 0
  negative : Nat := 0

def initial : State := {}

def usable (s : State) : Bool := s.live && !s.exhausted

def stop (s : State) : State :=
  { s with live := false, confirmed := 0, staged := none }

def invalidate (limit : Nat) (s : State) : State :=
  if usable s then
    { s with
      gen := (if s.gen < limit then s.gen + 1 else s.gen),
      exhausted := decide (limit ≤ s.gen), confirmed := 0,
      stale := true, dirty := true, staged := none }
  else s

def verifyBegin (limit : Nat) (s : State) : State :=
  if usable s then { invalidate limit s with verifying := s.verifying + 1 }
  else s

def verifyReturn (s : State) (ok : Bool) : State :=
  if s.verifying == 0 then s
  else
    let result := if ok then s else stop s
    { result with verifying := s.verifying - 1 }

def frontReturn (s : State) : State :=
  if s.phase != .front then s
  else if !usable s then { s with phase := .ready, token := 0 }
  else { s with phase := .sample, token := s.gen }

private def publish (s : State) (tuple : Nat) (phase : Phase) : State :=
  { s with
    phase := phase, cached := tuple, revision := s.revision + 1, confirmed := 0,
    stale := false, token := 0, staged := none }

def sampleReturn (s : State) (tuple : Nat) : State :=
  if s.phase != .sample then s
  else
    let returned := { s with phase := .ready, token := 0 }
    if !s.live then returned
    else if tuple == 0 then stop { returned with failed := true }
    else if usable s && s.token == s.gen then publish s tuple .initialResize
    else { returned with dirty := s.dirty || usable s }

def resizeReturn (s : State) : State :=
  if s.phase == .initialResize || s.phase == .resize then
    { s with
      phase := .ready
      token := 0
      dirty := s.dirty || (s.phase == .initialResize && usable s) }
  else s

def frame (s : State) : State :=
  if usable s && s.phase == .ready && s.dirty && s.verifying == 0 then
    { s with phase := .renderer, token := s.gen }
  else s

def rendererReturn (s : State) : State :=
  if s.phase != .renderer then s
  else if usable s && s.token == s.gen then { s with phase := .drawable }
  else { s with phase := .ready, token := 0 }

def drawableReturn (limit : Nat) (s : State) (tuple : Nat) : State :=
  if s.phase != .drawable then s
  else if !(usable s && s.token == s.gen && tuple != 0) then
    { s with phase := .abandoning, token := 0, staged := none }
  else if tuple == s.cached then
    { s with phase := .draw, token := 0, confirmed := s.gen, stale := false, dirty := false }
  else
    let next := invalidate limit s
    { next with
      phase := .abandoning, token := 0,
      staged := if next.exhausted then none else some (next.gen, tuple) }

def abandonReturn (s : State) : State :=
  if s.phase != .abandoning then s
  else match s.staged with
  | some (token, tuple) =>
    if usable s && token == s.gen then publish s tuple .resize
    else { s with phase := .ready, staged := none }
  | none => { s with phase := .ready }

-- Replay covers successful draw and attach callouts with possible reentrant
-- invalidation or stop. A revoked candidate carries no submission debt.
private def rejectDraw (s : State) : State :=
  { s with phase := .ready, negative := s.negative + 1 }

def drawReturn (s : State) : State :=
  if s.phase != .draw then s
  else if usable s then { s with phase := .attach }
  else rejectDraw s

def attachReturn (s : State) : State :=
  if s.phase != .attach then s
  else if usable s then { s with phase := .ready, submitted := s.submitted + 1 }
  else rejectDraw s

theorem guarded_entry (s : State) (h : s.phase ≠ .ready) : frame s = s := by
  simp [frame, h]

theorem verification_blocks_entry (s : State) (h : s.verifying ≠ 0) : frame s = s := by
  simp [frame, h]

theorem verification_revokes_before_entry (s : State) (limit : Nat)
    (u : usable s = true) (h : s.gen < limit) :
    let r := verifyBegin limit s
    r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧ r.dirty = true ∧ r.stale = true ∧ frame r = r := by
  simp [verifyBegin, invalidate, u, h, frame]

theorem nested_verification_return_keeps_fence (s : State) (limit : Nat)
    (u : usable s = true) (outer : s.verifying ≠ 0) :
    let r := verifyReturn (verifyBegin limit s) true
    r.verifying = s.verifying ∧ r.confirmed = 0 ∧ frame r = r := by
  simp [verifyReturn, verifyBegin, invalidate, u, frame, outer]

theorem failed_verification_cannot_enter (s : State) (h : s.verifying ≠ 0) :
    let r := verifyReturn s false
    r.live = false ∧ r.confirmed = 0 ∧ r.dirty = s.dirty ∧ frame r = r := by
  simp [verifyReturn, stop, h, frame, usable]

theorem stopped_verification_cannot_enter (s : State) (h : s.verifying ≠ 0) :
    let r := verifyReturn (stop s) true
    r.live = false ∧ r.confirmed = 0 ∧ r.dirty = s.dirty ∧ frame r = r := by
  simp [verifyReturn, stop, h, frame, usable]

theorem delivered (s : State) (n : Nat) (u : usable s = true) (b : s.gen < n) :
    let r := invalidate n s
    r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧ r.staged = none ∧ r.dirty = true ∧ r.stale = true := by
  simp [invalidate, u, b, Nat.not_le.mpr b]

theorem stopped_front_returns (s : State) (l : s.live = false) (p : s.phase = .front) :
    frontReturn s = { s with phase := .ready, token := 0 } := by
  simp [frontReturn, usable, l, p]

theorem stopped_sample_returns (s : State) (l : s.live = false) (p : s.phase = .sample)
    (tuple : Nat) : sampleReturn s tuple = { s with phase := .ready, token := 0 } := by
  simp [sampleReturn, l, p]

theorem failed_sample_stops (s : State) (l : s.live = true) (p : s.phase = .sample) :
    sampleReturn s 0 = stop { s with phase := .ready, token := 0, failed := true } := by
  simp [sampleReturn, l, p]

theorem stopped_initial_resize_returns (s : State) (l : s.live = false)
    (p : s.phase = .initialResize) :
    resizeReturn s = { s with phase := .ready, token := 0 } := by
  simp [resizeReturn, usable, l, p]

theorem exhausted_draw_cannot_attach (s : State) (u : usable s = true)
    (p : s.phase = .draw) :
    let r := drawReturn (invalidate s.gen s)
    r.phase = .ready ∧ r.submitted = s.submitted ∧ r.negative = s.negative + 1 ∧
      attachReturn r = r := by
  simp only [invalidate, u, ite_true]
  simp [drawReturn, attachReturn, usable, p, rejectDraw]

theorem exhausted_attach_cannot_submit (s : State) (u : usable s = true)
    (p : s.phase = .attach) :
    let r := attachReturn (invalidate s.gen s)
    r.phase = .ready ∧ r.submitted = s.submitted ∧ r.negative = s.negative + 1 ∧
      attachReturn r = r := by
  simp only [invalidate, u, ite_true]
  simp [attachReturn, usable, p, rejectDraw]

theorem stale_renderer_skips_drawable (s : State) (p : s.phase = .renderer)
    (h : s.token ≠ s.gen) : (rendererReturn s).phase = .ready := by
  simp [rendererReturn, p, h]

theorem stale_drawable_cleanup (s : State) (p : s.phase = .drawable)
    (h : s.token ≠ s.gen) (n tuple : Nat) :
    let r := drawableReturn n s tuple
    r.phase = .abandoning ∧ r.staged = none ∧ r.cached = s.cached ∧
      r.confirmed = s.confirmed ∧ r.revision = s.revision := by
  simp [drawableReturn, p, h]

theorem equal_after_delivery (s : State) (n : Nat)
    (l : s.live = true) (e : s.exhausted = false) (p : s.phase = .ready)
    (h : s.gen < n) (v : s.cached ≠ 0) (f : s.verifying = 0) :
    let d := invalidate n s
    let r := drawableReturn n (rendererReturn (frame d)) s.cached
    r.confirmed = s.gen + 1 ∧ r.gen > s.gen ∧ r.revision = s.revision ∧
      r.stale = false := by
  simp [invalidate, frame, rendererReturn, drawableReturn, usable, l, e, p, h, v, f, Nat.not_le.mpr h]

theorem changed_stages (s : State) (n tuple : Nat) (p : s.phase = .drawable)
    (u : usable s = true) (t : s.token = s.gen) (v : tuple ≠ 0)
    (d : tuple ≠ s.cached) (b : s.gen < n) :
    let r := drawableReturn n s tuple
    r.phase = .abandoning ∧ r.staged = some (s.gen + 1, tuple) ∧
      r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧ r.cached = s.cached ∧ r.revision = s.revision := by
  simp [drawableReturn, invalidate, p, u, t, v, d, b, Nat.not_le.mpr b]

theorem invalidation_cancels_publication (s : State) (n : Nat) (u : usable s = true)
    (p : s.phase = .abandoning) :
    let r := abandonReturn (invalidate n s)
    r.cached = s.cached ∧ r.revision = s.revision ∧ r.staged = none ∧ r.confirmed = 0 := by
  simp [invalidate, abandonReturn, u, p]

theorem stop_cancels_publication (s : State) (p : s.phase = .abandoning) :
    let r := abandonReturn (stop s)
    r.cached = s.cached ∧ r.revision = s.revision ∧ r.staged = none ∧ r.confirmed = 0 := by
  simp [stop, abandonReturn, p]

theorem guarded_publication (s : State) (tuple : Nat) (p : s.phase = .abandoning)
    (u : usable s = true) (h : s.staged = some (s.gen, tuple)) :
    let r := abandonReturn s
    r.phase = .resize ∧ r.cached = tuple ∧ r.revision = s.revision + 1 ∧
      r.confirmed = 0 ∧ r.token = 0 ∧ r.staged = none := by
  simp [abandonReturn, p, u, h, publish]

theorem publication_requires_current_stage (s : State)
    (h : (abandonReturn s).revision > s.revision) :
    s.phase = .abandoning ∧ usable s = true ∧
      ∃ tuple, s.staged = some (s.gen, tuple) ∧ (abandonReturn s).cached = tuple := by
  unfold abandonReturn at h
  split at h
  · simp at h
  · rename_i hp
    have p : s.phase = .abandoning := by simpa using hp
    cases hs : s.staged with
    | none => simp [hs] at h
    | some pair =>
      obtain ⟨token, tuple⟩ := pair
      simp only [hs] at h
      split at h
      · rename_i hc
        have facts : usable s = true ∧ token = s.gen := by simpa using hc
        obtain ⟨u, rfl⟩ := facts
        exact ⟨p, u, tuple, rfl, by simp [abandonReturn, p, hs, u, publish]⟩
      · simp at h

theorem resize_invalidation_preserves_publication (s : State) (n : Nat)
    (p : s.phase = .resize) (u : usable s = true) :
    let r := resizeReturn (invalidate n s)
    r.phase = .ready ∧ r.cached = s.cached ∧ r.revision = s.revision ∧
      r.confirmed = 0 ∧ r.stale = true := by
  simp [invalidate, resizeReturn, p, u]

theorem fresh_equal_after_resize (s : State) (p : s.phase = .resize)
    (c : s.confirmed = 0) (l : s.live = true) (e : s.exhausted = false)
    (d : s.dirty = true) (v : s.cached ≠ 0) (f : s.verifying = 0) (n : Nat) :
    let r := resizeReturn s
    let a := frame r
    let b := rendererReturn a
    (frame s).confirmed = 0 ∧ (drawableReturn n s s.cached).confirmed = 0 ∧
    r.confirmed = 0 ∧ a.confirmed = 0 ∧ b.confirmed = 0 ∧
    (drawableReturn n b s.cached).confirmed = s.gen := by
  simp [resizeReturn, frame, rendererReturn, drawableReturn, usable, p, c, l, e, d, v, f]

theorem confirmation_requires_fresh_equal (s : State) (n tuple : Nat)
    (z : s.confirmed = 0) (h : (drawableReturn n s tuple).confirmed ≠ 0) :
    s.phase = .drawable ∧ usable s = true ∧ s.token = s.gen ∧ tuple = s.cached ∧ tuple ≠ 0 := by
  unfold drawableReturn at h
  split at h
  · exact False.elim (h z)
  · rename_i hp
    have p : s.phase = .drawable := by simpa using hp
    split at h
    · exact False.elim (h z)
    · rename_i hf
      have f : usable s = true ∧ s.token = s.gen ∧ tuple ≠ 0 := by
        simpa [Bool.and_eq_true, and_assoc] using hf
      split at h
      · rename_i he
        exact ⟨p, f.1, f.2.1, by simpa using he, f.2.2⟩
      · simp [invalidate, f.1] at h

theorem overflow (s : State) (u : usable s = true) :
    let r := invalidate s.gen s
    r.exhausted = true ∧ r.confirmed = 0 ∧ r.gen = s.gen ∧ r.staged = none := by
  simp [invalidate, u]

theorem exhausted_refuses_work (s : State) (h : s.exhausted = true) (n tuple : Nat) :
    invalidate n s = s ∧ frame s = s ∧
      (drawableReturn n s tuple).cached = s.cached ∧
      (abandonReturn s).revision = s.revision := by
  simp [invalidate, frame, drawableReturn, abandonReturn, usable, h]
  constructor
  · split <;> rfl
  · split <;> (try split) <;> rfl

end Geometry
