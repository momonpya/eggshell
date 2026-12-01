module

public import Eggshell.DB.Delta
public import Eggshell.Union

@[expose] public section
namespace Eggshell.DB.UnionRules

/-- Equality facts are distinct from reference-list congruence facts. Exact
arguments have no recursive equality premise. These are the existing native
`Equivalent`/`RefsEquivalent` judgments, not embedding-based identity. -/
inductive Fact where
  | value (left right : Value)
  | refs (left right : Refs)
  deriving DecidableEq

def Meaning (edges : List UnionEdge) : Fact → Prop
  | .value left right => Equivalent edges left right
  | .refs left right => RefsEquivalent edges left right

structure Checked (edges : List UnionEdge) where
  rule : Delta.Rule Fact
  sound : (∀ premise ∈ rule.premises, Meaning edges premise) → Meaning edges rule.conclusion

def reflexive (edges : List UnionEdge) (value : Value) : Checked edges :=
  ⟨⟨[], .value value value⟩, fun _ => .refl value⟩

def explicit (edges : List UnionEdge) (edge : UnionEdge) (admitted : edge ∈ edges) : Checked edges :=
  ⟨⟨[], .value edge.left edge.right⟩, fun _ => .union edge admitted⟩

def symmetric (edges : List UnionEdge) (left right : Value) : Checked edges :=
  ⟨⟨[.value left right], .value right left⟩, fun valid => .symm (valid (.value left right) (by simp))⟩

def transitive (edges : List UnionEdge) (left middle right : Value) : Checked edges :=
  ⟨⟨[.value left middle, .value middle right], .value left right⟩,
    fun valid => .trans (valid (.value left middle) (by simp)) (valid (.value middle right) (by simp))⟩

def application (edges : List UnionEdge) (operator : Operator) (left right : Refs) : Checked edges :=
  ⟨⟨[.refs left right], .value (.apply operator left) (.apply operator right)⟩,
    fun valid => .apply operator (valid (.refs left right) (by simp))⟩

def emptyRefs (edges : List UnionEdge) : Checked edges :=
  ⟨⟨[], .refs .nil .nil⟩, fun _ => .nil⟩

def semantic (edges : List UnionEdge) (left right : Value) (lefts rights : Refs) : Checked edges :=
  ⟨⟨[.value left right, .refs lefts rights], .refs (.semantic left lefts) (.semantic right rights)⟩,
    fun valid => .semantic (valid (.value left right) (by simp)) (valid (.refs lefts rights) (by simp))⟩

def exact (edges : List UnionEdge) (value : Value) (lefts rights : Refs) : Checked edges :=
  ⟨⟨[.refs lefts rights], .refs (.exact value lefts) (.exact value rights)⟩,
    fun valid => .exact (valid (.refs lefts rights) (by simp))⟩

/-- Every round of a program built from checked native rules preserves the
native equality judgment. This proves more than matching Exact footprints. -/
theorem fullStep_sound (edges : List UnionEdge) (checked : List (Checked edges))
    (known : List Fact) (valid : ∀ fact ∈ known, Meaning edges fact) :
    ∀ fact ∈ Delta.fullStep (checked.map (·.rule)) known, Meaning edges fact := by
  intro fact present
  simp only [Delta.fullStep, List.mem_eraseDups, List.mem_append, Delta.derive_mem] at present
  rcases present with old | ⟨rule, member, enabled, conclusion⟩
  · exact valid fact old
  · obtain ⟨certificate, member, rfl⟩ := List.mem_map.mp member
    apply conclusion ▸ certificate.sound
    intro premise used
    exact valid premise ((Delta.enabled_iff _ _).mp enabled premise used)

/-- A completed delta computation from checked rules cannot manufacture a
native equality. The least-fixed-point invariant supplies semantic soundness
even when the program contains cycles or runs from an earlier frontier. -/
theorem round_sound (edges : List UnionEdge) (checked : List (Checked edges)) (seeds : List Fact)
    (seedsValid : ∀ fact ∈ seeds, Meaning edges fact)
    (round : Delta.Round (checked.map (·.rule)) seeds) :
    ∀ fact ∈ round.known, Meaning edges fact := by
  classical
  let model := (Delta.domain (checked.map (·.rule)) seeds).filter (fun fact => decide (Meaning edges fact))
  have initial : ∀ fact ∈ seeds, fact ∈ model := by
    intro fact present
    simp [model, Delta.domain, present, seedsValid fact present]
  have closed : Delta.Closed (checked.map (·.rule)) model := by
    intro rule member enabled
    obtain ⟨certificate, certMember, rfl⟩ := List.mem_map.mp member
    have valid : Meaning edges certificate.rule.conclusion := by
      apply certificate.sound
      intro premise used
      have present := (Delta.enabled_iff _ _).mp enabled premise used
      simpa [model] using (List.mem_filter.mp present).2
    apply List.mem_filter.mpr
    refine ⟨?_, by simpa using valid⟩
    simp only [Delta.domain, List.mem_eraseDups, List.mem_append, List.mem_map]
    exact Or.inr ⟨certificate.rule, ⟨certificate, certMember, rfl⟩, rfl⟩
  intro fact present
  have found := round.least model initial closed fact present
  simpa [model] using (List.mem_filter.mp found).2

theorem saturation_preserves_exact (edges : List UnionEdge) (checked : List (Checked edges))
    (left right : Value)
    (present : Fact.value left right ∈ (Delta.saturate (checked.map (·.rule)) []).val.known) :
    Value.SameExactFootprint left right := by
  have valid := round_sound edges checked [] (by simp) (Delta.saturate _ _).val _ present
  exact Equivalent.exactAuthority valid

end Eggshell.DB.UnionRules
