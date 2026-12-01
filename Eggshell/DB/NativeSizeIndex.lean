module

public import Eggshell.DB.NativeSize
public import Eggshell.DB.Tables

@[expose] public section
namespace Eggshell.DB.NativeSizeIndex
open Lean Storage NativeSize UnionFind

/-- A completed measurement counts every structural occurrence, including
Exact provenance. Unknown children are never assigned cost zero. -/
def collect : List (Node × Option Nat) → Option (List Nat)
  | [] => some []
  | (_, none) :: _ => none
  | (_, some size) :: rest => (collect rest).map (size :: ·)

def resolve (frame : Frame) (samples : List (Node × Option Nat)) : Except String (Option Nat) :=
  if samples.map Prod.fst = frame.children then
    .ok ((collect samples).map frame.cost)
  else .error "native size measurements belong to different children"

def SamplesSound (image : StoredMeaning.Image) (samples : List (Node × Option Nat)) : Prop :=
  ∀ node size, (node, some size) ∈ samples → Meaning image node size

theorem collect_sound (sound : SamplesSound image samples)
    (found : collect samples = some sizes) : Meanings image (samples.map Prod.fst) sizes := by
  induction samples generalizing sizes with
  | nil => cases found; exact .nil
  | cons sample tail ih =>
    rcases sample with ⟨node, value⟩
    cases value with
    | none => cases found
    | some size =>
      cases rest : collect tail with
      | none => simp [collect, rest] at found
      | some values =>
        have same : size :: values = sizes := by simpa [collect, rest] using found
        subst sizes
        exact .cons (sound node size (by simp))
          (ih (fun n s member => sound n s (by simp [member])) rest)

theorem resolve_sound (valid : frame.Valid image node)
    (sound : SamplesSound image samples)
    (resolved : resolve frame samples = .ok (some size)) : Meaning image node size := by
  unfold resolve at resolved
  split at resolved
  · rename_i aligned
    cases found : collect samples with
    | none => simp [found] at resolved
    | some sizes =>
      have result : frame.cost sizes = size := by simpa [found] using resolved
      have children := collect_sound sound found
      rw [aligned] at children
      obtain ⟨expected, values, meaning, known, exact⟩ := valid
      have same := known.unique children
      subst values
      rwa [exact, result] at meaning
  · contradiction

/-- End-to-end arithmetic contract for the native codec, including the
payload-length and immutable-object premises made explicit by StoredMeaning. -/
theorem value_cost_exact (valid : SizedImage image)
    (stored : StoredMeaning.At image ref object)
    (meaning : StoredMeaning.ValueAt image ref value)
    (decoded : NativeSize.decode .value object = .ok frame)
    (sound : SamplesSound image samples)
    (resolved : resolve frame samples = .ok (some size)) : size = value.structuralSize := by
  have frameValid := NativeSize.decode_valid valid stored (Meaning.value meaning) decoded
  exact (resolve_sound frameValid sound resolved).unique (.value meaning)

theorem collect_pending (member : (node, none) ∈ samples) : collect samples = none := by
  induction samples with
  | nil => simp at member
  | cons sample tail ih =>
    rcases sample with ⟨head, value⟩
    cases value with
    | none => rfl
    | some size =>
      have rest : (node, none) ∈ tail := by simpa using member
      simp [collect, ih rest]

theorem resolve_pending (aligned : samples.map Prod.fst = frame.children)
    (member : (node, none) ∈ samples) : resolve frame samples = .ok none := by
  simp [resolve, aligned, collect_pending member]

def missing (samples : List (Node × Option Nat)) : List Node :=
  samples.filterMap fun (node, size) => if size.isNone then some node else none

theorem missing_bounded (frame : Frame) (aligned : samples.map Prod.fst = frame.children) :
    (missing samples).length ≤ 2 := by
  have length : samples.length = frame.children.length := by
    simpa using congrArg List.length aligned
  have bounded := frame.bounded
  unfold missing
  exact Nat.le_trans (List.length_filterMap_le _ _) (by omega)

theorem missing_member (member : node ∈ missing samples) : (node, none) ∈ samples := by
  obtain ⟨⟨candidate, size⟩, present, selected⟩ := List.mem_filterMap.mp member
  cases size with
  | none => have same : candidate = node := Option.some.inj selected; subst candidate; exact present
  | some _ => simp at selected

theorem missing_complete (member : (node, none) ∈ samples) : node ∈ missing samples := by
  exact List.mem_filterMap.mpr ⟨(node, none), member, rfl⟩

theorem collect_incomplete (incomplete : collect samples = none) :
    ∃ node, (node, none) ∈ samples := by
  induction samples with
  | nil => cases incomplete
  | cons sample tail ih =>
    rcases sample with ⟨node, size⟩
    cases size with
    | none => exact ⟨node, by simp⟩
    | some size =>
      cases rest : collect tail with
      | none =>
        obtain ⟨missing, member⟩ := ih rest
        exact ⟨missing, by simp [member]⟩
      | some values => simp [collect, rest] at incomplete

theorem unresolved_has_work (unresolved : resolve frame samples = .ok none) :
    missing samples ≠ [] := by
  unfold resolve at unresolved
  split at unresolved
  · cases result : collect samples with
    | none =>
      obtain ⟨node, member⟩ := collect_incomplete result
      exact List.ne_nil_of_mem (missing_complete member)
    | some sizes => simp [result] at unresolved
  · contradiction

/-- Cache validity is scoped to an immutable object image, not digest
injectivity. The actual reducer above supplies every newly inserted value. -/
def Sound (image : StoredMeaning.Image) (cache : Node → Option Nat) : Prop :=
  ∀ node size, cache node = some size → Meaning image node size

def remember (cache : Node → Option Nat) (node : Node) (size : Nat) : Node → Option Nat :=
  fun queried => if queried = node then some size else cache queried

theorem remember_sound (known : Sound image cache) (valid : frame.Valid image node)
    (sound : SamplesSound image samples)
    (resolved : resolve frame samples = .ok (some size)) :
    Sound image (remember cache node size) := by
  intro queried value found
  unfold remember at found
  split at found
  · rename_i same
    subst queried
    cases found
    exact resolve_sound valid sound resolved
  · exact known queried value found

def measurements : String := "native-structural-size.v1"
def progress : String := "native-structural-size.progress.v1"

structure Receipt where
  source : String
  node : Node
  size : Nat
  deriving ToJson, FromJson

def Receipt.encode (receipt : Receipt) : Object :=
  .record (toJson ("eggshell.native-size.complete.v2", receipt)).compress []

theorem receipt_does_not_retain_source (receipt : Receipt) :
    Segment.dependencies receipt.encode = [] := rfl

def Receipt.metadata (receipt : Receipt) : String :=
  (toJson ("eggshell.native-size.complete.v2", receipt)).compress

def Receipt.accepts (receipt : Receipt) (source : String) (node : Node) : Bool :=
  decide (receipt.source = source ∧ receipt.node = node)

theorem receipt_binding (receipt : Receipt) (source : String) (node : Node)
    (accepted : receipt.accepts source node = true) : receipt.source = source ∧ receipt.node = node := by
  simpa [Receipt.accepts] using accepted

/-- Read-only lookup of a completed size; no source Value or payload is
opened. Full reference metadata and DB identity are checked on a cache hit. -/
def lookupWith (source : String) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (node : Node) : IO (Option Nat) := do
  let some ref ← TableRoot.get store (← tableRootWith getKey measurements) (bits (NativeSize.key node).toUTF8) |
    return none
  let .record metadata dependencies ← store.get ref |
    throw (IO.userError "invalid native size receipt")
  let (format, receipt) : String × Receipt ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native-size.complete.v2" && receipt.accepts source node &&
      dependencies.isEmpty do
    throw (IO.userError "native size receipt binding changed")
  pure (some receipt.size)

def lookup (tx : Transaction) (node : Node) : IO (Option Nat) :=
  lookupWith tx.base.head.identity tx.base.db.objects.store tx.get node

def requireWith (source : String) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (node : Node) : IO Nat := do
  let some size ← lookupWith source store getKey node |
    throw (IO.userError "indexed search unresolved: structural measurement is not published")
  pure size

/-- Intermediate measurements share the source object's physical lifetime.
They neither publish a searchable root nor add a global root that pins bodies. -/
def cachedWith (source : String) (annotation : ObjectRef → String → IO (Option String))
    (node : Node) : IO (Option Nat) := do
  let some metadata ← annotation node.reference "native-size.v2" | return none
  let (format, receipt) : String × Receipt ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native-size.complete.v2" &&
      receipt.accepts source node do
    throw (IO.userError "native size annotation binding changed")
  pure (some receipt.size)

def cached (tx : Transaction) (node : Node) : IO (Option Nat) :=
  cachedWith tx.base.head.identity tx.base.db.session.annotation node

/-- The caller already admitted a published owner and resolved its child.
This reads a scalar for that immutable child, not a publication receipt. It
must not be used to acknowledge a root whose other indexes are unfinished. -/
def requireCachedWith (source : String) (annotation : ObjectRef → String → IO (Option String))
    (node : Node) : IO Nat := do
  let some size ← cachedWith source annotation node |
    throw (IO.userError "indexed search unresolved: structural annotation is missing")
  pure size

def mark (tx : Transaction) (node : Node) (size : Nat) : IO Transaction := do
  tx.base.db.session.annotate node.reference "native-size.v2"
    (Receipt.metadata ⟨tx.base.head.identity, node, size⟩)
  pure tx

/-- Only requested roots have a logical publication receipt. The receipt
contains scalar metadata and cannot extend the source graph's lifetime. -/
def publishMeasurement (tx : Transaction) (root : Node) : IO Transaction := do
  let some size ← cached tx root |
    throw (IO.userError "native size traversal ended without a measurement")
  let ref ← tx.base.db.objects.store.put (Receipt.encode ⟨tx.base.head.identity, root, size⟩)
  let tx ← tx.tableSet measurements (NativeSize.key root) (some ref)
  tx.tableSet progress (NativeSize.key root) none

/-- Both the source node and the stack tail belong to this database. They
remain GC roots while the private transaction checkpoint is retained. -/
structure Cell where
  node : Node
  tail : Option ObjectRef

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.native-size.cell.v1", cell.node)).compress
    (cell.node.reference :: cell.tail.toList)

def Cell.decode (object : Object) : Except String Cell := do
  let .record metadata dependencies := object | throw "invalid native size stack"
  let (format, node) : String × Node ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.native-size.cell.v1" && node.reference.valid do
    throw "invalid native size command"
  match dependencies with
  | [source] =>
    unless source == node.reference do throw "native size stack node changed"
    pure ⟨node, none⟩
  | [source, tail] =>
    unless source == node.reference do throw "native size stack node changed"
    pure ⟨node, some tail⟩
  | _ => throw "invalid native size stack dependencies"

def prepend (store : ObjectStore) (nodes : List Node) (tail : Option ObjectRef) :
    IO (Option ObjectRef) := do
  unless nodes.length ≤ 2 do throw (IO.userError "invalid native size expansion")
  let mut next := tail
  for node in nodes.reverse do
    next := some (← store.put (Cell.encode ⟨node, next⟩))
  pure next

structure Job where
  source : String
  root : Node
  todo : Option ObjectRef
  deriving ToJson, FromJson

def Job.dependencies (job : Job) : List ObjectRef := job.root.reference :: job.todo.toList

theorem job_fanout (job : Job) : job.dependencies.length ≤ 2 := by
  cases job.todo <;> simp [Job.dependencies]

def save (tx : Transaction) (job : Job) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put
    (.record (toJson ("eggshell.native-size.job.v1", job)).compress job.dependencies)
  tx.tableSet progress (NativeSize.key job.root) (some ref)

def load (tx : Transaction) (root : Node) : IO Job := do
  let store := tx.base.db.objects.store
  let some ref ← tx.tableGet progress (NativeSize.key root) |
    return ⟨tx.base.head.identity, root, ← prepend store [root] none⟩
  let .record metadata dependencies ← store.get ref | throw (IO.userError "invalid native size job")
  let (format, job) : String × Job ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native-size.job.v1" && job.source == tx.base.head.identity &&
      job.root == root && dependencies == job.dependencies do
    throw (IO.userError "native size job binding changed")
  pure job

/-- At most one source frame and two child measurements per step. The
memo and stack cells are persistent; only the current stack root is resident.
Its checkpoint is published at the page boundary, not rewritten per node. -/
def tick (tx : Transaction) (todo : Option ObjectRef)
    (observe : Node → IO Unit := fun _ => pure ()) : IO (Transaction × Option ObjectRef) := do
  let some top := todo | return (tx, none)
  let store := tx.base.db.objects.store
  let cell ← IO.ofExcept (Cell.decode (← store.get top))
  if (← cached tx cell.node).isSome then
    return (tx, cell.tail)
  observe cell.node
  let frame ← IO.ofExcept (NativeSize.decode cell.node.kind (← store.get cell.node.reference))
  let samples ← frame.children.mapM fun child => do
    unless child.reference.height < cell.node.reference.height do
      throw (IO.userError "native size dependency does not decrease")
    pure (child, ← cached tx child)
  match ← IO.ofExcept (resolve frame samples) with
  | some size =>
    let tx ← mark tx cell.node size
    pure (tx, cell.tail)
  | none =>
    let waiting := missing samples
    unless !waiting.isEmpty do throw (IO.userError "native size unresolved without a missing child")
    let todo ← prepend store waiting (some top)
    pure (tx, todo)

/-- The same transition kernel is used regardless of checkpoint grouping.
This loop retains one transaction and one stack reference, not all states. -/
def runStepsM [Monad m] (step : σ → m σ) (state : σ) : Nat → m σ
  | 0 => pure state
  | count + 1 => do runStepsM step (← step state) count

theorem runStepsM_partition [Monad m] [LawfulMonad m] (step : σ → m σ)
    (state : σ) (first second : Nat) :
    runStepsM step state (first + second) =
      (runStepsM step state first >>= fun middle => runStepsM step middle second) := by
  induction first generalizing state with
  | zero => simp [runStepsM]
  | succ first ih => simp [Nat.succ_add, runStepsM, ih, bind_assoc]

/-- Save-time work, outside the search hook. A checkpoint owns the exact
private root containing both completed measurements and the disk stack.
The caller publishes it atomically with the document's other indexes. -/
def ensure (tx : Transaction) (root : Node)
    (checkpoint : Transaction → IO Unit := fun _ => pure ())
    (observe : Node → IO Unit := fun _ => pure ()) : IO Transaction := do
  if (← lookup tx root).isSome then
    return ← tx.tableSet progress (NativeSize.key root) none
  let job ← load tx root
  let mut current := tx
  let mut pending := job.todo
  repeat
    let session := current.base.db.session
    let (next, rest) ← session.stage fun staged => do
      let stagedTx := {current with base := {current.base with db := {current.base.db with session := staged}}}
      let (next, rest) ← runStepsM (fun state : Transaction × Option ObjectRef =>
        tick state.1 state.2 observe) (stagedTx.buffer, pending) 32
      let next ← if rest.isNone then publishMeasurement next root
        else save next {job with todo := rest}
      pure (← next.freeze, rest)
    current := {next with base := {next.base with db := {next.base.db with session}}}
    pending := rest
    checkpoint current
    if pending.isNone then return current

end Eggshell.DB.NativeSizeIndex
