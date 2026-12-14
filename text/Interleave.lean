import metal.Batch
import text.Placement

/-
  Ordering, bounded batching, whole-frame preflight atomicity and full-scissor handoff
  invariants for interleaved host-encoder rendering (`text/interleave.odin` +
  `text/painter.odin`, `paths/encode.odin`, `metal/renderer.odin`).

  Part 1: arbitrary ordered tagged spans (`paths`, `quads`, `sprites`) with skipped
  entries (`none`). Flattening the shared-encoder batched emission (paths in slice order,
  quads via `Gekko.Metal.Batch`, sprites via saved prefix + chunked overflow suffix in
  `Gekko.Text.Placement`) equals the direct visible trace, preserves span boundaries
  without cross-span reordering or merging, drops empty spans without effect, and
  produces the exact same result under any ordered pixel fold as the split-pass reference.

  Part 2: bounded chunks and upload counts. Every quad and sprite batch uploaded across
  any frame has 1..127 records (payload strictly below 4096 bytes), and a sprite span
  performs exactly `ceil(V / 127)` uploads.

  Part 3: whole-frame preflight atomicity. Any invalid entry in any path or sprite span
  (including after >127 visible draws or in the final span) rejects the whole frame before
  emitting any command, while malformed quads keep `metal`'s skip semantics.

  Part 4: full-scissor handoff. A visible sprite borrow resets any incoming scissor to
  full, applies arbitrary per-draw clips, and restores full scissor on exit; an empty or
  all-invisible sprite borrow issues zero commands and leaves scissor unchanged. Starting
  from a full scissor, every span boundary in any interleaved frame preserves full scissor.

  Not covered (device-test obligations): Metal API validation, floating-point snapping and
  edge rounding, shader texel addressing, and hardware blend arithmetic.
  No sorry, no custom axioms (only core Lean axioms).
-/
namespace Gekko.Text.Interleave

open Gekko.Metal.Batch
open Gekko.Text.Placement

/-! ## Part 1: ordered tagged spans and trace preservation -/

/-- One encoder draw event across the three pipelines. -/
inductive Ev (P Q S : Type) where
  | path : P → Ev P Q S
  | quad : Q → Ev P Q S
  | sprite : S → Ev P Q S

/-- One host-ordered span of possibly-skipped (`none`) draw entries. -/
inductive Span (P Q S : Type) where
  | paths : List (Option P) → Span P Q S
  | quads : List (Option Q) → Span P Q S
  | sprites : List (Option S) → Span P Q S

/-- Direct visible event trace of one span (reference / split-pass order). -/
def spanVisible {P Q S : Type} : Span P Q S → List (Ev P Q S)
  | Span.paths ps => (vis ps).map Ev.path
  | Span.quads qs => (vis qs).map Ev.quad
  | Span.sprites ss => (vis ss).map Ev.sprite

/-- Shared-encoder batched event trace of one span:
    paths emit visible items in order, quads use `Metal.Batch`, and sprites use
    `Text.Placement.batches` (saved 127-prefix + chunked overflow suffix). -/
def spanBatched {P Q S : Type} : Span P Q S → List (Ev P Q S)
  | Span.paths ps => (vis ps).map Ev.path
  | Span.quads qs => (flat (finish (run State.empty qs))).map Ev.quad
  | Span.sprites ss => (flat (batches ss)).map Ev.sprite

/-- Direct visible event trace of a whole ordered frame. -/
def frameVisible {P Q S : Type} : List (Span P Q S) → List (Ev P Q S)
  | [] => []
  | sp :: rest => spanVisible sp ++ frameVisible rest

/-- Shared-encoder batched event trace of a whole ordered frame. -/
def frameBatched {P Q S : Type} : List (Span P Q S) → List (Ev P Q S)
  | [] => []
  | sp :: rest => spanBatched sp ++ frameBatched rest

theorem spanBatched_eq_spanVisible {P Q S : Type} (sp : Span P Q S) :
    spanBatched sp = spanVisible sp := by
  cases sp with
  | paths ps => rfl
  | quads qs =>
    simp only [spanBatched, spanVisible, (batching_correct qs).1]
  | sprites ss =>
    simp only [spanBatched, spanVisible, uploaded_trace ss]

/-- Flattening the shared-encoder batched emission preserves the exact visible trace
    of any arbitrary sequence of tagged spans. -/
theorem frameBatched_eq_frameVisible {P Q S : Type} (fs : List (Span P Q S)) :
    frameBatched fs = frameVisible fs := by
  induction fs with
  | nil => rfl
  | cons sp rest ih =>
    simp only [frameBatched, frameVisible, spanBatched_eq_spanVisible sp, ih]

theorem frameVisible_append {P Q S : Type} (a b : List (Span P Q S)) :
    frameVisible (a ++ b) = frameVisible a ++ frameVisible b := by
  induction a with
  | nil => rfl
  | cons sp rest ih =>
    simp only [List.cons_append, frameVisible, ih, List.append_assoc]

/-- Span concatenation commutes with emission: spans are never reordered or merged
    across span boundaries. -/
theorem frameBatched_append {P Q S : Type} (a b : List (Span P Q S)) :
    frameBatched (a ++ b) = frameBatched a ++ frameBatched b := by
  rw [frameBatched_eq_frameVisible, frameBatched_eq_frameVisible, frameBatched_eq_frameVisible]
  exact frameVisible_append a b

/-- Empty spans of any kind contribute zero events anywhere in a frame. -/
theorem empty_span_noop {P Q S : Type} (pre post : List (Span P Q S)) :
    frameBatched (pre ++ [Span.paths []] ++ post) = frameBatched (pre ++ post) ∧
    frameBatched (pre ++ [Span.quads []] ++ post) = frameBatched (pre ++ post) ∧
    frameBatched (pre ++ [Span.sprites []] ++ post) = frameBatched (pre ++ post) := by
  simp only [frameBatched_append, frameBatched, spanBatched_eq_spanVisible, spanVisible, vis,
    List.map_nil, List.append_nil, and_self]

/-- Strictly alternating path, sprite, quad, sprite spans keep exact A B C D order. -/
theorem alternating_abcd {P Q S : Type}
    (a : List (Option P)) (b : List (Option S)) (c : List (Option Q)) (d : List (Option S)) :
    frameBatched [Span.paths a, Span.sprites b, Span.quads c, Span.sprites d] =
      (vis a).map Ev.path ++ (vis b).map Ev.sprite ++
      (vis c).map Ev.quad ++ (vis d).map Ev.sprite := by
  rw [frameBatched_eq_frameVisible]
  simp [frameVisible, spanVisible, List.append_assoc]

/-- Pipeline event tags are pairwise disjoint. -/
theorem ev_tags_disjoint {P Q S : Type} (p : P) (q : Q) (s : S) :
    (Ev.path p : Ev P Q S) ≠ Ev.quad q ∧
    (Ev.path p : Ev P Q S) ≠ Ev.sprite s ∧
    (Ev.quad q : Ev P Q S) ≠ Ev.sprite s := by
  refine ⟨?_, ?_, ?_⟩ <;> (intro h; cases h)

/-- Ordered pixel/image update for one event. -/
def stepEv {P Q S β : Type} (fp : P → β → β) (fq : Q → β → β) (fs : S → β → β)
    (img : β) : Ev P Q S → β
  | Ev.path p => fp p img
  | Ev.quad q => fq q img
  | Ev.sprite s => fs s img

/-- Split-pass reference fold: apply each span sequentially to the running image. -/
def splitFold {P Q S β : Type} (fp : P → β → β) (fq : Q → β → β) (fs : S → β → β)
    (img : β) : List (Span P Q S) → β
  | [] => img
  | sp :: rest =>
    splitFold fp fq fs ((spanVisible sp).foldl (stepEv fp fq fs) img) rest

/-- Shared-encoder batched fold equals the sequential split-pass fold for every frame
    and every ordered pixel update function, starting from any initial image/clear. -/
theorem shared_eq_split_fold {P Q S β : Type}
    (fp : P → β → β) (fq : Q → β → β) (fs : S → β → β)
    (init : β) (spans : List (Span P Q S)) :
    (frameBatched spans).foldl (stepEv fp fq fs) init =
      splitFold fp fq fs init spans := by
  rw [frameBatched_eq_frameVisible]
  induction spans generalizing init with
  | nil => rfl
  | cons sp rest ih =>
    simp only [frameVisible, splitFold, List.foldl_append]
    exact ih ((spanVisible sp).foldl (stepEv fp fq fs) init)

/-! ## Part 2: bounded chunks and sprite upload count -/

/-- Exact number of `setVertexBytes` uploads for one sprite span is `ceil(V / 127)`. -/
theorem sprite_batches_length {S : Type} (ss : List (Option S)) :
    (batches ss).length = ((vis ss).length + 126) / 127 := by
  unfold batches
  have hcap := capacity ss 127
  have hpc := prefix_and_cursor ss 127
  have hdrop : (vis (ss.drop (plan 127 ss).2)).length = (vis ss).length - 127 := by
    rw [hpc.2.2, List.length_drop]
  by_cases hv : (vis ss).length = 0
  · have hnil : (plan 127 ss).1 = [] := by
      have : (plan 127 ss).1.length = 0 := by omega
      exact List.eq_nil_of_length_eq_zero this
    simp [hnil, finish, run, State.empty, hv]
  · have hpos : 0 < (plan 127 ss).1.length := by omega
    have hne : (plan 127 ss).1.isEmpty = false := by
      cases h1 : (plan 127 ss).1 with
      | nil => simp [h1] at hpos
      | cons _ _ => rfl
    by_cases hlt : (plan 127 ss).1.length < (vis ss).length
    · have hlen := (batching_correct (ss.drop (plan 127 ss).2)).2.2
      simp only [hne, hlt, ↓reduceIte, Bool.false_eq_true, List.length_append, List.length_cons,
        List.length_nil, hlen, hdrop]
      omega
    · simp only [hne, hlt, ↓reduceIte, Bool.false_eq_true, finish, run, State.empty,
        List.append_nil, List.length_cons, List.length_nil]
      omega

/-- Every batch payload in any span (quad or sprite) has 1..127 records (< 4096 bytes). -/
def spanBatchesBounded {P Q S : Type} : Span P Q S → Prop
  | Span.paths _ => True
  | Span.quads qs =>
    ∀ b ∈ finish (run State.empty qs), 1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096
  | Span.sprites ss =>
    ∀ b ∈ batches ss, 1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096

theorem frame_batches_bounded {P Q S : Type} (spans : List (Span P Q S)) :
    ∀ sp ∈ spans, spanBatchesBounded sp := by
  intro sp _
  cases sp with
  | paths _ => trivial
  | quads qs => exact (batching_correct qs).2.1
  | sprites ss => exact upload_bounds ss

/-! ## Part 3: whole-frame preflight atomicity -/

/-- One raw input entry for a fallible pipeline (paths or sprites). -/
inductive Checked (α : Type) where
  | invalid : Checked α
  | skip : Checked α
  | draw : α → Checked α

/-- One raw frame span before preflight. Malformed quads are skipped (`none`) rather than
    rejecting the frame, matching `metal.emit_quads`. -/
inductive RawSpan (P Q S : Type) where
  | paths : List (Checked P) → RawSpan P Q S
  | quads : List (Option Q) → RawSpan P Q S
  | sprites : List (Checked S) → RawSpan P Q S

/-- Strict validation of a fallible slice: returns `none` iff any entry is `invalid`. -/
def validateList {α : Type} : List (Checked α) → Option (List (Option α))
  | [] => some []
  | Checked.invalid :: _ => none
  | Checked.skip :: xs => (validateList xs).map (none :: ·)
  | Checked.draw x :: xs => (validateList xs).map (some x :: ·)

def validateSpan {P Q S : Type} : RawSpan P Q S → Option (Span P Q S)
  | RawSpan.paths ps => (validateList ps).map Span.paths
  | RawSpan.quads qs => some (Span.quads qs)
  | RawSpan.sprites ss => (validateList ss).map Span.sprites

def validateFrame {P Q S : Type} : List (RawSpan P Q S) → Option (List (Span P Q S))
  | [] => some []
  | sp :: rest =>
    match validateSpan sp, validateFrame rest with
    | some vsp, some vrest => some (vsp :: vrest)
    | _, _ => none

/-- Whole-frame encode: preflights every span first; on any failure returns `none`
    (zero passes opened, zero commands emitted). -/
def encodeFrame {P Q S : Type} (raw : List (RawSpan P Q S)) : Option (List (Ev P Q S)) :=
  (validateFrame raw).map frameBatched

theorem validateList_none_of_mem_invalid {α : Type} (xs : List (Checked α))
    (h : Checked.invalid ∈ xs) : validateList xs = none := by
  induction xs with
  | nil => cases h
  | cons a rest ih =>
    simp only [List.mem_cons] at h
    rcases h with rfl | hmem
    · rfl
    · cases a with
      | invalid => rfl
      | skip => simp [validateList, ih hmem]
      | draw x => simp [validateList, ih hmem]

theorem validateFrame_none_of_bad_span {P Q S : Type}
    (pre post : List (RawSpan P Q S)) (bad : RawSpan P Q S)
    (hbad : validateSpan bad = none) :
    validateFrame (pre ++ bad :: post) = none := by
  induction pre with
  | nil => simp [validateFrame, hbad]
  | cons sp rest ih =>
    simp only [List.cons_append, validateFrame, ih]
    cases validateSpan sp <;> rfl

/-- A late invalid sprite entry (even after >127 valid sprites and earlier valid spans)
    rejects the entire frame before any output is emitted. -/
theorem late_invalid_sprite_emits_nothing {P Q S : Type}
    (pre post : List (RawSpan P Q S)) (sPre sPost : List (Checked S)) :
    encodeFrame (pre ++ RawSpan.sprites (sPre ++ Checked.invalid :: sPost) :: post) = none := by
  unfold encodeFrame
  have hlist : validateList (sPre ++ Checked.invalid :: sPost) = none :=
    validateList_none_of_mem_invalid _ (by simp)
  have hspan : validateSpan (RawSpan.sprites (sPre ++ Checked.invalid :: sPost) : RawSpan P Q S) = none := by
    simp [validateSpan, hlist]
  rw [validateFrame_none_of_bad_span pre post _ hspan]
  rfl

/-- A late invalid path entry rejects the entire frame before any output is emitted. -/
theorem late_invalid_path_emits_nothing {P Q S : Type}
    (pre post : List (RawSpan P Q S)) (pPre pPost : List (Checked P)) :
    encodeFrame (pre ++ RawSpan.paths (pPre ++ Checked.invalid :: pPost) :: post) = none := by
  unfold encodeFrame
  have hlist : validateList (pPre ++ Checked.invalid :: pPost) = none :=
    validateList_none_of_mem_invalid _ (by simp)
  have hspan : validateSpan (RawSpan.paths (pPre ++ Checked.invalid :: pPost) : RawSpan P Q S) = none := by
    simp [validateSpan, hlist]
  rw [validateFrame_none_of_bad_span pre post _ hspan]
  rfl

/-- Whenever whole-frame validation succeeds, `encodeFrame` produces the exact visible trace. -/
theorem encodeFrame_some_eq_visible {P Q S : Type}
    (raw : List (RawSpan P Q S)) (fs : List (Span P Q S))
    (hv : validateFrame raw = some fs) :
    encodeFrame raw = some (frameVisible fs) := by
  simp only [encodeFrame, hv, Option.map_some, frameBatched_eq_frameVisible]

/-! ## Part 4: full-scissor handoff state machine -/

/-- Abstract hardware scissor state: either the full target box or a narrower clip. -/
inductive ScissorState where
  | full : ScissorState
  | narrow : ScissorState
deriving DecidableEq

/-- Transition of hardware scissor state across one sprite batch draw sequence,
    given each draw's clip scissor state. -/
def runSpriteClips : ScissorState → List ScissorState → ScissorState
  | cur, [] => cur
  | _, c :: rest => runSpriteClips c rest

/-- Scissor transition of `emit_draws` on a sprite span:
    - no visible sprites: zero encoder commands, incoming scissor unchanged;
    - at least one visible sprite: sets `full`, applies per-draw clips, restores `full`
      if the final bound scissor is not `full`. -/
def spriteSpanScissor (incoming : ScissorState) (clips : List ScissorState) : ScissorState :=
  match clips with
  | [] => incoming
  | _ :: _ =>
    let after := runSpriteClips ScissorState.full clips
    if after == ScissorState.full then after else ScissorState.full

/-- Scissor transition of any span in a host pass:
    - visible paths set `full`; empty paths touch nothing;
    - quads preserve the incoming scissor (requiring `full`);
    - sprites follow `spriteSpanScissor`. -/
def spanScissor (incoming : ScissorState) : Span Unit Unit ScissorState → ScissorState
  | Span.paths ps => if (vis ps).isEmpty then incoming else ScissorState.full
  | Span.quads _ => incoming
  | Span.sprites ss => spriteSpanScissor incoming (vis ss)

def frameScissor : ScissorState → List (Span Unit Unit ScissorState) → ScissorState
  | cur, [] => cur
  | cur, sp :: rest => frameScissor (spanScissor cur sp) rest

/-- An empty or all-invisible sprite borrow leaves the encoder's scissor completely
    untouched (zero commands issued). -/
theorem invisible_sprite_leaves_scissor (incoming : ScissorState) :
    spriteSpanScissor incoming [] = incoming := rfl

/-- Any visible sprite borrow ends with `full` scissor, even if the incoming scissor was
    poisoned (`narrow`) and the last sprite had a `narrow` clip. -/
theorem visible_sprite_restores_full (incoming : ScissorState) (c : ScissorState)
    (rest : List ScissorState) :
    spriteSpanScissor incoming (c :: rest) = ScissorState.full := by
  unfold spriteSpanScissor
  cases h : runSpriteClips ScissorState.full (c :: rest) <;> rfl

/-- Starting from full scissor, every span preserves full scissor at its exit boundary
    (so every subsequent `metal.emit_quads`, `paths.emit_paths`, and `text.emit_draws`
    sees full scissor). -/
theorem spanScissor_preserves_full (sp : Span Unit Unit ScissorState) :
    spanScissor ScissorState.full sp = ScissorState.full := by
  cases sp with
  | paths ps =>
    simp only [spanScissor]
    cases (vis ps).isEmpty <;> rfl
  | quads _ => rfl
  | sprites ss =>
    simp only [spanScissor]
    cases h : vis ss with
    | nil => rfl
    | cons c rest => exact visible_sprite_restores_full ScissorState.full c rest

theorem frameScissor_preserves_full (spans : List (Span Unit Unit ScissorState)) :
    frameScissor ScissorState.full spans = ScissorState.full := by
  induction spans with
  | nil => rfl
  | cons sp rest ih =>
    simp only [frameScissor, spanScissor_preserves_full sp, ih]

end Gekko.Text.Interleave
