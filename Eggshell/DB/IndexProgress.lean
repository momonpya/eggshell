module

public import Eggshell.DB.TextIndex

@[expose] public section
namespace Eggshell.DB.IndexProgress
open Lean Storage TextIndex

/-- A progress record owns the document, the unpublished index root, and at
most two prior term references. There is no response body in this record. -/
structure Frame where
  base : Head
  root : Option ObjectRef
  owner : ObjectRef
  ordinal : Nat
  replay : Bool
  stage : Stage
  acquired : Nat
  scanner : Scanner
  pending : Array Nat
  count : Nat
  bytes : Nat
  recent : List SurfaceLayout.Unit
  complete : Bool
  lines : LineIndex.State
  deriving ToJson, FromJson

def Frame.dependencies (frame : Frame) : List ObjectRef :=
  frame.owner :: frame.root.toList ++ frame.recent.map (·.term)

theorem frame_fanout (frame : Frame) (bounded : frame.recent.length ≤ 2) :
    frame.dependencies.length ≤ 4 := by
  simp only [Frame.dependencies, List.length_cons, List.length_append, List.length_map]
  cases frame.root <;> simp_all <;> omega

def captureRoot (job : Job) (root : Option ObjectRef) : Frame := {
  base := job.builder.tx.base.head
  root
  owner := job.builder.owner
  ordinal := job.builder.ordinal
  replay := job.builder.replay
  stage := job.stage
  acquired := job.cursor.acquired
  scanner := job.cursor.scanner
  pending := job.cursor.pending.data.data.map UInt8.toNat
  count := job.cursor.layout.count
  bytes := job.cursor.layout.bytes
  recent := job.cursor.layout.window.recent
  complete := job.cursor.complete
  lines := job.cursor.lines }

def capture (job : Job) : Except String Frame := do
  let root ← job.builder.tx.root.saved?
  pure (captureRoot job root)

theorem capture_saved (job : Job) (frame : Frame) (accepted : capture job = .ok frame) :
    ∃ root, job.builder.tx.root = .saved root ∧ frame = captureRoot job root := by
  unfold capture at accepted
  cases saved : job.builder.tx.root with
  | saved root => simp only [saved, LogicalRoot.Root.saved?] at accepted; cases accepted; exact ⟨root, rfl, rfl⟩
  | buffered _ _ => simp only [saved, LogicalRoot.Root.saved?] at accepted; contradiction

/-- Batching changes no byte of the persisted continuation or its owned
dependencies. This connects the scoped writer to the actual restart format. -/
theorem capture_withSession (job : Job) (session : Packed.Session) :
    capture (job.withSession session) = capture job := rfl

theorem capture_pending (job : Job) (frame : Frame) (accepted : capture job = .ok frame) :
    frame.pending.size ≤ 3 := by
  obtain ⟨_, _, rfl⟩ := capture_saved job frame accepted
  simpa [captureRoot] using job.cursor.pending.bound

theorem capture_fanout (job : Job) (frame : Frame) (accepted : capture job = .ok frame) :
    frame.dependencies.length ≤ 4 := by
  obtain ⟨_, _, rfl⟩ := capture_saved job frame accepted
  exact frame_fanout _ job.cursor.layout.window.bounded

def restoreCursor (frame : Frame) : Except String TextIndex.Cursor := do
  if pending : frame.pending.size ≤ 3 then
    if recent : frame.recent.length ≤ 2 then
      pure ⟨frame.acquired, frame.scanner,
        ⟨⟨frame.pending.map UInt8.ofNat⟩, by
          change (frame.pending.map UInt8.ofNat).size ≤ 3
          simpa only [Array.size_map] using pending⟩,
        ⟨frame.count, frame.bytes, ⟨frame.recent, recent⟩⟩, frame.complete, none, frame.lines⟩
    else throw "index progress retained too many prior terms"
  else throw "index progress retained too many UTF-8 bytes"

/-- The exact scanner, unfinished UTF-8, source positions, and prior windows
survive a capture/restore round trip. Only the live byte-tree traversal cache
is discarded; the next read reconstructs it at the saved acquired offset. -/
theorem restore_capture (job : Job) (frame : Frame) (accepted : capture job = .ok frame) :
    restoreCursor frame = .ok {job.cursor with remaining := none} := by
  obtain ⟨_, _, rfl⟩ := capture_saved job frame accepted
  have pending : job.cursor.pending.data.data.size ≤ 3 := job.cursor.pending.bound
  unfold restoreCursor captureRoot
  simp only [Array.size_map]
  simp only [pending, job.cursor.layout.window.bounded, ↓reduceDIte]
  simp only [Array.map_map, Function.comp_def, UInt8.ofNat_toNat, Array.map_id']
  rfl

def write (job : Job) : IO ObjectRef := do
  let frame ← IO.ofExcept (capture job)
  let store := job.builder.tx.base.db.objects.store
  store.put (.record (toJson ("eggshell.index.progress.v2", frame)).compress frame.dependencies)

/-- Loading progress does not acquire a writer lock or read either text body.
Its original snapshot is checked before any resumed indexing work is done. -/
def inspect (store : ObjectStore) (reference : ObjectRef) : IO Frame := do
  let .record metadata dependencies ← store.get reference |
    throw (IO.userError "invalid index progress object")
  let (format, raw) : String × Json ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.index.progress.v2" do
    throw (IO.userError "unsupported index checkpoint version; retain the immutable source for explicit reindexing")
  let frame : Frame ← IO.ofExcept (fromJson? raw)
  unless dependencies == frame.dependencies do
    throw (IO.userError "invalid index progress dependency manifest")
  unless frame.pending.all (· < 256) do throw (IO.userError "invalid index progress byte")
  let _ ← IO.ofExcept (restoreCursor frame)
  pure frame

def read (db : Database) (reference : ObjectRef) : IO Job := do
  let store := db.objects.store
  let frame ← inspect store reference
  let snapshot ← db.snapshot
  unless publishable frame.base snapshot.head do throw (IO.userError "stale index progress snapshot")
  let cursor ← IO.ofExcept (restoreCursor frame)
  let document ← MemoryIndex.readDocument store frame.owner
  let documentFrame ← MemoryIndex.readDocumentFrame store frame.owner
  let tx : Transaction := ⟨snapshot, .saved frame.root⟩
  let builder : MemoryIndex.Builder := ⟨tx, document, documentFrame.source, frame.owner,
    frame.ordinal, frame.replay⟩
  let field := if frame.stage == .work then MemoryIndex.Field.work else .body
  let source := if field == .work then document.work else document.body
  unless cursor.acquired ≤ source.bytes &&
      cursor.scanner.offset + cursor.pending.data.size == cursor.acquired &&
      cursor.lines.offset == cursor.scanner.offset do
    throw (IO.userError "index progress source accounting differs")
  if frame.stage == .ready then
    unless (← tx.tableGet "owners" frame.owner.id) == some frame.owner &&
        (← tx.get (MemoryIndex.layoutKey frame.owner .work)).isSome &&
        (← tx.get (MemoryIndex.layoutKey frame.owner .body)).isSome &&
        (← tx.get (MemoryIndex.lineLayoutKey frame.owner .work)).isSome &&
        (← tx.get (MemoryIndex.lineLayoutKey frame.owner .body)).isSome do
      throw (IO.userError "index progress is not ready for publication")
  pure ⟨builder, frame.stage, cursor⟩

end Eggshell.DB.IndexProgress
