module

public import Eggshell.DB.CongruenceModel

@[expose] public section
namespace Eggshell.DB.SignatureModel

variable {term signature : Type} [DecidableEq term] [DecidableEq signature]

/-- One nomination per signature, and one latest signature per term. A
nomination must still be checked against the current forest before union.
The reverse map lets updates reclaim obsolete keys without a table scan. -/
structure Index (term signature : Type) where
  latest : term → Option signature
  witness : signature → Option term

def owns (found : Option term) (node : term) : Bool := decide (found = some node)

theorem owns_exact (found : Option term) (node : term) :
    owns found node = true ↔ found = some node := by simp [owns]

/-- A delayed update cannot delete a key that now belongs to another term. -/
def release (index : Index term signature) (node : term) (key : signature) : Option term :=
  if index.latest node = some key ∧ owns (index.witness key) node then none else index.witness key

def Index.install (index : Index term signature) (node : term) (key : signature) : Index term signature where
  latest := fun other => if other = node then some key else index.latest other
  witness := fun other => if other = key then some node else release index node other

def Index.Consistent (index : Index term signature) : Prop :=
  ∀ key node, index.witness key = some node → index.latest node = some key

theorem release_other_owner (index : Index term signature) (node other : term) (key : signature)
    (different : other ≠ node) (owner : index.witness key = some other) :
    release index node key = some other := by simp [release, owns, owner, different]

theorem install_latest (index : Index term signature) (node : term) (key : signature) :
    (index.install node key).latest node = some key := by simp [Index.install]

theorem install_witness (index : Index term signature) (node : term) (key : signature) :
    (index.install node key).witness key = some node := by simp [Index.install]

theorem install_unrelated (index : Index term signature) (node : term) (key other : signature)
    (notNew : other ≠ key) (notOld : index.latest node ≠ some other) :
    (index.install node key).witness other = index.witness other := by
  simp [Index.install, release, notNew, notOld]

def replace {key value : Type} [DecidableEq key] (table : key → Option value)
    (target : key) (entry : Option value) : key → Option value :=
  fun key => if key = target then entry else table key

/-- The exact three point edits used by the DB adapter, including its
conditional old-key deletion. Intermediate maps are never published. -/
def Index.sparseInstall (index : Index term signature) (node : term) (key : signature) : Index term signature :=
  let witness := match index.latest node with
    | none => index.witness
    | some old => if old ≠ key ∧ owns (index.witness old) node then
        replace index.witness old none else index.witness
  ⟨replace index.latest node (some key), replace witness key (some node)⟩

theorem sparse_install_exact (index : Index term signature) (node : term) (key : signature) :
    index.sparseInstall node key = index.install node key := by
  apply congrArg (Index.mk _)
  funext other
  by_cases same : other = key
  · simp [replace, same]
  · cases previous : index.latest node with
    | none => simp [replace, release, previous, same]
    | some old =>
      by_cases oldKey : other = old
      · subst other
        cases owned : owns (index.witness old) node <;> simp [replace, release, previous, same, owned]
      · have notOld : old ≠ other := Ne.symm oldKey
        have notKey : key ≠ other := Ne.symm same
        by_cases isNew : old = key <;> cases owned : owns (index.witness old) node <;>
          simp_all [replace, release]

/-- Every retained signature key has a live reverse row. Replacing an old
signature does not accumulate an unowned history of keys. -/
theorem install_consistent (index : Index term signature) (node : term) (key : signature)
    (valid : index.Consistent) : (index.install node key).Consistent := by
  intro other owner found
  by_cases newKey : other = key
  · subst other
    simp only [Index.install, ↓reduceIte, Option.some.injEq] at found
    subst owner
    exact install_latest index node key
  · simp only [Index.install, if_neg newKey, release] at found
    split at found
    · cases found
    · rename_i retained
      have old := valid other owner found
      have different : owner ≠ node := by
        intro same
        subst owner
        exact retained ⟨old, by simp [owns, found]⟩
      simpa [Index.install, different] using old

omit [DecidableEq term] [DecidableEq signature] in
/-- A consistent table cannot retain two different keys for one owner.
With finite maps this bounds the live signature rows by live term rows. -/
theorem witness_keys_injective (index : Index term signature) (valid : index.Consistent)
    (left right : signature) (node : term) (a : index.witness left = some node)
    (b : index.witness right = some node) : left = right := by
  exact Option.some.inj ((valid left node a).symm.trans (valid right node b))

/-- Quiescent coverage is a separate obligation from queue emptiness. Once
every term is related to its current signature witness, one witness suffices
to establish all pairwise congruences; no pairwise candidate scan is needed. -/
def Covered (index : Index term signature) (current : term → signature)
    (related : term → term → Prop) : Prop :=
  ∀ node, ∃ witness, index.witness (current node) = some witness ∧ related node witness

omit [DecidableEq term] [DecidableEq signature] in
theorem covered_congruent (index : Index term signature) (current : term → signature)
    (related : term → term → Prop) (symmetric : ∀ {a b}, related a b → related b a)
    (transitive : ∀ {a b c}, related a b → related b c → related a c)
    (covered : Covered index current related) (left right : term)
    (same : current left = current right) : related left right := by
  obtain ⟨a, foundA, first⟩ := covered left
  obtain ⟨b, foundB, second⟩ := covered right
  rw [same, foundB] at foundA
  cases foundA
  exact transitive first (symmetric second)

/-- Coverage while a rebuild is in progress. New terms and changed
signatures must be pending; processed terms retain a current witness.
This explicitly tracks new matches, not just past positive witnesses. -/
def CoveredExcept (index : Index term signature) (current : term → signature)
    (related : term → term → Prop) (pending : term → Prop) : Prop :=
  ∀ node, ¬ pending node → ∃ witness,
    index.witness (current node) = some witness ∧
    current witness = current node ∧ related node witness

omit [DecidableEq term] [DecidableEq signature] in
theorem empty_pending_covered (index : Index term signature) (current : term → signature)
    (related : term → term → Prop) (pending : term → Prop)
    (valid : CoveredExcept index current related pending) (empty : ∀ node, ¬ pending node) :
    Covered index current related := by
  intro node
  obtain ⟨witness, found, _, same⟩ := valid node (empty node)
  exact ⟨witness, found, same⟩

/-- Installing a processed signature and acknowledging its work preserves
coverage. The only admission premise is equality to a *current* nominated
witness. Stale nominees impose no admission and cannot break clean terms. -/
theorem install_preserves_coverage (index : Index term signature) (current : term → signature)
    (related : term → term → Prop) (pending : term → Prop) (node : term)
    (reflexive : ∀ a, related a a)
    (symmetric : ∀ {a b}, related a b → related b a)
    (transitive : ∀ {a b c}, related a b → related b c → related a c)
    (valid : CoveredExcept index current related pending)
    (admitted : ∀ witness, index.witness (current node) = some witness →
      current witness = current node → related node witness) :
    CoveredExcept (index.install node (current node)) current related
      (fun other => pending other ∧ other ≠ node) := by
  intro other clean
  by_cases itself : other = node
  · subst other
    exact ⟨node, install_witness index node (current node), rfl, reflexive node⟩
  · have wasClean : ¬ pending other := fun p => clean ⟨p, itself⟩
    obtain ⟨old, found, currentOld, same⟩ := valid other wasClean
    by_cases key : current other = current node
    · have joined := admitted old (key ▸ found) (currentOld.trans key)
      refine ⟨node, ?_, key.symm, transitive same (symmetric joined)⟩
      simp [Index.install, key]
    · refine ⟨old, ?_, currentOld, same⟩
      have different : old ≠ node := by
        intro sameNode
        subst old
        exact key currentOld.symm
      simpa [Index.install, key] using release_other_owner index node old (current other) different found

omit [DecidableEq term] [DecidableEq signature] in
/-- A forest merge preserves previous normalized-signature equality. Mark
every changed signature pending; unrelated clean signatures retain valid
witnesses without recomputation. This composes with reverse_index_exact. -/
theorem change_preserves_coverage (index : Index term signature)
    (before after : term → signature) (oldRelated newRelated : term → term → Prop)
    (pending : term → Prop) (valid : CoveredExcept index before oldRelated pending)
    (signatures : ∀ a b, before a = before b → after a = after b)
    (relations : ∀ a b, oldRelated a b → newRelated a b) :
    CoveredExcept index after newRelated (fun node => pending node ∨ after node ≠ before node) := by
  intro node clean
  have wasClean : ¬ pending node := fun p => clean (Or.inl p)
  have unchanged : after node = before node := Classical.byContradiction fun p => clean (Or.inr p)
  obtain ⟨witness, found, current, same⟩ := valid node wasClean
  refine ⟨witness, ?_, signatures witness node current, relations node witness same⟩
  simpa [unchanged] using found

omit [DecidableEq term] [DecidableEq signature] in
theorem weaken_relations (index : Index term signature) (current : term → signature)
    (oldRelated newRelated : term → term → Prop) (pending : term → Prop)
    (valid : CoveredExcept index current oldRelated pending)
    (relations : ∀ a b, oldRelated a b → newRelated a b) :
    CoveredExcept index current newRelated pending := by
  intro node clean
  obtain ⟨witness, found, same, related⟩ := valid node clean
  exact ⟨witness, found, same, relations node witness related⟩

/-- The worker's atomic merge/finish transition installs the pre-merge
signature. If that merge changes the very term being processed, its new
notification survives the old activation's acknowledgement. -/
theorem install_then_change_preserves_coverage (index : Index term signature)
    (before after : term → signature) (oldRelated newRelated : term → term → Prop)
    (pending : term → Prop) (node : term)
    (reflexive : ∀ a, newRelated a a)
    (symmetric : ∀ {a b}, newRelated a b → newRelated b a)
    (transitive : ∀ {a b c}, newRelated a b → newRelated b c → newRelated a c)
    (valid : CoveredExcept index before oldRelated pending)
    (relations : ∀ a b, oldRelated a b → newRelated a b)
    (signatures : ∀ a b, before a = before b → after a = after b)
    (admitted : ∀ witness, index.witness (before node) = some witness →
      before witness = before node → newRelated node witness) :
    CoveredExcept (index.install node (before node)) after newRelated
      (fun other => (pending other ∧ other ≠ node) ∨ after other ≠ before other) :=
  change_preserves_coverage _ before after newRelated newRelated _
    (install_preserves_coverage index before newRelated pending node reflexive symmetric transitive
      (weaken_relations index before oldRelated newRelated pending valid relations) admitted)
    signatures (fun _ _ same => same)

omit [DecidableEq term] [DecidableEq signature] in
/-- Connect the coverage invariant to the actual ranked-forest transition
and losing-class reverse uses. There is no full-graph signature rescan in
this update: the pending predicate is exactly the reverse-index result. -/
theorem union_preserves_coverage {α literal : Type} [DecidableEq α]
    (index : Index α (CongruenceModel.Form literal α))
    (forms : α → CongruenceModel.Form literal α) (forest : UnionFindModel.Forest α)
    (pending : α → Prop) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner)
    (valid : CoveredExcept index (fun node => (forms node).normalize forest.root)
      (fun a b => forest.root a = forest.root b) pending) :
    let next := forest.link loser winner loserRoot winnerRoot different ordered
    CoveredExcept index (fun node => (forms node).normalize next.root)
      (fun a b => next.root a = next.root b)
      (fun node => pending node ∨ loser ∈ (forms node).dependencies.map forest.root) := by
  dsimp only
  let next := forest.link loser winner loserRoot winnerRoot different ordered
  have redirect : next.root = fun node => CongruenceModel.redirect loser winner (forest.root node) := by
    funext node
    exact forest.link_root loser winner loserRoot winnerRoot different ordered node
  have signatures : ∀ a b, (forms a).normalize forest.root = (forms b).normalize forest.root →
      (forms a).normalize next.root = (forms b).normalize next.root := by
    intro a b same
    rw [redirect]
    exact CongruenceModel.Form.normalize_equal_preserved _ _ _ _ same
  have relations : ∀ a b, forest.root a = forest.root b → next.root a = next.root b := by
    intro a b same
    simp only [redirect, same]
  have preserved := change_preserves_coverage index _ _ _ _ pending valid signatures relations
  intro node clean
  apply preserved node
  rintro (old | changed)
  · exact clean (Or.inl old)
  · exact clean (Or.inr ((forms node).union_changed_iff forest loser winner loserRoot winnerRoot
      different ordered |>.mp changed))

end Eggshell.DB.SignatureModel
