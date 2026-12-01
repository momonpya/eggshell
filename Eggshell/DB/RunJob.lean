module

public import Eggshell.DB.RunFile
public import Eggshell.DB.RunMerge

@[expose] public section
namespace Eggshell.DB.RunJob

abbrev Root := RunDirectory.Ref RunFile.Address

/-- An input names one sealed incarnation, never "the newest run" at the
time of a later resume. Each job owns durable links to both inputs. -/
structure Input where
  extent : RunFile.Extent
  generation : Nat
  root : Root
  deriving Lean.ToJson, Lean.FromJson, BEq, DecidableEq

def inputCodec : Wire.Codec Input :=
  (Wire.text.product (Wire.natural.product
    (Wire.natural.product (RunDirectory.codec RunFile.addressCodec)))).iso
    (fun input => (input.extent.run, input.extent.bytes, input.generation, input.root))
    (fun (run, bytes, generation, root) => ⟨⟨run, bytes⟩, generation, root⟩)
    (by intro input; cases input; rfl)

def cursorCodec : Wire.Codec (RunCursor.Cursor RunFile.Address) :=
  ((RunDirectory.codec RunFile.addressCodec).product
    ((Wire.list (RunDirectory.codec RunFile.addressCodec)).product Wire.natural)).iso
    (fun cursor => (cursor.root, cursor.pending, cursor.offset))
    (fun (root, pending, offset) => ⟨root, pending, offset⟩)
    (by intro cursor; cases cursor; rfl)

def builderCodec : Wire.Codec (RunDirectory.Builder RunFile.Address) :=
  ((Wire.list (Wire.optional (RunDirectory.codec RunFile.addressCodec))).product Wire.natural).iso
    (fun builder => (builder.frontier, builder.leaves))
    (fun (frontier, leaves) => ⟨frontier, leaves⟩)
    (by intro builder; cases builder; rfl)

def frameCodec : Wire.Codec (RunMerge.Frame RunFile.Address) :=
  (cursorCodec.product (cursorCodec.product (builderCodec.product Wire.natural))).iso
    (fun frame => (frame.newer, frame.older, frame.builder, frame.emitted))
    (fun (newer, older, builder, emitted) => ⟨newer, older, builder, emitted⟩)
    (by intro frame; cases frame; rfl)

structure Working where
  newer : Input
  older : Input
  frame : RunMerge.Frame RunFile.Address

def Working.codec : Wire.Codec Working :=
  (inputCodec.product (inputCodec.product frameCodec)).iso
    (fun work => (work.newer, work.older, work.frame))
    (fun (newer, older, frame) => ⟨newer, older, frame⟩)
    (by intro work; cases work; rfl)

/-- No row value is present in either restart state. Completed output no
longer depends on the input descriptors; retirement remains a catalog action. -/
abbrev Payload := Sum Working Root

def payloadCodec : Wire.Codec Payload :=
  Wire.sum Working.codec (RunDirectory.codec RunFile.addressCodec)

def packetCodec : Wire.Codec (String × Payload) := Wire.text.product payloadCodec
def tag : List UInt8 := [69, 71, 77, 1]

def encode (schema : String) (payload : Payload) : ByteArray :=
  (tag ++ packetCodec.encode (schema, payload)).toByteArray

def decode (bytes : ByteArray) : Except String (String × Payload) := do
  unless bytes.size ≤ 65536 && bytes.data.toList.take tag.length == tag do
    throw "invalid merge restart page"
  let (packet, rest) ← packetCodec.decode (bytes.data.toList.drop tag.length)
  unless rest.isEmpty do throw "trailing merge restart data"
  pure packet

theorem checkpoint_roundtrip (schema : String) (payload : Payload)
    (size : (encode schema payload).size ≤ 65536) :
    decode (encode schema payload) = .ok (schema, payload) := by
  have codec := packetCodec.roundtrip (schema, payload) []
  simp only [List.append_nil] at codec
  have sized : tag.length + (packetCodec.encode (schema, payload)).length ≤ 65536 := by
    simpa [encode] using size
  simp [decode, encode, sized, codec, bind, Except.bind, pure, Except.pure]

def inspect (directory : System.FilePath) (head : RunFile.Head) (schema : String) : IO Payload := do
  let some checkpoint := head.checkpoint | throw (IO.userError "missing merge restart pointer")
  let reader ← RunFile.Reader.open directory head.extent
  let (stored, payload) ← IO.ofExcept (decode (← reader.read checkpoint))
  unless !schema.isEmpty && stored == schema do throw (IO.userError "different row schema in run job")
  pure payload

def Input.valid (input : Input) : Bool :=
  input.extent.valid && input.root.valid && RunFile.contains input.extent input.root.address

/-- Inspect the immutable input's own published schema/root, not only a
caller-supplied offset. No input page may be accepted from another run. -/
def Input.open (input : Input) (directory : System.FilePath) (schema : String) : IO RunFile.Reader := do
  unless input.valid do throw (IO.userError "invalid merge input descriptor")
  let head ← RunFile.readHead directory input.extent.run
  unless head.sealed && head.ticket.generation == input.generation && head.extent == input.extent do
    throw (IO.userError "merge input is not its captured sealed incarnation")
  let .inr root ← inspect directory head schema | throw (IO.userError "merge input is incomplete")
  unless root == input.root do throw (IO.userError "merge input root differs from its publication")
  RunFile.Reader.open directory input.extent

/-- A committed outer catalog already binds the exact sealed generation,
extent and directory root. Point reads therefore open that acknowledged extent
directly instead of rereading the run's mutable owner record and checkpoint on
every view. Page addresses and checksums still validate every fetched page. -/
def Input.openCatalog (input : Input) (directory : System.FilePath) : IO RunFile.Reader := do
  unless input.valid do throw (IO.userError "invalid catalog run descriptor")
  RunFile.Reader.open directory input.extent

theorem catalog_open_bound (input : Input) (accepted : input.valid = true) :
    RunFile.contains input.extent input.root.address = true := by
  simp only [Input.valid, Bool.and_eq_true] at accepted
  exact accepted.2

def publish (writer : RunFile.Writer) (schema : String) (payload : Payload)
    (observe : RunFile.Boundary → IO Unit := fun _ => pure ()) : IO RunFile.Head := do
  unless !schema.isEmpty do throw (IO.userError "missing row schema")
  let checkpoint ← writer.append (encode schema payload)
  writer.publish (some checkpoint) payload.isRight observe

/-- The same complete form is used by a newly built input and a merged run. -/
def finish (writer : RunFile.Writer) (schema : String) (root : Root) : IO Input := do
  unless root.valid && RunFile.contains ⟨writer.run, ← writer.bytes.get⟩ root.address do
    throw (IO.userError "completed root is outside its output run")
  let head ← publish writer schema (.inr root)
  pure ⟨head.extent, head.ticket.generation, root⟩

def Input.ticket (input : Input) : RunFile.Ticket := ⟨input.extent.run, input.generation⟩

structure Ownership where
  output : String
  newer : RunFile.Ticket
  older : RunFile.Ticket
  deriving DecidableEq

def ticketCodec : Wire.Codec RunFile.Ticket :=
  (Wire.text.product Wire.natural).iso
    (fun ticket => (ticket.run, ticket.generation))
    (fun (run, generation) => ⟨run, generation⟩)
    (by intro ticket; cases ticket; rfl)

def Ownership.codec : Wire.Codec Ownership :=
  (Wire.text.product (ticketCodec.product ticketCodec)).iso
    (fun owner => (owner.output, owner.newer, owner.older))
    (fun (output, newer, older) => ⟨output, newer, older⟩)
    (by intro owner; cases owner; rfl)

def Ownership.encode (owner : Ownership) : ByteArray :=
  ([69, 71, 79, 1] ++ Ownership.codec.encode owner).toByteArray

def Ownership.decode (bytes : ByteArray) : Except String Ownership := do
  unless bytes.size ≤ 4096 && bytes.data.toList.take 4 == [69, 71, 79, 1] do
    throw "invalid merge input ownership record"
  let (owner, rest) ← Ownership.codec.decode (bytes.data.toList.drop 4)
  unless rest.isEmpty do throw "trailing merge input ownership data"
  pure owner

theorem ownership_roundtrip (owner : Ownership) (size : owner.encode.size ≤ 4096) :
    Ownership.decode owner.encode = .ok owner := by
  have codec := Ownership.codec.roundtrip owner []
  simp only [List.append_nil] at codec
  have sized : (Ownership.codec.encode owner).length ≤ 4092 := by
    simpa [Ownership.encode] using size
  simp [Ownership.decode, Ownership.encode, sized, codec, bind, Except.bind, pure, Except.pure]

def ownershipDirectory (directory : System.FilePath) (output : String) : System.FilePath :=
  directory / ("inputs-" ++ output)

def Ownership.matches (owner : Ownership) (output : String) (newer older : Input) : Bool :=
  decide (owner = ⟨output, newer.ticket, older.ticket⟩)

theorem ownership_matches_exact (owner : Ownership) (output : String) (newer older : Input)
    (accepted : owner.matches output newer older = true) :
    owner.output = output ∧ owner.newer = newer.ticket ∧ owner.older = older.ticket := by
  have equal : owner = ⟨output, newer.ticket, older.ticket⟩ := by simpa [Ownership.matches] using accepted
  subst owner
  exact ⟨rfl, rfl, rfl⟩

def readOwnership (directory : System.FilePath) (output : String) : IO Ownership := do
  unless RunFile.validDigest output do throw (IO.userError "invalid merge ownership identity")
  IO.ofExcept (Ownership.decode (← FileSystem.boundedBytes
    (ownershipDirectory directory output / "owner") 4096))

def startAt (directory : System.FilePath) (output schema : String)
    (newer older : Input) : IO RunFile.Head := do
  let _ ← newer.open directory schema
  let _ ← older.open directory schema
  let initial ← if (← FileSystem.symlinkMetadata? (RunFile.headPath directory output)).isSome then
      RunFile.readHead directory output
    else RunFile.createPlanned directory output
  if initial.checkpoint.isSome then
    let payload ← inspect directory initial schema
    if (← FileSystem.symlinkMetadata? (ownershipDirectory directory output / "owner")).isSome then
      let owner ← readOwnership directory output
      unless owner.matches output newer older do
        throw (IO.userError "planned merge output belongs to different inputs")
    else unless initial.sealed && payload.isRight do
      throw (IO.userError "incomplete planned merge lost its input ownership")
    match payload with
    | .inl work =>
        unless work.newer == newer && work.older == older do
          throw (IO.userError "planned merge checkpoint differs from its catalog inputs")
    | .inr _ => pure ()
    return initial
  RunFile.withWriter directory initial.ticket fun writer => do
    let pins := ownershipDirectory directory initial.ticket.run
    let _ ← RunFile.pinSealed directory pins newer.ticket
    let _ ← RunFile.pinSealed directory pins older.ticket
    let _ ← newer.open pins schema
    let _ ← older.open pins schema
    let ownership : Ownership := ⟨initial.ticket.run, newer.ticket, older.ticket⟩
    let bytes := ownership.encode
    unless bytes.size ≤ 4096 do throw (IO.userError "merge ownership exceeds metadata budget")
    FileSystem.immutableBytes (pins / "owner") bytes
    let frame : RunMerge.Frame RunFile.Address :=
      ⟨RunCursor.begin newer.root, RunCursor.begin older.root, {}, 0⟩
    publish writer schema (.inl ⟨newer, older, frame⟩)

def start (directory : System.FilePath) (schema : String) (newer older : Input) : IO RunFile.Head := do
  startAt directory (← RunFile.freshIdentity) schema newer older

def Working.bound (work : Working) (head : RunFile.Head) : Bool :=
  decide (work.frame.newer.root = work.newer.root) && decide (work.frame.older.root = work.older.root) &&
    work.frame.builder.frontier.all (fun slot =>
      slot.all (fun ref => RunFile.contains head.extent ref.address))

theorem bound_inputs (work : Working) (head : RunFile.Head) (accepted : work.bound head = true) :
    work.frame.newer.root = work.newer.root ∧ work.frame.older.root = work.older.root := by
  simp only [Working.bound, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact accepted.1

structure Progress (budget : Nat) where
  head : RunFile.Head
  completed : Option Input
  reads : Nat
  bounded : reads ≤ budget
  appended : Nat
  metadataWritten : Nat

/-- Reopen exactly one durable slice. Publication flushes only its new rows;
the previous output prefix is neither decoded nor copied. The input-page
budget excludes the bounded restart/owner records and directory carry writes.
The caller must use a stable schema name for its value codec. -/
def advance (directory : System.FilePath) (schema : String) (value : Wire.Codec α)
    (ticket : RunFile.Ticket) (budget : Nat)
    (observe : RunFile.Boundary → IO Unit := fun _ => pure ()) : IO (Progress budget) :=
  RunFile.withWriter directory ticket fun writer => do
    let head ← writer.current.get
    let .inl work ← inspect directory head schema | throw (IO.userError "merge output already completed")
    unless work.bound head do throw (IO.userError "merge restart refers to another input or output")
    if budget == 0 then return ⟨head, none, 0, Nat.zero_le _, 0, 0⟩
    let ownership ← readOwnership directory ticket.run
    unless ownership.matches ticket.run work.newer work.older do
      throw (IO.userError "merge restart differs from its retained inputs")
    let pins := ownershipDirectory directory ticket.run
    let newer ← work.newer.open pins schema
    let older ← work.older.open pins schema
    let fetch := fun address =>
      if address.run == work.newer.extent.run then newer.read address else older.read address
    let state ← IO.ofExcept (RunMerge.restore value work.frame)
    let next ← RunMerge.advance value RunFile.addressCodec fetch writer.append budget state
    let state ← next.state.flush RunFile.addressCodec writer.append
    let payload ← if state.done then do
      let some root ← state.builder.finish RunFile.addressCodec writer.append |
        throw (IO.userError "nonempty inputs produced an empty merge output")
      pure (.inr root)
    else do
      let frame ← IO.ofExcept (RunMerge.capture state)
      pure (.inl {work with frame})
    let head ← publish writer schema payload observe
    let completed := match payload with
      | .inl _ => none
      | .inr root => some ⟨head.extent, head.ticket.generation, root⟩
    pure ⟨head, completed, next.reads, next.bounded,
      ← writer.appended.get, ← writer.metadataWritten.get⟩

theorem reads_bounded (progress : Progress budget) : progress.reads ≤ budget := progress.bounded

def releasable (head : RunFile.Head) (ticket : RunFile.Ticket) (payload : Payload) : Bool :=
  head.sealed && decide (head.ticket = ticket) && payload.isRight

theorem release_requires_complete (head : RunFile.Head) (ticket : RunFile.Ticket) (payload : Payload)
    (accepted : releasable head ticket payload = true) :
    head.sealed = true ∧ head.ticket = ticket ∧ payload.isRight = true := by
  simpa [releasable, and_assoc] using accepted

theorem working_cannot_release (head : RunFile.Head) (ticket : RunFile.Ticket) (work : Working) :
    releasable head ticket (.inl work) = false := by simp [releasable]

/-- Release only a complete output's input links, under the output guard. The
ownership record is removed last, so interrupted unlinks can be repeated.
Canonical input names and other jobs' names are never removed here. -/
def releaseInputs (directory : System.FilePath) (schema : String) (ticket : RunFile.Ticket) : IO Unit := do
  unless RunFile.validDigest ticket.run do throw (IO.userError "invalid merge output identity")
  let guard ← FileSystem.openRead (directory / (ticket.run ++ ".lock")).toString
  unless ← FileSystem.tryReadLock guard true do
    throw (IO.userError "merge output busy; retry input release without waiting")
  try
    let head ← RunFile.readHead directory ticket.run
    let payload ← inspect directory head schema
    unless releasable head ticket payload do
      throw (IO.userError "cannot release inputs of an active or different merge output")
    let pins := ownershipDirectory directory ticket.run
    if (← FileSystem.symlinkMetadata? (pins / "owner")).isSome then
      let owner ← readOwnership directory ticket.run
      unless owner.output == ticket.run && RunFile.validDigest owner.newer.run &&
          RunFile.validDigest owner.older.run do
        throw (IO.userError "invalid merge ownership binding")
      for input in [owner.newer, owner.older] do
        for file in [RunFile.path pins input.run, RunFile.headPath pins input.run] do
          let _ ← FileSystem.removeRegular file.toString
          pure ()
      let _ ← FileSystem.removeRegular (pins / "owner").toString
      pure ()
    -- Keep the empty directory as an idempotent completion marker. A catalog
    -- removes it with the output's lifecycle, never by scanning live jobs.
  finally FileSystem.unlockRead guard

end Eggshell.DB.RunJob
