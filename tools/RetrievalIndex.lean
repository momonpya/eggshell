module

public import Eggshell.Persistence
public import Eggshell.DB.Sidecar
public import Eggshell.Receipt
public import Eggshell.PreparedRoot
public import tools.RetrievalGrams
public import tools.FocusWindows

@[expose] public section

namespace Eggshell.RetrievalResearch.Index
open Lean
open Persistence Store

def contract : String := Sha256.hex (
  (include_str "RetrievalGrams.lean").toUTF8 ++
  (include_str "RetrievalCategories.lean").toUTF8 ++
  (include_str "../Eggshell/SearchUnicode.lean").toUTF8 ++
  (include_str "../Eggshell/SearchRank.lean").toUTF8 ++
  (include_str "RetrievalIndex.lean").toUTF8 ++ Plugin.focusWindowContract.toUTF8 ++
  PreparedRoot.implementation.toUTF8)

/-- Source roots are append ordinals; candidate deletion changes population.
Both remain stable across derived query/matcher memo publications. -/
structure Stamp where
  database : String
  authority : String
  roots : Nat
  candidates : Nat
  contract : String
  deriving ToJson, FromJson, BEq, DecidableEq

def stamp (source : Snapshot) : IO Stamp := do
  pure {
    database := source.head.identity, authority := Sha256.hex source.head.authority.toUTF8
    roots := ← getNat source.get "roots", candidates := ← getNat source.get "candidates", contract}

def authority (source : Snapshot) : String :=
  "eggshell.lexical:" ++ source.head.identity ++ ":" ++
    Sha256.hex source.head.authority.toUTF8 ++ ":" ++ contract

def path (source : Snapshot) (storage : DB.Sidecar.Storage) : IO System.FilePath := do
  pure ((← DB.Sidecar.locate source storage).directory / "lexical" / contract / "tree")

def readStamp (index : Snapshot) : IO (Option Stamp) := do
  let some bytes ← index.get "ready" | return none
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid lexical readiness record")
  some <$> IO.ofExcept (fromJson? (← IO.ofExcept (Json.parse text)))

structure Reader (source : Snapshot) where
  index : Snapshot
  expected : Stamp
  storage : DB.Sidecar.Storage

private def checkedReader? (source index : Snapshot) (expected : Stamp) (storage : DB.Sidecar.Storage) :
    IO (Option (Reader source)) := do
  unless (← readStamp index) == some expected &&
      (← getNat index.get "documents") == expected.candidates do return none
  return some ⟨index, expected, storage⟩

@[no_expose] def openAt? (source : Snapshot) (storage : DB.Sidecar.Storage) :
    IO (Option (Reader source)) := do
  let expected ← stamp source
  try
    let workspace ← DB.PageMap.pin (← path source storage)
    unless workspace.head.authority == authority source do return none
    let some index ← PreparedRoot.select? source workspace | return none
    checkedReader? source index expected storage
  catch _ => pure none

/-- The publication lane must have its own complete index. A reader may
borrow the shared index before opening or registering a private overlay. -/
def openFor? (source : Snapshot) (storage : DB.Sidecar.Storage) : IO (Option (Reader source)) := do
  let project ← openAt? source .database
  if project.isSome || storage == .database then return project
  DB.Sidecar.observe source
  openAt? source .user

def open? (source : Snapshot) : IO (Option (Reader source)) :=
  openFor? source .user

def Reader.posting (reader : Reader source) (unit : String) : IO (List Nat × Nat) := do
  let some term ← findTerm? reader.index reader.index.get unit | return ([], 0)
  let rows ← directory reader.index (key "posting" term.id)
  let count ← getNat reader.index.get (key "frequency" term.id)
  unless rows.length == count do throw (IO.userError "lexical posting frequency disagrees")
  for (ordinal, owner) in rows do
    let indexed ← IO.ofExcept (payloadSize (← reader.index.get (key "owner" owner)))
    let live ← IO.ofExcept (payloadSize (← source.get (key "member" owner)))
    unless indexed == ordinal && live == ordinal &&
        (← getNat source.get (key "candidate" owner)) == 1 do
      throw (IO.userError "lexical posting names a different live source owner")
  pure (rows.map Prod.snd, count)

structure FocusTerms where
  owner : List String
  windows : List (List String)
  deriving BEq

def focusTermCodec : DB.Wire.Codec (List (List Nat)) :=
  DB.Wire.list (DB.Wire.list DB.Wire.natural)

theorem focus_term_codec_exact (windows : List (List Nat)) (tail : List UInt8) :
    focusTermCodec.decode (focusTermCodec.encode windows ++ tail) = .ok (windows,tail) :=
  focusTermCodec.roundtrip windows tail

def Reader.queryTerms (reader : Reader source) (question : String) :
    IO (Std.HashMap Nat String) := do
  let mut found := {}
  for term in SearchRank.terms question do
    if let some original ← findTerm? reader.index reader.index.get term then
      found := found.insert original.id original.spelling
  return found

private def Reader.focusTermsAt? (reader : Reader basis) (source : Snapshot)
    (query : Std.HashMap Nat String) (owner : Nat) : IO (Option FocusTerms) := do
  let some indexed ← reader.index.get (key "owner" owner) | return none
  unless (← source.get (key "member" owner)) == some indexed &&
      (← getNat source.get (key "candidate" owner)) == 1 do return none
  let ownerBytes ← readChunks reader.index reader.index.get "ownerTerms" owner
  let (ownerTerms, ownerTail) ← IO.ofExcept ((DB.Wire.list DB.Wire.natural).decode ownerBytes.data.toList)
  let windowBytes ← readChunks reader.index reader.index.get "focusTerms" owner
  let (windows, windowTail) ← IO.ofExcept (focusTermCodec.decode windowBytes.data.toList)
  unless ownerTail.isEmpty && windowTail.isEmpty && !windows.isEmpty do return none
  let project := fun terms => hashDistinct (terms.filterMap (fun id => query[id]?))
  return some ⟨project ownerTerms,windows.map project⟩

structure FocusBasis (source : Snapshot) where
  basis : Snapshot
  reader : Reader basis
  lineage : SourceDelta.Lineage basis.head source.head
  changed : Std.HashSet Nat

theorem FocusBasis.same_database (view : FocusBasis source) :
    view.basis.head.identity = source.head.identity := view.lineage.same_identity

theorem FocusBasis.no_future_publication (view : FocusBasis source) :
    view.basis.head.revision ≤ source.head.revision := view.lineage.revision_le

/-- Background warm can overtake a pinned request. Prefer the newest earlier
   named view from the same bounded catalogue in that case. -/
private def priorFocusView? (source catalogue : Snapshot) : IO (Option PreparedRoot.View) := do
  let usable := fun (view : PreparedRoot.View) =>
    view.source.revision < source.head.revision && source.head.revision - view.source.revision ≤ 128
  let some latest ← PreparedRoot.read? catalogue "latest" | return none
  if latest.source.revision < source.head.revision then return (some latest).filter usable
  catalogue.foldRange ⟨"view:", "view;"⟩ (fun best row => do
    let some raw := row.2 | return best
    let view ← PreparedRoot.decode raw
    if row.1 == PreparedRoot.key view.source && usable view &&
        !best.any (fun prior => view.source.revision ≤ prior.source.revision) then
      return some view
    return best) (none : Option PreparedRoot.View)

/-- An earlier exact root supplies only per-owner terms. The pinned target
still supplies membership, and the authenticated delta excludes changed rows.
Population and frequencies are computed afresh from the admitted owners. -/
private def priorFocusBasis? (source : Snapshot) (storage : DB.Sidecar.Storage) :
    IO (Option (FocusBasis source)) := do
  try
    let some workspace ← DB.PageMap.open? (← path source storage) | return none
    unless workspace.head.authority == authority source do return none
    let some catalogue ← DB.PageMap.open? (PreparedRoot.path workspace) | return none
    unless catalogue.head.authority == PreparedRoot.authority source.head workspace.head do return none
    let some view ← priorFocusView? source catalogue | return none
    let some delta ← SourceDelta.read? source view.source | return none
    let some history ← DB.PageMap.HistoryReader.make? source view.source | return none
    let some index ← DB.PageMap.HistoryReader.make? workspace view.index | return none
    let some reader ← checkedReader? history.snapshot index.snapshot
      (← stamp history.snapshot) storage | return none
    return some ⟨history.snapshot, reader, by rw [history.pinned]; exact delta.lineage,
      .ofList delta.owners⟩
  catch _ => pure none

@[no_expose] def focusBasis? (source : Snapshot) (usePrior : Bool) : IO (Option (FocusBasis source)) := do
  if let some reader ← open? source then return some ⟨source,reader,.same _,{}⟩
  if !usePrior then return none
  if let some prior ← priorFocusBasis? source .database then return some prior
  priorFocusBasis? source .user

/-- One pinned dictionary lookup per query term and project. The projected
rows contain only query terms, so document frequencies can still be counted
over the current admitted Work neighborhood. -/
@[no_expose] def focusTermsFor (source : Snapshot) (question : String) (owners : Array (Nat × Nat))
    (usePrior := false) (receipt : Option String := none) :
    IO (Std.HashMap Nat FocusTerms) := do
  if owners.isEmpty then return {}
  let some view ← focusBasis? source usePrior | return {}
  let query ← view.reader.queryTerms question
  let mut found := {}
  for (id,owner) in owners do
    if view.changed.contains owner then continue
    if let some terms ← try view.reader.focusTermsAt? source query owner catch _ => pure none then
      found := found.insert id terms
  if view.basis.head.revision < source.head.revision then
    Receipt.observe receipt ("prior-focus-lexical-" ++ source.head.identity) (Json.mkObj [
      ("basisRevision", toJson view.basis.head.revision), ("readRevision", toJson source.head.revision),
      ("changedOwners", toJson view.changed.size), ("requested", toJson owners.size),
      ("reused", toJson found.size)])
  return found

def ready (source : Snapshot) (storage : DB.Sidecar.Storage := .user) : IO Bool := do
  if (← getNat source.get "candidates") == 0 then return true
  pure (← openFor? source storage).isSome

def status (source : Snapshot) : IO Json := do
  let expected ← stamp source
  pure (Json.mkObj [("contract", toJson contract), ("stamp", toJson expected),
    ("ready", toJson (← ready source))])

/-- Hybrid nominations require complete lexical as well as numerical input.
A missing/partial index is pending, never a completed empty ranking. -/
def strictLookup (source : Snapshot) : IO (String → IO (List Nat × Nat)) := do
  if (← getNat source.get "candidates") == 0 then return fun _ => pure ([], 0)
  let some reader ← open? source |
    throw (IO.userError "dictionary-free lexical index is pending explicit/background warm")
  pure reader.posting

def strictPosting (source : Snapshot) (unit : String) : IO (List Nat × Nat) := do
  (← strictLookup source) unit

/-- Cold-index delivery uses existing original-unit postings as coarse advice.
It does not repair the index or claim the new normalized ranking is complete.
Normal operation requires warm; width/case aliases are guaranteed by that
complete index, not by this degraded original-unit path. -/
def originalPosting (source : Snapshot) (unit : String) : IO (List Nat × Nat) := do
  let text := String.ofList (unit.toList.drop 1)
  let units := (LogicalText.logical text).units.map (·.text)
  let mut matched : Option (Std.HashSet Nat) := none
  for part in units do
    let ids := Std.HashSet.ofList (← Store.postings source part)
    matched := some (match matched with | none => ids | some before => before.filter ids.contains)
  let ids ← (matched.getD {}).toList.filterM fun id => do
    pure ((← source.get (key "member" id)).isSome &&
      (← getNat source.get (key "candidate" id)) == 1)
  pure (ids, ids.length)

def coarseLookup (source : Snapshot) (receipt : Option String := none) :
    IO (String → IO (List Nat × Nat)) := do
  if (← getNat source.get "candidates") == 0 then return fun _ => pure ([], 0)
  if let some reader ← open? source then return reader.posting
  Receipt.observe receipt ("lexical-index-" ++ source.head.identity) (Json.mkObj [
    ("status", toJson "pending"), ("route", toJson "original-unit-postings"),
    ("database", toJson source.head.identity), ("contract", toJson contract)])
  pure (originalPosting source)

def reverseTerms (writer : DB.PageMap.Writer) (owner : Nat) : IO (List Nat) := do
  let bytes ← readChunks (← writer.snapshot) writer.get "ownerTerms" owner
  let (terms, tail) ← IO.ofExcept ((DB.Wire.list DB.Wire.natural).decode bytes.toList)
  unless tail.isEmpty && hashDistinct terms == terms do throw (IO.userError "invalid lexical reverse index")
  pure terms

def retract (writer : DB.PageMap.Writer) (owner ordinal : Nat) : IO Unit := do
  for (term, index) in (← reverseTerms writer owner).zipIdx do
    let count ← getNat writer.get (key "frequency" term)
    if count == 0 then throw (IO.userError "lexical frequency underflow")
    putNat writer (key "frequency" term) (count - 1)
    writer.put (key (key "posting" term) ordinal) none
    if index % 256 == 255 then writer.flush
  writer.put (key "owner" owner) none

def add (writer : DB.PageMap.Writer) (source : Snapshot) (document : SearchDocument)
    (ordinal : Nat) : IO Bool := do
  let retained ← writer.get (key "ownerTerms" document.owner)
  let terms ← if retained.isSome then reverseTerms writer document.owner else do
    let reader ← NodeReader.new source
    let owner ← reader.outcome (← reader.locateOutcome document.owner)
    let intern : Intern := ⟨writer, ← IO.mkRef {}⟩
    let remembered ← IO.mkRef ({} : Std.HashMap String Nat)
    let termId := fun unit => do
      let known ← remembered.get
      if let some id := known[unit]? then return id
      let id ← intern.term unit
      remembered.set (known.insert unit id)
      if known.size % 256 == 255 then writer.flush
      return id
    let text := searchText owner
    let windows := SearchRank.windows text
    unless windows.map windowKey == document.windows do
      throw (IO.userError "lexical focus windows differ from their original positions")
    let workChars := ((text? owner.work).getD "").length
    let terms ← (tokens text).mapM termId
    let focus ← windows.zipIdx.mapM fun (window, index) =>
      (SearchRank.terms (Plugin.evidenceWindowText workChars index window)).mapM termId
    putChunks writer "focusTerms" document.owner (focusTermCodec.encode focus).toByteArray
    pure terms
  for (term, index) in terms.zipIdx do
    putNat writer (key "frequency" term) ((← getNat writer.get (key "frequency" term)) + 1)
    putNat writer (key (key "posting" term) ordinal) document.owner
    if index % 256 == 255 then writer.flush
  putChunks writer "ownerTerms" document.owner ((DB.Wire.list DB.Wire.natural).encode terms).toByteArray
  putNat writer (key "owner" document.owner) ordinal
  pure retained.isNone

structure Result where
  stamp : Stamp
  added : Nat := 0
  removed : Nat := 0
  hydrated : Nat := 0
  batches : Nat := 0
  mode : String := "warm"
  examinedOwners : Nat := 0
  deriving ToJson

def readBasis (index : Snapshot) : IO (Option DB.PageMap.Head) := do
  let some bytes ← index.get "basis" | return none
  unless bytes.size ≤ 16384 do throw (IO.userError "oversized lexical basis")
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid lexical basis encoding")
  some <$> IO.ofExcept (Json.parse text >>= fromJson?)

def documentOrdinals (source : Snapshot) (documents : List SearchDocument) :
    IO (List (SearchDocument × Nat)) :=
  documents.mapM fun document => do
    pure (document, ← getNat source.get (key "member" document.owner))

structure EditPlan where
  removed : List (Nat × Nat)
  added : List (SearchDocument × Nat)
  live : Std.HashMap Nat Nat
  fullScan : Bool
  examinedOwners : Nat

def edits (before : List (Nat × Nat)) (after : List (SearchDocument × Nat))
    (fullScan : Bool) (examinedOwners : Nat) : EditPlan :=
  let live := Std.HashMap.ofList (after.map fun (document, ordinal) => (document.owner, ordinal))
  let known := Std.HashMap.ofList before
  ⟨before.filter (fun (owner, ordinal) => live[owner]? != some ordinal),
    after.filter (fun (document, ordinal) => known[document.owner]? != some ordinal),
    live,fullScan,examinedOwners⟩

/-- An authenticated source delta localizes changes to these owners. The
completed workspace supplies the old population and reverse postings. -/
def deltaEdits (source initial : Snapshot) (expected : Stamp) : IO (Option EditPlan) := do
  let some stampBefore ← readStamp initial | return none
  let some basis ← readBasis initial | return none
  let some delta ← SourceDelta.read? source basis | return none
  let some history ← DB.PageMap.HistoryReader.make? source basis | return none
  let before := history.snapshot
  unless (← stamp before) == stampBefore &&
      (← getNat initial.get "documents") == stampBefore.candidates do return none
  let old ← documentOrdinals before (← SourceDelta.documents before delta.owners)
  let fresh ← documentOrdinals source (← SourceDelta.documents source delta.owners)
  let oldOrdinals := old.map fun (document, ordinal) => (document.owner, ordinal)
  let known := Std.HashMap.ofList oldOrdinals
  for owner in delta.owners do
    let recorded ← initial.get (key "owner" owner)
    let actual ← IO.ofExcept <| recorded.mapM (fun bytes => payloadSize (some bytes))
    unless actual == known[owner]? do return none
  let plan := edits oldOrdinals fresh false delta.owners.length
  unless stampBefore.candidates + plan.added.length ==
      expected.candidates + plan.removed.length do return none
  return some plan

/-- Explicit maintenance only. Read hooks never create or repair an index.
Page batches bound the writer's pending edits; a single durable head covers
all postings and readiness. The previous completed view remains readable. -/
def warm (source : Snapshot) (storage : DB.Sidecar.Storage) : IO Result := do
  let expected ← stamp source
  if expected.candidates == 0 then return {stamp := expected}
  if let some known ← openFor? source storage then
    return {stamp := known.expected}
  DB.Sidecar.withIndexClaim (DB.Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let folder ← DB.Sidecar.childDirectory sidecar.directory "lexical"
    let folder ← DB.Sidecar.childDirectory folder contract
    let target := folder / "tree"
    let initial ← if ← target.pathExists then DB.PageMap.pin target
      else DB.PageMap.create target (authority source)
    unless initial.head.authority == authority source do throw (IO.userError "foreign lexical index")
    if (← readBasis initial) == some source.head && (← readStamp initial) == some expected &&
        (← getNat initial.get "documents") == expected.candidates then
      PreparedRoot.publish source initial
      return {stamp := expected}
    let plan ← match ← deltaEdits source initial expected with
      | some plan => pure plan
      | none => do
        let wanted ← documentOrdinals source (← searchDocuments source)
        let previous ← directory initial "owner"
        pure (edits previous wanted true wanted.length)
    let (hydrated,completed,_) ← DB.PageMap.withWriter initial fun writer => do
      for ((owner, ordinal), position) in plan.removed.zipIdx do
        retract writer owner ordinal
        if position % 32 == 31 then writer.flush
      let mut hydrated := 0
      for ((document, ordinal), position) in plan.added.zipIdx do
        if ← add writer source document ordinal then hydrated := hydrated + 1
        if position % 32 == 31 then writer.flush
      if plan.fullScan then
        writer.flush
        let staged ← writer.snapshot
        let observed ← directory {staged with head := {staged.head with root := ← writer.root.get}} "owner"
        unless observed.length == expected.candidates &&
            observed.all (fun (owner, ordinal) => plan.live[owner]? == some ordinal) do
          throw (IO.userError "lexical index does not cover the complete source catalogue")
      putNat writer "documents" expected.candidates
      writer.put "basis" (some (toJson source.head).compress.toUTF8)
      writer.put "ready" (some (toJson expected).compress.toUTF8)
      return hydrated
    PreparedRoot.publish source {initial with head := completed}
    let batches := (plan.removed.length+31)/32 + (plan.added.length+31)/32
    let mode := if plan.fullScan then "full-source" else "publication-delta"
    return {
      stamp := expected, added := plan.added.length, removed := plan.removed.length,
      hydrated, batches, mode, examinedOwners := plan.examinedOwners }) storage

end Eggshell.RetrievalResearch.Index
