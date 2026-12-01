module

public import Eggshell.DB.NativeStream
public import Eggshell.DB.RootCatalog
public import Eggshell.DB.StructuralIntern

@[expose] public section
namespace Eggshell.DB.NativeChildren
open Lean Storage GraphCodec
open StoredMeaning

/-- Physical child positions are indexed separately from logical equality and
All admission. A missing physical reference is NOT a proof that a Work is not
a subwork: equivalent encodings and Union aliases must also be considered. -/
structure Header where
  owner : ObjectRef
  parent : ObjectRef
  children : ObjectRef
  deriving BEq, DecidableEq, ToJson, FromJson

def Header.encode (header : Header) : Object :=
  .record "eggshell.native.children.v1" [header.owner, header.parent, header.children]

def Header.decode : Object → Except String Header
  | .record "eggshell.native.children.v1" [owner, parent, children] => .ok ⟨owner, parent, children⟩
  | _ => .error "invalid native children header"

theorem header_roundtrip (header : Header) : Header.decode header.encode = .ok header := by
  cases header; rfl

def inspectParent (owner arguments : ObjectRef) : Query.Plan ObjectRef Object (Except String Header) :=
  .read arguments fun stored => .done <| match stored with
    | none => .error "missing All parent cell"
    | some object => match RefFrame.decode object with
      | .error error => .error error
      | .ok (.cons .semantic parent children) =>
        if children.height < arguments.height then .ok ⟨owner, parent, children⟩
        else .error "All reference cell does not decrease in height"
      | .ok _ => .error "All frame has no Semantic parent"

def inspect (owner : ObjectRef) : Query.Plan ObjectRef Object (Except String Header) :=
  .read owner fun stored => match stored with
    | none => .done (.error "missing All frame")
    | some object => match ValueFrame.decode object with
      | .error error => .done (.error error)
      | .ok (.apply .all arguments) => inspectParent owner arguments
      | .ok _ => .done (.error "child index requires an All frame")

def loadHeader (store : ObjectStore) (owner : ObjectRef) : IO Header := do
  IO.ofExcept (← Query.runM (m := IO) (fun ref => some <$> store.get ref) (inspect owner)).value

/-- One witness per supporting root, not merely the first root ever seen.
Removing one supporting relation can therefore retain the other witnesses.
`cell` preserves a position without loading the child or parent's body. -/
structure Witness where
  owner : ObjectRef
  parent : ObjectRef
  cell : ObjectRef
  child : ObjectRef
  deriving BEq, DecidableEq

def Witness.encode (witness : Witness) : Object :=
  .record "eggshell.native.child.v1" [witness.owner, witness.parent, witness.cell, witness.child]

def Witness.decode : Object → Except String Witness
  | .record "eggshell.native.child.v1" [owner, parent, cell, child] => .ok ⟨owner, parent, cell, child⟩
  | _ => .error "invalid native child witness"

theorem witness_roundtrip (witness : Witness) : Witness.decode witness.encode = .ok witness := by
  cases witness; rfl

def Prefix (image : Image) (header : Header) : Prop :=
  ∃ arguments, At image header.owner (ValueFrame.apply .all arguments).encode ∧
    At image arguments (RefFrame.cons .semantic header.parent header.children).encode

theorem inspectParent_reads (database : ObjectRef → Option Object) (owner arguments : ObjectRef) :
    (Query.run database (inspectParent owner arguments)).reads.length = 1 := rfl

theorem inspect_reads (database : ObjectRef → Option Object) (owner : ObjectRef) :
    (Query.run database (inspect owner)).reads.length ≤ 2 := by
  cases stored : database owner with
  | none => simp [inspect, Query.run, stored]
  | some object =>
    cases decoded : ValueFrame.decode object with
    | error => simp [inspect, Query.run, stored, decoded]
    | ok frame =>
      cases frame with
      | atom => simp [inspect, Query.run, stored, decoded]
      | apply operator arguments =>
        cases operator <;> simp [inspect, Query.run, stored, decoded, inspectParent]

theorem inspectParent_sound (image : Image) (owner arguments : ObjectRef) (header : Header)
    (found : (Query.run (fun ref => image ref.id) (inspectParent owner arguments)).value = .ok header) :
    header.owner = owner ∧
      At image arguments (RefFrame.cons .semantic header.parent header.children).encode := by
  cases stored : image arguments.id with
  | none => simp [inspectParent, Query.run, stored] at found
  | some object =>
    cases decoded : RefFrame.decode object with
    | error error => simp [inspectParent, Query.run, stored, decoded] at found
    | ok frame =>
      cases frame with
      | nil => simp [inspectParent, Query.run, stored, decoded] at found
      | cons authority parent children =>
        cases authority with
        | exact => simp [inspectParent, Query.run, stored, decoded] at found
        | semantic =>
          by_cases lower : children.height < arguments.height
          · have equal : (⟨owner, parent, children⟩ : Header) = header := by
              simpa [inspectParent, Query.run, stored, decoded, lower] using found
            subst header
            refine ⟨rfl, ?_⟩
            change image arguments.id = _
            rw [reference_frame_decode_sound object _ decoded]
            exact stored
          · simp [inspectParent, Query.run, stored, decoded, lower] at found

/-- The actual two-read decoder establishes the prefix used by the logical
witness proof; payload interpretation and digest injectivity are unnecessary. -/
theorem inspect_sound (image : Image) (owner : ObjectRef) (header : Header)
    (found : (Query.run (fun ref => image ref.id) (inspect owner)).value = .ok header) :
    header.owner = owner ∧ Prefix image header := by
  cases stored : image owner.id with
  | none => simp [inspect, Query.run, stored] at found
  | some object =>
    cases decoded : ValueFrame.decode object with
    | error error => simp [inspect, Query.run, stored, decoded] at found
    | ok frame =>
      cases frame with
      | atom => simp [inspect, Query.run, stored, decoded] at found
      | apply operator arguments =>
        cases operator <;> try simp [inspect, Query.run, stored, decoded] at found
        have accepted : (Query.run (fun ref => image ref.id) (inspectParent owner arguments)).value = .ok header := by
          simpa [inspect, Query.run, stored, decoded] using found
        obtain ⟨same, parentAt⟩ := inspectParent_sound image owner arguments header accepted
        refine ⟨same, arguments, ?_, parentAt⟩
        change image header.owner.id = _
        rw [same, value_frame_decode_sound object _ decoded]
        exact stored

theorem prefix_meaning (image : Image) (header : Header) (valid : Prefix image header)
    (native : ValueAt image header.owner value) :
    ∃ parent children, ValueAt image header.parent parent ∧
      RefsAt image header.children children ∧ value = .apply .all (.semantic parent children) := by
  obtain ⟨arguments, ownerFrame, parentFrame⟩ := valid
  cases native with
  | atom other _ => cases value_frame_unique ownerFrame other
  | apply other refs =>
    have same := ValueFrame.apply.inj (value_frame_unique ownerFrame other)
    rcases same with ⟨rfl, rfl⟩
    obtain ⟨parent, children, parentAt, childrenAt, shape⟩ :=
      NativeStream.cons_meaning image arguments .semantic header.parent header.children parentFrame refs
    exact ⟨parent, children, parentAt, childrenAt, congrArg (Value.apply .all) shape⟩

/-- A position is reached only by following stored reference cells. This is
the representation invariant carried by the paged continuation, not a claim
that an arbitrary stored ObjectRef is a child of an arbitrary root. -/
inductive Suffix (image : Image) : ObjectRef → ObjectRef → Prop where
  | here : Suffix image ref ref
  | step (stored : At image head (RefFrame.cons authority value tail).encode)
      (rest : Suffix image tail target) : Suffix image head target

theorem Suffix.trans (left : Suffix image a b) (right : Suffix image b c) : Suffix image a c := by
  induction left with
  | here => exact right
  | step stored _ ih => exact .step stored (ih right)

def StoredEdge (image : Image) (parent child : ObjectRef) : Prop :=
  ∃ object, At image parent object ∧ child ∈ Segment.dependencies object

/-- A cursor cell is already reachable from its immutable source chain.
Keeping the source root therefore keeps the cursor, without a duplicate pin. -/
theorem suffix_reachable (image : Image) (path : Suffix image head tail) :
    Reclamation.Reachable (StoredEdge image) head tail := by
  induction path with
  | here => exact .root
  | @step head authority value tail target stored _ ih =>
    apply Reclamation.Reachable.trans (Reclamation.Reachable.step .root ?_) ih
    exact ⟨_, stored, by cases authority <;> simp [Segment.dependencies, RefFrame.encode]⟩

theorem owner_retains_cursor (image : Image) (header : Header)
    (valid : Prefix image header) (position : Suffix image header.children cursor) :
    Reclamation.Reachable (StoredEdge image) header.owner cursor := by
  obtain ⟨arguments, owner, parent⟩ := valid
  have toArgs : Reclamation.Reachable (StoredEdge image) header.owner arguments :=
    .step .root ⟨_, owner, by simp [Segment.dependencies, ValueFrame.encode]⟩
  have toChildren : Reclamation.Reachable (StoredEdge image) header.owner header.children :=
    .step toArgs ⟨_, parent, by simp [Segment.dependencies, RefFrame.encode]⟩
  exact toChildren.trans (suffix_reachable image position)

theorem suffix_meaning (image : Image) (suffix : Suffix image head tail)
    (native : RefsAt image head refs) :
    ∃ rest, RefsAt image tail rest ∧ ∀ item ∈ rest.toList, item ∈ refs.toList := by
  induction suffix generalizing refs with
  | here => exact ⟨refs, native, fun _ present => present⟩
  | @step head authority value tail target stored rest ih =>
    obtain ⟨body, values, _bodyAt, valuesAt, shape⟩ :=
      NativeStream.cons_meaning image head authority value tail stored native
    obtain ⟨result, resultAt, subset⟩ := ih valuesAt
    refine ⟨result, resultAt, fun item present => ?_⟩
    have member := subset item present
    cases authority <;> simp [shape, Refs.toList, member]

/-- If the root is an accepted All edge, a witness reached by this cursor is
one of that edge's actual children. This premise is essential: reference IDs
alone never establish logical All validity or Union equivalence. -/
theorem witness_meaning (image : Image) (header : Header) (edge : AllEdge)
    (valid : Prefix image header) (native : ValueAt image header.owner edge.relation)
    (suffix : Suffix image header.children cell)
    (position : At image cell (RefFrame.cons .semantic child tail).encode) :
    ∃ value, ValueAt image child value ∧ value ∈ edge.children := by
  obtain ⟨parent, refs, _parentAt, refsAt, shape⟩ := prefix_meaning image header valid native
  obtain ⟨rest, restAt, subset⟩ := suffix_meaning image suffix refsAt
  obtain ⟨value, remaining, valueAt, _remainingAt, cellShape⟩ :=
    NativeStream.cons_meaning image cell .semantic child tail position restAt
  have member : (.semantic, value) ∈ refs.toList :=
    subset _ (by simp [cellShape, Refs.toList])
  have relation := shape.symm.trans edge.relation_eq
  have same : refs = Refs.ofList (edge.children.map Ref.semantic) := by
    have both : parent = edge.parent ∧ refs = Refs.ofList (edge.children.map Ref.semantic) := by
      simpa only [Value.applyList, Refs.ofList, Value.apply.injEq,
        Refs.semantic.injEq, true_and] using relation
    exact both.2
  refine ⟨value, valueAt, ?_⟩
  simpa [same, Refs.toList_ofList, Ref.semantic] using member

def posting (child : ObjectRef) : String :=
  (toJson ("native-child-postings.v1", child.id)).compress

def readyKey (owner : ObjectRef) : String :=
  RootCatalog.childrenReadyKey owner

def literalPosting (canonical : ObjectRef) : String :=
  (toJson ("native-child-literal-postings.v1", canonical.id)).compress

def plan (child : ObjectRef) : Query.Plan String ObjectRef (Option TableRoot) :=
  tablePlan (posting child)

theorem lookup_dependency (database : String → Option ObjectRef) (child : ObjectRef) :
    (Query.run database (plan child)).reads =
      [⟨tableKey (posting child), database (tableKey (posting child))⟩] := rfl

theorem new_child_invalidates (before after : String → Option ObjectRef) (child root : ObjectRef)
    (absent : before (tableKey (posting child)) = none)
    (added : after (tableKey (posting child)) = some root) :
    ¬ Query.Valid after (Query.run before (plan child)).reads := by
  intro valid
  have same := valid ⟨tableKey (posting child), none⟩ (by simp [lookup_dependency, absent])
  rw [added] at same
  contradiction

structure Lookup where
  child : ObjectRef
  cursor : Cursor
  reads : List (Query.Read String ObjectRef)

/-- This returns candidates, not a completion judgment. Every witness must
be admitted against the same snapshot's catalog, accepted All relations and
established equality. Negative reads participate in request invalidation. -/
def lookupWith (getKey : String → IO (Option ObjectRef)) (child : ObjectRef) : IO Lookup := do
  let result ← Query.runM (m := IO) getKey (plan child)
  pure ⟨child, Cursor.begin result.value, result.reads⟩

def page (store : ObjectStore) (lookup : Lookup) (budget : Nat := 32) :
    IO (List Witness × Lookup) := do
  let result ← DB.rows store lookup.cursor budget
  let witnesses ← result.values.toList.mapM fun reference => do
    let witness ← IO.ofExcept (Witness.decode (← store.get reference))
    unless witness.child == lookup.child do throw (IO.userError "child index key differs from witness")
    let .cons .semantic child _ _ ← NativeStream.load store witness.cell |
      throw (IO.userError "child witness is not a Semantic position")
    unless child == witness.child do throw (IO.userError "child witness position changed")
    pure witness
  pure (witnesses, {lookup with cursor := result.next})

/-- One cursor and one private radix root regardless of the number of
children. The source chain and original snapshot remain pinned by the durable
checkpoint. Publication occurs only after the entire chain has been indexed. -/
structure Job where
  tx : Transaction
  header : Header
  next : ObjectRef
  count : Nat := 0
  ready : Bool := false
  intern : Option StructuralIntern.Job := none

def Job.witness (job : Job) (child : ObjectRef) : Witness :=
  ⟨job.header.owner, job.header.parent, job.next, child⟩

def Job.move (job : Job) (tx : Transaction) (next : ObjectRef) : Job :=
  {job with tx, next, count := job.count + 1, intern := none}

def Job.suspend (job : Job) (tx : Transaction) (cursor : StructuralIntern.Job) : Job :=
  {job with tx, intern := some cursor}

theorem suspend_keeps_position (job : Job) (tx : Transaction) (cursor : StructuralIntern.Job) :
    (job.suspend tx cursor).next = job.next ∧ (job.suspend tx cursor).count = job.count := ⟨rfl, rfl⟩

theorem suspend_stores_cursor (job : Job) (tx : Transaction) (cursor : StructuralIntern.Job) :
    (job.suspend tx cursor).intern = some cursor := rfl

theorem move_releases_child_cursor (job : Job) (tx : Transaction) (next : ObjectRef) :
    (job.move tx next).intern = none := rfl

theorem move_count (job : Job) (tx : Transaction) (next : ObjectRef) :
    (job.move tx next).count = job.count + 1 := rfl

/-- The executable continuation consumes exactly the current reference cell.
This connects a stored NativeStream chain with each persisted witness. No
assumption that distinct ObjectRefs have distinct logical Values is used. -/
theorem move_suffix (job : Job) (tx : Transaction) (next child : ObjectRef)
    (meaning : ObjectRef → List ObjectRef)
    (cell : meaning job.next = child :: meaning next) :
    (job.witness child).child :: meaning (job.move tx next).next = meaning job.next := by
  simpa [Job.witness, Job.move] using cell.symm

theorem move_preserves_position (image : Image) (job : Job) (tx : Transaction)
    (child next : ObjectRef) (reached : Suffix image job.header.children job.next)
    (cell : At image job.next (RefFrame.cons .semantic child next).encode) :
    Suffix image (job.move tx next).header.children (job.move tx next).next :=
  reached.trans (.step cell .here)

theorem job_witness_meaning (image : Image) (job : Job) (edge : AllEdge)
    (child next : ObjectRef) (valid : Prefix image job.header)
    (native : ValueAt image job.header.owner edge.relation)
    (reached : Suffix image job.header.children job.next)
    (cell : At image job.next (RefFrame.cons .semantic child next).encode) :
    ∃ value, ValueAt image (job.witness child).child value ∧ value ∈ edge.children :=
  witness_meaning image job.header edge valid native reached cell

def tick (job : Job) : IO (Except String Job) := do
  if job.ready then return .ok job
  let store := job.tx.base.db.objects.store
  match ← NativeStream.load store job.next with
  | .nil =>
    unless job.intern.isNone do return .error "All ended with unfinished child interning"
    unless job.count > 0 do return .error "All frame has no children"
    let header ← store.put job.header.encode
    let tx ← job.tx.set (readyKey job.header.owner) (some header)
    pure (.ok {job with tx, ready := true})
  | .cons authority child tail _ =>
    unless authority == .semantic do return .error "All child position is not Semantic"
    -- Shared references prove identity. Unequal references do NOT prove
    -- logical inequality; logical All admission is deliberately separate.
    if child == job.header.parent then return .error "All contains its own parent"
    -- Finish one structural reducer step before advancing the child cursor.
    -- Its progress belongs to this same private transaction and checkpoint.
    let (tx, progress) ← StructuralIntern.ensureOwned job.tx ⟨.value, child⟩ job.intern
    let canonical ← match progress with
      | .pending cursor => return .ok (job.suspend tx cursor)
      | .complete canonical => pure canonical
    let job := {job with tx}
    let witness := job.witness child
    let tx ← if let some previous ← job.tx.tableGet (posting child) job.header.owner.id then do
        let previous ← IO.ofExcept (Witness.decode (← store.get previous))
        unless previous.owner == witness.owner && previous.parent == witness.parent &&
            previous.child == witness.child do throw (IO.userError "child support binding differs")
        pure job.tx
      else do
        job.tx.tableSet (posting child) job.header.owner.id (some (← store.put witness.encode))
    -- More than one physical child may share a literal key in one parent.
    -- Keep independent physical encodings; their meanings are verified by the interner.
    let tx ← tx.tableSet (literalPosting canonical)
      (toJson (job.header.owner.id, child.id)).compress (some (← store.put witness.encode))
    pure (.ok (job.move tx tail))

def advance : Nat → Job → IO (Except String Job)
  | 0, job => pure (.ok job)
  | budget + 1, job => do
    if job.ready then return .ok job
    match ← tick job with
    | .error error => pure (.error error)
    | .ok next => advance budget next

theorem advance_zero (job : Job) : advance 0 job = pure (.ok job) := rfl

def Job.withSession (job : Job) (session : Packed.Session) : Job :=
  {job with tx := {job.tx with base := {job.tx.base with db := {job.tx.base.db with session}}}}

/-- A batch has one durable manifest publication; its stage capability never escapes.
This budget limits work per checkpoint, not accepted source/client capacity. -/
def advanceDurable (job : Job) (budget : Nat := 32) : IO (Except String Job) := do
  if budget == 0 || job.ready then return .ok job
  let session := job.tx.base.db.session
  let next : Except String Job ← session.stage fun staged => do
    let live := job.withSession staged
    match ← advance budget {live with tx := live.tx.buffer} with
    | .error error => pure (.error error)
    | .ok next => pure (.ok {next with tx := ← next.tx.freeze})
  pure (next.map (·.withSession session))

structure Frame where
  base : Head
  initial : Option ObjectRef
  root : Option ObjectRef
  header : Header
  next : ObjectRef
  count : Nat
  ready : Bool
  intern : Option StructuralIntern.Job
  deriving ToJson, FromJson

def Frame.dependencies (frame : Frame) : List ObjectRef :=
  [frame.header.owner] ++ frame.initial.toList ++ frame.root.toList ++
    frame.intern.toList.map (·.encode.reference)

/-- `base` is a CAS identity, never dereferenced from this checkpoint. A
resume reacquires the current head and requires exact equality first; a stale
base is rejected. `next` is retained through `header.owner`, as proved by
`owner_retains_cursor`; the remaining pin owns a partially interned child. -/
theorem frame_fanout (frame : Frame) : frame.dependencies.length ≤ 4 := by
  simp only [Frame.dependencies, List.length_append, List.length_cons, List.length_nil]
  cases frame.initial <;> cases frame.root <;> cases frame.intern <;> simp <;> omega

def capture (initial : Option ObjectRef) (job : Job) : Except String Frame := do
  let root ← job.tx.root.saved?
  pure ⟨job.tx.base.head, initial, root, job.header, job.next, job.count, job.ready, job.intern⟩

def restore (snapshot : Snapshot) (frame : Frame) : Job :=
  ⟨⟨snapshot, .saved frame.root⟩, frame.header, frame.next, frame.count, frame.ready, frame.intern⟩

theorem restore_capture (initial : Option ObjectRef) (job : Job) (frame : Frame)
    (accepted : capture initial job = .ok frame) : restore job.tx.base frame = job := by
  rcases job with ⟨⟨snapshot, root⟩, header, next, count, ready, intern⟩
  cases root <;> simp only [capture, LogicalRoot.Root.saved?] at accepted
  · cases accepted; rfl
  · contradiction

theorem capture_withSession (initial : Option ObjectRef) (job : Job) (session : Packed.Session) :
    capture initial (job.withSession session) = capture initial job := rfl

theorem capture_owns_intern (initial : Option ObjectRef) (job : Job) (cursor : StructuralIntern.Job)
    (active : job.intern = some cursor) (frame : Frame) (accepted : capture initial job = .ok frame) :
    cursor.encode.reference ∈ frame.dependencies := by
  unfold capture at accepted
  cases root : job.tx.root with
  | saved ref =>
      simp only [root, LogicalRoot.Root.saved?] at accepted
      cases accepted
      simp [Frame.dependencies, active]
  | buffered _ _ => simp only [root, LogicalRoot.Root.saved?] at accepted; contradiction

theorem restore_intern_exact (snapshot : Snapshot) (frame : Frame) :
    (restore snapshot frame).intern = frame.intern := rfl

def progressKey (identity : String) (owner : ObjectRef) : String :=
  Blake3.hex (Blake3.digest "eggshell.native.children.progress.v1".toUTF8
    [identity.toUTF8, (toJson owner).compress.toUTF8])

def checkpoint (initial : Option ObjectRef) (job : Job) : IO Unit := do
  let frame ← IO.ofExcept (capture initial job)
  let db := job.tx.base.db
  for cursor in job.intern do
    let _ ← db.objects.store.put cursor.encode
    pure ()
  let ref ← db.objects.store.put
    (.record (toJson ("eggshell.native.children.progress.v2", frame)).compress frame.dependencies)
  db.checkpoint (progressKey job.tx.base.head.identity job.header.owner) ref

def inspectProgress (store : ObjectStore) (ref : ObjectRef) : IO Frame := do
  let .record metadata dependencies ← store.get ref | throw (IO.userError "invalid child index checkpoint")
  let (format, frame) : String × Frame ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native.children.progress.v2" && dependencies == frame.dependencies &&
      (!frame.ready || frame.intern.isNone) do
    throw (IO.userError "invalid child index checkpoint binding")
  for cursor in frame.intern do
    unless decide ((← store.get cursor.encode.reference) = cursor.encode) do
      throw (IO.userError "child interning checkpoint differs from retained cursor")
  pure frame

/-- Called by the save worker. Each bounded batch has a durable private
checkpoint; readers see neither partial postings nor a partial parent root.
An intervening commit rebases by rebuilding from retained immutable metadata,
never overwrites another writer. Ordinary replay only checks the ready marker. -/
def prepare (tx : Transaction) (owner : ObjectRef)
    (observe : Job → IO Unit := fun _ => pure ()) : IO Transaction := do
  let db := tx.base.db
  let store := db.objects.store
  let key := progressKey tx.base.head.identity owner
  if let some saved ← tx.get (readyKey owner) then
    let header ← IO.ofExcept (Header.decode (← store.get saved))
    unless header == (← loadHeader store owner) do throw (IO.userError "child index owner differs")
    return tx
  let header ← loadHeader store owner
  let mut job : Job := {tx, header, next := header.children}
  if let some ref ← db.progress key then
    let frame ← inspectProgress store ref
    unless frame.header == header do throw (IO.userError "child index source differs")
    if publishable frame.base tx.base.head && frame.initial == (← tx.savedRoot) then
      job := restore tx.base frame
      if job.ready then
        unless (← job.tx.get (readyKey owner)) == some header.encode.reference do
          throw (IO.userError "completed child checkpoint has no matching ready marker")
  checkpoint (← tx.savedRoot) job
  observe job
  while !job.ready do
    match ← advanceDurable job with
    | .error error =>
      -- A syntactically impossible All cannot be repaired by retrying. Drop
      -- its private progress root; the capture/source lifecycle stays with
      -- the caller. IO exceptions instead retain the last durable page.
      db.retireProgress key
      throw (IO.userError error)
    | .ok next => job := next
    checkpoint (← tx.savedRoot) job
    observe job
  pure job.tx

/-- Only a published index may release its restart root. A failed parent or
document commit leaves that root available to the next worker invocation. -/
def retire (db : Database) (owner : ObjectRef) : IO Unit := do
  let snapshot ← db.snapshot
  unless (← snapshot.get (readyKey owner)).isSome && (← RootCatalog.member snapshot owner) do
    throw (IO.userError "cannot retire an unpublished child index")
  db.retireProgress (progressKey snapshot.head.identity owner)

end Eggshell.DB.NativeChildren
