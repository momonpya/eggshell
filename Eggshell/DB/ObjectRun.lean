module

public import Eggshell.DB.RunJob
public import Eggshell.DB.Pages
public import Eggshell.DB.Epoch
public import Eggshell.DB.CandidateLog
public import Eggshell.DB.RunFilter
public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.DB.ObjectRun
open Lean Storage

/-- Immutable objects are rows in sorted immutable runs. Their content hash is
the row key; there is no second object registry and no per-object routing-tree
rewrite. -/
def schema : String := "eggshell.object.rows.v1"

def valueCodec : Wire.Codec (List UInt8) := Wire.blob
def rowCost := SortedRun.rowCost valueCodec
abbrev Buffer := DeltaBuffer.Buffer (List UInt8) rowCost

def empty : Buffer := DeltaBuffer.empty
/-- Body and count rows share their hash prefix and differ only in the final
kind bit. They therefore occupy the same leaf whenever either row fits there,
instead of forcing two unrelated directory walks for every object. -/
def key (ref : ObjectRef) : Radix.Key := Eggshell.DB.bits ref.id.toUTF8 ++ [false]
def countKey (ref : ObjectRef) : Radix.Key := Eggshell.DB.bits ref.id.toUTF8 ++ [true]

theorem key_count_separate (ref : ObjectRef) : key ref ≠ countKey ref := by
  simp [key, countKey]

structure Count where
  ref : ObjectRef
  incoming : Nat
  deriving BEq, DecidableEq, ToJson, FromJson

def Count.encode (count : Count) : List UInt8 := (toJson count).compress.toUTF8.data.toList

def Count.decode (bytes : List UInt8) : Except String Count := do
  let some text := String.fromUTF8? bytes.toByteArray | throw "invalid object count encoding"
  let count : Count ← Json.parse text >>= fromJson?
  unless count.ref.valid do throw "invalid counted object reference"
  pure count

def Buffer.object? (buffer : Buffer) (ref : ObjectRef) : Except String (Option Object) := do
  match buffer.changes[key ref]? with
  | none => pure none
  | some none => pure none
  | some (some bytes) =>
      let object ← Object.decode bytes.toByteArray
      unless object.reference == ref do throw "resident object differs from its content key"
      pure (some object)

def Buffer.count? (buffer : Buffer) (ref : ObjectRef) : Except String (Option Nat) := do
  match buffer.changes[countKey ref]? with
  | none | some none => pure none
  | some (some bytes) =>
      let count ← Count.decode bytes
      unless count.ref == ref do throw "resident count differs from its content key"
      pure (some count.incoming)

def Buffer.setCount (buffer : Buffer) (ref : ObjectRef) (incoming : Nat) : Buffer :=
  buffer.set (countKey ref) (some (Count.encode ⟨ref, incoming⟩))

def Buffer.eraseObject (buffer : Buffer) (ref : ObjectRef) : Buffer :=
  (buffer.set (key ref) none).set (countKey ref) none

def changedCount (incoming : Nat) (added : Bool) : Except String Nat :=
  if added then .ok (incoming + 1)
  else if incoming = 0 then .error "incoming object reference count underflow"
  else .ok (incoming - 1)

theorem increment_exact (accepted : changedCount incoming true = .ok next) :
    next = incoming + 1 := by simpa [changedCount] using accepted.symm

theorem decrement_exact (accepted : changedCount incoming false = .ok next) :
    incoming = next + 1 := by
  simp only [changedCount, Bool.false_eq_true, ↓reduceIte] at accepted
  split at accepted
  · contradiction
  · simp only [Except.ok.injEq] at accepted; omega

def collectible (incoming : Nat) : Bool := incoming == 0

theorem collectible_has_no_incoming (accepted : collectible incoming = true) : incoming = 0 := by
  simpa [collectible] using accepted

def Buffer.insert (buffer : Buffer) (object : Object) : Except String Buffer := do
  let ref := object.reference
  let bytes := object.encode.data.toList
  match ← buffer.object? ref with
  | none => pure (buffer.set (key ref) (some bytes))
  | some previous =>
      unless previous = object do throw "immutable object collision in resident run"
      pure buffer

structure Run where
  input : RunJob.Input
  prefixes : List Nat
  filter : RunFilter.Filter
  deriving BEq, DecidableEq

def keyPrefix (key : Radix.Key) : Nat :=
  (key.take 8).foldl (fun value bit => 2 * value + if bit then 1 else 0) 0

theorem key_count_prefix_same (ref : ObjectRef)
    (wide : 8 ≤ (Eggshell.DB.bits ref.id.toUTF8).length) :
    keyPrefix (key ref) = keyPrefix (countKey ref) := by
  simp only [keyPrefix, key, countKey]
  rw [List.take_append_of_le_length wide, List.take_append_of_le_length wide]

def prefixes (changes : DeltaBuffer.Map (List UInt8)) : List Nat :=
  (changes.toList.map fun row => keyPrefix row.1).eraseDups

theorem prefix_present (changes : DeltaBuffer.Map (List UInt8))
    (row : Radix.Key × Option (List UInt8)) (member : row ∈ changes.toList) :
    keyPrefix row.1 ∈ prefixes changes := by
  apply List.mem_eraseDups.mpr
  exact List.mem_map.mpr ⟨row, member, rfl⟩

theorem prefix_filter_accepts (changes : DeltaBuffer.Map (List UInt8))
    (row : Radix.Key × Option (List UInt8)) (member : row ∈ changes.toList) :
    (prefixes changes).contains (keyPrefix row.1) = true := by
  simpa using prefix_present changes row member

theorem run_filter_accepts (changes : DeltaBuffer.Map (List UInt8))
    (row : Radix.Key × Option (List UInt8)) (member : row ∈ changes.toList) :
    (RunFilter.ofKeys (changes.toList.map Prod.fst)).mayContain row.1 = true := by
  apply RunFilter.ofKeys_mayContain
  exact List.mem_map.mpr ⟨row, member, rfl⟩

def Run.valid (run : Run) : Bool :=
  run.input.valid && run.prefixes.all (· < 256) && run.prefixes.length ≤ 256 &&
    run.prefixes.eraseDups.length == run.prefixes.length && run.filter.valid

def Run.mayContainKey (run : Run) (wanted : Radix.Key) : Bool :=
  run.prefixes.contains (keyPrefix wanted) && run.filter.mayContain wanted

def Run.mayContain (run : Run) (ref : ObjectRef) : Bool := run.mayContainKey (key ref)

def runCodec : Wire.Codec Run :=
  (RunJob.inputCodec.product ((Wire.list Wire.natural).product Wire.bits)).iso
    (fun run => (run.input, run.prefixes, run.filter.bits.toList))
    (fun (input, prefixes, bits) => ⟨input, prefixes, ⟨bits.toArray⟩⟩)
    (by intro run; cases run; simp)

structure Retired where
  run : String
  epoch : Nat
  deriving BEq, DecidableEq, ToJson, FromJson

def retiredCodec : Wire.Codec Retired :=
  (Wire.text.product Wire.natural).iso
    (fun retired => (retired.run, retired.epoch))
    (fun (run, epoch) => ⟨run, epoch⟩)
    (by intro retired; cases retired; rfl)

/-- The plan is published before its output files are created. `output` is a
stable recovery identity, while both input runs remain active for readers
until the completed output and retirement records are published together. -/
structure Merge where
  output : String
  newer : Run
  older : Run
  deriving BEq, DecidableEq

def mergeCodec : Wire.Codec Merge :=
  (Wire.text.product (runCodec.product runCodec)).iso
    (fun merge => (merge.output, merge.newer, merge.older))
    (fun (output, newer, older) => ⟨output, newer, older⟩)
    (by intro merge; cases merge; rfl)

structure Catalog where
  runs : List Run := []
  retired : List Retired := []
  merging : Option Merge := none
  queue : Option CandidateLog.Cursor := none
  retirementQueue : Option CandidateLog.Cursor := none
  deriving BEq, DecidableEq

def distinctIds (ids : List String) : Bool := decide ids.Nodup

def Catalog.valid (catalog : Catalog) : Bool :=
  let active := catalog.runs.map (·.input.extent.run)
  let retired := catalog.retired.map (·.run)
  let merging := catalog.merging.toList.map (·.output)
  let queue := catalog.queue.toList.map (·.run)
  let retirementQueue := catalog.retirementQueue.toList.map (·.run)
  catalog.runs.all Run.valid && retired.all RunFile.validDigest &&
    catalog.merging.all (fun (merge : Merge) => RunFile.validDigest merge.output &&
      merge.newer.valid && merge.older.valid && merge.newer != merge.older &&
      catalog.runs.any (fun run => run.input.extent.run == merge.newer.input.extent.run) &&
      catalog.runs.any (fun run => run.input.extent.run == merge.older.input.extent.run)) &&
    catalog.queue.all CandidateLog.Cursor.valid &&
    catalog.retirementQueue.all CandidateLog.Cursor.valid &&
    distinctIds (active ++ retired ++ merging ++ queue ++ retirementQueue)

def catalogTag : String := "eggshell.object.catalog.v10"

/-- The negative filter belongs to one immutable run incarnation.  Keeping it
beside that run writes its fixed-size bits once; catalog publications retain
only a digest-bound link instead of copying every older filter again. -/
def filterPath (directory : System.FilePath) (run : String) : System.FilePath :=
  directory / (run ++ ".filter")

def persistFilter (directory : System.FilePath) (run : String) (filter : RunFilter.Filter) :
    IO Unit := do
  unless RunFile.validDigest run && filter.valid do
    throw (IO.userError "invalid immutable run filter")
  FileSystem.immutableBytes (filterPath directory run) filter.encode.toUTF8

def readFilter (directory : System.FilePath) (run : String) : IO RunFilter.Filter := do
  unless RunFile.validDigest run do throw (IO.userError "invalid immutable run identity")
  let bytes ← FileSystem.boundedBytes (filterPath directory run) 4096
  let some encoded := String.fromUTF8? bytes |
    throw (IO.userError "invalid immutable run filter encoding")
  let filter ← IO.ofExcept (RunFilter.decode encoded)
  unless filter.valid do throw (IO.userError "invalid immutable run filter")
  pure filter

/-- The physical catalog binds each sealed run descriptor by digest instead
of copying its two full key fences into every publication.  The sealed owner
record reconstructs the descriptor on open; this link detects substitution. -/
structure RunLink where
  run : String
  descriptor : String
  prefixes : List Nat
  deriving BEq, DecidableEq, ToJson, FromJson

def descriptorDigest (input : RunJob.Input) (filter : RunFilter.Filter) : String :=
  Blake3.hex (Blake3.digest "eggshell.object.run-descriptor.v2".toUTF8
    [(RunJob.inputCodec.encode input).toByteArray, filter.encode.toUTF8])

def Run.link (run : Run) : RunLink :=
  ⟨run.input.extent.run, descriptorDigest run.input run.filter,
    run.prefixes⟩

def RunLink.valid (link : RunLink) : Bool :=
  RunFile.validDigest link.run && RunFile.validDigest link.descriptor &&
    link.prefixes.all (· < 256) && link.prefixes.length ≤ 256 &&
    link.prefixes.eraseDups.length == link.prefixes.length

def RunLink.accepts (link : RunLink) (run : Run) : Bool := decide (link = run.link)

theorem run_link_binds_input (link : RunLink) (run : Run)
    (accepted : link.accepts run = true) :
    link.run = run.input.extent.run ∧
      link.descriptor = descriptorDigest run.input run.filter ∧
      link.prefixes = run.prefixes := by
  have equal : link = run.link := by simpa [RunLink.accepts] using accepted
  subst link
  simp [Run.link]

structure StoredMerge where
  output : String
  newer : RunLink
  older : RunLink
  deriving BEq, DecidableEq, ToJson, FromJson

structure StoredCatalog where
  format : String := catalogTag
  runs : List RunLink := []
  retired : List Retired := []
  merging : Option StoredMerge := none
  queue : Option CandidateLog.Cursor := none
  retirementQueue : Option CandidateLog.Cursor := none
  deriving BEq, DecidableEq, ToJson, FromJson

def StoredCatalog.valid (catalog : StoredCatalog) : Bool :=
  let active := catalog.runs.map (·.run)
  let retired := catalog.retired.map (·.run)
  let merging := catalog.merging.toList.map (·.output)
  let queue := catalog.queue.toList.map (·.run)
  let retirementQueue := catalog.retirementQueue.toList.map (·.run)
  catalog.format == catalogTag && catalog.runs.all RunLink.valid &&
    catalog.retired.all (RunFile.validDigest ·.run) &&
    catalog.merging.all (fun merge => RunFile.validDigest merge.output &&
      merge.newer.valid && merge.older.valid && merge.newer != merge.older &&
      catalog.runs.contains merge.newer && catalog.runs.contains merge.older) &&
    catalog.queue.all CandidateLog.Cursor.valid &&
    catalog.retirementQueue.all CandidateLog.Cursor.valid &&
    distinctIds (active ++ retired ++ merging ++ queue ++ retirementQueue)

def Catalog.stored (catalog : Catalog) : StoredCatalog := {
  runs := catalog.runs.map Run.link
  retired := catalog.retired
  merging := catalog.merging.map fun merge =>
    ⟨merge.output, merge.newer.link, merge.older.link⟩
  queue := catalog.queue
  retirementQueue := catalog.retirementQueue }

def Catalog.encode (catalog : Catalog) : String := (toJson catalog.stored).compress

def StoredCatalog.decode (text : String) : Except String StoredCatalog := do
  let stored : StoredCatalog ← Json.parse text >>= fromJson?
  unless stored.valid do throw "invalid immutable object catalog format"
  pure stored

def RunLink.open (directory : System.FilePath) (link : RunLink) : IO Run := do
  unless link.valid do throw (IO.userError "invalid immutable run link")
  let filter ← readFilter directory link.run
  let head ← RunFile.readHead directory link.run
  unless head.sealed do throw (IO.userError "catalog linked a mutable object run")
  let .inr root ← RunJob.inspect directory head schema |
    throw (IO.userError "catalog linked an incomplete object run")
  let run : Run := ⟨⟨head.extent, head.ticket.generation, root⟩, link.prefixes, filter⟩
  unless run.valid && link.accepts run do
    throw (IO.userError "sealed object run descriptor differs from its catalog link")
  pure run

/-- Opening is bounded by the active-run cap.  It reads only each sealed
owner/checkpoint descriptor; no row body or graph is reconstructed. -/
def Catalog.decode (directory : System.FilePath) (text : String) : IO Catalog := do
  let stored ← IO.ofExcept (StoredCatalog.decode text)
  let runs ← stored.runs.mapM (RunLink.open directory)
  let merging ← stored.merging.mapM fun merge => do
    let some newer := runs.find? (merge.newer.accepts ·) |
      throw (IO.userError "object merge newer link is missing")
    let some older := runs.find? (merge.older.accepts ·) |
      throw (IO.userError "object merge older link is missing")
    pure (⟨merge.output, newer, older⟩ : Merge)
  let catalog : Catalog :=
    ⟨runs, stored.retired, merging, stored.queue, stored.retirementQueue⟩
  unless catalog.valid do throw (IO.userError "invalid immutable object run catalog")
  pure catalog

theorem valid_runs (catalog : Catalog) (accepted : catalog.valid = true)
    (run : Run) (member : run ∈ catalog.runs) : run.valid = true := by
  simp only [Catalog.valid, Bool.and_eq_true] at accepted
  exact List.all_eq_true.mp accepted.1.1.1.1.1 run member

def Catalog.activeIds (catalog : Catalog) : List String :=
  catalog.runs.map (·.input.extent.run)

def Catalog.owns (catalog : Catalog) (run : String) : Bool :=
  catalog.runs.any (fun active => active.input.extent.run == run) ||
    catalog.retired.any (fun retired => retired.run == run) ||
    catalog.merging.any (fun merge => merge.output == run) ||
    catalog.queue.any (fun queue => queue.run == run) ||
    catalog.retirementQueue.any (fun queue => queue.run == run)

def retiredFrom (epoch : Nat) (before after : List Run) : List Retired :=
  (before.filter fun run => !(after.any fun kept => kept.input.extent.run == run.input.extent.run)).map
    fun run => ⟨run.input.extent.run, epoch⟩

theorem retirement_epoch_deletable (retired current : Nat)
    (advanced : current = retired + 1) : Epoch.deletable retired current 0 = true := by
  simp [Epoch.deletable, advanced]

theorem active_retired_disjoint (catalog : Catalog) (accepted : catalog.valid = true)
    (active : Run) (retired : Retired) (activeMember : active ∈ catalog.runs)
    (retiredMember : retired ∈ catalog.retired) :
    active.input.extent.run ≠ retired.run := by
  simp only [Catalog.valid, Bool.and_eq_true] at accepted
  have unique :
      ((catalog.runs.map (·.input.extent.run) ++ catalog.retired.map (·.run)) ++
        (catalog.merging.toList.map (·.output) ++ catalog.queue.toList.map (·.run) ++
          catalog.retirementQueue.toList.map (·.run))).Nodup := by
    simpa [distinctIds, List.append_assoc] using accepted.2
  have prefixUnique := (List.nodup_append.mp unique).1
  have separated := (List.nodup_append.mp prefixUnique).2.2
  exact separated active.input.extent.run
    (List.mem_map.mpr ⟨active, activeMember, rfl⟩) retired.run
    (List.mem_map.mpr ⟨retired, retiredMember, rfl⟩)

theorem valid_merge_input_ids (catalog : Catalog) (plan : Merge)
    (accepted : catalog.valid = true) (planned : catalog.merging = some plan) :
    plan.newer.input.extent.run ∈ catalog.runs.map (·.input.extent.run) ∧
      plan.older.input.extent.run ∈ catalog.runs.map (·.input.extent.run) := by
  simp only [Catalog.valid, Bool.and_eq_true] at accepted
  have valid := accepted.1.1.1.2
  rw [planned] at valid
  simp only [Option.all, Bool.and_eq_true] at valid
  constructor
  · let ⟨run, member, equal⟩ := List.any_eq_true.mp valid.1.2
    exact List.mem_map.mpr ⟨run, member, by simpa using equal⟩
  · let ⟨run, member, equal⟩ := List.any_eq_true.mp valid.2
    exact List.mem_map.mpr ⟨run, member, by simpa using equal⟩

theorem valid_merge_output_fresh (catalog : Catalog) (plan : Merge)
    (accepted : catalog.valid = true) (planned : catalog.merging = some plan) :
    plan.output ∉ catalog.runs.map (·.input.extent.run) ++ catalog.retired.map (·.run) := by
  simp only [Catalog.valid, Bool.and_eq_true] at accepted
  have unique :
      ((catalog.runs.map (·.input.extent.run) ++ catalog.retired.map (·.run)) ++
        (catalog.merging.toList.map (·.output) ++ catalog.queue.toList.map (·.run) ++
          catalog.retirementQueue.toList.map (·.run))).Nodup := by
    simpa [distinctIds, List.append_assoc] using accepted.2
  have suffix : (catalog.runs.map (·.input.extent.run) ++ catalog.retired.map (·.run)).Nodup ∧
      (catalog.merging.toList.map (·.output) ++ catalog.queue.toList.map (·.run) ++
        catalog.retirementQueue.toList.map (·.run)).Nodup ∧
      ∀ a ∈ catalog.runs.map (·.input.extent.run) ++ catalog.retired.map (·.run),
        ∀ b ∈ catalog.merging.toList.map (·.output) ++ catalog.queue.toList.map (·.run) ++
          catalog.retirementQueue.toList.map (·.run),
          a ≠ b := List.nodup_append.mp unique
  intro member
  have outputMember : plan.output ∈ catalog.merging.toList.map (·.output) := by
    simp [planned]
  exact suffix.2.2 plan.output member plan.output (by simp [outputMember]) rfl

inductive CachedPage where
  | leaf (rows : DeltaBuffer.Map (List UInt8))
  | branch (children : RunDirectory.Branch RunFile.Address)

/-- Directory pages are small and reused on every lookup. Decoded leaves can
be much larger, so they receive an independent, deliberately small budget. -/
def branchCacheEntries : Nat := 64
def leafCacheEntries : Nat := 16

abbrev PageIdentity := String × RunFile.Address

structure PageCache where
  branches : List (PageIdentity × RunDirectory.Branch RunFile.Address) := []
  leaves : List (PageIdentity × DeltaBuffer.Map (List UInt8)) := []
  branchesBounded : branches.length ≤ branchCacheEntries := by
    simp [Eggshell.DB.ObjectRun.branchCacheEntries]
  leavesBounded : leaves.length ≤ leafCacheEntries := by
    simp [Eggshell.DB.ObjectRun.leafCacheEntries]

def PageCache.lookup (cache : PageCache) (identity : PageIdentity) : Option CachedPage :=
  match cache.branches.find? (fun old => old.1 == identity) with
  | some (_, branch) => some (.branch branch)
  | none => (cache.leaves.find? (fun old => old.1 == identity)).map fun (_, rows) => .leaf rows

def PageCache.remember (cache : PageCache) (identity : PageIdentity) : CachedPage → PageCache
  | .branch branch =>
      let branches := ((identity, branch) :: cache.branches.filter
        (fun old => old.1 != identity)).take branchCacheEntries
      ⟨branches, cache.leaves, (by
        simp [branches, branchCacheEntries]
        omega), cache.leavesBounded⟩
  | .leaf rows =>
      let leaves := ((identity, rows) :: cache.leaves.filter
        (fun old => old.1 != identity)).take leafCacheEntries
      ⟨cache.branches, leaves, cache.branchesBounded, (by
        simp [leaves, leafCacheEntries]
        omega)⟩

theorem PageCache.retained_bounded (cache : PageCache) :
    cache.branches.length ≤ branchCacheEntries ∧
      cache.leaves.length ≤ leafCacheEntries :=
  ⟨cache.branchesBounded, cache.leavesBounded⟩

structure Opened where
  directory : System.FilePath
  runs : IO.Ref (List Run)
  readers : IO.Ref (List (String × RunFile.Reader))
  pages : IO.Ref PageCache

def Opened.forget (opened : Opened) (ids : List String) : IO Unit := do
  opened.readers.modify (·.filter fun cached => !(ids.contains cached.1))
  opened.pages.modify fun cache =>
    let branches := cache.branches.filter fun cached => !(ids.contains cached.1.1)
    let leaves := cache.leaves.filter fun cached => !(ids.contains cached.1.1)
    ⟨branches, leaves,
      Nat.le_trans (List.length_filter_le _ _) cache.branchesBounded,
      Nat.le_trans (List.length_filter_le _ _) cache.leavesBounded⟩

def Catalog.open (catalog : Catalog) (directory : System.FilePath) : IO Opened := do
  unless catalog.valid do throw (IO.userError "invalid immutable object run catalog")
  pure ⟨directory, ← IO.mkRef catalog.runs, ← IO.mkRef [], ← IO.mkRef {}⟩

def Opened.reader (opened : Opened) (run : Run) : IO RunFile.Reader := do
  let readers ← opened.readers.get
  if let some (_, reader) := readers.find? (fun cached => cached.1 == run.input.extent.run) then
    return reader
  let reader ← run.input.openCatalog opened.directory
  opened.readers.set ((if readers.length < 64 then readers else readers.drop 1) ++
    [(run.input.extent.run, reader)])
  pure reader

def rowsMap (rows : List (SortedRun.Row (List UInt8))) : DeltaBuffer.Map (List UInt8) :=
  rows.foldl (fun map row => map.insert row.1 row.2) {}

def Opened.load (opened : Opened) (run : Run) (reader : RunFile.Reader)
    (root : RunDirectory.Ref RunFile.Address) : IO CachedPage := do
  let cache ← opened.pages.get
  let identity := (run.input.extent.run, root.address)
  if let some page := cache.lookup identity then return page
  let loaded ← RunDirectory.load valueCodec RunFile.addressCodec reader.read root
  let page := match loaded with
    | .leaf rows => CachedPage.leaf (rowsMap rows)
    | .branch children => .branch children
  opened.pages.set (cache.remember identity page)
  pure page

def Opened.lookup (opened : Opened) (run : Run) (reader : RunFile.Reader)
    (root : RunDirectory.Ref RunFile.Address) (wanted : Radix.Key) : IO (Option (Option (List UInt8))) := do
  match ← opened.load run reader root with
  | .leaf rows => pure rows[wanted]?
  | .branch branch =>
      let child := branch.select wanted
      if _descending : child.depth < root.depth then opened.lookup run reader child wanted
      else throw (IO.userError "cached object run directory height did not decrease")
termination_by root.depth
decreasing_by exact _descending

def Opened.raw? (opened : Opened) (wanted : Radix.Key) : IO (Option (List UInt8)) := do
  for run in ← opened.runs.get do
    unless run.mayContainKey wanted do continue
    let reader ← opened.reader run
    match ← opened.lookup run reader run.input.root wanted with
    | none => pure ()
    | some none => return none
    | some (some bytes) => return some bytes
  pure none

def Opened.get? (opened : Opened) (ref : ObjectRef) : IO (Option Object) := do
  unless ref.valid do throw (IO.userError "invalid immutable object identity")
  let some bytes ← opened.raw? (key ref) | return none
  let object ← IO.ofExcept (Object.decode bytes.toByteArray)
  unless object.reference == ref do
    throw (IO.userError "immutable object run key differs from its content")
  pure (some object)

def Opened.count? (opened : Opened) (ref : ObjectRef) : IO (Option Nat) := do
  unless ref.valid do throw (IO.userError "invalid counted object identity")
  let some bytes ← opened.raw? (countKey ref) | return none
  let count ← IO.ofExcept (Count.decode bytes)
  unless count.ref == ref do throw (IO.userError "object count key differs from its content")
  pure (some count.incoming)

def Opened.get (opened : Opened) (ref : ObjectRef) : IO Object := do
  let some object ← opened.get? ref | throw (IO.userError "immutable object is missing")
  pure object

def Opened.contains (opened : Opened) (ref : ObjectRef) : IO Bool :=
  return (← opened.get? ref).isSome

def flush (writer : RunFile.Writer) (builder : RunDirectory.Builder RunFile.Address)
    (buffer : Buffer) : IO (RunDirectory.Builder RunFile.Address) := do
  if buffer.changes.isEmpty then return builder
  let some page := SortedRun.prepare valueCodec buffer |
    throw (IO.userError "immutable object row page exceeds its physical budget")
  builder.push RunFile.addressCodec writer.append page

/-- Build one immutable sorted run. A row is serialized once into a leaf;
directory construction adds only logarithmic fixed-size pages. -/
def writeAt (directory : System.FilePath) (run : String)
    (changes : DeltaBuffer.Map (List UInt8)) : IO Run := do
  unless !changes.isEmpty do throw (IO.userError "cannot publish an empty immutable object run")
  let initial ← RunFile.createPlanned directory run
  RunFile.withWriter directory initial.ticket fun writer => do
    let mut builder : RunDirectory.Builder RunFile.Address := {}
    let mut buffer : Buffer := empty
    for row in changes.toList do
      let next := buffer.set row.1 row.2
      if SortedRun.tag.length + next.charged + 1 ≤ 65536 then
        buffer := next
      else
        builder ← flush writer builder buffer
        buffer := (empty.set row.1 row.2)
        unless SortedRun.tag.length + buffer.charged + 1 ≤ 65536 do
          throw (IO.userError "one immutable object cannot fit in a run leaf")
    builder ← flush writer builder buffer
    let some root ← builder.finish RunFile.addressCodec writer.append |
      throw (IO.userError "immutable object run has no directory root")
    let input ← RunJob.finish writer schema root
    let run : Run := ⟨input, prefixes changes, RunFilter.ofKeys (changes.toList.map Prod.fst)⟩
    unless run.valid do throw (IO.userError "published immutable run descriptor is invalid")
    persistFilter directory run.input.extent.run run.filter
    pure run

def write (directory : System.FilePath) (changes : DeltaBuffer.Map (List UInt8)) : IO Run := do
  writeAt directory (← RunFile.freshIdentity) changes

def mergeAt (directory : System.FilePath) (output : String) (newer older : Run) : IO Run := do
  let initial ← RunJob.startAt directory output schema newer.input older.input
  let mut head := initial
  let mut completed : Option RunJob.Input := none
  let slices := newer.input.root.pages + older.input.root.pages + 2
  for _ in [:slices] do
    let progress ← RunJob.advance directory schema valueCodec head.ticket 256
    head := progress.head
    if let some input := progress.completed then
      completed := some input
      break
    unless 0 < progress.reads do
      throw (IO.userError "object run merge made no progress")
  let some input := completed | throw (IO.userError "bounded object run merge did not complete")
  RunJob.releaseInputs directory schema head.ticket
  let run : Run := ⟨input, (newer.prefixes ++ older.prefixes).eraseDups,
    RunFilter.union newer.filter older.filter⟩
  unless run.valid do throw (IO.userError "merged immutable run descriptor is invalid")
  persistFilter directory run.input.extent.run run.filter
  pure run

def merge (directory : System.FilePath) (newer older : Run) : IO Run := do
  mergeAt directory (← RunFile.freshIdentity) newer older

def tier (run : Run) : Nat := run.input.root.rows.log2

def mergeCandidate : List Run → Option (Run × Run)
  | [] | [_] => none
  | newer :: older :: rest =>
      if tier older == tier newer then some (newer, older)
      else mergeCandidate (older :: rest)

def replaceAdjacent (newer older output : Run) : List Run → Option (List Run)
  | [] | [_] => none
  | first :: second :: rest =>
      if first == newer && second == older then some (output :: rest)
      else (replaceAdjacent newer older output (second :: rest)).map (first :: ·)

/-- Binary size classes bound the number of small point-read runs. Large
merges are left for resumable maintenance; a hook never starts an unbounded
compaction. -/
structure Compacted where
  runs : List Run
  retired : List String := []

def mergeable (sameTier : Bool) (newer older : Run) : Bool :=
  (!sameTier || tier older == tier newer) &&
    older.input.extent.bytes + newer.input.extent.bytes ≤ 512 * 1024 &&
    older.input.root.rows + newer.input.root.rows ≤ 4096

/-- Merge the first adjacent equal-size pair and leave every newer/older
barrier in place.  An output occupies exactly the pair's former position. -/
def mergeLastAdjacent (directory : System.FilePath) (reserve : String → IO Unit)
    (sameTier : Bool) :
    List Run → IO (Option Compacted)
  | [] | [_] => pure none
  | newer :: older :: rest => do
      match ← mergeLastAdjacent directory reserve sameTier (older :: rest) with
      | some compacted => pure (some {compacted with runs := newer :: compacted.runs})
      | none =>
          if mergeable sameTier newer older then
            let output ← RunFile.freshIdentity
            reserve output
            let merged ← mergeAt directory output newer older
            pure (some ⟨merged :: rest,
              [newer.input.extent.run, older.input.extent.run]⟩)
          else pure none

def insertCompacted (directory : System.FilePath) (reserve : String → IO Unit)
    (run : Run) (runs : List Run) : IO Compacted := do
  let mut runs := run :: runs
  let compacted ← mergeLastAdjacent directory reserve true runs
  let compacted ← match compacted with
    | some compacted => pure (some compacted)
    | none =>
      if 16 < runs.length then
          let forced ← mergeLastAdjacent directory reserve false runs
          pure forced
        else pure none
  match compacted with
  | none => pure ⟨runs, []⟩
  | some compacted => pure compacted

theorem adjacent_carry_keeps_barrier (newer older : Run) (barrier rest : List Run) :
    newer :: older :: barrier ++ rest = [newer, older] ++ barrier ++ rest := by simp

def compactAdded (directory : System.FilePath) (reserve : String → IO Unit)
    (added current : List Run) : IO Compacted := do
  let mut runs := current
  let mut retired := []
  for run in added.reverse do
    let next ← insertCompacted directory reserve run runs
    runs := next.runs
    retired := next.retired ++ retired
  pure ⟨runs, retired⟩

/-- Delete one already epoch-protected canonical run. The per-run guard also
excludes a concurrent hard-link pin. Missing files are accepted because an
interrupted retirement resumes from the durable catalog. -/
def removeRetired (directory : System.FilePath) (run : String) : IO Bool := do
  unless RunFile.validDigest run do throw (IO.userError "invalid retired run identity")
  let lock := directory / (run ++ ".lock")
  if (← FileSystem.symlinkMetadata? lock).isSome then
    let guard ← FileSystem.openRead lock.toString
    unless ← FileSystem.tryReadLock guard true do return false
    try
      for path in [RunFile.path directory run, RunFile.headPath directory run, filterPath directory run,
          CandidateLog.cursorPath directory run] do
        let _ ← FileSystem.removeRegular path.toString
        pure ()
    finally FileSystem.unlockRead guard
    let _ ← FileSystem.removeRegular lock.toString
  else
    for path in [RunFile.path directory run, RunFile.headPath directory run, filterPath directory run,
        CandidateLog.cursorPath directory run] do
      let _ ← FileSystem.removeRegular path.toString
      pure ()
  let ownership := RunJob.ownershipDirectory directory run
  if ← ownership.pathExists then
    let entries ← ownership.readDir
    if entries.isEmpty then IO.FS.removeDir ownership
  pure true

/-- A successful run lookup is the exact immutable object selected by the
content reference; run ordering can affect work but not meaning. -/
def Meaning (resolve : Run → ObjectRef → Option Object)
    (runs : List Run) (ref : ObjectRef) (object : Object) : Prop :=
  object.reference = ref ∧ (runs.findSome? fun run => resolve run ref) = some object

theorem meaning_reference (resolve : Run → ObjectRef → Option Object)
    (runs : List Run) (ref : ObjectRef) (object : Object)
    (found : Meaning resolve runs ref object) : object.reference = ref := found.1

end Eggshell.DB.ObjectRun
