module

public import Eggshell.DB.StructuralHash
public import Eggshell.DB.NativeEquality
public import Eggshell.DB.ForeignStack
public import Eggshell.DB.Dependency

@[expose] public section
namespace Eggshell.DB.StructuralIntern
open Lean Storage GraphCodec

inductive Kind where
  | bytes | value | refs
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

structure Input where
  kind : Kind
  reference : ObjectRef
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def Input.key (input : Input) : String := (toJson (input.kind, input.reference.id)).compress
def mappingTable : String := "structural.canonical.v1"
def shapesTable : String := "structural.shapes.v1"
def bytesTable : String := "structural.bytes.v1"
def progressTable : String := "structural.progress.v1"

structure Entry where
  source : Input
  canonical : ObjectRef
  deriving Repr, DecidableEq, ToJson, FromJson

def Entry.encode (entry : Entry) : Object :=
  .record (toJson ("eggshell.structural.entry.v1", entry)).compress [entry.source.reference, entry.canonical]

def Entry.decode (object : Object) : Except String Entry := do
  let .record metadata dependencies := object | throw "invalid structural intern entry"
  let (format, entry) : String × Entry ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.structural.entry.v1" &&
      dependencies == [entry.source.reference, entry.canonical] do
    throw "structural intern entry dependencies changed"
  pure entry

def lookupWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (input : Input) : IO (Option ObjectRef) := do
  let some ref ← Dependency.readWith store getKey (.row mappingTable input.key) | return none
  let entry ← IO.ofExcept (Entry.decode (← store.get ref))
  unless entry.source == input do throw (IO.userError "structural mapping request changed")
  pure (some entry.canonical)

def lookup (tx : Transaction) (input : Input) : IO (Option ObjectRef) :=
  lookupWith tx.base.db.objects.store tx.get input

/-- Structural mappings are immutable. Semantic Union never modifies them.
A conflicting result fails instead of changing Exact-key interpretation. -/
def publish (tx : Transaction) (input : Input) (canonical : ObjectRef) : IO Transaction := do
  if let some previous ← lookup tx input then
    unless previous == canonical do throw (IO.userError "structural canonical identity changed")
    return tx
  let ref ← tx.base.db.objects.store.put (Entry.encode ⟨input, canonical⟩)
  tx.tableSet mappingTable input.key (some ref)

structure Shape where
  tag : String
  children : List Input
  deriving Repr, DecidableEq, ToJson, FromJson

def Shape.rekey (shape : Shape) (canonical : Input → ObjectRef) : Shape :=
  {shape with children := shape.children.map fun child => ⟨child.kind, canonical child⟩}

def valueShape : ValueFrame → Shape
  | .atom bytes => ⟨"value.atom", [⟨.bytes, bytes⟩]⟩
  | .apply operator args => ⟨operatorTag operator, [⟨.refs, args⟩]⟩

def refsShape : RefFrame → Shape
  | .nil => ⟨"refs.nil", []⟩
  | .cons authority value tail =>
    ⟨(match authority with | .semantic => "refs.semantic" | .exact => "refs.exact"),
      [⟨.value, value⟩, ⟨.refs, tail⟩]⟩

def inspect (kind : Kind) (object : Object) : Except String Shape :=
  match kind with
  | .bytes => .error "byte streams use the incremental structural reader"
  | .value => (ValueFrame.decode object).map valueShape
  | .refs => (RefFrame.decode object).map refsShape

theorem inspect_bounded (kind : Kind) (object : Object) (shape : Shape)
    (found : inspect kind object = .ok shape) : shape.children.length ≤ 2 := by
  cases kind with
  | bytes => cases found
  | value =>
    unfold inspect at found
    cases decoded : ValueFrame.decode object with
    | error => simp [decoded, Except.map] at found
    | ok frame =>
      simp only [decoded, Except.map, Except.ok.injEq] at found
      cases found
      cases frame <;> simp [valueShape]
  | refs =>
    unfold inspect at found
    cases decoded : RefFrame.decode object with
    | error => simp [decoded, Except.map] at found
    | ok frame =>
      simp only [decoded, Except.map, Except.ok.injEq] at found
      cases found
      cases frame <;> simp [refsShape]

inductive Command where
  | visit (input : Input)
  | finish (input : Input)
  deriving Repr, DecidableEq, ToJson, FromJson

def Command.input : Command → Input | .visit input | .finish input => input

structure Cell where
  command : Command
  tail : Option ObjectRef

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.structural.todo.v1", cell.command)).compress
    (cell.command.input.reference :: cell.tail.toList)

def Cell.decode (object : Object) : Except String Cell := do
  let .record metadata dependencies := object | throw "invalid structural continuation"
  let (format, command) : String × Command ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.structural.todo.v1" do throw "unsupported structural continuation"
  let source :: tail := dependencies | throw "missing structural continuation input"
  unless source == command.input.reference && tail.length ≤ 1 do
    throw "structural continuation input changed"
  pure ⟨command, tail.head?⟩

def prepend (store : ObjectStore) (commands : List Command) (tail : Option ObjectRef) : IO (Option ObjectRef) := do
  unless commands.length ≤ 3 do throw (IO.userError "structural continuation fanout exceeds three")
  let mut next := tail
  for command in commands.reverse do next ← some <$> store.put (Cell.encode ⟨command, next⟩)
  pure next

structure Bucket where
  digest : Freshness.Fingerprint
  value : ObjectRef
  tail : Option ObjectRef
  deriving ToJson, FromJson

def Bucket.encode (bucket : Bucket) : Object :=
  .record (toJson ("eggshell.structural.bucket.v1", bucket.digest)).compress (bucket.value :: bucket.tail.toList)

def Bucket.decode (object : Object) : Except String Bucket := do
  let .record metadata dependencies := object | throw "invalid structural byte bucket"
  let (format, digest) : String × Freshness.Fingerprint ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.structural.bucket.v1" do throw "unsupported structural byte bucket"
  match dependencies with
  | [value] => pure ⟨digest, value, none⟩
  | [value, tail] => pure ⟨digest, value, some tail⟩
  | _ => throw "invalid structural byte bucket dependencies"

def bucketKey (digest : Freshness.Fingerprint) : String := (toJson digest).compress

def bucketStable (observed current : Option ObjectRef) : Bool := decide (observed = current)

theorem bucket_stable_exact (observed current : Option ObjectRef) :
    bucketStable observed current = true ↔ observed = current := by simp [bucketStable]

theorem new_bucket_rechecked (observed current : Option ObjectRef) (changed : observed ≠ current) :
    bucketStable observed current = false := by simp [bucketStable, changed]

inductive BytesPhase where
  | hashing (digest : Freshness.Fingerprint) (buffer : ObjectRef) (todo : Option ObjectRef)
  | probing (digest : Freshness.Fingerprint) (observed todo comparison : Option ObjectRef)
  deriving ToJson, FromJson

def BytesPhase.dependencies : BytesPhase → List ObjectRef
  | .hashing _ buffer todo => buffer :: todo.toList
  | .probing _ observed todo comparison => observed.toList ++ todo.toList ++ comparison.toList

theorem bytes_phase_fanout (phase : BytesPhase) : phase.dependencies.length ≤ 3 := by
  cases phase with
  | hashing digest buffer todo => cases todo <;> simp [BytesPhase.dependencies]
  | probing digest observed todo comparison =>
    cases observed <;> cases todo <;> cases comparison <;> simp [BytesPhase.dependencies]

structure BytesJob where
  input : ObjectRef
  phase : BytesPhase
  deriving ToJson, FromJson

def BytesJob.encode (job : BytesJob) : Object :=
  .record (toJson ("eggshell.structural.byte-job.v1", job)).compress (job.input :: job.phase.dependencies)

def BytesJob.decode (object : Object) : Except String BytesJob := do
  let .record metadata dependencies := object | throw "invalid structural byte job"
  let (format, job) : String × BytesJob ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.structural.byte-job.v1" && dependencies == job.input :: job.phase.dependencies do
    throw "structural byte job binding changed"
  pure job

def bytesStart (store : ObjectStore) (input : ObjectRef) : IO BytesJob := do
  pure ⟨input, .hashing Freshness.initial (← store.put (.data ByteArray.empty))
    (← ForeignStack.push store input none)⟩

inductive ByteResult where
  | pending (job : BytesJob)
  | complete (canonical : ObjectRef)

/-- One source frame or one equality-reducer transition. Source chunks and
the carried logical-page buffer are separately bounded. Collision buckets
and arbitrary-depth source trees stay on disk. A completed digest only
nominates candidates; exact byte comparison is required for reuse. -/
def bytesTick (tx : Transaction) (job : BytesJob) : IO (Transaction × ByteResult) := do
  let store := tx.base.db.objects.store
  match job.phase with
  | .hashing digest buffer todo =>
    let .data bytes ← store.get buffer | throw (IO.userError "structural hash buffer is not a data block")
    let state : StructuralHash.State ← if bounded : bytes.size < Freshness.pageBytes then
        pure ⟨digest, bytes, bounded⟩
      else throw (IO.userError "structural hash buffer exceeds its page")
    match ← ForeignStack.pop store todo with
    | none =>
      let digest := StructuralHash.finish state
      unless digest.bytes == job.input.bytes do throw (IO.userError "structural hash byte count changed")
      let bucket ← tx.tableGet bytesTable (bucketKey digest)
      pure (tx, .pending {job with phase := .probing digest bucket bucket none})
    | some cell =>
      match ← store.get cell.node with
      | .record .. => throw (IO.userError "metadata is not a structural byte stream")
      | .branch left right =>
        unless left.height < cell.node.height && right.height < cell.node.height do
          throw (IO.userError "structural byte traversal does not decrease")
        let tail ← ForeignStack.push store right cell.tail
        let tail ← ForeignStack.push store left tail
        pure (tx, .pending {job with phase := .hashing digest buffer tail})
      | .data bytes =>
        unless bytes.size ≤ Freshness.pageBytes do throw (IO.userError "structural source block exceeds the store page")
        let state := StructuralHash.feed state bytes.data.toList
        let buffer ← store.put (.data state.buffer)
        pure (tx, .pending {job with phase := .hashing state.digest buffer cell.tail})
  | .probing digest observed todo comparison =>
    let some candidate := todo | do
      let current ← tx.tableGet bytesTable (bucketKey digest)
      if !bucketStable observed current then
        -- Another completed stream entered this bucket while comparison
        -- was suspended. Recheck the new membership before claiming absence.
        return (tx, .pending {job with phase := .probing digest current current none})
      let entry ← store.put (Bucket.encode ⟨digest, job.input, current⟩)
      let tx ← tx.tableSet bytesTable (bucketKey digest) (some entry)
      pure (tx, .complete job.input)
    let candidate ← IO.ofExcept (Bucket.decode (← store.get candidate))
    unless candidate.digest == digest && candidate.value.bytes == job.input.bytes do
      throw (IO.userError "structural byte bucket key changed")
    if candidate.value.bytes == 0 then
      let .data empty ← store.get candidate.value |
        throw (IO.userError "empty structural candidate is not a byte stream")
      unless empty.isEmpty do throw (IO.userError "empty structural candidate contains bytes")
    let request := Equality.Task.bytes job.input candidate.value 0 0 job.input.bytes
    let cursor ← match comparison with
      | none => NativeEquality.start store tx.base.head.identity request
      | some ref => IO.ofExcept (NativeEquality.Cursor.decode (← store.get ref))
    match ← NativeEquality.advance store store tx.base.head.identity request cursor 1 with
    | .pending cursor =>
      let comparison ← store.put cursor.encode
      pure (tx, .pending {job with phase := .probing digest observed todo (some comparison)})
    | .complete true => pure (tx, .complete candidate.value)
    | .complete false =>
      pure (tx, .pending {job with phase := .probing digest observed candidate.tail none})

structure Job where
  source : String
  request : Input
  todo : Option ObjectRef
  bytes : Option ObjectRef
  deriving ToJson, FromJson

def Job.matches (job : Job) (source : String) (input : Input) : Bool :=
  decide (job.source = source ∧ job.request = input)

def Job.dependencies (job : Job) : List ObjectRef :=
  job.request.reference :: job.todo.toList ++ job.bytes.toList

theorem job_fanout (job : Job) : job.dependencies.length ≤ 3 := by
  cases todo : job.todo <;> cases bytes : job.bytes <;> simp [Job.dependencies, todo, bytes]

def Job.encode (job : Job) : Object :=
  .record (toJson ("eggshell.structural.job.v1", job)).compress job.dependencies

def Job.decode (object : Object) : Except String Job := do
  let .record metadata dependencies := object | throw "invalid structural job"
  let (format, job) : String × Job ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.structural.job.v1" && dependencies == job.dependencies do
    throw "structural job dependencies changed"
  pure job

def start (tx : Transaction) (input : Input) : IO Job := do
  pure ⟨tx.base.head.identity, input, ← prepend tx.base.db.objects.store [.visit input] none, none⟩

def save (tx : Transaction) (job : Job) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put job.encode
  tx.tableSet progressTable job.request.key (some ref)

def finishShape (tx : Transaction) (input : Input) : IO Transaction := do
  let store := tx.base.db.objects.store
  let shape ← IO.ofExcept (inspect input.kind (← store.get input.reference))
  let children ← shape.children.mapM fun child => do
    let some canonical ← lookup tx child | throw (IO.userError "structural child is not yet interned")
    pure (Input.mk child.kind canonical)
  let shape := {shape with children}
  let key := (toJson (input.kind, shape)).compress
  let (tx, canonical) ← match ← tx.tableGet shapesTable key with
    | some ref => do
      let .record metadata [canonical] ← store.get ref | throw (IO.userError "invalid structural shape witness")
      let (format, kind, storedShape) : String × Kind × Shape ← IO.ofExcept (Json.parse metadata >>= fromJson?)
      unless format == "eggshell.structural.shape.v1" && kind == input.kind && storedShape == shape do
        throw (IO.userError "structural shape key changed")
      pure (tx, canonical)
    | none => do
      let ref ← store.put (.record (toJson ("eggshell.structural.shape.v1", input.kind, shape)).compress [input.reference])
      pure (← tx.tableSet shapesTable key (some ref), input.reference)
  publish tx input canonical

inductive Progress (σ : Type) where
  | pending (job : σ)
  | complete (canonical : ObjectRef)

def Progress.answer : Progress σ → Option ObjectRef
  | .pending _ => none
  | .complete canonical => some canonical

theorem pending_is_not_complete (cursor : σ) :
    (Progress.pending cursor).answer = none := rfl

/-- The owner chooses where to checkpoint this cursor. The reducer changes
only structural mappings/buckets, never the keyed progress directory. Thus a
parent that already checkpoints its private transaction need not rewrite that
directory on every comparison or traversal step. -/
def reduce (tx : Transaction) (input : Input) (job : Job) : IO (Transaction × Progress Job) := do
  unless job.matches tx.base.head.identity input do
    throw (IO.userError "structural job source or request changed")
  if let some canonical ← lookup tx input then
    return (tx, .complete canonical)
  let store := tx.base.db.objects.store
  let some pending := job.todo | throw (IO.userError "structural job ended without a canonical result")
  let cell ← IO.ofExcept (Cell.decode (← store.get pending))
  let subject := cell.command.input
  if (← lookup tx subject).isSome then
    return (tx, .pending {job with todo := cell.tail, bytes := none})
  let (tx, next) ← match cell.command with
    | .visit subject =>
      match subject.kind with
      | .bytes => do
        let bytes ← match job.bytes with
          | none => bytesStart store subject.reference
          | some ref => IO.ofExcept (BytesJob.decode (← store.get ref))
        unless bytes.input == subject.reference do throw (IO.userError "structural byte request changed")
        let (tx, result) ← bytesTick tx bytes
        match result with
        | .pending bytes =>
          pure (tx, {job with bytes := some (← store.put bytes.encode)})
        | .complete canonical =>
          pure (← publish tx subject canonical, {job with todo := cell.tail, bytes := none})
      | _ => do
        unless job.bytes.isNone do throw (IO.userError "structural byte job attached to a metadata frame")
        let shape ← IO.ofExcept (inspect subject.kind (← store.get subject.reference))
        for child in shape.children do
          unless child.reference.height < subject.reference.height do
            throw (IO.userError "structural graph traversal does not decrease")
        let todo ← prepend store (shape.children.map Command.visit ++ [.finish subject]) cell.tail
        pure (tx, {job with todo})
    | .finish subject => do
      unless job.bytes.isNone do throw (IO.userError "structural byte job attached to a finishing frame")
      pure (← finishShape tx subject, {job with todo := cell.tail})
  if next.todo.isNone then
    let some canonical ← lookup tx input | throw (IO.userError "structural result was not published")
    pure (tx, .complete canonical)
  else pure (tx, .pending next)

/-- One requested structural DAG, using a keyed cursor for independent
callers. The shared reducer also serves checkpoint-owning parent operations;
neither path is allowed to guess a result from unfinished structural work. -/
def ensure (tx : Transaction) (input : Input) : IO (Transaction × Option ObjectRef) := do
  if let some canonical ← lookup tx input then
    return (← tx.tableSet progressTable input.key none, some canonical)
  let job ← match ← tx.tableGet progressTable input.key with
    | none => start tx input
    | some ref => IO.ofExcept (Job.decode (← tx.base.db.objects.store.get ref))
  let (tx, progress) ← reduce tx input job
  match progress with
  | .complete canonical => pure (← tx.tableSet progressTable input.key none, some canonical)
  | .pending next => pure (← save tx next, none)

/-- A parent owns both its private transaction and this constant-width
cursor. No progress-table edit or cursor-object write occurs here. The
parent serializes and retains the cursor at its durable batch boundary. -/
def ensureOwned (tx : Transaction) (input : Input) :
    Option Job → IO (Transaction × Progress Job)
  | some job => reduce tx input job
  | none => do
    if let some canonical ← lookup tx input then return (tx, .complete canonical)
    reduce tx input (← start tx input)

/-- Resuming a parent-owned checkpoint runs the exact same reducer used by
the keyed API. Its cursor is neither restarted nor written to that API's
progress table as a prerequisite for doing the next unit of work. -/
theorem owned_resume_is_reducer (tx : Transaction) (input : Input) (job : Job) :
    ensureOwned tx input (some job) = reduce tx input job := by
  rfl

end Eggshell.DB.StructuralIntern
