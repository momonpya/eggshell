module

public import Eggshell.Storage.Chunks
public import Eggshell.FileSystem
public import Eggshell.Blake3
public import Lean.Data.Json

@[expose] public section

namespace Eggshell.Storage
open Lean System

structure ObjectRef where
  id : String
  bytes : Nat
  height : Nat
  deriving Repr, BEq, DecidableEq, Hashable, ToJson, FromJson

def ObjectRef.valid (ref : ObjectRef) : Bool :=
  ref.id.length == 64 && ref.id.toList.all (fun c =>
    ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

inductive Object where
  | data (bytes : ByteArray)
  | branch (left right : ObjectRef)
  | record (metadata : String) (dependencies : List ObjectRef)
  deriving DecidableEq

def maximumHeight : List ObjectRef → Nat
  | [] => 0
  | ref :: rest => max ref.height (maximumHeight rest)

theorem member_height_le (refs : List ObjectRef) (ref : ObjectRef) (present : ref ∈ refs) :
    ref.height ≤ maximumHeight refs := by
  induction refs with
  | nil => simp at present
  | cons head rest induction =>
    simp only [List.mem_cons] at present
    rcases present with same | member
    · subst ref; exact Nat.le_max_left _ _
    · exact Nat.le_trans (induction member) (Nat.le_max_right _ _)

def Object.encode : Object → ByteArray
  | .data bytes => (ByteArray.empty.push 0) ++ bytes
  | .branch left right => (ByteArray.empty.push 1) ++ (toJson (left, right)).compress.toUTF8
  | .record metadata dependencies => (ByteArray.empty.push 2) ++ (toJson (metadata, dependencies)).compress.toUTF8

def Object.reference (object : Object) : ObjectRef :=
  let id := Blake3.hex (Blake3.digest "eggshell.storage.object.v1".toUTF8 [object.encode])
  match object with
  | .data bytes => ⟨id, bytes.size, 0⟩
  | .branch left right => ⟨id, left.bytes + right.bytes, max left.height right.height + 1⟩
  | .record _ dependencies => ⟨id, 0, maximumHeight dependencies + 1⟩

theorem branch_height_decreases (left right : ObjectRef) :
    left.height < (Object.branch left right).reference.height ∧
    right.height < (Object.branch left right).reference.height := by
  simp only [Object.reference]
  omega

theorem record_height_decreases (metadata : String) (dependencies : List ObjectRef) (ref : ObjectRef)
    (present : ref ∈ dependencies) : ref.height < (Object.record metadata dependencies).reference.height := by
  exact Nat.lt_of_le_of_lt (member_height_le dependencies ref present) (Nat.lt_succ_self _)

def Object.decode (encoded : ByteArray) : Except String Object := do
  if encoded.size == 0 then throw "empty storage object"
  let payload := encoded.extract 1 encoded.size
  match encoded[0]! with
  | 0 => pure (.data payload)
  | 1 =>
      let some text := String.fromUTF8? payload | throw "invalid branch encoding"
      let (left, right) : ObjectRef × ObjectRef ← Json.parse text >>= fromJson?
      unless left.valid && right.valid && left.bytes > 0 && right.bytes > 0 do
        throw "invalid branch references"
      pure (.branch left right)
  | 2 =>
      let some text := String.fromUTF8? payload | throw "invalid record encoding"
      let (metadata, dependencies) : String × List ObjectRef ← Json.parse text >>= fromJson?
      unless metadata.utf8ByteSize ≤ 8192 && dependencies.length ≤ 4 && dependencies.all ObjectRef.valid do
        throw "invalid record page"
      pure (.record metadata dependencies)
  | _ => throw "unknown storage object format"

structure Objects where
  directory : FilePath
  blockBytes : Nat := 1048576
  deriving Repr

def Objects.validate (store : Objects) : IO Unit := do
  unless store.directory.isAbsolute do throw (IO.userError "object store path must be absolute")
  unless store.blockBytes > 0 && store.blockBytes ≤ 8388608 do
    throw (IO.userError "block budget must be between 1 and 8388608 bytes")
  FileSystem.rejectSymlinkAncestors store.directory
  FileSystem.durableDirectory store.directory
  FileSystem.privateDirectory store.directory

def Objects.path (store : Objects) (ref : ObjectRef) : IO FilePath := do
  unless ref.valid do throw (IO.userError "invalid object identifier")
  pure (store.directory / "objects" / (ref.id.take 2).toString / (ref.id.drop 2).toString)

def Objects.get (store : Objects) (ref : ObjectRef) : IO Object := do
  unless store.blockBytes > 0 && store.blockBytes ≤ 8388608 do
    throw (IO.userError "invalid object read budget")
  let encoded ← FileSystem.boundedBytes (← store.path ref) (max (store.blockBytes + 1) 65536)
  let object ← IO.ofExcept (Object.decode encoded)
  unless object.reference == ref do throw (IO.userError "object content or reference metadata changed")
  match object with
  | .data data =>
      unless data.size ≤ store.blockBytes do throw (IO.userError "data block exceeds budget")
  | .branch .. =>
      unless encoded.size ≤ 65536 do throw (IO.userError "branch page exceeds budget")
  | .record .. =>
      unless encoded.size ≤ 65536 do throw (IO.userError "record page exceeds budget")
  pure object

/-- Existing digest candidates are compared byte-for-byte; a collision is an error. -/
def Objects.put (store : Objects) (object : Object) : IO ObjectRef := do
  store.validate
  let encoded := object.encode
  match object with
  | .data data =>
      unless data.size ≤ store.blockBytes do throw (IO.userError "data block exceeds budget")
  | .branch left right =>
      unless left.valid && right.valid && left.bytes > 0 && right.bytes > 0 && encoded.size ≤ 65536 do
        throw (IO.userError "invalid branch page")
      let _ ← store.get left
      let _ ← store.get right
  | .record metadata dependencies =>
      unless metadata.utf8ByteSize ≤ 8192 && dependencies.length ≤ 4 &&
          dependencies.all ObjectRef.valid && encoded.size ≤ 65536 do
        throw (IO.userError "invalid record page")
      for dependency in dependencies do let _ ← store.get dependency; pure ()
  let ref := object.reference
  let path ← store.path ref
  if (← FileSystem.regularMetadata? path).isSome then
    unless (← FileSystem.boundedBytes path (max (store.blockBytes + 1) 65536)) == encoded do
      throw (IO.userError "object collision or corrupt immutable object")
  else FileSystem.immutableBytes path encoded
  pure ref

abbrev ObjectFrontier := List (Option ObjectRef)

/-- The tree algorithm depends on verified object operations, not a filesystem,
database, transport, graph semantics, or a particular harness. -/
structure ObjectStore where
  blockBytes : Nat
  validate : IO Unit
  get : ObjectRef → IO Object
  put : Object → IO ObjectRef

def Objects.store (objects : Objects) : ObjectStore :=
  ⟨objects.blockBytes, objects.validate, objects.get, objects.put⟩

/-- A canonical object construction. References are determined by content;
the writer may fail, but cannot supply a different reference to later steps.
The continuation delays construction of the next physical block. -/
inductive ObjectPlan (α : Type) where
  | done (value : α)
  | error (message : String)
  | put (object : Object) (next : Unit → ObjectPlan α)

def ObjectPlan.bind (plan : ObjectPlan α) (next : α → ObjectPlan β) : ObjectPlan β :=
  match plan with
  | .done value => next value
  | .error message => .error message
  | .put object rest => .put object (fun () => (rest ()).bind next)

def ObjectPlan.result : ObjectPlan α → Except String α
  | .done value => .ok value
  | .error message => .error message
  | .put _ next => (next ()).result

def ObjectPlan.runM [Monad m] (write : Object → m Unit) : ObjectPlan α → m (Except String α)
  | .done value => pure (.ok value)
  | .error message => pure (.error message)
  | .put object next => do write object; (next ()).runM write

theorem ObjectPlan.result_bind (plan : ObjectPlan α) (next : α → ObjectPlan β) :
    (plan.bind next).result = plan.result >>= (fun value => (next value).result) := by
  induction plan with
  | done => rfl
  | error => rfl
  | put object rest ih => exact ih ()

/-- Any successfully executed write trace returns the reference-only result.
Storage failures propagate; no shortened trace is interpreted as a result. -/
theorem ObjectPlan.run_success (write : Object → Except String Unit) (plan : ObjectPlan α)
    (result : α) (completed : plan.runM write = .ok (.ok result)) :
    plan.result = .ok result := by
  induction plan with
  | done value => cases completed; rfl
  | error message => cases completed
  | put object next ih =>
    cases written : write object with
    | error message =>
      simp only [runM, written] at completed
      cases completed
    | ok token =>
      cases token
      simp only [runM, written] at completed
      exact ih () completed

theorem ObjectPlan.run_ignoring_writes (plan : ObjectPlan α) :
    (plan.runM (m := Id) (fun _ => pure ())).run = plan.result := by
  induction plan with
  | done => rfl
  | error => rfl
  | put object next ih => exact ih ()

def ObjectPlan.persist (plan : ObjectPlan α) (store : ObjectStore) : IO α := do
  IO.ofExcept (← plan.runM fun object => do
    let actual ← store.put object
    unless decide (actual = object.reference) do
      throw (IO.userError "object writer changed the planned reference"))

def carryPlan (ref : ObjectRef) : ObjectFrontier → ObjectPlan ObjectFrontier
  | [] => .done [some ref]
  | none :: rest => .done (some ref :: rest)
  | some previous :: rest =>
    if previous.height == ref.height then
      let object := Object.branch previous ref
      .put object fun () => (carryPlan object.reference rest).bind fun tail => .done (none :: tail)
    else .error "invalid carry frontier"

def finishPlanFrom (root : Option ObjectRef) : List ObjectRef → ObjectPlan ObjectRef
  | [] => match root with
    | some ref => .done ref
    | none => .put (.data ByteArray.empty) fun () => .done (Object.data ByteArray.empty).reference
  | ref :: rest => match root with
    | none => finishPlanFrom (some ref) rest
    | some previous =>
      let object := Object.branch previous ref
      .put object fun () => finishPlanFrom (some object.reference) rest

def finishPlan (frontier : ObjectFrontier) : ObjectPlan ObjectRef :=
  finishPlanFrom none (frontier.reverse.filterMap id)

/-- Shared by resident-byte writes and lookup-key computation. The block
partition is the same canonical partition used by stream ingestion. -/
def bytesPlanFrom (bytes : ByteArray) (blockBytes : Nat) (positive : 0 < blockBytes)
    (offset : Nat) (frontier : ObjectFrontier) : ObjectPlan ObjectRef :=
  if _remaining : offset < bytes.size then
    let stop := min bytes.size (offset + blockBytes)
    let object := Object.data (bytes.extract offset stop)
    .put object fun () => (carryPlan object.reference frontier).bind fun next =>
      bytesPlanFrom bytes blockBytes positive stop next
  else finishPlan frontier
termination_by bytes.size - offset
decreasing_by omega

def bytesPlan (blockBytes : Nat) (bytes : ByteArray) : ObjectPlan ObjectRef :=
  if valid : 0 < blockBytes ∧ blockBytes ≤ 8388608 then
    bytesPlanFrom bytes blockBytes valid.1 0 []
  else .error "invalid stream block budget"

/-- No filesystem/DB capability is accepted. This computes a lookup key,
not evidence that any corresponding object exists in the source database. -/
def bytesReference (blockBytes : Nat) (bytes : ByteArray) : Except String ObjectRef :=
  (bytesPlan blockBytes bytes).result

def ObjectStore.putBytes (store : ObjectStore) (bytes : ByteArray) : IO ObjectRef := do
  store.validate
  (bytesPlan store.blockBytes bytes).persist store

def verifyExpected (expected actual : Object) : Except String Unit :=
  if actual = expected then .ok () else .error "lookup key content differs from the requested bytes"

theorem verifyExpected_exact (expected actual : Object)
    (accepted : verifyExpected expected actual = .ok ()) : actual = expected := by
  unfold verifyExpected at accepted
  split at accepted
  · assumption
  · contradiction

/-- A positive term lookup verifies its bytes without inserting it. Merely
computing the same digest is not evidence of content equality. Only the
requested key's canonical blocks are checked, never the source corpus. -/
def ObjectStore.verifyBytes (store : ObjectStore) (bytes : ByteArray) : IO ObjectRef := do
  IO.ofExcept (← (bytesPlan store.blockBytes bytes).runM fun expected => do
    IO.ofExcept (verifyExpected expected (← store.get expected.reference)))

theorem bytesReference_matches_writer (write : Object → Except String Unit)
    (blockBytes : Nat) (bytes : ByteArray) (ref : ObjectRef)
    (completed : (bytesPlan blockBytes bytes).runM write = .ok (.ok ref)) :
    bytesReference blockBytes bytes = .ok ref :=
  ObjectPlan.run_success write _ _ completed

def ObjectStore.carry (store : ObjectStore) (ref : ObjectRef) (frontier : ObjectFrontier) : IO ObjectFrontier :=
  (carryPlan ref frontier).persist store

def ObjectStore.finish (store : ObjectStore) (frontier : ObjectFrontier) : IO ObjectRef :=
  (finishPlan frontier).persist store

/-- Fill canonical block boundaries even if a pipe or file read returns a short fragment. -/
def readBlock (read : USize → IO ByteArray) (budget : Nat) : IO ByteArray := do
  unless budget > 0 && budget ≤ 8388608 do throw (IO.userError "invalid stream block budget")
  let mut block : BoundedBytes budget := ⟨ByteArray.empty, by simp⟩
  while block.data.size < budget do
    let part ← read (budget - block.data.size).toUSize
    if part.isEmpty then break
    unless part.size ≤ budget - block.data.size do throw (IO.userError "reader exceeded requested size")
    block := appendRange block part 0 part.size
  pure block.data

/-- Resume at a previously committed byte offset. The source adapter must bind
the cursor to the same immutable source and position its reader at `total`. -/
def ObjectStore.resumeFrom (store : ObjectStore) (frontier : ObjectFrontier) (total : Nat)
    (read : USize → IO ByteArray)
    (checkpoint : ObjectFrontier → Nat → IO Unit := fun _ _ => pure ()) : IO ObjectRef := do
  store.validate
  unless (frontier.filterMap id |>.map (·.bytes) |>.sum) == total do
    throw (IO.userError "capture frontier byte count differs")
  for (part, rank) in frontier.zipIdx do
    if let some ref := part then
      unless ref.height == rank do throw (IO.userError "capture frontier rank differs")
      let _ ← store.get ref
      pure ()
  let mut frontier := frontier
  let mut total := total
  repeat
    let data ← readBlock read store.blockBytes
    if data.isEmpty then break
    frontier ← store.carry (← store.put (.data data)) frontier
    total := total + data.size
    checkpoint frontier total
  store.finish frontier

/-- Streaming input has no total-size limit; completed blocks are checkpointed. -/
def ObjectStore.ingestFrom (store : ObjectStore) (read : USize → IO ByteArray)
    (checkpoint : ObjectFrontier → Nat → IO Unit := fun _ _ => pure ()) : IO ObjectRef :=
  store.resumeFrom [] 0 read checkpoint

def ObjectStore.ingest (store : ObjectStore) (input : IO.FS.Handle)
    (checkpoint : ObjectFrontier → Nat → IO Unit := fun _ _ => pure ()) : IO ObjectRef :=
  store.ingestFrom input.read checkpoint

def Objects.ingestFrom (store : Objects) (read : USize → IO ByteArray)
    (checkpoint : ObjectFrontier → Nat → IO Unit := fun _ _ => pure ()) : IO ObjectRef :=
  store.store.ingestFrom read checkpoint

def Objects.ingest (store : Objects) (input : IO.FS.Handle)
    (checkpoint : ObjectFrontier → Nat → IO Unit := fun _ _ => pure ()) : IO ObjectRef :=
  store.store.ingest input checkpoint

structure Slice where
  ref : ObjectRef
  start : Nat
  stop : Nat
  deriving Repr, ToJson, FromJson

/-- A continuation, never a claim that missing or unvisited evidence is absent. -/
structure RangeCursor where
  todo : List Slice
  deriving Repr, ToJson, FromJson

structure RangePage (budget : Nat) where
  data : ByteArray
  bound : data.size ≤ budget
  next : RangeCursor

def rangeCursor (ref : ObjectRef) (start length : Nat) : RangeCursor :=
  ⟨[⟨ref, start, min ref.bytes (start + length)⟩]⟩

/-- The visit budget yields a resumable cursor. It does not truncate the logical object. -/
def ObjectStore.readPage (store : ObjectStore) (cursor : RangeCursor)
    (byteBudget : Nat := 1048576) (visitBudget : Nat := 256) : IO (RangePage byteBudget) := do
  unless byteBudget > 0 && byteBudget ≤ 8388608 && visitBudget > 0 && visitBudget ≤ 65536 do
    throw (IO.userError "invalid range-page resource budget")
  let mut todo := cursor.todo
  let mut output : BoundedBytes byteBudget := ⟨ByteArray.empty, by simp⟩
  for _ in [0:visitBudget] do
    let job :: rest := todo | break
    if output.data.size == byteBudget then break
    -- Empty evidence still requires an existing, verified empty object.
    if job.ref.bytes == 0 then
      match ← store.get job.ref with
      | .data data => unless data.isEmpty do throw (IO.userError "empty reference contains data")
      | _ => throw (IO.userError "metadata records are not byte streams")
    if job.start ≥ job.stop || job.start ≥ job.ref.bytes then
      todo := rest
      continue
    match ← store.get job.ref with
    | .data data =>
        let stop := rangeStop output data job.start job.stop
        output := appendRange output data job.start job.stop
        todo := if stop < min job.stop data.size then {job with start := stop} :: rest else rest
    | .branch left right =>
        let ranges := splitRange left.bytes job.start job.stop
        let rightSlice := {ref := right, start := ranges.2.1, stop := ranges.2.2 : Slice}
        let leftSlice := {ref := left, start := ranges.1.1, stop := ranges.1.2 : Slice}
        todo := leftSlice :: rightSlice :: rest
    | .record .. => throw (IO.userError "metadata records are not byte streams")
  pure ⟨output.data, output.bound, ⟨todo⟩⟩

def Objects.readPage (store : Objects) (cursor : RangeCursor)
    (byteBudget : Nat := 1048576) (visitBudget : Nat := 256) : IO (RangePage byteBudget) :=
  store.store.readPage cursor byteBudget visitBudget

def RangePage.complete (page : RangePage budget) : Bool := page.next.todo.isEmpty

theorem completed_page_has_no_pending (page : RangePage budget) (done : page.complete = true) :
    page.next.todo = [] := by simpa [RangePage.complete] using done

end Eggshell.Storage
