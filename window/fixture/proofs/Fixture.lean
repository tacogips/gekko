-- Integer observations after checked native decoding. Zero encodes invalid.
namespace Fixture

structure Sample where
  target : Nat
  backing : Nat
  width : Nat
  height : Nat
  px : Nat
  py : Nat
  baseRev : Nat
  rev : Nat
  changed : Bool
  floorSeq : Nat
  seq : Nat
  presented : Bool
  coherent : Bool
  deriving Repr

def axis (n pixels scale : Nat) : Bool :=
  decide (0 < n ∧ n ≤ 8192 ∧ pixels = n * scale)

def fresh (s : Sample) : Bool :=
  decide (0 < s.baseRev ∧ s.baseRev ≤ s.rev ∧
    (s.changed = false ∨ s.baseRev < s.rev) ∧ s.floorSeq < s.seq)

def ready (s : Sample) : Bool :=
  decide (s.target = 1 ∨ s.target = 2) && decide (s.backing = s.target) &&
    axis s.width s.px s.target && axis s.height s.py s.target &&
    fresh s && s.presented && s.coherent

structure Saved where
  backing : Nat
  width : Nat
  height : Nat

def restored (b : Saved) (s : Sample) (frameEqual : Bool) : Bool :=
  ready s && frameEqual && decide (s.target = b.backing) &&
    decide (s.width = b.width) && decide (s.height = b.height)

theorem ready_spec (s : Sample) : ready s = true ↔
    (s.target = 1 ∨ s.target = 2) ∧ s.backing = s.target ∧
    (0 < s.width ∧ s.width ≤ 8192 ∧ s.px = s.width * s.target) ∧
    (0 < s.height ∧ s.height ≤ 8192 ∧ s.py = s.height * s.target) ∧
    (0 < s.baseRev ∧ s.baseRev ≤ s.rev ∧
      (s.changed = false ∨ s.baseRev < s.rev) ∧ s.floorSeq < s.seq) ∧
    s.presented = true ∧ s.coherent = true := by
  simp [ready, axis, fresh, and_assoc]

theorem stale_rejected (s : Sample)
    (bad : s.seq ≤ s.floorSeq ∨ s.rev < s.baseRev ∨
      (s.changed = true ∧ s.rev = s.baseRev)) : ready s = false := by
  cases h : ready s with
  | false => rfl
  | true =>
    obtain ⟨_, _, _, _, ⟨_, le, newer, later⟩, _, _⟩ := (ready_spec s).mp h
    rcases bad with old | old | ⟨changed, same⟩
    · omega
    · omega
    · rcases newer with unchanged | advanced
      · simp [changed] at unchanged
      · omega

theorem restore_spec (b : Saved) (s : Sample) (eqFrame : Bool) :
    restored b s eqFrame = true ↔ ready s = true ∧ eqFrame = true ∧
      s.target = b.backing ∧ s.width = b.width ∧ s.height = b.height := by
  simp [restored, and_assoc]

theorem original_pixels (b : Saved) (s : Sample) (f : Bool)
    (ok : restored b s f = true) :
    s.backing = b.backing ∧ s.px = b.width * b.backing ∧
    s.py = b.height * b.backing ∧ s.presented = true := by
  obtain ⟨r, _, t, w, h⟩ := (restore_spec b s f).mp ok
  obtain ⟨_, a, ⟨_, _, x⟩, ⟨_, _, y⟩, _, p, _⟩ := (ready_spec s).mp r
  exact ⟨a.trans t, by rw [x, w, t], by rw [y, h, t], p⟩

theorem bounded (n p k : Nat) (a : axis n p k = true) (sk : k = 1 ∨ k = 2) :
    0 < p ∧ p ≤ 16384 := by
  simp [axis] at a
  rcases sk with rfl | rfl <;> omega

def good : Sample := ⟨2,2,320,180,640,360,7,8,true,9,10,true,true⟩
def saved : Saved := ⟨2,320,180⟩
theorem reachable : restored saved good true = true := by decide

def vectors : List Sample := [
  good, {good with target := 0}, {good with target := 3},
  {good with backing := 1}, {good with width := 0}, {good with height := 0},
  {good with width := 8192, px := 16384}, {good with height := 8193, py := 16386},
  {good with px := 639}, {good with py := 361}, {good with baseRev := 0},
  {good with rev := 6}, {good with rev := 7}, {good with rev := 7, changed := false},
  {good with seq := 9}, {good with seq := 8}, {good with presented := false},
  {good with coherent := false}, {good with height := 181, py := 362},
  {good with target := 1, backing := 1, px := 320, py := 180},
  {good with rev := 18446744073709551615, seq := 4294967295}]

def bit (b : Bool) : Nat := if b then 1 else 0
end Fixture

open Fixture
def main : IO Unit := do
  for s in vectors do
    for f in [true, false] do
      let cols := [s.target,s.backing,s.width,s.height,s.px,s.py,s.baseRev,s.rev,
        bit s.changed,s.floorSeq,s.seq,bit s.presented,bit s.coherent,bit f,
        bit (fresh s),bit (ready s),bit (restored saved s f)]
      IO.println (String.intercalate " " (cols.map toString))
