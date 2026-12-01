module

public import Lean.Data.Json.FromToJson

@[expose] public section

namespace Eggshell.Evidence

open Lean

/-- One exact artifact in the currently observed World. -/
structure Artifact where
  locator : String
  content : String
  deriving Repr, DecidableEq, ToJson, FromJson

structure Assumption where
  name : String
  value : String
  deriving Repr, DecidableEq, ToJson, FromJson

structure Snapshot where
  artifacts : List Artifact := []
  assumptions : List Assumption := []
  deriving Repr, DecidableEq, ToJson, FromJson

/-- Locator text is a search hint; exact content is the evidence identity. -/
structure ContentWitness where
  content : String
  locatorHints : List String := []
  deriving Repr, DecidableEq, ToJson, FromJson

structure AssumptionWitness where
  name : String
  value : String
  deriving Repr, DecidableEq, ToJson, FromJson

structure Receipt where
  evidence : List ContentWitness
  assumptions : List AssumptionWitness := []
  deriving Repr, DecidableEq, ToJson, FromJson

inductive Resolution where
  | current
  | relocated
  | changed
  | missing
  | ambiguous
  deriving Repr, DecidableEq, ToJson, FromJson

namespace Resolution

def reusable : Resolution → Bool
  | .current | .relocated => true
  | .changed | .missing | .ambiguous => false

@[simp] theorem changed_not_reusable : changed.reusable = false := rfl
@[simp] theorem missing_not_reusable : missing.reusable = false := rfl
@[simp] theorem ambiguous_not_reusable : ambiguous.reusable = false := rfl
@[simp] theorem relocated_reusable : relocated.reusable = true := rfl

end Resolution

def contentMatches (snapshot : Snapshot) (witness : ContentWitness) : List Artifact :=
  snapshot.artifacts.filter (fun artifact => artifact.content == witness.content)

def hinted (witness : ContentWitness) (artifacts : List Artifact) : List Artifact :=
  artifacts.filter (fun artifact => witness.locatorHints.contains artifact.locator)

/-- Resolve an already content-filtered candidate set. -/
def resolveCandidates (snapshot : Snapshot) (witness : ContentWitness) :
    List Artifact → Resolution
  | [] =>
      if snapshot.artifacts.any fun artifact =>
          witness.locatorHints.contains artifact.locator then .changed else .missing
  | [artifact] =>
      if witness.locatorHints.contains artifact.locator then .current else .relocated
  | candidates =>
      match hinted witness candidates with
      | [_] => .current
      | _ => .ambiguous

/--
Content decides identity. A locator only resolves one candidate when identical
content occurs more than once; it never makes different bytes reusable.
-/
def resolve (snapshot : Snapshot) (witness : ContentWitness) : Resolution :=
  resolveCandidates snapshot witness (contentMatches snapshot witness)

theorem unique_content_match_reusable {snapshot : Snapshot}
    {witness : ContentWitness} {artifact : Artifact}
    (unique : contentMatches snapshot witness = [artifact]) :
    (resolve snapshot witness).reusable = true := by
  unfold resolve
  rw [unique]
  simp only [resolveCandidates]
  split <;> rfl

theorem no_content_match_not_reusable {snapshot : Snapshot}
    {witness : ContentWitness}
    (absent : contentMatches snapshot witness = []) :
    (resolve snapshot witness).reusable = false := by
  unfold resolve
  rw [absent]
  simp only [resolveCandidates]
  split <;> rfl

/-- Names and paths may change without invalidating a unique exact artifact. -/
theorem locator_change_preserves_reuse
    {snapshot : Snapshot} {content oldLocator newLocator : String}
    (uniqueOld : contentMatches snapshot {
      content, locatorHints := [oldLocator]
    } = [{ locator := newLocator, content }]) :
    (resolve snapshot {
      content, locatorHints := [oldLocator]
    }).reusable = true :=
  unique_content_match_reusable uniqueOld

def assumptionCurrent (snapshot : Snapshot) (witness : AssumptionWitness) : Bool :=
  snapshot.assumptions.any fun assumption =>
    assumption.name == witness.name && assumption.value == witness.value

def Receipt.current (receipt : Receipt) (snapshot : Snapshot) : Bool :=
  !receipt.evidence.isEmpty &&
    (receipt.evidence.all fun witness => (resolve snapshot witness).reusable) &&
    receipt.assumptions.all (assumptionCurrent snapshot)

theorem empty_evidence_not_current (snapshot : Snapshot)
    (assumptions : List AssumptionWitness) :
    (Receipt.current { evidence := [], assumptions } snapshot) = false := by
  simp [Receipt.current]

theorem missing_evidence_not_current {snapshot : Snapshot} {receipt : Receipt}
    {witness : ContentWitness} (member : witness ∈ receipt.evidence)
    (missing : resolve snapshot witness = .missing) :
    receipt.current snapshot = false := by
  have rejected :
      receipt.evidence.all (fun item => (resolve snapshot item).reusable) = false := by
    rw [List.all_eq_false]
    exact ⟨witness, member, by simp [missing]⟩
  simp [Receipt.current, rejected]

end Eggshell.Evidence
