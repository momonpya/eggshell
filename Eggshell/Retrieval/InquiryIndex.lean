module

public import Eggshell.DB.PreparedRoot

@[expose] public section

namespace Eggshell.InquiryIndex
open Lean DB Persistence.Store

def authority (source : Snapshot) : String :=
  "eggshell.source-inquiries:" ++ source.head.identity ++ ":" ++ Sha256.hex source.head.authority.toUTF8

def folder (source : Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "source-inquiries"

def basis? (index : Snapshot) : IO (Option PageMap.Head) := do
  let some raw ← index.get "basis" | return none
  unless raw.size ≤ 16384 do throw (IO.userError "oversized inquiry index basis")
  let some text := String.fromUTF8? raw | throw (IO.userError "invalid inquiry index basis")
  some <$> IO.ofExcept (Json.parse text >>= fromJson?)

def openAt? (source : Snapshot) (storage : Sidecar.Storage) : IO (Option Snapshot) := do
  let some index ← Sidecar.openIndex? (← folder source storage) | return none
  unless index.head.authority == authority source do return none
  let some prepared ← PreparedRoot.select? source index | return none
  let some cut ← basis? prepared | return none
  if cut == source.head || (← SourceDelta.sameSources source cut) then
    return some prepared
  return none

def open? (source : Snapshot) : IO (Option Snapshot) := do
  try
    if let some project ← openAt? source .database then return some project
    openAt? source .user
  catch _ => return none

def live (source : Snapshot) (id : Nat) : IO Bool := do
  return (← source.get (key "member" id)).isSome

def atom (source : Snapshot) (id limit : Nat) : IO (Option String) := do
  unless (← readFrame source source.get id).frame == .atom do return none
  let size ← getNat source.get (key "body" id)
  unless size ≤ limit do return none
  return String.fromUTF8? (← source.readPayload (key "body" id))

structure Turn where
  session : Nat
  turn : Nat
  prompt : Nat
  all : Nat

def receiptFields? (source : Snapshot) (id : Nat) : IO (Option (List Nat)) := do
  let .apply .receipt refs := (← readFrame source source.get id).frame | return none
  return exactIds refs

def occurrence? (frame : NodeFrame) : Option (List Nat × List Nat) :=
  match frame with
  | .apply .occurrence refs => Relation.splitOccurrence refs
  | _ => none

/-- Receipt positions are checked against the original turn and live All
relation. Only shallow frames are needed for the parent answer. -/
def readTurn (source : Snapshot) (id : Nat) : IO (Option Turn) := do
  let some [session, turn, prompt, result, owner, decomposition, marker] ←
    receiptFields? source id | return none
  let interrupted := (← atom source marker 40) == some "interrupted before final response"
  let all := if interrupted then owner else decomposition
  unless ← live source all do return none
  let some header := AllHeader.fromFrame? (← readFrame source source.get all) | return none
  unless header.parent == prompt do return none
  unless interrupted do
    unless ← live source owner do return none
    let some parent := OutcomeHeader.fromFrame? (← readFrame source source.get owner) | return none
    unless parent.work == prompt && parent.outcome == result do return none
    let observed ← parent.observations.anyM fun ref => do
      let frame := (← readFrame source source.get ref).frame
      let some ([work, answer], [s, t, location]) := occurrence? frame | return false
      if work == prompt && answer == result && s == session && t == turn then
        return (← readFrame source source.get location).frame == .atom
      return false
    unless observed do return none
  return some ⟨session, turn, prompt, all⟩

def Turn.observes (turn : Turn) (work outcome : Nat) (frame : NodeFrame) : Option Nat :=
  match occurrence? frame with
  | some ([output, invoked], [session, id, use]) =>
      if output == outcome && invoked == work && session == turn.session && id == turn.turn
      then some use else none
  | _ => none

theorem Turn.observation_has_original (turn : Turn) (work outcome use : Nat) (frame : NodeFrame)
    (matched : turn.observes work outcome frame = some use) :
    occurrence? frame = some ([outcome, work], [turn.session, turn.turn, use]) := by
  unfold observes at matched
  split at matched
  · rename_i output invoked session id observed eq
    split at matched
    · rename_i valid
      simp only [Bool.and_eq_true, beq_iff_eq] at valid
      injection matched with same
      simpa [valid.1.1.1, valid.1.1.2, valid.1.2, valid.2, same] using eq
    · contradiction
  · contradiction

def hasOriginalFile (records : List SourceEvidence.Record) : Bool :=
  records.any (fun record => record.files.any (·.content.isSome))

theorem hasOriginalFile_iff (records : List SourceEvidence.Record) :
    hasOriginalFile records = true ↔
      ∃ record ∈ records, ∃ file ∈ record.files, file.content.isSome = true := by
  simp [hasOriginalFile, List.any_eq_true]

/-- Resolve native originals in this turn. Only owners with a fingerprinted
file can feed the coordinate-bearing inquiry route. -/
def readFileOwners (source : Snapshot) (receipt : Nat) (withinTime : IO Bool) :
    IO (Array Nat) := do
  unless ← live source receipt do return #[]
  let some turn ← readTurn source receipt | return #[]
  let some all := AllHeader.fromFrame? (← readFrame source source.get turn.all) | return #[]
  unless all.children.length ≤ 128 do return #[]
  let reader ← NodeReader.new source
  let mut selected := #[]
  let mut examined := 0
  for work in all.children.eraseDups do
    for (_, owner) in (← directory source (key "searchWork" work)) do
      if examined ≥ 512 || !(← withinTime) then return #[]
      examined := examined + 1
      let located ← locateOutcome source owner
      unless located.header.work == work do
        throw (IO.userError "inquiry Work posting changed its original Work")
      let found ← located.header.observations.anyM fun ref => do
        let frame := (← readFrame source source.get ref).frame
        let some use := turn.observes work located.header.outcome frame | return false
        let size ← getNat source.get (key "body" use)
        return size > 0 && (← readFrame source source.get use).frame == .atom
      unless found do continue
      if hasOriginalFile (← reader.sources owner) then
        if selected.size == 8 then return #[]
        selected := selected.push owner
  return selected

def readOwners (source : Snapshot) (receipt deadline : Nat) : IO (Array Nat) :=
  readFileOwners source receipt ((· < deadline) <$> IO.monoMsNow)

def retract (writer : PageMap.Writer) (snapshot : Snapshot) (id ordinal : Nat) : IO Unit := do
  let reverseKey := key "terms" id
  let bytes ← readChunks snapshot writer.get "terms" id
  let (terms, tail) ← IO.ofExcept ((Wire.list Wire.natural).decode bytes.toList)
  unless tail.isEmpty && terms.eraseDups == terms do throw (IO.userError "invalid inquiry reverse terms")
  for term in terms do
    let count ← getNat writer.get (key "frequency" term)
    if count == 0 then throw (IO.userError "inquiry frequency underflow")
    putNat writer (key "frequency" term) (count-1)
    writer.put (key (key "posting" term) ordinal) none
  writer.put (key "receipt" id) none
  let size ← getNat writer.get reverseKey
  writer.put reverseKey none
  for i in [:((size+4095)/4096)] do
    writer.put (key reverseKey i) none

def add (writer : PageMap.Writer) (id ordinal : Nat) (prompt : String) : IO Unit := do
  let intern : Intern := ⟨writer, ← IO.mkRef {}⟩
  let terms ← (SearchRank.terms prompt).mapM intern.term
  putChunks writer "terms" id ((Wire.list Wire.natural).encode terms).toByteArray
  putNat writer (key "receipt" id) ordinal
  for term in terms do
    let count ← getNat writer.get (key "frequency" term)
    putNat writer (key "frequency" term) (count+1)
    putNat writer (key (key "posting" term) ordinal) id

structure Refresh where
  mode : String
  examined : Nat := 0
  added : Nat := 0
  removed : Nat := 0
  receipts : Nat
  deriving ToJson

/-- The workspace is updated through authenticated publication changes.
Retained readers remain on an exact prepared root. -/
def refresh (source : Snapshot) (storage : Sidecar.Storage) : IO Refresh := do
  if let some ready ← openAt? source storage then
    return {mode := "ready", receipts := ← getNat ready.get "documents"}
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let path := sidecar.directory / "source-inquiries"
    let index ← match ← PageMap.open? path with
      | some value => pure value
      | none => PageMap.create path (authority source)
    unless index.head.authority == authority source do throw (IO.userError "foreign inquiry index")
    let previous ← basis? index
    if previous.any (fun before => before.revision > source.head.revision) then
      throw (IO.userError "newer inquiry index already published")
    let delta ← match previous with
      | none => pure none
      | some before => (·.map (·.owners)) <$> SourceDelta.read? source before
    let changed ← match delta with
      | some ids => pure ids
      | none => do
          let current ← rootIds source
          let old ← (·.map Prod.fst) <$> directory index "receipt"
          pure (hashDistinct (current ++ old))
    let (result, published, _) ← PageMap.withWriter index fun writer => do
      let mut added := 0
      let mut removed := 0
      for (receipt, pos) in changed.zipIdx do
        let keyName := key "member" receipt
        let liveOrdinal ← IO.ofExcept ((← source.get keyName).mapM fun raw => payloadSize (some raw))
        let existing ← IO.ofExcept ((← writer.get (key "receipt" receipt)).mapM fun raw => payloadSize (some raw))
        if existing != liveOrdinal then
          if let some ordinal := existing then
            retract writer (← writer.snapshot) receipt ordinal
            removed := removed + 1
          if let some ordinal := liveOrdinal then
            if let some fields ← receiptFields? source receipt then
              if let [_, _, prompt, _, _, _, _] := fields then
                if let some text ← atom source prompt 65536 then
                  unless (← readFileOwners source receipt (pure true)).isEmpty do
                    add writer receipt ordinal text
                    added := added + 1
        if pos % 32 == 31 then writer.flush
      let previousCount ← getNat writer.get "documents"
      unless removed ≤ previousCount do throw (IO.userError "inquiry document count underflow")
      let count := previousCount-removed+added
      putNat writer "documents" count
      writer.put "basis" (some (toJson source.head).compress.toUTF8)
      let mode := if delta.isSome then "publication-delta" else "full-source"
      return (⟨mode, changed.length, added, removed, count⟩ : Refresh)
    PreparedRoot.publish source {index with head := published}
    return result) storage

def checkDeadline (deadline : Nat) : IO Unit := do
  unless (← IO.monoMsNow) < deadline do throw (IO.userError "inquiry lookup expired")

/-- Score source-bearing inquiry postings in original DB/root order. Repeated
inquiries without a recorded file cannot exhaust the shortlist. -/
def shortlist (sources : Array Snapshot) (question : String) (deadline : Nat) :
    IO (List (Nat × Nat)) := do
  let mut population := 0
  let mut frequencies : Std.HashMap String Nat := {}
  let mut matching : Std.HashMap (Nat × Nat) (Nat × List String) := {}
  let terms := SearchRank.terms question
  for (source, position) in sources.toList.zipIdx do
    checkDeadline deadline
    let some index ← open? source | continue
    population := population + (← getNat index.get "documents")
    for unit in terms do
      checkDeadline deadline
      let some term ← findTerm? index index.get unit | continue
      let count ← getNat index.get (key "frequency" term.id)
      if count > 4096 then continue
      let rows ← directory index (key "posting" term.id)
      unless rows.length == count do throw (IO.userError "inquiry posting frequency disagrees")
      frequencies := frequencies.insert unit (frequencies.getD unit 0 + count)
      for (ordinal, receipt) in rows do
        checkDeadline deadline
        let name := (position,receipt)
        let entry := matching.getD name (ordinal,[])
        unless ordinal == entry.1 do throw (IO.userError "inquiry postings disagree on source order")
        matching := matching.insert name (ordinal,unit::entry.2)
        if matching.size > 8192 then return []
  let rows := matching.toList.mergeSort fun (a, ao, _) (b, bo, _) =>
    a.1 < b.1 || (a.1 == b.1 && ao ≤ bo)
  let order := SearchRank.rankRows question rows (fun row term => row.2.2.contains term)
    (frequencies.getD · 0) false population
  return (order.take 8).filterMap fun position => rows[position]?.map (·.1)

end Eggshell.InquiryIndex
