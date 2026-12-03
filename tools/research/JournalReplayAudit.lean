import Eggshell.SynapseJournal
import Eggshell.CanonicalSourceDelivery

open Lean System Eggshell Eggshell.Synapses

private def readJson (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def replayRecord (replay : Journal.Replay) : Json :=
  Json.mkObj [
    ("consumed", toJson replay.consumed), ("usage", toJson replay.usage),
    ("consumers", toJson replay.consumers), ("origins", toJson replay.origins),
    ("pending", toJson replay.pending), ("unknown", toJson replay.unknown),
    ("ambiguousNativeUses", toJson replay.ambiguousNativeUses)]

/-- Count exactly recorded delivery keys and potential repeated owner work.
The input is the journal, not the rendered hook body or a reconstructed receipt. -/
private def inspectKnowledge (path : FilePath) : IO Unit := do
  let source ← DB.PageMap.pin path
  let some journal ← Journal.open? source | throw (IO.userError "missing captured journal")
  let count ← Persistence.Store.getNat journal.get "count"
  let mut starts := 0
  let mut answers := 0
  let mut classified := 0
  let mut keysByKind : Std.HashMap String Nat := {}
  let mut receivedRows : Std.HashSet String := {}
  let mut eventsWithRows := 0
  let mut ownersVisited := 0
  let mut pinnedOwners : Std.HashSet (String × String) := {}
  for ordinal in [:count] do
    let event ← Journal.entry journal ordinal
    let known ← match event.payload with
      | .start _ _ _ known =>
          starts := starts + 1
          if known.canCheckUsage && (← Journal.indexAt? source known).isSome then classified := classified + 1
          pure known
      | .answer _ _ _ known => answers := answers + 1; pure known
      | .finish .. => continue
    let mut shared := false
    for key in known.acknowledged do
      let kind := ((key.splitOn ":").head?).getD ""
      keysByKind := keysByKind.insert kind (keysByKind.getD kind 0 + 1)
      if kind == "c" then
        shared := true
        receivedRows := receivedRows.insert key
    if shared then eventsWithRows := eventsWithRows + 1
    let owners := Journal.ownerKeys known.acknowledged
    let scopes := #[known.source] ++ known.archived.toArray
    for scope in scopes do
      let pin := (toJson scope).compress
      for owner in owners do
        ownersVisited := ownersVisited + 1
        pinnedOwners := pinnedOwners.insert (pin,owner)
  unless (← DB.PageMap.pin source.directory).head == source.head &&
      (← DB.PageMap.pin journal.directory).head == journal.head do
    throw (IO.userError "journal knowledge audit input changed")
  IO.println (Json.mkObj [
    ("sourceRevision", toJson source.head.revision), ("events",toJson count),
    ("starts",toJson starts), ("answers",toJson answers), ("startsWithUsableIndex",toJson classified),
    ("receiptKeysByKind",toJson (keysByKind.toList.mergeSort fun a b => a.1 ≤ b.1)),
    ("eventsWithSharedRows",toJson eventsWithRows), ("uniqueSharedRowKeys",toJson receivedRows.size),
    ("ownerReferences",toJson ownersVisited), ("distinctPinnedOwnerReferences",toJson pinnedOwners.size)]).compress

private def indexFacts (source : DB.PageMap.Snapshot) (storage : DB.Sidecar.Storage)
    (scope : Index.Scope) : IO Json := do
  let some reader ← Index.open? source storage scope | return .null
  let facts ← Index.allFacts reader.index
  unless facts.size == reader.manifest.facts do
    throw (IO.userError "synaptic index count differs from its publication")
  return Json.mkObj [("count",toJson facts.size),("digest",toJson (Index.contentKey facts))]

/-- Check whether a saved omission conflicts with a confirmed shared row at
the recorded pre-read index. A locator or a later publication is insufficient. -/
private def inspectOmissions (path : FilePath) : IO Unit := do
  let source ← DB.PageMap.pin path
  let some journal ← Journal.open? source | throw (IO.userError "missing captured journal")
  let some usage ← Index.open? source .user .usage | throw (IO.userError "missing private usage index")
  let mut fileOmissions := 0
  let mut inspected := 0
  let mut partialCount := 0
  let mut completeCount := 0
  let mut rows := 0
  for fact in ← Index.allFacts usage.index do
    let .used event := fact | continue
    let .file file := event.source.subject | continue
    if event.kind != .omittedThenRead then continue
    fileOmissions := fileOmissions + 1
    let some start ← Journal.lookup? journal "start" event.event.occurrence | continue
    let .start _ _ _ known := start.payload | continue
    let some indexed ← Journal.usageIndex? source known | continue
    let stored ← indexed.lookup (.subject (.file file)) 100000 ((← IO.monoMsNow) + 10000)
    unless stored.complete do throw (IO.userError "incomplete historical original read index")
    let originals := stored.facts.filterMap fun fact => match fact with
      | .read read => if read.occurrence != event.event.occurrence then some read.source else none
      | _ => none
    let delivered := known.acknowledged.filterMap fun key => do
      let ["c", _, number] := key.splitOn ":" | none
      let line ← number.toNat?
      if line == 0 || key != CanonicalSource.Delivery.rowKey ⟨file,line⟩ then none
      else if event.source.first ≤ line && line ≤ event.source.last then
        let range : Range := ⟨file,line,line⟩
        if originals.any (·.contains range) then some range else none
      else none
    let delivered := delivered.eraseDups.toArray
    inspected := inspected + 1
    if !delivered.isEmpty then
      rows := rows + delivered.size
      if covered event.source delivered then completeCount := completeCount + 1
      else partialCount := partialCount + 1
  unless (← DB.PageMap.pin source.directory).head == source.head &&
      (← DB.PageMap.pin journal.directory).head == journal.head &&
      (← DB.PageMap.pin usage.index.directory).head == usage.index.head do
    throw (IO.userError "usage audit input changed")
  IO.println (Json.mkObj [
    ("sourceRevision",toJson source.head.revision),("fileOmissions",toJson fileOmissions),
    ("inspected",toJson inspected),("partialContradictions",toJson partialCount),
    ("completeContradictions",toJson completeCount),("confirmedRows",toJson rows)]).compress

/-- Replay one accepted answering turn without warming or writing any index.
Compare the digests with the same captured inputs and pinned storage heads. -/
def main (args : List String) : IO Unit := do
  if let ["knowledge", path] := args then
    return ← inspectKnowledge (.mk path)
  if let ["omissions", path] := args then
    return ← inspectOmissions (.mk path)
  if let ["facts", path] := args then
    let source ← DB.PageMap.pin (.mk path)
    let shared ← indexFacts source .database .shared
    let usage ← indexFacts source .user .usage
    IO.println (Json.mkObj [("source",toJson source.head),("shared",shared),("usage",usage)]).compress
    return
  let [path] := args | throw (IO.userError "journal_replay_audit TRIAL")
  let root ← IO.FS.realPath (.mk path)
  unless (← Paths.dataRoot) == root / "private" do
    throw (IO.userError "expected the trial's private root")
  let receipt ← readJson (root / "answer-run/usage.json")
  unless receipt.getObjValD "protocolPassed" == toJson true do
    throw (IO.userError "expected an accepted answering turn")
  let scope ← IO.ofExcept (receipt.getObjVal? "scope")
  let session ← IO.ofExcept (scope.getObjValAs? String "threadId")
  let turn ← IO.ofExcept (scope.getObjValAs? String "turnId")
  let source ← DB.PageMap.pin (root / "work.egg")
  let some journal ← Journal.open? source | throw (IO.userError "missing captured journal")
  let some index ← Index.open? source .database .shared | throw (IO.userError "missing warmed shared index")
  let entries ← Journal.turnEntries journal ⟨session, turn⟩
  let finishes := entries.filter fun entry => match entry.payload with
    | .finish .. => true
    | _ => false
  unless !finishes.isEmpty do throw (IO.userError "turn has no saved tool outputs")
  let started ← IO.monoMsNow
  let replay ← Journal.replay source entries (started+180000)
  let elapsed := (← IO.monoMsNow)-started
  unless (← DB.PageMap.pin source.directory).head == source.head &&
      (← DB.PageMap.pin journal.directory).head == journal.head &&
      (← DB.PageMap.pin index.index.directory).head == index.index.head do
    throw (IO.userError "replay inputs changed during the measurement")
  let report := Json.mkObj [
    ("source", toJson source.head), ("journal", toJson journal.head), ("index", toJson index.index.head),
    ("eventDigest", toJson (Index.contentKey entries)), ("events", toJson entries.size),
    ("finishes", toJson finishes.size), ("elapsedMs", toJson elapsed),
    ("resultDigest", toJson (Index.contentKey (replayRecord replay))),
    ("consumed", toJson replay.consumed.size), ("usage", toJson replay.usage.size),
    ("origins", toJson replay.origins.size), ("pending", toJson replay.pending),
    ("unknown", toJson replay.unknown), ("ambiguousNativeUses", toJson replay.ambiguousNativeUses)]
  IO.println report.compress
