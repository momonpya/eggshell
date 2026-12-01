module

public import Eggshell.DB.NativeSizeIndex
public import Eggshell.DB.NativeStream
public import Eggshell.ValueHash

@[expose] public section
namespace Eggshell.DB.NativeDisplay
open Lean Storage GraphCodec StoredMeaning

/-- These are the existing display-hash equations, not a new graph identity.
The same operations are used by the resumable physical traversal below. -/
def bytesStep (state : UInt64) (bytes : ByteArray) : UInt64 :=
  bytes.data.foldl (fun state byte => mixHash state (ValueHash.byteHash byte)) state

def atomEnd (state : UInt64) : UInt64 :=
  ValueHash.arrayHash [ValueHash.tag "atom", mixHash 23 state]

def argumentStep (state : UInt64) (authority : Authority) (child : UInt64) : UInt64 :=
  mixHash state (ValueHash.arrayHash
    [ValueHash.tag (match authority with | .semantic => "semantic" | .exact => "exact"), child])

def argumentsEnd (operator : Operator) (state : UInt64) : UInt64 :=
  ValueHash.arrayHash [ValueHash.tag "apply", ValueHash.tag (Operator.name operator),
    mixHash 23 state]

theorem bytes_partition (first second : ByteArray) (state : UInt64) :
    bytesStep state (first ++ second) = bytesStep (bytesStep state first) second := by
  simp [bytesStep, ByteArray.data_append]

theorem atom_exact (bytes : ByteArray) :
    atomEnd (bytesStep 7 bytes) = ValueHash.value (.atom bytes) := rfl

theorem atom_partition (first second : ByteArray) :
    atomEnd (bytesStep (bytesStep 7 first) second) = ValueHash.value (.atom (first ++ second)) := by
  rw [← bytes_partition, atom_exact]

theorem argument_exact (authority : Authority) (child : Value) (rest : Refs) (state : UInt64) :
    ValueHash.references
      (match authority with | .semantic => .semantic child rest | .exact => .exact child rest) state =
    ValueHash.references rest (argumentStep state authority (ValueHash.value child)) := by
  cases authority <;> rfl

theorem arguments_exact (operator : Operator) (refs : Refs) :
    argumentsEnd operator (ValueHash.references refs 7) = ValueHash.value (.apply operator refs) := rfl

/-- A byte cursor records the exact consumed prefix, not merely a byte count.
The proof's bytes are a specification; the runtime keeps offset and UInt64. -/
def BodyCursor (whole : ByteArray) (offset : Nat) (state : UInt64) : Prop :=
  ∃ past suffix, whole = past ++ suffix ∧ offset = past.size ∧ state = bytesStep 7 past

theorem body_start (whole : ByteArray) : BodyCursor whole 0 7 := by
  exact ⟨ByteArray.empty, whole, by simp, rfl, rfl⟩

theorem body_advance (past chunk suffix : ByteArray) :
    BodyCursor (past ++ (chunk ++ suffix)) (past.size + chunk.size)
      (bytesStep (bytesStep 7 past) chunk) := by
  refine ⟨past ++ chunk, suffix, by simp [ByteArray.append_assoc], by simp, ?_⟩
  exact (bytes_partition past chunk 7).symm

theorem body_finish (whole : ByteArray) (offset : Nat) (state : UInt64)
    (valid : BodyCursor whole offset state) (finished : offset = whole.size) :
    atomEnd state = ValueHash.value (.atom whole) := by
  obtain ⟨past, suffix, bytes, count, state⟩ := valid
  have empty : suffix.size = 0 := by
    rw [bytes, ByteArray.size_append] at finished
    omega
  have gone := ByteArray.size_eq_zero_iff.mp empty
  subst suffix
  simp only [ByteArray.append_empty] at bytes
  subst whole
  rw [state, atom_exact]

theorem body_start_stored (image : Image) (owner payload : ObjectRef) (native : Value)
    (frame : At image owner (ValueFrame.atom payload).encode)
    (stored : ValueAt image owner native) :
    ∃ bytes, native = .atom bytes ∧ Bytes image payload bytes ∧ BodyCursor bytes 0 7 := by
  cases stored with
  | atom other body =>
    have same := ValueFrame.atom.inj (value_frame_unique frame other)
    subst same
    exact ⟨_, rfl, body, body_start _⟩
  | apply other _ => cases value_frame_unique frame other

theorem body_finish_stored (image : Image) (owner payload : ObjectRef)
    (bytes : ByteArray) (offset : Nat) (state : UInt64)
    (sized : NativeSize.SizedImage image) (frame : At image owner (ValueFrame.atom payload).encode)
    (body : Bytes image payload bytes) (cursor : BodyCursor bytes offset state)
    (finished : offset = payload.bytes) :
    ∀ native, ValueAt image owner native → atomEnd state = ValueHash.value native := by
  have complete : offset = bytes.size := finished.trans (NativeSize.bytes_size sized body)
  intro native stored
  have same := (ValueAt.atom frame body).unique stored
  rw [← same]
  exact body_finish bytes offset state cursor complete

/-- A parent cursor keeps the exact remaining reference chain and its
accumulator equation. Thus a completed child can be reused without its body. -/
def ArgumentsCursor (image : Image) (owner : ObjectRef) (operator : Operator)
    (cursor : ObjectRef) (state : UInt64) : Prop :=
  ∃ whole rest, ValueAt image owner (.apply operator whole) ∧ RefsAt image cursor rest ∧
    argumentsEnd operator (ValueHash.references rest state) = ValueHash.value (.apply operator whole)

theorem arguments_start (image : Image) (owner cursor : ObjectRef) (operator : Operator)
    (whole : Refs) (value : ValueAt image owner (.apply operator whole))
    (arguments : RefsAt image cursor whole) : ArgumentsCursor image owner operator cursor 7 :=
  ⟨whole, whole, value, arguments, arguments_exact operator whole⟩

theorem arguments_start_stored (image : Image) (owner cursor : ObjectRef)
    (operator : Operator) (native : Value)
    (frame : At image owner (ValueFrame.apply operator cursor).encode)
    (stored : ValueAt image owner native) : ArgumentsCursor image owner operator cursor 7 := by
  cases stored with
  | atom other _ => cases value_frame_unique frame other
  | apply other arguments =>
    obtain ⟨rfl, rfl⟩ := ValueFrame.apply.inj (value_frame_unique frame other)
    exact arguments_start image owner cursor operator _ (.apply frame arguments) arguments

theorem arguments_advance (image : Image) (owner cursor child tail : ObjectRef)
    (operator : Operator) (authority : Authority) (state hash : UInt64)
    (valid : ArgumentsCursor image owner operator cursor state)
    (cell : At image cursor (RefFrame.cons authority child tail).encode)
    (cached : ∀ body, ValueAt image child body → hash = ValueHash.value body) :
    ArgumentsCursor image owner operator tail (argumentStep state authority hash) := by
  obtain ⟨whole, rest, value, arguments, equation⟩ := valid
  obtain ⟨body, suffix, stored, remaining, same⟩ :=
    NativeStream.cons_meaning image cursor authority child tail cell arguments
  refine ⟨whole, suffix, value, remaining, ?_⟩
  rw [same] at equation
  cases authority <;>
    simpa only [ValueHash.references, argumentStep, cached body stored] using equation

theorem arguments_finish (image : Image) (owner cursor : ObjectRef) (operator : Operator)
    (state : UInt64) (valid : ArgumentsCursor image owner operator cursor state)
    (empty : At image cursor RefFrame.nil.encode) :
    ∀ whole, ValueAt image owner whole → argumentsEnd operator state = ValueHash.value whole := by
  obtain ⟨whole, rest, value, arguments, equation⟩ := valid
  have gone : rest = .nil := arguments.unique (.nil empty)
  subst rest
  intro native same
  rw [← value.unique same]
  exact equation

def field : String := "native-display.v1"
def progress : String := "native-display.progress.v1"

/-- The existing display algorithm includes Lean's JSON/runtime hash. A
future toolchain must not silently interpret cached scalars under a different
implementation; explicit reindexing is a separate format-upgrade operation. -/
def algorithm : String := "value-json-array.v1/lean-" ++ Lean.versionString

structure Receipt where
  source : String
  owner : ObjectRef
  hash : UInt64
  algorithm : String
  deriving ToJson, FromJson

def Receipt.accepts (receipt : Receipt) (source : String) (owner : ObjectRef) : Bool :=
  decide (receipt.source = source ∧ receipt.owner = owner ∧ receipt.algorithm = NativeDisplay.algorithm)

theorem receipt_binding (receipt : Receipt) (source : String) (owner : ObjectRef)
    (accepted : receipt.accepts source owner = true) :
    receipt.source = source ∧ receipt.owner = owner ∧ receipt.algorithm = NativeDisplay.algorithm := by
  simpa [Receipt.accepts] using accepted

def lookupWith (source : String) (annotation : ObjectRef → String → IO (Option String))
    (owner : ObjectRef) : IO (Option UInt64) := do
  let some encoded ← annotation owner field | return none
  let receipt : Receipt ← IO.ofExcept (Json.parse encoded >>= fromJson?)
  unless receipt.accepts source owner do throw (IO.userError "native display receipt binding changed")
  pure (some receipt.hash)

def lookup (tx : Transaction) (owner : ObjectRef) : IO (Option UInt64) :=
  lookupWith tx.base.head.identity tx.base.db.session.annotation owner

def requireWith (source : String) (annotation : ObjectRef → String → IO (Option String))
    (owner : ObjectRef) : IO UInt64 := do
  let some hash ← lookupWith source annotation owner |
    throw (IO.userError "indexed search unresolved: native display metadata is incomplete")
  pure hash

def mark (tx : Transaction) (owner : ObjectRef) (hash : UInt64) : IO Unit :=
  tx.base.db.session.annotate owner field
    (toJson (Receipt.mk tx.base.head.identity owner hash algorithm)).compress

instance : ToJson Operator where
  toJson operator := .str (Operator.name operator)

instance : FromJson Operator where
  fromJson? value := value.getStr? >>= Operator.ofName

/-- The cursor contains references and scalar state, never a saved Value or
an in-memory list of children. Its stack is persisted as immutable cells. -/
inductive Task where
  | value (owner : ObjectRef)
  | body (owner payload : ObjectRef) (offset : Nat) (state : UInt64)
  | arguments (owner : ObjectRef) (operator : Operator) (cursor : ObjectRef) (state : UInt64)
  deriving ToJson, FromJson

def Task.dependencies : Task → List ObjectRef
  | .value owner => [owner]
  | .body owner payload _ _ => [owner, payload]
  | .arguments owner _ cursor _ => [owner, cursor]

structure Cell where
  task : Task
  tail : Option ObjectRef

def Cell.dependencies (cell : Cell) : List ObjectRef := cell.task.dependencies ++ cell.tail.toList

theorem cell_bounded (cell : Cell) : cell.dependencies.length ≤ 3 := by
  rcases cell with ⟨task, tail⟩
  cases task <;> cases tail <;> simp [Cell.dependencies, Task.dependencies]

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.native-display.cell.v1", cell.task, cell.tail)).compress cell.dependencies

def Cell.decode (object : Object) : Except String Cell := do
  let .record metadata dependencies := object | throw "invalid native display cursor"
  let (format, task, tail) : String × Task × Option ObjectRef ← Json.parse metadata >>= fromJson?
  let cell : Cell := ⟨task, tail⟩
  unless format == "eggshell.native-display.cell.v1" && dependencies == cell.dependencies do
    throw "native display cursor dependencies changed"
  pure cell

def push (store : ObjectStore) (task : Task) (tail : Option ObjectRef) : IO (Option ObjectRef) :=
  some <$> store.put (Cell.encode ⟨task, tail⟩)

/-- At most one 4096-byte range or one reference frame is consumed per tick.
Completed children are reused through source-owned immutable annotations. -/
def tick (tx : Transaction) (todo : Option ObjectRef)
    (observe : Task → IO Unit := fun _ => pure ()) : IO (Option ObjectRef) := do
  let some top := todo | return none
  let store := tx.base.db.objects.store
  let cell ← IO.ofExcept (Cell.decode (← store.get top))
  observe cell.task
  match cell.task with
  | .value owner =>
    if (← lookup tx owner).isSome then return cell.tail
    match ← IO.ofExcept (ValueFrame.decode (← store.get owner)) with
    | .atom payload =>
      unless payload.height < owner.height do throw (IO.userError "native display Atom does not decrease")
      push store (.body owner payload 0 7) cell.tail
    | .apply operator arguments =>
      unless arguments.height < owner.height do throw (IO.userError "native display arguments do not decrease")
      push store (.arguments owner operator arguments 7) cell.tail
  | .body owner payload offset state =>
    unless offset ≤ payload.bytes do throw (IO.userError "native display byte cursor exceeds its source")
    if offset == payload.bytes then
      mark tx owner (atomEnd state)
      return cell.tail
    let count := min 4096 (payload.bytes - offset)
    let bytes ← DB.readRange store payload offset count
    unless bytes.size == count do throw (IO.userError "native display byte range is incomplete")
    push store (.body owner payload (offset + count) (bytesStep state bytes)) cell.tail
  | .arguments owner operator cursor state =>
    match ← IO.ofExcept (RefFrame.decode (← store.get cursor)) with
    | .nil =>
      mark tx owner (argumentsEnd operator state)
      pure cell.tail
    | .cons authority child tail =>
      unless child.height < cursor.height && tail.height < cursor.height do
        throw (IO.userError "native display reference cell does not decrease")
      match ← lookup tx child with
      | none => push store (.value child) (some top)
      | some hash => push store (.arguments owner operator tail (argumentStep state authority hash)) cell.tail

structure Job where
  source : String
  owner : ObjectRef
  todo : Option ObjectRef
  algorithm : String
  deriving ToJson, FromJson

def Job.accepts (job : Job) (source : String) (owner : ObjectRef) : Bool :=
  decide (job.source = source ∧ job.owner = owner ∧ job.algorithm = NativeDisplay.algorithm)

theorem job_binding (job : Job) (source : String) (owner : ObjectRef)
    (accepted : job.accepts source owner = true) :
    job.source = source ∧ job.owner = owner ∧ job.algorithm = NativeDisplay.algorithm := by
  simpa [Job.accepts] using accepted

def save (tx : Transaction) (job : Job) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put
    (.record (toJson ("eggshell.native-display.job.v1", job)).compress (job.owner :: job.todo.toList))
  tx.tableSet progress job.owner.id (some ref)

def load (tx : Transaction) (owner : ObjectRef) : IO Job := do
  let store := tx.base.db.objects.store
  let some ref ← tx.tableGet progress owner.id |
    return ⟨tx.base.head.identity, owner, ← push store (.value owner) none, algorithm⟩
  let .record metadata dependencies ← store.get ref | throw (IO.userError "invalid native display job")
  let (format, job) : String × Job ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native-display.job.v1" && job.accepts tx.base.head.identity owner &&
      dependencies == job.owner :: job.todo.toList do
    throw (IO.userError "native display job binding changed")
  pure job

/-- Save-time traversal uses the existing transaction checkpoint. A resumed
operation retains only one disk-stack head and does not rehash known children.
The final scalar is collected with its source, with no global memo table. -/
def ensure (tx : Transaction) (owner : ObjectRef)
    (checkpoint : Transaction → IO Unit := fun _ => pure ())
    (observe : Task → IO Unit := fun _ => pure ()) : IO Transaction := do
  if (← lookup tx owner).isSome then return ← tx.tableSet progress owner.id none
  let job ← load tx owner
  let mut current := tx
  let mut pending := job.todo
  repeat
    let session := current.base.db.session
    let (next, rest) ← session.stage fun staged => do
      let stagedTx := {current with base := {current.base with db := {current.base.db with session := staged}}}
      let rest ← NativeSizeIndex.runStepsM (tick stagedTx · observe) pending 32
      let next ← if rest.isNone then stagedTx.buffer.tableSet progress owner.id none
        else save stagedTx.buffer {job with todo := rest}
      pure (← next.freeze, rest)
    current := {next with base := {next.base with db := {next.base.db with session}}}
    pending := rest
    checkpoint current
    if pending.isNone then
      let _ ← requireWith current.base.head.identity current.base.db.session.annotation owner
      return current

end Eggshell.DB.NativeDisplay
