namespace Geometry

inductive Phase where
  | front | sample | initialResize | ready | renderer | drawable | abandoning | resize | draw | attach | retry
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
  attempts : Nat := 0
  parked : Bool := false
  token : Nat := 0
  staged : Option (Nat × Nat) := none
  submitted : Nat := 0
  negative : Nat := 0

def initial : State := {}

def usable (s : State) : Bool := s.live && !s.exhausted

def legacyValid (s : State) : Bool := s.cached != 0 && !s.exhausted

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
  if s.phase == .ready && s.verifying == 0 && usable s then
    let revoked := invalidate limit s
    if revoked.exhausted then revoked else { revoked with verifying := 1 }
  else s

-- Native in_appearance returns success synchronously for nested delivery.
def verifyNested (limit : Nat) (s : State) : State :=
  if s.phase == .ready && s.verifying == 1 then invalidate limit s
  else s

def verifyReturn (s : State) (ok : Bool) : State :=
  if s.verifying == 0 then s
  else
    let result := if ok then s else stop s
    { result with verifying := 0 }

private def endCycle (s : State) : State :=
  { s with phase := .ready, attempts := 0, token := 0 }

private def retryBoundary (s : State) : State :=
  if !usable s then endCycle s
  else if s.attempts < 3 then { s with phase := .retry, token := 0 }
  else { endCycle s with parked := true, dirty := true }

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
  if s.phase == .resize then retryBoundary s
  else if s.phase == .initialResize then
    { s with phase := .ready, token := 0, dirty := s.dirty || usable s }
  else s

def startupHeld (s : State) : Bool :=
  s.phase == .front || s.phase == .sample || s.phase == .initialResize

-- In an ordinary stopped owner, callback lifetime must be clear before
-- the existing lifecycle and GPU checks can allow detach or release.
def teardownBlocked (s : State) (otherCallbackActive : Bool) : Bool :=
  startupHeld s || otherCallbackActive

theorem stopped_front_holds_until_return (s : State) (p : s.phase = .front) :
    teardownBlocked (stop s) false = true ∧
      teardownBlocked (frontReturn (stop s)) false = false := by
  simp [teardownBlocked, startupHeld, frontReturn, stop, usable, p]

theorem stopped_sample_holds_until_return (s : State) (p : s.phase = .sample)
    (tuple : Nat) :
    teardownBlocked (stop s) false = true ∧
      teardownBlocked (sampleReturn (stop s) tuple) false = false := by
  simp [teardownBlocked, startupHeld, sampleReturn, stop, p]

theorem stopped_initial_resize_holds_until_return (s : State) (p : s.phase = .initialResize) :
    teardownBlocked (stop s) false = true ∧
      teardownBlocked (resizeReturn (stop s)) false = false := by
  simp [teardownBlocked, startupHeld, resizeReturn, stop, p]

private def borrow (s : State) : State :=
  { s with phase := .renderer, token := s.gen, attempts := s.attempts + 1 }

def frame (s : State) : State :=
  if usable s && s.phase == .ready && s.dirty && !s.parked && s.verifying == 0 then
    borrow { s with attempts := 0 }
  else s

def retry (s : State) : State :=
  if s.phase == .retry && usable s && s.attempts < 3 then borrow s
  else s

def rendererReturn (s : State) : State :=
  if s.phase != .renderer then s
  else if usable s && s.token == s.gen then { s with phase := .drawable }
  else retryBoundary s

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
    else retryBoundary { s with staged := none }
  | none => retryBoundary s

-- Replay covers successful draw and attach callouts with possible reentrant
-- invalidation or stop. A revoked candidate carries no submission debt.
private def rejectDraw (s : State) : State :=
  { endCycle s with negative := s.negative + 1 }

def drawReturn (s : State) : State :=
  if s.phase != .draw then s
  else if usable s then { s with phase := .attach }
  else rejectDraw s

def attachReturn (s : State) : State :=
  if s.phase != .attach then s
  else if usable s then { endCycle s with submitted := s.submitted + 1 }
  else rejectDraw s

theorem guarded_entry (s : State) (h : s.phase ≠ .ready) : frame s = s := by
  simp [frame, h]

theorem verification_blocks_entry (s : State) (h : s.verifying ≠ 0) : frame s = s := by
  simp [frame, h]

theorem verification_revokes_before_entry (s : State) (limit : Nat)
    (p : s.phase = .ready) (u : usable s = true) (h : s.gen < limit)
    (f : s.verifying = 0) :
    let r := verifyBegin limit s
    r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧ r.dirty = true ∧ r.stale = true ∧ frame r = r := by
  simp [verifyBegin, p, invalidate, u, h, Nat.not_le.mpr h, frame, f]

theorem saturated_delivery_skips_verification (s : State) (limit : Nat)
    (p : s.phase = .ready) (u : usable s = true) (h : s.gen = limit)
    (f : s.verifying = 0) :
    let r := verifyBegin limit s
    r.live = s.live ∧ r.exhausted = true ∧ r.gen = limit ∧ r.verifying = 0 ∧
      legacyValid r = false ∧ r.confirmed = 0 ∧ r.dirty = true ∧ r.stale = true ∧
      r.cached = s.cached ∧ r.revision = s.revision ∧
      frame r = r ∧ verifyReturn r false = r := by
  simp only [usable] at u
  simp [verifyBegin, p, invalidate, u, h, f, legacyValid, frame, usable, verifyReturn]

theorem nested_saturation_preserves_outer_return (s : State) (limit : Nat)
    (p : s.phase = .ready) (u : usable s = true) (h : s.gen = limit)
    (f : s.verifying = 1) :
    let r := verifyNested limit s
    r.exhausted = true ∧ r.verifying = 1 ∧ frame r = r ∧
      (verifyReturn r true).verifying = 0 ∧ (verifyReturn r true).exhausted = true := by
  simp only [usable] at u
  simp [verifyNested, p, invalidate, u, h, f, frame, usable, verifyReturn]

theorem nested_verification_keeps_outer_fence (s : State) (limit : Nat)
    (p : s.phase = .ready) (u : usable s = true) (outer : s.verifying = 1)
    (b : s.gen < limit) :
    let r := verifyNested limit s
    r.verifying = 1 ∧ r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧
      frame r = r ∧ verifyBegin limit r = r := by
  simp [verifyNested, verifyBegin, p, invalidate, u, b, frame, outer]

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
  simp [drawReturn, attachReturn, usable, p, rejectDraw, endCycle]

theorem exhausted_attach_cannot_submit (s : State) (u : usable s = true)
    (p : s.phase = .attach) :
    let r := attachReturn (invalidate s.gen s)
    r.phase = .ready ∧ r.submitted = s.submitted ∧ r.negative = s.negative + 1 ∧
      attachReturn r = r := by
  simp only [invalidate, u, ite_true]
  simp [attachReturn, usable, p, rejectDraw, endCycle]

theorem retry_refuses_outer_entry (s : State) (p : s.phase = .retry) (n : Nat) :
    frame s = s ∧ verifyBegin n s = s := by
  simp [frame, verifyBegin, p]

theorem stale_renderer_retries_inside_cycle (s : State) (p : s.phase = .renderer)
    (h : s.token ≠ s.gen) (u : usable s = true) (b : s.attempts < 3) :
    let r := rendererReturn s
    r.phase = .retry ∧ r.attempts = s.attempts ∧ r.token = 0 ∧
      (retry r).phase = .renderer ∧ (retry r).token = s.gen ∧
      (retry r).attempts = s.attempts + 1 := by
  obtain ⟨l, e⟩ : s.live = true ∧ s.exhausted = false := by simpa [usable] using u
  simp [rendererReturn, retryBoundary, retry, borrow, p, h, l, e, b, usable]

theorem stale_drawable_cleanup (s : State) (p : s.phase = .drawable)
    (h : s.token ≠ s.gen) (n tuple : Nat) :
    let r := drawableReturn n s tuple
    r.phase = .abandoning ∧ r.staged = none ∧ r.cached = s.cached ∧
      r.confirmed = s.confirmed ∧ r.revision = s.revision := by
  simp [drawableReturn, p, h]

theorem equal_after_delivery (s : State) (n : Nat)
    (l : s.live = true) (e : s.exhausted = false) (p : s.phase = .ready)
    (h : s.gen < n) (v : s.cached ≠ 0) (f : s.verifying = 0) (k : s.parked = false) :
    let d := invalidate n s
    let r := drawableReturn n (rendererReturn (frame d)) s.cached
    r.confirmed = s.gen + 1 ∧ r.gen > s.gen ∧ r.revision = s.revision ∧
      r.stale = false := by
  simp [invalidate, frame, rendererReturn, drawableReturn, usable, l, e, p, h, v, f, k, borrow, Nat.not_le.mpr h]

theorem changed_stages (s : State) (n tuple : Nat) (p : s.phase = .drawable)
    (u : usable s = true) (t : s.token = s.gen) (v : tuple ≠ 0)
    (d : tuple ≠ s.cached) (b : s.gen < n) :
    let r := drawableReturn n s tuple
    r.phase = .abandoning ∧ r.staged = some (s.gen + 1, tuple) ∧
      r.gen = s.gen + 1 ∧ r.confirmed = 0 ∧ r.cached = s.cached ∧ r.revision = s.revision := by
  simp [drawableReturn, invalidate, p, u, t, v, d, b, Nat.not_le.mpr b]

private theorem retry_preserves_geometry (s : State) :
    (retryBoundary s).cached = s.cached ∧ (retryBoundary s).revision = s.revision ∧
    (retryBoundary s).staged = s.staged ∧ (retryBoundary s).confirmed = s.confirmed := by
  unfold retryBoundary
  split <;> (try split) <;> simp [endCycle]

theorem invalidation_cancels_publication (s : State) (n : Nat) (u : usable s = true)
    (p : s.phase = .abandoning) :
    let r := abandonReturn (invalidate n s)
    r.cached = s.cached ∧ r.revision = s.revision ∧ r.staged = none ∧ r.confirmed = 0 := by
  simpa [invalidate, abandonReturn, u, p] using retry_preserves_geometry (invalidate n s)

theorem stop_cancels_publication (s : State) (p : s.phase = .abandoning) :
    let r := abandonReturn (stop s)
    r.cached = s.cached ∧ r.revision = s.revision ∧ r.staged = none ∧ r.confirmed = 0 := by
  simp [stop, abandonReturn, p, retryBoundary, endCycle, usable]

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
    | none => simp [hs, (retry_preserves_geometry s).2.1] at h
    | some pair =>
      obtain ⟨token, tuple⟩ := pair
      simp only [hs] at h
      split at h
      · rename_i hc
        have facts : usable s = true ∧ token = s.gen := by simpa using hc
        obtain ⟨u, rfl⟩ := facts
        exact ⟨p, u, tuple, rfl, by simp [abandonReturn, p, hs, u, publish]⟩
      · rw [(retry_preserves_geometry { s with staged := none }).2.1] at h
        exact False.elim (Nat.lt_irrefl s.revision h)

theorem resize_invalidation_preserves_publication (s : State) (n : Nat)
    (p : s.phase = .resize) (u : usable s = true) (b : s.attempts < 3)
    (g : s.gen < n) :
    let r := resizeReturn (invalidate n s)
    r.phase = .retry ∧ r.cached = s.cached ∧ r.revision = s.revision ∧
      r.confirmed = 0 ∧ r.stale = true ∧ (retry r).token = s.gen + 1 := by
  obtain ⟨l, e⟩ : s.live = true ∧ s.exhausted = false := by simpa [usable] using u
  simp [invalidate, resizeReturn, retryBoundary, retry, borrow, usable, p, l, e, b,
    g, Nat.not_le.mpr g]

theorem fresh_equal_after_resize (s : State) (p : s.phase = .resize)
    (c : s.confirmed = 0) (l : s.live = true) (e : s.exhausted = false)
    (v : s.cached ≠ 0) (b : s.attempts < 3) (n : Nat) :
    let r := resizeReturn s
    let a := retry r
    let d := rendererReturn a
    r.phase = .retry ∧ r.attempts = s.attempts ∧ r.confirmed = 0 ∧
    frame r = r ∧ verifyBegin n r = r ∧
    a.phase = .renderer ∧ a.attempts = s.attempts + 1 ∧ a.token = s.gen ∧
    d.phase = .drawable ∧ d.token = s.gen ∧ d.confirmed = 0 ∧
    (drawableReturn n d s.cached).confirmed = s.gen := by
  simp [resizeReturn, retryBoundary, retry, borrow, frame, verifyBegin, rendererReturn,
    drawableReturn, usable, p, c, l, e, v, b]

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

theorem notification_exhaustion_revokes_legacy (s : State) (u : usable s = true) :
    let r := invalidate s.gen s
    legacyValid r = false ∧ r.cached = s.cached := by
  simp [invalidate, u, legacyValid]

theorem discovery_exhaustion_revokes_legacy (s : State) (tuple : Nat)
    (p : s.phase = .drawable) (u : usable s = true) (t : s.token = s.gen)
    (v : tuple ≠ 0) (d : tuple ≠ s.cached) :
    let r := drawableReturn s.gen s tuple
    legacyValid r = false ∧ r.cached = s.cached ∧ r.staged = none := by
  simp [drawableReturn, p, u, t, v, d, invalidate, legacyValid]

theorem exhausted_refuses_work (s : State) (h : s.exhausted = true) (n tuple : Nat) :
    invalidate n s = s ∧ frame s = s ∧
      (drawableReturn n s tuple).cached = s.cached ∧
      (abandonReturn s).revision = s.revision := by
  simp [invalidate, frame, drawableReturn, abandonReturn, usable, h, retryBoundary, endCycle]
  constructor
  · split <;> rfl
  · split
    · cases s.staged with
      | none => rfl
      | some pair => cases pair <;> rfl
    · rfl

end Geometry

namespace Geometry.RetrySchedule

-- Counts renderer entries in one cycle. Active observations are at renderer
-- entry. Terminal observations follow cleanup and dispatch unwind.
structure State where
  active : Bool := false
  parked : Bool := false
  dirty : Bool := true
  displaying : Bool := true
  deferred : Bool := false
  attempts : Nat := 0

def enter (s : State) : State :=
  if s.active || s.parked || !s.dirty then s
  else { s with active := true, attempts := 1 }

private def parkRetry (s : State) : State :=
  { s with
    active := false,
    parked := true, dirty := true, deferred := false }

def retry (s : State) : State :=
  if !s.active then s
  else if s.attempts < 3 then
    { s with attempts := s.attempts + 1, deferred := true }
  else parkRetry s

-- Both transient returns use this decision after satisfying candidate ownership.
def transientExit (s : State) : State :=
  if !s.active then s
  else if s.deferred then parkRetry s
  else { s with active := false }

def canFlush (s : State) : Bool := s.deferred && !s.parked

-- eligible represents the other health gates and cadence threshold.
def health (s : State) (eligible : Bool) : State :=
  if eligible && !s.active && !s.displaying && s.dirty then
    { s with parked := false, displaying := true }
  else s

theorem parked_refuses_entry (s : State) (h : s.parked = true) : enter s = s := by
  simp [enter, h]

theorem display_stack_cannot_release (s : State) (h : s.displaying = true) (eligible : Bool) :
    health s eligible = s := by
  simp [health, h]

theorem retry_observes_next_renderer (s : State)
    (a : s.active = true) (n : s.attempts < 3) :
    let r := retry s
    r.active = true ∧ r.attempts = s.attempts + 1 ∧ r.deferred = true ∧
      r.displaying = s.displaying := by
  simp [retry, a, n]

theorem third_retry_parks_dirty (s : State) (a : s.active = true) (n : s.attempts = 3) :
    let r := retry s
    r.attempts = 3 ∧ r.parked = true ∧ r.dirty = true ∧ r.active = false ∧ enter r = r := by
  simp [retry, a, n, parkRetry, enter]

theorem transient_with_queued_geometry_cannot_restart (s : State)
    (a : s.active = true) (d : s.deferred = true) (onStack : s.displaying = true)
    (eligible : Bool) :
    let r := transientExit s
    r.attempts = s.attempts ∧ r.dirty = true ∧ r.parked = true ∧
      canFlush r = false ∧ enter r = r ∧ health r eligible = r := by
  simp [transientExit, a, d, parkRetry, canFlush, enter, health, onStack]

theorem ordinary_transient_retries_without_park (s : State)
    (a : s.active = true) (d : s.dirty = true) (q : s.deferred = false)
    (p : s.parked = false) :
    let r := transientExit s
    r.parked = false ∧ canFlush r = false ∧
      (health { r with displaying := false } true).displaying = true := by
  simp [transientExit, a, d, q, p, canFlush, health]

theorem later_eligible_retry_gets_fresh_budget (s : State)
    (a : s.active = false) (d : s.dirty = true) :
    let r := enter (health { s with displaying := false } true)
    r.active = true ∧ r.displaying = true ∧ r.parked = false ∧
      r.dirty = true ∧ r.attempts = 1 := by
  simp [health, enter, a, d]

end Geometry.RetrySchedule
