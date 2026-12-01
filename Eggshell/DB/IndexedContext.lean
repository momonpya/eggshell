module

public import Eggshell.DB.SurfaceLayout
public import Eggshell.ContextIndex

@[expose] public section
namespace Eggshell.DB.IndexedContext
open Storage MemoryIndex LogicalText

/-- The existing context selector consumes only this many occurrences per
query term. This equality is independent of the size of the saved outcome. -/
def select (lookup : String → List LogicalText.Unit) (query : List LogicalText.Unit)
    (weights : List Nat) : List ContextIndex.Hit :=
  ContextIndex.select (fun key => (lookup key).take ((ContextIndex.quotas query).getD key 0))
    query weights {}

theorem select_exact (lookup : String → List LogicalText.Unit) (query : List LogicalText.Unit)
    (weights : List Nat) :
    select lookup query weights = ContextIndex.select lookup query weights {} := by
  apply ContextIndex.select_take
  intro key
  simp [ContextIndex.quotas_exact]

structure Term where
  text : String
  ref : ObjectRef
  limit : Nat

structure Roots where
  owner : ObjectRef
  field : Field
  layout : Option ObjectRef
  anchorRoot : Option TableRoot
  terms : List Term

/-- The table root itself, including its absence, is a dependency. Appending
an occurrence invalidates a demanded query even if all older units remain. -/
def roots (owner : ObjectRef) (field : Field) (terms : List Term) :
    Query.Plan String ObjectRef Roots :=
  .read (layoutKey owner field) fun layout =>
    tableRead anchorHeadsTable fun anchorRoot =>
      .done ⟨owner, field, layout, anchorRoot, terms⟩

def prepare (store : ObjectStore) (query : List LogicalText.Unit) : IO (List Term) := do
  let quotas := ContextIndex.quotas query
  let mut terms : List Term := []
  for (text, limit) in quotas.toList do
    terms := ⟨text, ← IO.ofExcept (bytesReference store.blockBytes text.toUTF8), limit⟩ :: terms
  pure terms.reverse

def loadUnit (summary : SurfaceLayout.Summary)
    (sourceBytes : Nat) (term : Term)
    (anchor : SurfaceLayout.Anchor) : IO LogicalText.Unit := do
  unless anchor.last == anchor.first + 1 && anchor.logicalStop ≤ summary.bytes &&
      anchor.sourceStop ≤ sourceBytes do
    throw (IO.userError "logical unit is outside the committed layout or source")
  pure (anchor.logicalUnit term.text)

structure Occurrences (limit : Nat) where
  units : List LogicalText.Unit
  bounded : units.length ≤ limit

/-- Recursion decreases the query quota, never the corpus size. Even a
corrupt occurrence chain cannot make this request traverse indefinitely. -/
def readOccurrences (store : ObjectStore) (summary : SurfaceLayout.Summary)
    (sourceBytes : Nat) (term : Term) :
    (limit : Nat) → SurfaceLayout.AnchorCursor → IO (Occurrences limit)
  | 0, _ => pure ⟨[], by simp⟩
  | _ + 1, [] => pure ⟨[], by simp⟩
  | remaining + 1, (head, offset) :: rest => do
    let link ← IO.ofExcept (SurfaceLayout.Link.decode (← store.get head))
    let (anchor, next) ← IO.ofExcept (link.step head offset rest)
    let unit ← loadUnit summary sourceBytes term anchor
    let tail ← readOccurrences store summary sourceBytes term remaining next
    pure ⟨unit :: tail.units, by simp only [List.length_cons]; exact Nat.succ_le_succ tail.bounded⟩

theorem occurrences_bounded (result : Occurrences limit) : result.units.length ≤ limit := result.bounded

/-- Decode only the query's quota of newest single-unit occurrences. The
metadata links are followed directly; no source/normalized body is read. -/
def materialize (store : ObjectStore) (roots : Roots) : IO ContextIndex.Occurrences := do
  let some layout := roots.layout | throw (IO.userError "logical layout is not complete")
  let summary ← IO.ofExcept (SurfaceLayout.Summary.decode (← store.get layout))
  let document ← readDocumentFrame store roots.owner
  let sourceBytes := (match roots.field with | .work => document.work | .body => document.body).bytes
  let mut result : ContextIndex.Occurrences := {}
  for term in roots.terms do
    let lane := anchorsTable roots.owner roots.field term.ref
    let head ← SurfaceLayout.storedHead store roots.anchorRoot lane 1
    let cursor := head.toList.map (·, 0)
    unless cursor.isEmpty do
      let _ ← store.verifyBytes term.text.toUTF8
      pure ()
    let selected ← readOccurrences store summary sourceBytes term term.limit cursor
    result := result.insert term.text selected.units
  pure result

def hits (snapshot : Snapshot) (owner : ObjectRef) (field : Field)
    (query : List LogicalText.Unit) (weights : List Nat) : IO (List ContextIndex.Hit) := do
  let store := snapshot.db.objects.store
  let terms ← prepare store query
  let value ← Query.runM (m := IO) snapshot.get (roots owner field terms)
  let index ← materialize store value.value
  pure (ContextIndex.select (fun key => index.getD key []) query weights {})

end Eggshell.DB.IndexedContext
