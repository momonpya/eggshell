module

public import Eggshell.Storage.JsonFields

@[expose] public section
namespace Eggshell.Storage.Ingress
open Lean

/-- The small-input buffer is a byte budget, not a limit on accepted input.
Larger inputs move to immutable chunk storage. -/
structure Prefix where
  bytes : ByteArray
  offset : Nat := 0

def Prefix.pull (preamble : Prefix) (requested : Nat) : ByteArray × Prefix :=
  let stop := min preamble.bytes.size (preamble.offset + requested)
  (preamble.bytes.extract preamble.offset stop, {preamble with offset := stop})

theorem Prefix.pull_bound (preamble : Prefix) (requested : Nat) :
    (preamble.pull requested).1.size ≤ requested := by
  simp only [pull, ByteArray.size_extract]
  omega

theorem Prefix.pull_exact (preamble : Prefix) (requested : Nat) :
    (preamble.pull requested).1 = preamble.bytes.extract preamble.offset (preamble.offset + requested) := by
  simp only [pull]
  apply ByteArray.ext
  simp only [ByteArray.data_extract]
  by_cases fits : preamble.offset + requested ≤ preamble.bytes.size
  · rw [Nat.min_eq_right fits]
  · rw [Nat.min_eq_left (by omega)]
    symm
    apply Array.extract_of_size_lt
    exact Nat.lt_of_not_ge fits

theorem Prefix.pull_position (preamble : Prefix) (requested : Nat)
    (valid : preamble.offset ≤ preamble.bytes.size) :
    (preamble.pull requested).2.offset = preamble.offset + (preamble.pull requested).1.size := by
  simp only [pull, ByteArray.size_extract]
  omega

theorem Prefix.pull_valid (preamble : Prefix) (requested : Nat) :
    (preamble.pull requested).2.offset ≤ (preamble.pull requested).2.bytes.size := by
  simp only [pull]
  exact Nat.min_le_left _ _

def nextRequest (buffer : BoundedBytes budget) : Nat :=
  min 4096 (budget + 1 - buffer.data.size)

inductive Accumulation (budget : Nat) where
  | buffered (buffer : BoundedBytes budget)
  | spill (buffer : BoundedBytes (budget + 1))

def Accumulation.bytes : Accumulation budget → ByteArray
  | .buffered buffer | .spill buffer => buffer.data

def accumulate (buffer : BoundedBytes budget) (part : ByteArray)
    (received : part.size ≤ nextRequest buffer) : Accumulation budget :=
  if fits : part.size ≤ budget - buffer.data.size then
    .buffered (appendRange buffer part 0 part.size)
  else .spill ⟨buffer.data ++ part, by
    have bound := buffer.bound
    simp only [nextRequest] at received
    simp only [ByteArray.size_append]
    omega⟩

theorem accumulate_exact (buffer : BoundedBytes budget) (part : ByteArray)
    (received : part.size ≤ nextRequest buffer) :
    (accumulate buffer part received).bytes = buffer.data ++ part := by
  unfold accumulate
  split
  · exact appendWhole_exact buffer part (by assumption)
  · rfl

theorem accumulate_bound (buffer : BoundedBytes budget) (part : ByteArray)
    (received : part.size ≤ nextRequest buffer) :
    (accumulate buffer part received).bytes.size ≤ budget + 1 := by
  rw [accumulate_exact]
  have bound := buffer.bound
  simp only [nextRequest] at received
  simp only [ByteArray.size_append]
  omega

structure Progress where
  format : String := "eggshell.ingress.v1"
  bytes : Nat
  frontier : ObjectFrontier
  complete : Option ObjectRef := none
  deriving ToJson, FromJson

def Progress.valid (progress : Progress) : Bool :=
  progress.format == "eggshell.ingress.v1" &&
    (progress.frontier.filterMap id |>.map (·.bytes) |>.sum) == progress.bytes &&
    progress.complete.all (fun root => root.bytes == progress.bytes)

theorem Progress.valid_counts (progress : Progress) (valid : progress.valid = true) :
    (progress.frontier.filterMap id |>.map (·.bytes) |>.sum) = progress.bytes := by
  simp only [Progress.valid, Bool.and_eq_true, beq_iff_eq] at valid
  exact valid.1.2

theorem Progress.complete_size (progress : Progress) (valid : progress.valid = true)
    (ready : progress.complete = some root) : root.bytes = progress.bytes := by
  simp [Progress.valid, ready] at valid
  exact valid.2

structure Captured where
  root : ObjectRef
  job : String
  checkpoint : System.FilePath

structure Reference where
  root : ObjectRef
  job : String
  deriving Repr, ToJson, FromJson, DecidableEq, BEq

def Reference.objects (reference : Reference) (base : Objects) : Except String Objects :=
  if reference.job.length == 32 && reference.job.toList.all (fun c =>
      ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f')) then
    .ok {base with directory := base.directory / reference.job}
  else .error "invalid ingress job identifier"

inductive Input where
  | buffered (bytes : ByteArray)
  | stored (capture : Captured)

def Input.reference? : Input → Option Reference
  | .buffered _ => none
  | .stored capture => some ⟨capture.root, capture.job⟩

def saveProgress (path : System.FilePath) (progress : Progress) : IO Unit := do
  unless progress.valid do throw (IO.userError "invalid ingress checkpoint")
  FileSystem.atomicBytes path (toJson progress).compress.toUTF8

/-- Every completed block is durable before its checkpoint is published.
If the producer or later JSON parsing stops, the preamble remains available.
No response or graph semantics are asserted for an incomplete input. -/
def spill (objects : Objects) (inbox : System.FilePath) (preamble : ByteArray)
    (read : USize → IO ByteArray)
    (observe : Progress → IO Unit := fun _ => pure ()) : IO Captured := do
  let token := Blake3.hex (← IO.getRandomBytes 16)
  let checkpoint := inbox / (token ++ ".json")
  let directory := objects.directory / token
  if (← FileSystem.symlinkMetadata? directory).isSome ||
      (← FileSystem.symlinkMetadata? checkpoint).isSome then
    throw (IO.userError "ingress job already exists")
  let objects := {objects with directory}
  let pending ← IO.mkRef (Prefix.mk preamble 0)
  let latest ← IO.mkRef ({bytes := 0, frontier := []} : Progress)
  saveProgress checkpoint (← latest.get)
  let root ← objects.ingestFrom (fun requested => do
    let source ← pending.get
    if source.offset < source.bytes.size then
      let (part, next) := source.pull requested.toNat
      pending.set next
      pure part
    else read requested) (fun frontier bytes => do
      let progress : Progress := {bytes, frontier}
      saveProgress checkpoint progress
      latest.set progress
      observe progress)
  let complete := { (← latest.get) with complete := some root }
  saveProgress checkpoint complete
  observe complete
  pure ⟨root, token, checkpoint⟩

/-- The stdin receiver never grows a byte buffer with total input size.
At most `memoryBudget + 1` preamble bytes are passed to the chunk writer.
An empty producer read is EOF; short reads are retained in their exact order. -/
def receive (objects : Objects) (inbox : System.FilePath) (read : USize → IO ByteArray)
    (memoryBudget : Nat := 65536) (observe : Progress → IO Unit := fun _ => pure ()) : IO Input := do
  unless memoryBudget > 0 && memoryBudget ≤ 65536 do
    throw (IO.userError "invalid ingress memory budget")
  let mut buffer : BoundedBytes memoryBudget := ⟨ByteArray.empty, by simp⟩
  repeat
    let part ← read (nextRequest buffer).toUSize
    if part.isEmpty then return .buffered buffer.data
    if received : part.size ≤ nextRequest buffer then
      match accumulate buffer part received with
      | .buffered next => buffer := next
      | .spill next => return .stored (← spill objects inbox next.data read observe)
    else throw (IO.userError "stdin reader exceeded requested byte budget")

/-- Explicit compatibility boundary until the indexed JSON consumer replaces
the native Json AST. Reception above is bounded; this decoder still restores
the requested complete JSON input, and must not be reported as bounded. -/
def readComplete (base : Objects) (reference : Reference) : IO ByteArray := do
  let objects ← IO.ofExcept (reference.objects base)
  let mut result := ByteArray.empty
  let mut cursor := rangeCursor reference.root 0 reference.root.bytes
  repeat
    let page ← objects.readPage cursor 65536
    result := result ++ page.data
    if page.complete then break
    cursor := page.next
  pure result

def parseBytes (bytes : ByteArray) : IO Json := do
  let some text := String.fromUTF8? bytes | throw (IO.userError "hook input is not UTF-8")
  IO.ofExcept (Json.parse text)

def decode (objects : Objects) (input : Input) : IO Json := do
  match input with
  | .buffered bytes => parseBytes bytes
  | .stored capture => parseBytes (← readComplete objects ⟨capture.root, capture.job⟩)

/-- Remove only the recovery checkpoint once another durable record owns
the complete input. Referenced immutable chunks are kept. -/
def acknowledged (input : Input) : IO Unit := do
  if let .stored capture := input then
    if (← FileSystem.regularMetadata? capture.checkpoint).isSome then
      IO.FS.removeFile capture.checkpoint

/-- Before publication all objects belong exclusively to this capture job.
Disabled memory and non-observation hooks can discard it without deleting a
different process's chunks. Published receipt jobs are never discarded here. -/
def discard (objects : Objects) (input : Input) : IO Unit := do
  if let some reference := input.reference? then
    let owned ← IO.ofExcept (reference.objects objects)
    FileSystem.rejectSymlinkAncestors owned.directory
    if ← owned.directory.pathExists then IO.FS.removeDirAll owned.directory
  acknowledged input

end Eggshell.Storage.Ingress
