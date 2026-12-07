module
public import Eggshell.Retrieval.RetrievalIndex
public import Std.Data.HashMap.Lemmas

@[expose] public section

namespace Eggshell.LexicalReads
open Lean DB Persistence.Store

def firstTable (rows : List PageMap.Row) : Std.HashMap String (Option ByteArray) :=
  rows.foldr (fun row table => table.insert row.1 row.2) {}

theorem firstTable_exact (rows : List PageMap.Row) (name : String) :
    (firstTable rows)[name]? = (rows.find? (fun row => row.1 == name)).map Prod.snd := by
  induction rows with
  | nil => simp [firstTable]
  | cons row rest ih =>
      change ((firstTable rest).insert row.1 row.2)[name]? = _
      rw [Std.HashMap.getElem?_insert, List.find?_cons, ih]
      cases row.1 == name <;> rfl

/-- The sparse table retains the first original full-key value, including
tombstones. Hashes do not replace key equality or original source values. -/
structure View (rows : List PageMap.Row) where
  table : Std.HashMap String (Option ByteArray)
  exact : ∀ name, table[name]? = (rows.find? (fun row => row.1 == name)).map Prod.snd

def View.make (rows : List PageMap.Row) : View rows := ⟨firstTable rows,firstTable_exact rows⟩

def View.value (view : View rows) (name : String) : Option ByteArray := view.table[name]?.join

theorem View.value_exact (view : View rows) (name : String) :
    view.value name = (rows.find? (fun row => row.1 == name)).bind Prod.snd := by
  unfold View.value
  rw [view.exact]
  cases rows.find? (fun row => row.1 == name) <;> rfl

abbrev Captured := Std.HashMap String (Except IO.Error (Option ByteArray))

def failed (names : List String) (error : IO.Error) : Captured :=
  names.foldl (fun values name => values.insert name (.error error)) {}

/-- Visit only the original point paths, sharing their checked page loads.
As in getAt, load before testing fences, and use route even for gaps. Errors
belong to individual keys: speculative IO must not change the first logical
failure or bypass an earlier membership check. No source body is decoded. -/
def getManyAt (snapshot : PageMap.Snapshot) (ref : PageMap.Ref)
    (names : List String) : IO Captured := do
  let loaded : Except IO.Error (PageMap.Loaded ref) ←
    try pure (.ok (← snapshot.load ref)) catch error => pure (.error error)
  match loaded with
  | .error error => return failed names error
  | .ok loaded =>
      let (outside,inside) := names.partition fun name => name < ref.first || ref.last < name
      let mut values : Captured := outside.foldl (fun values name => values.insert name (.ok none)) {}
      match loaded.page with
      | .leaf rows =>
          let view := View.make rows
          for name in inside do values := values.insert name (.ok (view.value name))
      | .branch children =>
          let mut groups : Std.HashMap Nat (PageMap.Ref × List String) := {}
          for name in inside do
            match PageMap.route children name with
            | none => values := values.insert name (.error (IO.userError "empty branch"))
            | some (ordinal,child) =>
                let before := (groups[ordinal]?.map Prod.snd).getD []
                groups := groups.insert ordinal (child,name :: before)
          for (_,child,requested) in groups.toList do
            if _smaller : child.height < ref.height then
              let next ← getManyAt snapshot child requested
              for (name,value) in next.toList do values := values.insert name value
            else
              for name in requested do
                values := values.insert name (.error (IO.userError "index height did not decrease"))
      return values
termination_by ref.height

def batchLimit : Nat := 1024

structure Batch where
  snapshot : PageMap.Snapshot
  names : List String
  bounded : names.length ≤ batchLimit
  values : Captured

/-- A batch is bounded independently of total DB size. It shares the immutable
root, original page authentication and physical counters, without recording
speculative reads as logical memo dependencies. No whole namespace is loaded. -/
def load (snapshot : PageMap.Snapshot) (names : List String) : IO Batch := do
  if bounded : names.length ≤ batchLimit then
    let quiet ← PageMap.QuietReader.make snapshot
    let values ← match snapshot.head.root with
      | none => pure (names.foldl (fun values name => values.insert name (.ok none)) {})
      | some root => getManyAt quiet.snapshot root names
    return ⟨snapshot,names,bounded,values⟩
  else throw (IO.userError "lexical point batch exceeds its key bound")

def Batch.read (batch : Batch) (name : String) : IO (Option ByteArray) := do
  let some captured := batch.values[name]? |
    throw (IO.userError "lexical lookup escaped its requested point batch")
  let value ← match captured with
    | .error error => throw error
    | .ok value => pure value
  batch.snapshot.observe (.point name value)
  return value

theorem Batch.keys_bounded (batch : Batch) : batch.names.length ≤ batchLimit := batch.bounded

structure Metrics where
  preparationMs : Nat := 0
  batches : Nat := 0
  requestedKeys : Nat := 0
  largestBatch : Nat := 0
  postingCalls : Nat := 0
  postingRows : Nat := 0
  postingMs : Nat := 0
  validatedOwners : Nat := 0
  validationHits : Nat := 0
  ordinalHits : Nat := 0
  deriving ToJson

/-- The ordinary source-counter decoder, factored without changing its
missing-value or malformed-tail behavior. -/
def counterValue (data : Option ByteArray) : Except String Nat := do
  let some bytes := data | return 0
  let (value,tail) ← Wire.natural.decode bytes.toList
  unless tail.isEmpty do throw "trailing bytes in DB counter"
  return value

/-- These are the actual retained bytes of all three original checks. A
request-local entry cannot merely assert an ordinal or a live-owner flag. -/
structure OwnerWitness where
  ordinal : Nat
  indexed : Option ByteArray
  member : Option ByteArray
  candidate : Option ByteArray
  indexedExact : payloadSize indexed = .ok ordinal
  memberExact : payloadSize member = .ok ordinal
  candidateExact : counterValue candidate = .ok 1

def OwnerWitness.check? (ordinal : Nat) (indexed member candidate : Option ByteArray) :
    Option OwnerWitness := do
  match indexedExact : payloadSize indexed with
  | .error _ => none
  | .ok original =>
    if same : original = ordinal then
      match memberExact : payloadSize member with
      | .error _ => none
      | .ok current =>
        if sameMember : current = ordinal then
          match candidateExact : counterValue candidate with
          | .ok 1 => some ⟨ordinal,indexed,member,candidate,
              by simpa only [same] using indexedExact,
              by simpa only [sameMember] using memberExact,candidateExact⟩
          | _ => none
        else none
    else none

theorem OwnerWitness.original_checks (witness : OwnerWitness) :
    payloadSize witness.indexed = .ok witness.ordinal ∧
    payloadSize witness.member = .ok witness.ordinal ∧
    counterValue witness.candidate = .ok 1 :=
  ⟨witness.indexedExact,witness.memberExact,witness.candidateExact⟩

def observe (source : PageMap.Snapshot) (receipt : Option String) (metrics : Metrics) : IO Unit :=
  Receipt.observe receipt ("lexical-reads-" ++ source.head.identity) (toJson metrics)

/-- Every check from Reader.posting remains, on original pinned values. Only
requested posting owners are batched; results are consumed in original order.
This creates no Work, Match, Union or completed authority. -/
def postingWith (reader : RetrievalResearch.Index.Reader source)
    (known : IO.Ref (Std.HashMap Nat OwnerWitness))
    (metrics : IO.Ref Metrics)
    (receipt : Option String) (unit : String) : IO (List Nat × Nat) := do
  let started ← IO.monoMsNow
  let some term ← findTerm? reader.index reader.index.get unit | return ([],0)
  let rows ← directory reader.index (key "posting" term.id)
  let count ← getNat reader.index.get (key "frequency" term.id)
  unless rows.length == count do throw (IO.userError "lexical posting frequency disagrees")
  let mut remaining := rows
  while !remaining.isEmpty do
    let selected := remaining.take (batchLimit / 2)
    remaining := remaining.drop (batchLimit / 2)
    let captured ← known.get
    let missing := selected.filter (fun (_,owner) => !captured.contains owner)
    let begin ← IO.monoMsNow
    let indexed ← load reader.index (missing.map fun (_,owner) => key "owner" owner)
    let live ← load source (missing.flatMap fun (_,owner) => [key "member" owner,key "candidate" owner])
    let elapsed := (← IO.monoMsNow)-begin
    metrics.modify fun before => {before with
      preparationMs := before.preparationMs+elapsed
      batches := before.batches+2
      requestedKeys := before.requestedKeys+indexed.names.length+live.names.length
      largestBatch := max before.largestBatch (max indexed.names.length live.names.length)}
    for (ordinal,owner) in selected do
      if let some previous := (← known.get)[owner]? then
        -- Replay the original logical reads, even after a trace reset. A
        -- conflicting posting still observes all three points before its
        -- Boolean rejection, exactly as the original monadic reader does.
        reader.index.observe (.point (key "owner" owner) previous.indexed)
        source.observe (.point (key "member" owner) previous.member)
        source.observe (.point (key "candidate" owner) previous.candidate)
        unless previous.ordinal == ordinal do
          throw (IO.userError "lexical posting names a different live source owner")
        metrics.modify fun before => {before with validationHits := before.validationHits+1}
      else
        let indexBytes ← indexed.read (key "owner" owner)
        let indexValue ← IO.ofExcept (payloadSize indexBytes)
        let memberBytes ← live.read (key "member" owner)
        let memberValue ← IO.ofExcept (payloadSize memberBytes)
        let candidateBytes ← live.read (key "candidate" owner)
        let candidateValue ← getNat (fun _ => pure candidateBytes) (key "candidate" owner)
        unless indexValue == ordinal && memberValue == ordinal && candidateValue == 1 do
          throw (IO.userError "lexical posting names a different live source owner")
        let some checked := OwnerWitness.check? ordinal indexBytes memberBytes candidateBytes |
          throw (IO.userError "lexical owner witness disagrees with its validated bytes")
        known.modify (·.insert owner checked)
        metrics.modify fun before => {before with validatedOwners := before.validatedOwners+1}
  let elapsed := (← IO.monoMsNow)-started
  metrics.modify fun before => {before with
    postingCalls := before.postingCalls+1
    postingRows := before.postingRows+rows.length
    postingMs := before.postingMs+elapsed}
  observe source receipt (← metrics.get)
  return (rows.map Prod.snd,count)

def posting (reader : RetrievalResearch.Index.Reader source) (metrics : IO.Ref Metrics)
    (receipt : Option String) (unit : String) : IO (List Nat × Nat) := do
  postingWith reader (← IO.mkRef {}) metrics receipt unit

structure Query where
  posting : String → IO (List Nat × Nat)
  ordinal : Nat → IO Nat
  report : IO Unit := pure ()

/-- One immutable source/index pair owns this cache. It never crosses a
request boundary. Ranking reuses the member bytes already checked above. -/
def query (reader : RetrievalResearch.Index.Reader source) (receipt : Option String := none) :
    IO Query := do
  let known ← IO.mkRef ({} : Std.HashMap Nat OwnerWitness)
  let metrics ← IO.mkRef ({} : Metrics)
  return {
    posting := postingWith reader known metrics receipt
    ordinal := fun owner => do
      let some checked := (← known.get)[owner]? |
        throw (IO.userError "lexical ordinal was not validated by this request")
      source.observe (.point (key "member" owner) checked.member)
      metrics.modify fun before => {before with ordinalHits := before.ordinalHits+1}
      return checked.ordinal
    report := do observe source receipt (← metrics.get) }

def make (reader : RetrievalResearch.Index.Reader source) (receipt : Option String := none) :
    IO (String → IO (List Nat × Nat)) := do
  return (← query reader receipt).posting

def strictLookup (source : PageMap.Snapshot) (receipt : Option String := none) :
    IO (String → IO (List Nat × Nat)) := do
  if (← getNat source.get "candidates") == 0 then return fun _ => pure ([],0)
  let some reader ← RetrievalResearch.Index.open? source |
    throw (IO.userError "dictionary-free lexical index is pending explicit/background warm")
  make reader receipt

def coarseQuery (source : PageMap.Snapshot) (receipt : Option String := none) : IO Query := do
  if (← getNat source.get "candidates") == 0 then
    return {posting := fun _ => pure ([],0),ordinal := fun _ => throw (IO.userError "empty lexical domain")}
  if let some reader ← RetrievalResearch.Index.open? source then return ← query reader receipt
  return {
    posting := ← RetrievalResearch.Index.coarseLookup source receipt
    ordinal := fun owner => getNat source.get (key "member" owner) }

def coarseLookup (source : PageMap.Snapshot) (receipt : Option String := none) :
    IO (String → IO (List Nat × Nat)) := do
  return (← coarseQuery source receipt).posting

end Eggshell.LexicalReads
