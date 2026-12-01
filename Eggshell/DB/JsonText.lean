module

public import Eggshell.DB.Store
public import Eggshell.DB.StoredMeaning
public import Eggshell.Storage.JsonFields
public import Eggshell.Storage.ByteWriter

@[expose] public section
namespace Eggshell.DB.JsonText
open Lean Storage JsonFields

/-- A restart point is between complete decoded pieces. Encoded offsets and
decoded byte counts are different; neither may be inferred from the other. -/
structure Cursor where
  source : ObjectRef
  span : Span
  offset : Nat
  written : Nat
  buffer : ObjectRef
  frontier : ObjectFrontier
  deriving ToJson, FromJson

def Cursor.valid (cursor : Cursor) : Bool :=
  cursor.span.valid cursor.source && cursor.span.start < cursor.offset &&
    cursor.offset < cursor.span.stop && cursor.buffer.bytes < Packed.blockBytes &&
    cursor.written == cursor.buffer.bytes + (cursor.frontier.filterMap id |>.map (·.bytes) |>.sum)

def Cursor.dependencies (cursor : Cursor) : List ObjectRef :=
  cursor.buffer :: cursor.frontier.filterMap id

theorem valid_cursor_retains_prefix (cursor : Cursor) (valid : cursor.valid = true) :
    cursor.buffer.bytes < Packed.blockBytes ∧
      cursor.written = (cursor.dependencies.map (·.bytes)).sum := by
  simp only [Cursor.valid, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at valid
  exact ⟨valid.1.2, by simpa [Cursor.dependencies] using valid.2⟩

inductive Saved where
  | pending (cursor : Cursor)
  | complete (payload : ObjectRef)

def Saved.result : Saved → Option ObjectRef
  | .pending _ => none
  | .complete payload => some payload

theorem pending_is_not_complete (cursor : Cursor) :
    (Saved.pending cursor).result = none := rfl

def Saved.encode : Saved → Object
  | .pending cursor => .record (toJson ("eggshell.json-text.pending.v1", cursor)).compress cursor.dependencies
  | .complete payload => .record "eggshell.json-text.complete.v1" [payload]

def Saved.decode : Object → Except String Saved
  | .record "eggshell.json-text.complete.v1" [payload] => pure (.complete payload)
  | .record metadata dependencies => do
    let (format, cursor) : String × Cursor ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.json-text.pending.v1" && cursor.valid &&
        dependencies == cursor.dependencies do throw "invalid JSON text checkpoint"
    pure (.pending cursor)
  | _ => .error "invalid JSON text checkpoint"

/-- The runtime applies this check after the shared stringPiece decoder.
No empty/reversed step, out-of-range step, or early closing quote is accepted. -/
def stepAllowed (before after stop : Nat) (complete : Bool) : Bool :=
  before < after && after ≤ stop && after - before ≤ 4096 &&
    (if complete then after == stop else after < stop)

theorem step_progress (before after stop : Nat) (complete : Bool)
    (accepted : stepAllowed before after stop complete = true) :
    before < after ∧ after ≤ stop ∧ after - before ≤ 4096 := by
  simp only [stepAllowed, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact ⟨accepted.1.1.1, accepted.1.1.2, accepted.1.2⟩

theorem complete_at_end (before after stop : Nat)
    (accepted : stepAllowed before after stop true = true) : after = stop := by
  have checked : before < after ∧ after ≤ stop ∧ after - before ≤ 4096 ∧ after = stop := by
    simpa [stepAllowed, and_assoc] using accepted
  exact checked.2.2.2

def cursorMatches (cursor : Cursor) (source : ObjectRef) (span : Span) : Bool :=
  decide (cursor.source = source ∧ cursor.span = span)

theorem resumed_same_source (cursor : Cursor) (source : ObjectRef) (span : Span)
    (accepted : cursorMatches cursor source span = true) :
    cursor.source = source ∧ cursor.span = span := by simpa [cursorMatches] using accepted

def start (sourceStore target : ObjectStore) (source : ObjectRef) (span : Span) : IO Cursor := do
  let reader ← Reader.createRange sourceStore source span
  unless (← reader.take) == 34 do throw (IO.userError "captured text is not a JSON string")
  let buffer ← target.put (.data ByteArray.empty)
  let cursor : Cursor := ⟨source, span, ← reader.absolute.get, 0, buffer, []⟩
  unless cursor.valid do throw (IO.userError "invalid initial JSON text cursor")
  pure cursor

def restoreWriter (target : ObjectStore) (cursor : Cursor) : IO ByteWriter.Writer := do
  unless cursor.valid && target.blockBytes == Packed.blockBytes do
    throw (IO.userError "invalid JSON text output cursor")
  let buffer ← readRange target cursor.buffer 0 cursor.buffer.bytes
  let writer : ByteWriter.Writer ← if bounded : buffer.size ≤ target.blockBytes then
    pure ⟨target, ← IO.mkRef ⟨buffer, bounded⟩, ← IO.mkRef [], ← IO.mkRef false⟩
    else throw (IO.userError "JSON text output buffer exceeds one block")
  for (part, rank) in cursor.frontier.zipIdx do
    for ref in part do
      unless ref.height == rank do throw (IO.userError "JSON text output frontier rank differs")
      let _ ← target.get ref
      pure ()
  writer.frontier.set cursor.frontier
  pure writer

/-- One bounded encoded-input slice. A piece is at most one input page; the
last piece may cross the scheduling boundary, never a string/scalar boundary.
The output buffer and canonical chunk frontier are part of the checkpoint. -/
def advance (sourceStore target : ObjectStore) (cursor : Cursor)
    (inputBudget : Nat) : IO Saved := do
  unless inputBudget > 0 do throw (IO.userError "JSON text needs a positive slice budget")
  let reader ← Reader.createRange sourceStore cursor.source ⟨cursor.offset, cursor.span.stop⟩
  let writer ← restoreWriter target cursor
  let mut written := cursor.written
  repeat
    let before ← reader.absolute.get
    let piece ← reader.stringPiece
    let after ← reader.absolute.get
    unless stepAllowed before after cursor.span.stop piece.isNone do
      throw (IO.userError "JSON text decoder crossed its checked piece boundary")
    match piece with
    | none =>
      let payload ← writer.finish
      unless payload.bytes == written do throw (IO.userError "completed JSON text byte count differs")
      return .complete payload
    | some piece =>
      unless piece.utf8ByteSize ≤ 4096 do throw (IO.userError "JSON text piece exceeds one page")
      writer.text piece
      written := written + piece.utf8ByteSize
    if after - cursor.offset ≥ inputBudget then
      let buffer ← target.put (.data (← writer.buffer.get).data)
      let next : Cursor := {cursor with offset := after, written, buffer, frontier := ← writer.frontier.get}
      unless next.valid do throw (IO.userError "invalid advanced JSON text cursor")
      return .pending next

def progressKey (binding : String) : String :=
  "json-text:" ++ Blake3.hex (Blake3.digest "eggshell.json-text.binding.v1".toUTF8 [binding.toUTF8])

def checkBinding (expected actual : String) : Except String Unit :=
  if expected = actual then .ok () else .error "JSON text checkpoint belongs to another input"

theorem checked_binding (expected actual : String)
    (accepted : checkBinding expected actual = .ok ()) : actual = expected := by
  unfold checkBinding at accepted
  split at accepted
  · exact (by assumption : expected = actual).symm
  · contradiction

def readSaved (store : ObjectStore) (binding : String) (root : ObjectRef) : IO Saved := do
  let .record metadata [saved] ← store.get root | throw (IO.userError "invalid bound JSON text checkpoint")
  let (format, original) : String × String ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.json-text.bound.v1" do throw (IO.userError "invalid JSON text binding format")
  IO.ofExcept (checkBinding binding original)
  IO.ofExcept (Saved.decode (← store.get saved))

def writeSaved (store : ObjectStore) (binding : String) (saved : Saved) : IO ObjectRef := do
  let ref ← store.put saved.encode
  store.put (.record (toJson ("eggshell.json-text.bound.v1", binding)).compress [ref])

/-- A completed body is a durable native object and never reopens the capture.
Pending pages are atomically rooted before the observer runs. A failed page
retains the old root; no checkpoint can substitute another input under a hash. -/
def materialize (db : Database) (binding : String)
    (source : IO (ObjectStore × ObjectRef × Span)) (inputBudget : Nat := 65536)
    (observe : Saved → IO Unit := fun _ => pure ()) : IO ObjectRef := do
  let previous ← (← db.progress (progressKey binding)).mapM (readSaved db.objects.store binding)
  if let some (.complete payload) := previous then return payload
  let (sourceStore, ref, span) ← source
  let mut cursor ← match previous with
    | some (.pending cursor) =>
      unless cursorMatches cursor ref span do throw (IO.userError "JSON text resume input differs")
      pure cursor
    | _ => db.session.stage fun session => start sourceStore session.store ref span
  repeat
    let (saved, root) ← db.session.stage fun session => do
      let saved ← advance sourceStore session.store cursor inputBudget
      pure (saved, ← writeSaved session.store binding saved)
    db.checkpoint (progressKey binding) root
    observe saved
    match saved with
    | .complete payload => return payload
    | .pending next => cursor := next

/-- The native Atom wrapper preserves the exact decoded bytes. The string
decoder and chunk writer supply Bytes; no digest-injectivity premise is used. -/
theorem decoded_atom_meaning (image : StoredMeaning.Image) (payload : ObjectRef) (text : String)
    (bytes : StoredMeaning.Bytes image payload text.toUTF8)
    (stored : StoredMeaning.At image (GraphCodec.ValueFrame.atom payload).encode.reference
      (GraphCodec.ValueFrame.atom payload).encode) :
    StoredMeaning.ValueAt image (GraphCodec.ValueFrame.atom payload).encode.reference (.text text) :=
  .atom stored bytes

end Eggshell.DB.JsonText
