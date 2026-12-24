/- Half-open rectangles over the integers. -/
namespace Gekko.Areas

structure Box where
  x0 : Int
  y0 : Int
  x1 : Int
  y1 : Int

def has (b : Box) (x y : Int) : Prop := b.x0 ≤ x ∧ x < b.x1 ∧ b.y0 ≤ y ∧ y < b.y1
def some (b : Box) : Prop := b.x0 < b.x1 ∧ b.y0 < b.y1
def meet (a b : Box) : Box := ⟨max a.x0 b.x0, max a.y0 b.y0, min a.x1 b.x1, min a.y1 b.y1⟩

theorem meet_exact (a b : Box) (x y : Int) : has (meet a b) x y ↔ has a x y ∧ has b x y := by
  simp only [has, meet]; omega

theorem empty_iff (b : Box) : ¬ some b ↔ ∀ x y, ¬ has b x y := by
  constructor
  · intro h x y; simp only [some, has] at *; omega
  · intro h s; exact h b.x0 b.y0 (by simp only [some, has] at *; omega)

def above (c h : Box) : Box := ⟨c.x0, c.y0, c.x1, h.y0⟩
def below (c h : Box) : Box := ⟨c.x0, h.y1, c.x1, c.y1⟩
def left (c h : Box) : Box := ⟨c.x0, h.y0, h.x0, h.y1⟩
def right (c h : Box) : Box := ⟨h.x1, h.y0, c.x1, h.y1⟩

theorem cover (c k : Box) (s : some (meet c k)) (x y : Int) :
    (has c x y ∧ ¬ has k x y) ↔
      has (above c (meet c k)) x y ∨ has (below c (meet c k)) x y ∨
      has (left c (meet c k)) x y ∨ has (right c (meet c k)) x y := by
  simp only [some, has, meet, above, below, left, right] at *; omega

theorem disjoint (c k : Box) (s : some (meet c k)) (x y : Int) :
    ¬ (has (above c (meet c k)) x y ∧ has (below c (meet c k)) x y) ∧
    ¬ (has (above c (meet c k)) x y ∧ has (left c (meet c k)) x y) ∧
    ¬ (has (above c (meet c k)) x y ∧ has (right c (meet c k)) x y) ∧
    ¬ (has (below c (meet c k)) x y ∧ has (left c (meet c k)) x y) ∧
    ¬ (has (below c (meet c k)) x y ∧ has (right c (meet c k)) x y) ∧
    ¬ (has (left c (meet c k)) x y ∧ has (right c (meet c k)) x y) := by
  simp only [some, has, meet, above, below, left, right] at *; omega

end Gekko.Areas
