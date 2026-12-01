module

public import Eggshell.DB.NativeAll
public import Eggshell.Extract
public import Eggshell.Quotient
public import Eggshell.WorkQuotient
public import Eggshell.DB.StructuralLookup

@[expose] public section
namespace Eggshell.DB.NativeSubwork
open Storage

/-- Enumerate exactly one run's equivalence class, including values absent
from the representative map. This adapter uses the current request's resident
quotient; it does not scan the persistent corpus to enumerate aliases. -/
def aliases (quotient : Quotient) (work : Value) : List Value :=
  (work :: quotient.canonical work :: quotient.representatives.keys).filter
    (quotient.toEquality.same work)

theorem aliases_exact (quotient : Quotient) (work value : Value) :
    value ∈ aliases quotient work ↔ quotient.toEquality.same work value = true := by
  constructor
  · intro member
    exact (List.mem_filter.mp member).2
  · intro same
    apply List.mem_filter.mpr
    refine ⟨?_, same⟩
    by_cases present : value ∈ quotient.representatives
    · simp [Std.HashMap.mem_keys.mpr present]
    · have fallback : quotient.canonical value = value :=
        Std.HashMap.getD_eq_fallback present
      have equal := (Quotient.same_iff_canonical_eq quotient).mp same
      rw [fallback] at equal
      simp [equal]

/-- Atom aliases depend only on the
explicit run-local Work Unions; application Work and mixed-kind Unions keep
the full quotient path. The caller supplies a quotient built with exactly
these edges and no persistent Unions, as in indexed native discovery. -/
def workAliasesWith (quotient : Quotient)
    (prepared : Option (QuotientBuilder.AtomQuotient.Index edges)) (work : Value) : List Value :=
  match work, prepared with
    | .atom bytes, some index => index.aliases bytes
    | _, _ => aliases quotient work

def workAliases (quotient : Quotient) (edges : List UnionEdge) : Value → List Value :=
  workAliasesWith quotient (QuotientBuilder.AtomQuotient.prepare edges)

theorem workAliases_exact (roots : List Value) (edges : List UnionEdge) (quotient : Quotient)
    (built : QuotientBuilder.build? roots [] edges = some quotient) (work value : Value) :
    value ∈ workAliases quotient edges work ↔ quotient.toEquality.same work value = true := by
  cases work with
  | atom bytes =>
    cases prepared : QuotientBuilder.AtomQuotient.prepare edges with
    | none => simpa only [workAliases, prepared, workAliasesWith] using aliases_exact quotient (.atom bytes) value
    | some index =>
      simpa only [workAliases, prepared, workAliasesWith] using index.aliases_exact roots quotient built bytes value
  | apply operator arguments => exact aliases_exact quotient (.apply operator arguments) value

theorem workAliases_from_view (graph : WorkGraph) (roots : List Value) (edges : List UnionEdge)
    (view : RunView) (made : RunView.make? graph roots [] edges = some view) (work value : Value) :
    value ∈ workAliases view.quotient view.localUnions work ↔
      view.quotient.toEquality.same work value = true := by
  cases built : QuotientBuilder.build? roots [] edges with
  | none => simp [RunView.make?, built] at made
  | some quotient =>
    simp [RunView.make?, built] at made
    subst view
    exact workAliases_exact roots edges quotient built work value

theorem workAliases_from_work_view (graph : WorkGraph) (roots : List Value) (edges : List UnionEdge)
    (view : RunView) (made : WorkQuotient.make? graph roots [] edges = some view) (work value : Value) :
    value ∈ workAliases view.quotient edges work ↔ view.quotient.toEquality.same work value = true := by
  cases work with
  | apply operator arguments => exact aliases_exact view.quotient (.apply operator arguments) value
  | atom bytes =>
    cases prepared : QuotientBuilder.AtomQuotient.prepare edges with
    | none => simpa only [workAliases, prepared, workAliasesWith] using aliases_exact view.quotient (.atom bytes) value
    | some index =>
      simp only [workAliases, prepared, workAliasesWith, QuotientBuilder.AtomQuotient.Index.aliases, index.exact]
      exact (WorkQuotient.make_aliases graph roots edges index.atoms view made bytes value).symm

/-- Index membership, including a negative result, agrees with the actual
full-corpus quotient. This does not assume equality of completed answers. -/
theorem workAliases_subwork_exact (roots : List Value) (edges : List UnionEdge)
    (quotient : Quotient) (built : QuotientBuilder.build? roots [] edges = some quotient)
    (graph : WorkGraph) (work : Value) (literal : Value → Bool)
    (indexed : ∀ value, literal value = graph.subworks.contains value) :
    (workAliases quotient edges work).any literal = graph.isSubwork quotient.toEquality work := by
  apply Bool.eq_iff_iff.mpr
  simp only [List.any_eq_true, WorkGraph.isSubwork]
  constructor
  · rintro ⟨value, member, found⟩
    refine ⟨value, ?_, (workAliases_exact roots edges quotient built work value).mp member⟩
    rw [indexed] at found
    exact List.contains_iff_mem.mp found
  · rintro ⟨value, member, same⟩
    exact ⟨value, (workAliases_exact roots edges quotient built work value).mpr same,
      by rw [indexed]; exact List.contains_iff_mem.mpr member⟩

/-- An exhaustive literal membership lookup over these aliases is exactly
the full Matcher's subwork predicate, including a negative answer. The IO
adapter must establish literal membership from a complete catalog index. -/
theorem aliases_subwork_exact (quotient : Quotient) (graph : WorkGraph) (work : Value)
    (literal : Value → Bool)
    (indexed : ∀ value, literal value = graph.subworks.contains value) :
    (aliases quotient work).any literal = graph.isSubwork quotient.toEquality work := by
  apply Bool.eq_iff_iff.mpr
  simp only [List.any_eq_true, WorkGraph.isSubwork]
  constructor
  · rintro ⟨value, member, found⟩
    refine ⟨value, ?_, (aliases_exact quotient work value).mp member⟩
    rw [indexed] at found
    exact List.contains_iff_mem.mp found
  · rintro ⟨value, member, same⟩
    exact ⟨value, (aliases_exact quotient work value).mpr same,
      by rw [indexed]; exact List.contains_iff_mem.mpr member⟩

/-- The request-local cache uses this representative, and is discarded
when saturation supplies a new quotient. Both positive and negative entries
therefore share the complete corpus predicate within one pass. -/
theorem subwork_canonical (quotient : Quotient) (graph : WorkGraph) (left right : Value)
    (same : quotient.canonical left = quotient.canonical right) :
    graph.isSubwork quotient.toEquality left = graph.isSubwork quotient.toEquality right := by
  simp only [WorkGraph.isSubwork, Quotient.toEquality, same]

/-- A missing lookup is a valid negative only after every published All
has its structural child index. A changed/unindexed catalog remains unknown.
The complete source inventory is checked again before handoff publication. -/
def literalWith (head : Head) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (value : Value) : IO Bool := do
  unless ← RootCatalog.childrenCompleteWith getKey do
    throw (IO.userError "indexed search unresolved: incomplete literal child index")
  let some canonical ← StructuralLookup.valueWith store getKey value | return false
  let mut cursor := DB.Cursor.begin (← tableRootWith getKey (NativeChildren.literalPosting canonical))
  let mut unknown := false
  while !cursor.todo.isEmpty do
    let page ← DB.rows store cursor 1 32
    for ref in page.values do
      let witness ← IO.ofExcept (NativeChildren.Witness.decode (← store.get ref))
      unless (← StructuralIntern.lookupWith store getKey ⟨.value, witness.child⟩) == some canonical do
        throw (IO.userError "literal child posting belongs to another value")
      let .cons .semantic child _ _ ← NativeStream.load store witness.cell |
        throw (IO.userError "literal child witness is not a Semantic position")
      unless child == witness.child do throw (IO.userError "literal child position changed")
      if ← RootCatalog.memberWith store getKey witness.owner then
        match (← NativeAll.assessWith store getKey head.identity witness.owner).accepted with
        | some true => return true
        | some false => pure ()
        | none => unknown := true
    cursor := page.next
  if unknown then throw (IO.userError "indexed search unresolved: parent validity")
  pure false

def scopedAliasesWith (head : Head) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (values : List Value) : IO Bool := do
  for value in values do
    if ← literalWith head store getKey value then return true
  pure false

def scopedWith (head : Head) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (quotient : Quotient) (work : Value) : IO Bool :=
  scopedAliasesWith head store getKey (aliases quotient work)

structure Cursor where
  head : Head
  lookup : NativeChildren.Lookup

structure Page where
  supports : List NativeChildren.Witness
  unresolved : Bool
  next : Cursor
  reads : List (Query.Read Dependency.Key ObjectRef)

/-- This is one physical alias lane. The caller must establish that this
alias belongs to the demanded Work's scoped equivalence class. Exhausting one
lane is not a negative answer about other encodings or Union aliases. -/
def startWith (head : Head) (getKey : String → IO (Option ObjectRef))
    (alias : ObjectRef) : IO Cursor := do
  pure ⟨head, ← NativeChildren.lookupWith getKey alias⟩

/-- Both catalog membership and All validity are observed in this immutable
snapshot. A missing decision stays unresolved; rejected Alls cannot authorize
completion. Only this page's dependencies are returned, not an ever-growing
resident log. The initial posting dependency remains in `lookup.reads`. -/
def pageWith (head : Head) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (cursor : Cursor) (budget : Nat := 32) : IO Page := do
  unless decide (head = cursor.head) do throw (IO.userError "subwork cursor snapshot changed")
  let reads ← IO.mkRef ([] : List (Query.Read Dependency.Key ObjectRef))
  let tracked := fun key => do
    let value ← Dependency.readWith store getKey key
    reads.modify (⟨key, value⟩ :: ·)
    pure value
  let (witnesses, lookup) ← NativeChildren.page store cursor.lookup budget
  let mut supports := []
  let mut unresolved := false
  for witness in witnesses do
    if ← RootCatalog.memberUsing store tracked witness.owner then
      let assessment ← NativeAll.assessWith store (fun key => tracked (.scalar key)) head.identity witness.owner
      match assessment.accepted with
      | none => unresolved := true
      | some false => pure ()
      | some true => supports := witness :: supports
  pure ⟨supports.reverse, unresolved, ⟨head, lookup⟩, (← reads.get).reverse⟩

/-- The page trace includes the posting root, even when the page/whole lane
is empty. New matching roots invalidate reuse; unrelated catalog rows do not.
Consumers combine traces only within the same source snapshot. -/
def Page.dependencies (page : Page) : List (Query.Read Dependency.Key ObjectRef) :=
  page.next.lookup.reads.map Dependency.lift ++ page.reads

/-- The bridge to the existing Matcher's subwork predicate. `same` can be
scoped Union/congruence equality; it must be established by that authority,
never inferred from a coincident physical reference key. -/
theorem child_is_subwork (graph : WorkGraph) (equality : Eggshell.Equality)
    (edge : AllEdge) (member : edge ∈ graph.all) (child work : Value)
    (belongs : child ∈ edge.children) (same : equality.same work child = true) :
    graph.isSubwork equality work = true := by
  apply List.any_eq_true.mpr
  refine ⟨child, ?_, same⟩
  simp only [WorkGraph.subworks, List.mem_eraseDups, List.mem_flatMap]
  exact ⟨edge, member, belongs⟩

/-- Compose the stored-position certificate with the production subwork
predicate. The caller supplies scoped equality for this alias; the child's
membership is derived from the native frames rather than assumed separately. -/
theorem witness_is_subwork (image : StoredMeaning.Image)
    (graph : WorkGraph) (equality : Eggshell.Equality)
    (header : NativeChildren.Header) (edge : AllEdge) (work : Value)
    (member : edge ∈ graph.all) (validPrefix : NativeChildren.Prefix image header)
    (native : StoredMeaning.ValueAt image header.owner edge.relation)
    (reached : NativeChildren.Suffix image header.children cell)
    (position : StoredMeaning.At image cell (GraphCodec.RefFrame.cons .semantic child tail).encode)
    (same : ∀ value, StoredMeaning.ValueAt image child value → equality.same work value = true) :
    graph.isSubwork equality work = true := by
  obtain ⟨value, nativeChild, belongs⟩ :=
    NativeChildren.witness_meaning image header edge validPrefix native reached position
  exact child_is_subwork graph equality edge member value work belongs (same value nativeChild)

/-- A directly queried native Work reference uses immutable-image uniqueness,
without assuming that different stored references mean different Values. -/
theorem literal_witness_is_subwork (image : StoredMeaning.Image)
    (graph : WorkGraph) (equality : Eggshell.Equality)
    (header : NativeChildren.Header) (edge : AllEdge) (work : Value)
    (member : edge ∈ graph.all) (validPrefix : NativeChildren.Prefix image header)
    (native : StoredMeaning.ValueAt image header.owner edge.relation)
    (reached : NativeChildren.Suffix image header.children cell)
    (position : StoredMeaning.At image cell (GraphCodec.RefFrame.cons .semantic child tail).encode)
    (queried : StoredMeaning.ValueAt image child work) :
    graph.isSubwork equality work = true := by
  apply witness_is_subwork image graph equality header edge work member validPrefix native reached position
  intro value nativeChild
  rw [← queried.unique nativeChild]
  exact equality.reflexive work

end Eggshell.DB.NativeSubwork
