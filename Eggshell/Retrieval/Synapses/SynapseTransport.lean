module

public import Eggshell.Retrieval.Synapses.SynapseRecommend

@[expose] public section

namespace Eggshell.Synapses.Transport
open Lean Persistence.Store _root_.Eggshell.Synapses.Extraction Recommend

structure Owner where
  database : String
  original : OutcomeEdge
  provenance : List SourceEvidence.Record

def Owner.document (owner : Owner) : Except String Document := do
  return {
    owner := Persistence.selectionKey owner.original.relation
    work := Persistence.selectionKey owner.original.work
    workText := text? owner.original.work
    source := text? owner.original.outcome
    native := owner.original.observations.any
      (Relation.observesOutcomeWork owner.original.outcome owner.original.work)
    occurrences := Provenance.identities owner.original
    files := ← fileMap (owner.provenance.toArray.map toJson) }

structure OutputRange where
  priority : Nat
  first : Nat
  limit : Nat
  path : Option (List JsonScalars.Segment)
  deriving BEq

structure LocatedOwner where
  owner : OutcomeEdge
  document : Document
  located : Array Located
  outputs : Array (LocatedOutput document)
  originalRanges : Thunk (Array (Range × OutputRange))

structure Observation where
  database : String
  owner : String
  work : String
  occurrence : Occurrence
  age : ObservationAge.Assessment
  metadataFailure : Option String := none
  deriving ToJson

structure Plan where
  results : Array Recommend.Result := #[]
  owners : Array LocatedOwner := #[]
  views : Array Extraction.DocumentView := #[]
  rows : Array Read := #[]
  unsupported : Nat := 0
  unlocatedFileOwners : Nat := 0
  observations : Array Observation := #[]

def Plan.complete (plan : Plan) : Bool := plan.results.all (·.complete)

def Plan.postings (plan : Plan) : AnswerPostings :=
  plan.results.foldl (fun all result => result.postings.fold (fun acc k v => acc.insert k v) all) {}

def Plan.documents (plan : Plan) : Array Document := plan.views.map (·.document)

def Plan.presentation (plan : Plan) (text : String) : Extraction.Presentation :=
  Extraction.presentedUsing text plan.views plan.rows

theorem Plan.presentation_exact (plan : Plan) (text : String) :
    plan.presentation text = Extraction.presented text plan.documents plan.rows :=
  Extraction.presentedUsing_exact text plan.views plan.rows

def Plan.ranges (plan : Plan) : List (Value × List (Nat × Nat × Nat)) :=
  plan.owners.toList.map fun owner =>
    (owner.owner.relation, (owner.located.toList.filterMap fun located =>
      if located.source.file?.isNone then none else some
      (located.offer.priority, located.row.binding.first, located.row.binding.limit)).eraseDups)

def originalRangesUsing (located : Array Located) (view : Thunk (Option (JsonScalars.Index raw))) :
    Array (Range × OutputRange) :=
  located.filterMap fun located => do
    let .original _ := located.source.subject | none
    some (located.source,{
      priority := located.offer.priority
      first := located.row.binding.first
      limit := located.row.binding.limit
      path := (view.get.bind (·.cover? located.row.binding.first located.row.binding.limit)).map (·.path)})

theorem originalRangesUsing_exact (located : Array Located) (input : OutputLayout raw) :
    originalRangesUsing located input.json =
      originalRangesUsing located (OutputLayout.make raw).json := by
  rw [input.is_canonical]

def Plan.outputRanges (plan : Plan) : List (Value × List OutputRange) := Id.run do
  let mut originals : Std.HashMap Range (Value × OutputRange) := {}
  for owner in plan.owners do
    for (source,range) in owner.originalRanges.get do
      if (originals[source]?).all (fun prior => range.priority < prior.2.priority) then
        originals := originals.insert source (owner.owner.relation,range)
  return plan.owners.toList.map fun owner =>
    let shared := originals.toArray.filterMap fun (_,origin,range) =>
      if origin == owner.owner.relation then some range else none
    let shared := shared.qsort fun a b => if a.first == b.first then a.limit < b.limit else a.first < b.first
    (owner.owner.relation, ((owner.outputs.toList.map fun located =>
      ({priority := located.offer.priority,first := located.fragment.binding.first
        limit := located.fragment.binding.limit,path := located.fragment.address.map (·.path)} : OutputRange)) ++
      shared.toList).eraseDups)

def outputBindingsFor (database : String) (doc : Document) (wanted : Array Range)
    (offers : Array Offer) (prepared : Option (ObservationContext.Prepared doc)) :
    Array Read × Array (LocatedOutput doc) :=
  (wanted.filterMap (fun source => prepared.bind (·.bindSource? database source)),
    (prepared.map (locateOutputsUsing offers database)).getD #[])

/-- Only exact Work or occurrence identity can make output analysis useful.
File rows continue through their independently checked layout path. -/
def outputBindings (database : String) (doc : Document) (wanted : Array Range)
    (offers : Array Offer) (input : OutputLayout (doc.source.getD "")) :
    Array Read × Array (LocatedOutput doc) :=
  if wanted.any (ObservationContext.sourceForWork doc.work) || offers.any (outputFor doc) then
    outputBindingsFor database doc wanted offers (ObservationContext.prepareUsing? doc input)
  else (#[],#[])

theorem outputBindings_exact (database : String) (doc : Document) (wanted : Array Range)
    (offers : Array Offer) (input : OutputLayout (doc.source.getD "")) :
    outputBindings database doc wanted offers input =
      outputBindingsFor database doc wanted offers (ObservationContext.prepare? doc) := by
  unfold outputBindings
  split
  · rw [ObservationContext.prepareUsing_exact]
  · rename_i noDemand
    have misses : wanted.any (ObservationContext.sourceForWork doc.work) = false ∧
        offers.any (outputFor doc) = false := by simpa using noDemand
    cases ObservationContext.prepare? doc with
    | none => simp [outputBindingsFor]
    | some prepared =>
      have reads : wanted.filterMap (prepared.bindSource? database) = #[] := by
        apply Array.filterMap_eq_empty_iff.mpr
        intro source member
        exact prepared.bindSource_outside_work database source (by
          simpa using Array.any_eq_false'.mp misses.1 source member)
      have outputs : locateOutputsUsing offers database prepared = #[] := by
        apply Array.filterMap_eq_empty_iff.mpr
        intro offer member
        exact locateOutputUsing_outside database prepared offer (by
          simpa using Array.any_eq_false'.mp misses.2 offer member)
      simp [outputBindingsFor,reads,outputs]

/-- Build only from the selected, pinned original rows. Database, owner and
occurrence must agree before a row can discharge a consumer lookup. -/
def fileRows (db : String) (catalog : Std.HashMap String (Array CanonicalSource.StoredRow)) :
    FileRows := Id.run do
  let mut files : FileRows := {}
  for (name,rows) in catalog do
    for row in rows do
      for origin in row.origins do
        if origin.binding.database == db && origin.binding.owner == name then
          files := files.insert origin.occurrence row.key
  return files

/-- Stored original rows are the only source of transport coordinates.
Neither a graph hint nor its priority may invent a range or an owner. -/
def build (prepared : Array Recommend.Prepared) (answers : Array (String × Nat))
    (owners : Array Owner) (query : String) (deadline : Nat)
    (catalog : Std.HashMap String (Array CanonicalSource.StoredRow) := {}) : IO Plan := do
  let mut plan : Plan := {}
  let assessedUnixMs ← ObservationAge.now
  for source in prepared do
    let consumers := owners.flatMap fun owner =>
      if owner.database != source.source.head.identity then #[] else
      let priorities := answers.filterMap fun (key,priority) =>
        if key == Persistence.selectionKey owner.original.relation then some priority else none
      (Provenance.identities owner.original).flatMap fun occurrence =>
        priorities.map fun priority => (occurrence,priority)
    let directory := if source.canonical.isSome then fileRows source.source.head.identity catalog else {}
    plan := {plan with results := plan.results.push (← source.collect answers query deadline {} consumers directory)}
  let offers := plan.results.flatMap (·.admitted)
  if offers.isEmpty then return plan
  let wanted := (offers.toList.filterMap (·.target.source?)).eraseDups.toArray
  for owner in owners do
    let .ok document := owner.document | plan := {plan with unsupported := plan.unsupported+1}; continue
    let input := OutputLayout.make (document.source.getD "")
    let recorded := recordedRowsUsing owner.database document input
    let (originalRows,outputs) := outputBindings owner.database document wanted offers input
    let rows := recorded.toOption.getD #[] ++ originalRows
    let located := Recommend.locate offers rows
    let json := input.json
    let originalRanges : Thunk (Array (Range × OutputRange)) := ⟨fun _ => originalRangesUsing located json⟩
    -- Metadata is fetched only for offered native origins, once per occurrence,
    -- with a fixed cap and the existing request deadline. It cannot block or
    -- filter the historical body when unavailable, expired, or clock-skewed.
    if !located.isEmpty || !outputs.isEmpty then
      for occurrence in document.occurrences do
        if plan.observations.any (fun prior => prior.database == owner.database &&
            prior.owner == document.owner && prior.occurrence == occurrence) then continue
        let (receivedUnixMs,metadataFailure) ←
          if plan.observations.size ≥ 256 || (← IO.monoMsNow) ≥ deadline then
            pure (none,some "metadata-budget")
          else if let some source := prepared.find? (·.source.head.identity == owner.database) then
            try
              let origin ← Provenance.lookup? source.source owner.original occurrence
              pure (origin.bind (·.receivedUnixMs),if origin.isNone then some "unrecorded" else none)
            catch _ => pure (none,some "metadata-unverified")
          else pure (none,some "source-unavailable")
        plan := {plan with observations := plan.observations.push {
          database := owner.database,owner := document.owner,work := document.work,occurrence
          age := ObservationAge.assess assessedUnixMs receivedUnixMs,metadataFailure}}
    plan := {plan with
      views := plan.views.push ⟨document,input⟩
      rows := plan.rows ++ rows
      unlocatedFileOwners := plan.unlocatedFileOwners +
        if !document.files.isEmpty && recorded.toOption.isNone then 1 else 0
      owners := plan.owners.push ⟨owner.original,document,located,outputs,originalRanges⟩}
  return plan

namespace ReceiptCoverage

def group (rows : List Range) : Std.HashMap Subject (List Range) :=
  rows.foldr (fun row buckets =>
    buckets.insert row.subject (row :: buckets.getD row.subject [])) {}

private theorem group_exact (rows : List Range) (subject : Subject) :
    (group rows).getD subject [] = rows.filter (fun row => row.subject == subject) := by
  induction rows with
  | nil => simp [group]
  | cons row rest ih =>
    change ((group rest).insert row.subject (row :: (group rest).getD row.subject [])).getD subject [] = _
    rw [Std.HashMap.getD_insert, List.filter_cons]
    split
    · rename_i same
      rw [eq_of_beq same]
      simp [ih]
    · simpa only [if_neg (by assumption)] using ih

def order (rows : List Range) : List Range :=
  rows.mergeSort (fun a b => a.first ≤ b.first)

def prepare (rows : Array Range) : Std.HashMap Subject (List Range) :=
  (group rows.toList).map (fun _ values => order values)

private theorem prepare_exact (rows : Array Range) (subject : Subject) :
    (prepare rows).getD subject [] = order ((rows.filter (·.subject == subject)).toList) := by
  rw [prepare, Std.HashMap.getD_map, Array.toList_filter, ← group_exact]
  rw [Std.HashMap.getD_eq_getD_getElem?]
  cases (group rows.toList)[subject]? <;> simp [order]

def covers (index : Std.HashMap Subject (List Range)) (wanted : Range) : Bool := Id.run do
  let mut position := wanted.first
  for row in index.getD wanted.subject [] do
    if position < row.first then return false
    if position ≤ row.last then position := row.last + 1
    if wanted.last < position then return true
  return false

theorem covers_exact (rows : Array Range) (wanted : Range) :
    covers (prepare rows) wanted = covered wanted rows := by
  simp only [covers, covered, prepare_exact, order]

end ReceiptCoverage

def Plan.presentationReceipt (plan : Plan) (delivery : Extraction.Presentation)
    (isCovered : Range → Bool) : Json :=
  let originals := ((plan.results.flatMap (·.admitted)).toList.filterMap fun offer => do
    let source ← offer.target.source?
    let .original _ := source.subject | none
    some source).eraseDups.toArray
  Json.mkObj [
    ("complete", toJson plan.complete), ("unsupportedOwners", toJson plan.unsupported),
    ("unlocatedFileOwners",toJson plan.unlocatedFileOwners),
    ("observationAges",toJson plan.observations),
    ("inputs", toJson (plan.results.map Recommend.Result.receipt)),
    ("originalReferences",toJson (originals.map fun source =>
      let bindings := plan.owners.flatMap fun owner => owner.located.filterMap fun located =>
        if located.source == source then some located.row.binding else none
      let origins := bindings.foldl (fun known binding => known.insert binding) ({} : Std.HashSet Binding)
      let origins := origins.toArray.qsort fun a b => (toJson a).compress < (toJson b).compress
      Json.mkObj [
      ("source",toJson source), ("bodyDelivered",toJson (isCovered source)),
      ("origins",toJson origins)])),
    ("originalOutputs",toJson (plan.owners.flatMap fun owner => owner.outputs.map fun located =>
      Json.mkObj [
        ("evidence",toJson located.offer.identity), ("binding",toJson located.fragment.binding),
        ("path",toJson (located.fragment.address.map (fun address => JsonScalars.pathJson address.path))),
        ("bodyDelivered",toJson (delivery.coversBinding located.fragment.binding)),
        ("addressDelivered",toJson (located.fragment.address.map (fun address =>
          delivery.coversAddress located.fragment.binding address.path)))])),
    ("offers", toJson (plan.results.flatMap fun result => result.admitted.map fun offer =>
      let delivered := match offer.target with
        | .range source => isCovered source
        | .output _ => plan.owners.any fun owner => owner.outputs.any fun located =>
            located.offer.identity == offer.identity && delivery.coversBinding located.fragment.binding
      Json.mkObj [("offer", offer.json), ("bodyDelivered", toJson delivered)]))]

theorem Plan.presentation_receipt_exact (plan : Plan) (delivery : Extraction.Presentation) :
    plan.presentationReceipt delivery (ReceiptCoverage.covers (ReceiptCoverage.prepare delivery.ranges)) =
      plan.presentationReceipt delivery (fun wanted => covered wanted delivery.ranges) := by
  rw [show ReceiptCoverage.covers (ReceiptCoverage.prepare delivery.ranges) =
    (fun wanted => covered wanted delivery.ranges) from funext (ReceiptCoverage.covers_exact delivery.ranges)]

def Plan.receiptWithPresentation (plan : Plan) (text : String) : Json × Extraction.Presentation :=
  let delivery := plan.presentation text
  let index := ReceiptCoverage.prepare delivery.ranges
  (plan.presentationReceipt delivery (ReceiptCoverage.covers index), delivery)

def Plan.receipt (plan : Plan) (text : String) : Json :=
  (plan.receiptWithPresentation text).1

end Eggshell.Synapses.Transport
