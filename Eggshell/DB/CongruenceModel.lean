module

public import Eggshell.DB.UnionFindModel
public import Eggshell.Union

@[expose] public section
namespace Eggshell.DB.CongruenceModel

/-- A native frame has at most two substitutable children. Literal keys
belong to the structural interning authority; they are never replaced by
semantic Union representatives. Argument lists are first-class frames so an
arbitrarily long Apply does not create an arbitrarily large signature. -/
inductive Form (literal child : Type) where
  | atom (bytes : literal)
  | apply (operator : Operator) (arguments : child)
  | nil
  | semantic (value tail : child)
  | exact (value : literal) (tail : child)
  deriving Repr, DecidableEq

def Form.dependencies : Form literal child → List child
  | .atom _ | .nil => []
  | .apply _ arguments => [arguments]
  | .semantic value tail => [value, tail]
  | .exact _ tail => [tail]

theorem Form.dependencies_bounded (form : Form literal child) : form.dependencies.length ≤ 2 := by
  cases form <;> simp [dependencies]

def Form.normalize (representative : child → root) : Form literal child → Form literal root
  | .atom bytes => .atom bytes
  | .apply operator arguments => .apply operator (representative arguments)
  | .nil => .nil
  | .semantic value tail => .semantic (representative value) (representative tail)
  | .exact value tail => .exact value (representative tail)

theorem Form.normalize_compose (form : Form literal child) (first : child → root)
    (second : root → next) :
    (form.normalize first).normalize second = form.normalize (fun child => second (first child)) := by
  cases form <;> rfl

/-- A representative redirect cannot split an already equal pair of
signatures. This is the premise needed to retain unaffected hashcons keys. -/
theorem Form.normalize_equal_preserved (left right : Form literal child)
    (first : child → root) (second : root → next)
    (same : left.normalize first = right.normalize first) :
    left.normalize (fun child => second (first child)) =
      right.normalize (fun child => second (first child)) := by
  rw [← left.normalize_compose first second, ← right.normalize_compose first second, same]

theorem Form.normalize_eq_iff (form : Form literal child) (before after : child → root) :
    form.normalize before = form.normalize after ↔
      ∀ child ∈ form.dependencies, before child = after child := by
  cases form <;> simp [normalize, dependencies]

def redirect [DecidableEq α] (loser winner value : α) : α :=
  if value = loser then winner else value

theorem redirect_fixed [DecidableEq α] (loser winner value : α) (different : loser ≠ winner) :
    redirect loser winner value = value ↔ value ≠ loser := by
  by_cases same : value = loser <;> simp_all [redirect, Ne.symm different]

/-- Exact affected-parent test: a signature changes iff a substitutable
child belonged to the losing class. Literal/Exact heads are excluded.
Thus a reverse dependency index can replace a complete signature rescan. -/
theorem Form.changed_iff [DecidableEq α] (form : Form literal child)
    (representative : child → α) (loser winner : α) (different : loser ≠ winner) :
    form.normalize (fun child => redirect loser winner (representative child)) ≠
        form.normalize representative ↔
      loser ∈ form.dependencies.map representative := by
  rw [ne_eq, form.normalize_eq_iff]
  simp only [redirect_fixed loser winner _ different]
  simp

theorem Form.union_changed_iff [DecidableEq α] (form : Form literal α)
    (forest : UnionFindModel.Forest α) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner) :
    form.normalize (forest.link loser winner loserRoot winnerRoot different ordered).root ≠
        form.normalize forest.root ↔ loser ∈ form.dependencies.map forest.root := by
  have same : (forest.link loser winner loserRoot winnerRoot different ordered).root =
      fun child => redirect loser winner (forest.root child) := by
    funext child
    exact forest.link_root loser winner loserRoot winnerRoot different ordered child
  rw [same]
  exact form.changed_iff forest.root loser winner different

/-- The reverse use relation is class-indexed. Linking classes only joins
their use sets; it does not rediscover dependencies of unrelated terms. -/
def UsedBy (forms : term → Form literal child) (representative : child → root)
    (classRoot : root) (parent : term) : Prop :=
  classRoot ∈ (forms parent).dependencies.map representative

theorem uses_after_union [DecidableEq α] (forms : term → Form literal child)
    (representative : child → α) (loser winner key : α) (different : loser ≠ winner) (parent : term) :
    UsedBy forms (fun child => redirect loser winner (representative child)) key parent ↔
      if key = loser then False else if key = winner then
        UsedBy forms representative loser parent ∨ UsedBy forms representative winner parent
      else UsedBy forms representative key parent := by
  simp only [UsedBy, List.mem_map]
  by_cases losing : key = loser
  · subst key
    simp only [↓reduceIte]
    constructor
    · rintro ⟨child, _, same⟩
      unfold redirect at same
      split at same <;> simp_all
    · simp
  · by_cases winning : key = winner
    · subst key
      simp only [if_neg losing, ↓reduceIte]
      constructor
      · rintro ⟨child, member, same⟩
        unfold redirect at same
        split at same
        · exact Or.inl ⟨child, member, by assumption⟩
        · exact Or.inr ⟨child, member, same⟩
      · rintro (⟨child, member, same⟩ | ⟨child, member, same⟩)
        · exact ⟨child, member, by simp [redirect, same]⟩
        · exact ⟨child, member, by simp [redirect, same, losing]⟩
    · simp only [if_neg losing, if_neg winning]
      constructor
      · rintro ⟨child, member, same⟩
        unfold redirect at same
        split at same
        · exact False.elim (winning same.symm)
        · exact ⟨child, member, same⟩
      · rintro ⟨child, member, same⟩
        exact ⟨child, member, by simp [redirect, same, losing]⟩

/-- A complete reverse use index nominates every changed signature and no
unchanged signature. An old result's positive evidence alone is insufficient;
the complete parent relation, including newly registered parents, is needed. -/
theorem reverse_index_exact [DecidableEq α] (forms : term → Form literal child)
    (representative : child → α) (parents : α → List term)
    (indexed : ∀ root parent, parent ∈ parents root ↔ UsedBy forms representative root parent)
    (loser winner : α) (different : loser ≠ winner) (parent : term) :
    parent ∈ parents loser ↔ (forms parent).normalize
        (fun child => redirect loser winner (representative child)) ≠
      (forms parent).normalize representative := by
  rw [indexed]
  exact ((forms parent).changed_iff representative loser winner different).symm

theorem refs_symm (same : RefsEquivalent edges left right) : RefsEquivalent edges right left := by
  cases same with
  | nil => exact .nil
  | semantic value tail => exact .semantic (.symm value) (refs_symm tail)
  | exact tail => exact .exact (refs_symm tail)
termination_by left.toList.length
decreasing_by all_goals simp [Refs.toList]

theorem refs_trans (first : RefsEquivalent edges left middle) (second : RefsEquivalent edges middle right) :
    RefsEquivalent edges left right := by
  cases first with
  | nil => exact second
  | semantic value tail =>
    cases second with
    | semantic next rest => exact .semantic (.trans value next) (refs_trans tail rest)
  | exact tail =>
    cases second with
    | exact rest => exact .exact (refs_trans tail rest)
termination_by left.toList.length
decreasing_by all_goals simp_all [Refs.toList]

def Related (edges : List UnionEdge) : Sum Value Refs → Sum Value Refs → Prop
  | .inl left, .inl right => Equivalent edges left right
  | .inr left, .inr right => RefsEquivalent edges left right
  | _, _ => False

theorem related_symm (same : Related edges left right) : Related edges right left := by
  cases left <;> cases right
  · exact .symm same
  · cases same
  · cases same
  · exact refs_symm same

theorem related_trans (first : Related edges left middle) (second : Related edges middle right) :
    Related edges left right := by
  cases left <;> cases middle <;> cases right
  · exact .trans first second
  · exact False.elim second
  · exact False.elim first
  · exact False.elim first
  · exact False.elim first
  · exact False.elim first
  · exact False.elim second
  · exact refs_trans first second

def Form.interpret (bytes : literal → ByteArray) (exact : literal → Value)
    (value : child → Value) (refs : child → Refs) : Form literal child → Sum Value Refs
  | .atom key => .inl (.atom (bytes key))
  | .apply operator arguments => .inl (.apply operator (refs arguments))
  | .nil => .inr .nil
  | .semantic head tail => .inr (.semantic (value head) (refs tail))
  | .exact head tail => .inr (.exact (exact head) (refs tail))

theorem Form.normalize_sound (form : Form literal child) (edges : List UnionEdge)
    (bytes : literal → ByteArray) (exact : literal → Value)
    (value : child → Value) (refs : child → Refs) (representative : child → child)
    (valuesSound : ∀ child, Equivalent edges (value child) (value (representative child)))
    (refsSound : ∀ child, RefsEquivalent edges (refs child) (refs (representative child))) :
    Related edges (form.interpret bytes exact value refs)
      ((form.normalize representative).interpret bytes exact value refs) := by
  cases form with
  | atom => exact .refl _
  | apply operator arguments => exact .apply operator (refsSound arguments)
  | nil => exact .nil
  | semantic head tail => exact .semantic (valuesSound head) (refsSound tail)
  | exact _ tail => exact .exact (refsSound tail)

/-- Equality of normalized native frames is a checked congruence, including
recursive list congruence. Exact heads retain literal meaning throughout. -/
theorem Form.same_signature_sound (left right : Form literal child) (edges : List UnionEdge)
    (bytes : literal → ByteArray) (exact : literal → Value)
    (value : child → Value) (refs : child → Refs) (representative : child → child)
    (valuesSound : ∀ child, Equivalent edges (value child) (value (representative child)))
    (refsSound : ∀ child, RefsEquivalent edges (refs child) (refs (representative child)))
    (same : left.normalize representative = right.normalize representative) :
    Related edges (left.interpret bytes exact value refs) (right.interpret bytes exact value refs) := by
  have first := left.normalize_sound edges bytes exact value refs representative valuesSound refsSound
  have second := right.normalize_sound edges bytes exact value refs representative valuesSound refsSound
  rw [same] at first
  exact related_trans first (related_symm second)

end Eggshell.DB.CongruenceModel
