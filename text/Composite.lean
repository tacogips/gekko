import metal.Batch

/-
  Composition order and clipping invariants of the fused pass in text/composite.odin
  (`encode_composite`). Reuses `Gekko.Metal.Batch.batching_correct` for the quad loop
  (`metal.emit_quads`); the sprite loop (`emit_sprites`) visits `Draw`s in slice order and
  skips invisible ones, which is the same `vis` filter over `Option`.

  Part 1: the emitted trace is the stable visible quads followed by the stable visible
  sprites, so the pass equals the two successive folds of the two-pass reference from the
  clear value, for any ordered pixel update and for empty groups.
  Part 2: integer half-open boxes. A pixel lies in the scissor iff it lies in the pixel
  clip, the sprite rectangle and the target on both axes. Disjoint intersections admit no
  pixel, every scissor pixel maps to an in-bounds texel `(x - ox, y - oy)` with the
  unchanged origin, and pixels outside the clip are never updated.

  Not covered (device-test obligations): floating point rounding in `edge_to_pixel` and
  NDC conversion, shader execution, blend arithmetic and attachment precision.
  Self-contained apart from metal/Batch.lean: `simp`, `omega`, `rfl`. No sorry, no axioms
  beyond the core ones (`open Classical` supplies decidability for `paint`, which adds
  only propext/choice/quot, already in the core audit set).
-/
namespace Gekko.Text.Composite

open Gekko.Metal.Batch

/-! ## Part 1: trace order -/

/-- One encoder event: a visible quad instance or a visible sprite draw. -/
inductive Ev (Q S : Type) where
  | quad : Q → Ev Q S
  | sprite : S → Ev Q S

variable {Q S β : Type}

/-- Quad events in submission order: the flattened batches of the shared loop. -/
def quadTrace (xs : List (Option Q)) : List (Ev Q S) :=
  (flat (finish (run State.empty xs))).map Ev.quad

/-- Sprite events in slice order, skipping draws that are not visible. -/
def spriteTrace (ds : List (Option S)) : List (Ev Q S) :=
  (vis ds).map Ev.sprite

/-- The whole pass: quads first, then sprites, in the one encoder. -/
def composite (xs : List (Option Q)) (ds : List (Option S)) : List (Ev Q S) :=
  quadTrace xs ++ spriteTrace ds

/-- The emitted trace is the stable visible quads appended to the stable visible sprites. -/
theorem composite_trace (xs : List (Option Q)) (ds : List (Option S)) :
    (composite xs ds : List (Ev Q S)) = (vis xs).map Ev.quad ++ (vis ds).map Ev.sprite := by
  have h := (batching_correct xs).1
  unfold composite quadTrace spriteTrace
  first
    | rw [h]
    | simp only [h]

/-- With no quads the trace is just the sprites (the pass still clears). -/
theorem composite_no_quads (ds : List (Option S)) :
    (composite ([] : List (Option Q)) ds : List (Ev Q S)) = spriteTrace ds := by
  rw [composite_trace]
  first
    | rfl
    | simp [spriteTrace, vis]

/-- With no sprites the trace is just the quads. -/
theorem composite_no_sprites (xs : List (Option Q)) :
    (composite xs ([] : List (Option S)) : List (Ev Q S)) = (vis xs).map Ev.quad := by
  rw [composite_trace]
  first
    | simp [vis]
    | rfl

/-- Quad events occupy exactly the first `V` positions and sprite events everything after. -/
theorem trace_split (xs : List (Option Q)) (ds : List (Option S)) :
    (composite xs ds : List (Ev Q S)).take (vis xs).length = (vis xs).map Ev.quad ∧
    (composite xs ds : List (Ev Q S)).drop (vis xs).length = (vis ds).map Ev.sprite := by
  rw [composite_trace]
  have h : ((vis xs).map (Ev.quad : Q → Ev Q S)).length = (vis xs).length := by simp
  constructor
  · first
      | exact List.take_left' h
      | simp
  · first
      | exact List.drop_left' h
      | simp

/-- A quad event is never a sprite event: the two groups cannot be confused or merged. -/
theorem quad_ne_sprite (q : Q) (s : S) : (Ev.quad q : Ev Q S) ≠ Ev.sprite s := by
  intro h
  cases h

/-- Apply one event to an image: quads use `fq`, sprites use `fs`. Any updates are allowed. -/
def stepEv (fq : Q → β → β) (fs : S → β → β) (img : β) : Ev Q S → β
  | Ev.quad q => fq q img
  | Ev.sprite s => fs s img

/-- The fused pass equals two successive folds from the clear value (quads, then sprites),
    for any ordered pixel update and for empty groups. -/
theorem fused_eq_two_pass (fq : Q → β → β) (fs : S → β → β) (clear : β)
    (xs : List (Option Q)) (ds : List (Option S)) :
    (composite xs ds : List (Ev Q S)).foldl (stepEv fq fs) clear =
      (vis ds).foldl (fun img s => fs s img)
        ((vis xs).foldl (fun img q => fq q img) clear) := by
  rw [composite_trace]
  first
    | (rw [List.foldl_append, List.foldl_map, List.foldl_map]; rfl)
    | simp [List.foldl_append, List.foldl_map, stepEv]

/-! ## Part 2: integer half-open boxes -/

/-- Half-open pixel box: `l ≤ x < r` and `t ≤ y < b`. -/
structure Box where
  l : Int
  t : Int
  r : Int
  b : Int

def Box.has (bx : Box) (x y : Int) : Prop :=
  bx.l ≤ x ∧ x < bx.r ∧ bx.t ≤ y ∧ y < bx.b

/-- `plan_draw`: `max(box.left, ox, 0)`, `min(box.right, ox + width, w)` and likewise for
    the vertical axis, where `clip` is the pixel clip from `quad_pixel_box`. -/
def scissor (clip : Box) (ox oy sw sh wd ht : Int) : Box :=
  ⟨max (max clip.l ox) 0, max (max clip.t oy) 0,
   min (min clip.r (ox + sw)) wd, min (min clip.b (oy + sh)) ht⟩

/-- A pixel is in the scissor iff it is in the clip, the sprite and the target, per axis. -/
theorem scissor_has (clip : Box) (ox oy sw sh wd ht x y : Int) :
    (scissor clip ox oy sw sh wd ht).has x y ↔
      clip.has x y ∧ (ox ≤ x ∧ x < ox + sw ∧ oy ≤ y ∧ y < oy + sh) ∧
        (0 ≤ x ∧ x < wd ∧ 0 ≤ y ∧ y < ht) := by
  simp only [scissor, Box.has]
  omega

/-- Disjoint clip and sprite rectangles (or an empty intersection) admit no pixel. -/
theorem disjoint_no_pixel (clip : Box) (ox oy sw sh wd ht : Int)
    (hd : clip.r ≤ ox ∨ ox + sw ≤ clip.l ∨ clip.b ≤ oy ∨ oy + sh ≤ clip.t) :
    ∀ x y, ¬ (scissor clip ox oy sw sh wd ht).has x y := by
  intro x y hx
  have h := (scissor_has clip ox oy sw sh wd ht x y).1 hx
  simp only [Box.has] at h
  omega

/-- An empty scissor (`r ≤ l` or `b ≤ t`) admits no pixel; `plan_draw` returns invisible. -/
theorem empty_scissor_no_pixel (clip : Box) (ox oy sw sh wd ht : Int)
    (he : (scissor clip ox oy sw sh wd ht).r ≤ (scissor clip ox oy sw sh wd ht).l ∨
          (scissor clip ox oy sw sh wd ht).b ≤ (scissor clip ox oy sw sh wd ht).t) :
    ∀ x y, ¬ (scissor clip ox oy sw sh wd ht).has x y := by
  intro x y hx
  simp only [Box.has] at hx he
  omega

/-- The texel read for a scissor pixel is `(x - ox, y - oy)`, which is inside the sprite.
    The origin is the unclipped sprite origin, so clipping never shifts or stretches ink. -/
theorem texel_in_bounds (clip : Box) (ox oy sw sh wd ht x y : Int)
    (hx : (scissor clip ox oy sw sh wd ht).has x y) :
    0 ≤ x - ox ∧ x - ox < sw ∧ 0 ≤ y - oy ∧ y - oy < sh := by
  have h := (scissor_has clip ox oy sw sh wd ht x y).1 hx
  simp only [Box.has] at h
  omega

/-- A larger clip admits at least the pixels of a smaller one (the origin is unchanged). -/
theorem scissor_mono (c1 c2 : Box) (ox oy sw sh wd ht x y : Int)
    (hl : c2.l ≤ c1.l) (hr : c1.r ≤ c2.r) (ht2 : c2.t ≤ c1.t) (hb : c1.b ≤ c2.b)
    (hx : (scissor c1 ox oy sw sh wd ht).has x y) :
    (scissor c2 ox oy sw sh wd ht).has x y := by
  simp only [scissor, Box.has] at hx ⊢
  omega

/-- The scissor lies inside the target. -/
theorem scissor_in_target (clip : Box) (ox oy sw sh wd ht x y : Int)
    (hx : (scissor clip ox oy sw sh wd ht).has x y) :
    0 ≤ x ∧ x < wd ∧ 0 ≤ y ∧ y < ht := by
  have h := (scissor_has clip ox oy sw sh wd ht x y).1 hx
  exact h.2.2

open Classical in
/-- Update the pixels of `bx` with `f`; every other pixel keeps its value. -/
noncomputable def paint (bx : Box) (f : Int → Int → β → β) (img : Int → Int → β) :
    Int → Int → β :=
  fun x y => if bx.has x y then f x y (img x y) else img x y

theorem paint_outside (bx : Box) (f : Int → Int → β → β) (img : Int → Int → β) (x y : Int)
    (hn : ¬ bx.has x y) : paint bx f img x y = img x y := by
  unfold paint
  exact ite_eq_right hn

/-- Pixels outside the clip are never changed by a clipped sprite draw. -/
theorem clip_outside_untouched (clip : Box) (ox oy sw sh wd ht : Int)
    (f : Int → Int → β → β) (img : Int → Int → β) (x y : Int) (hn : ¬ clip.has x y) :
    paint (scissor clip ox oy sw sh wd ht) f img x y = img x y := by
  apply paint_outside
  intro hs
  exact hn ((scissor_has clip ox oy sw sh wd ht x y).1 hs).1

end Gekko.Text.Composite
