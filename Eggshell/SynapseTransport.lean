module

public import Eggshell.SynapseRecommend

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

structure LinkedOriginal (doc : Document) where
  owner : Owner
  anchor : Occurrence
  evidence : String
  fragment : ObservationContext.Fragment doc
  sameDocument : owner.document = .ok doc

theorem LinkedOriginal.literal_original (found : LinkedOriginal doc) :
    doc.source = some found.fragment.raw ∧
      found.fragment.payload = String.ofList
        ((found.fragment.raw.toList.drop found.fragment.binding.first).take
          (found.fragment.binding.limit-found.fragment.binding.first)) :=
  ObservationContext.fragment_is_original found.fragment

abbrev LinkedEvidence := (doc : Document) × LinkedOriginal doc

/-- Retain a literal whose original producer is unique for this input slot
among the fully checked postings of the consumer. -/
def uniqueProducerEdges (consumer : Occurrence) (checked : Array (Index.CheckedFact (.consumer consumer))) :
    Array (String × Consumption) := Id.run do
  let mut owners : Std.HashMap (DataFormat × Nat × Nat) (Option Occurrence) := {}
  let mut exact := #[]
  for entry in checked do
    let .consumed edge := entry.fact | continue
    if edge.consumer != consumer then continue
    let input := (edge.inputFormat,edge.inputFirst,edge.inputLimit)
    let next := match owners[input]? with
      | none => some edge.producer
      | some old => old.filter (· == edge.producer)
    owners := owners.insert input next
    if edge.kind == .value || edge.kind == .pathLine then exact := exact.push (entry.identity,edge)
  return exact.filter fun (_,edge) =>
    owners[(edge.inputFormat,edge.inputFirst,edge.inputLimit)]?.any (· == some edge.producer)

/-- Traverse one observed input edge from a nominated native Work. The
producer's original is checked in its own pinned project. No Match is made. -/
def linkedOriginals (prepared : Recommend.Prepared) (anchors : Array (Owner × Nat))
    (alreadyAdmitted : Std.HashSet String) (previousFrontier : Option Nat)
    (deadline : Nat) : IO (Array LinkedEvidence) := do
  let some graph := prepared.shared | return #[]
  let source := prepared.source
  let state ← Provenance.state source
  let reader ← NodeReader.new source
  let mut checked : Std.HashSet Occurrence := {}
  let mut seen : Std.HashSet String := {}
  let mut spent := 0
  let mut results := #[]
  for (anchor,_) in anchors do
    if (← IO.monoMsNow) ≥ deadline then break
    if anchor.database != source.head.identity then continue
    for consumer in Provenance.identities anchor.original do
      if (← IO.monoMsNow) ≥ deadline then break
      if checked.contains consumer then continue
      checked := checked.insert consumer
      let some consumerTime ← Provenance.checkedAt? source state consumer | continue
      let found ← graph.lookup (.consumer consumer) 256 deadline (some (1024*1024))
      if !found.complete then continue
      for (identity,edge) in uniqueProducerEdges consumer found.checked do
        if (← IO.monoMsNow) ≥ deadline then break
        if seen.contains identity then continue
        seen := seen.insert identity
        let some producerTime ← Provenance.checkedAt? source state edge.producer | continue
        if producerTime.origin.group != consumerTime.origin.group ||
            producerTime.origin.finished != edge.producerFinish ||
            consumerTime.origin.started != edge.consumerStart then continue
        let id := producerTime.origin.owner
        let some member ← source.get (key "member" id) | continue
        let ordinal ← IO.ofExcept (payloadSize (some member))
        if previousFrontier.any (ordinal < ·) then continue
        let location ← reader.locateOutcome id
        let size ← IO.ofExcept (payloadSize (← source.get (key "body" location.header.outcome)))
        if spent+size > 16*1024*1024 then continue
        spent := spent+size
        let original ← reader.outcome location
        let ownerKey := Persistence.selectionKey original.relation
        if alreadyAdmitted.contains ownerKey then continue
        let provenance ← reader.sources id
        let owner : Owner := ⟨source.head.identity,original,provenance⟩
        match same : owner.document with
        | .error _ => continue
        | .ok doc =>
          let some fragment := ObservationContext.locate? source.head.identity doc edge | continue
          results := results.push ⟨doc,⟨owner,consumer,identity,fragment,same⟩⟩
  return results

structure OutputRange where
  priority : Nat
  first : Nat
  limit : Nat
  path : Option (List JsonScalars.Segment)
  deriving BEq

structure LocatedOwner where
  owner : OutcomeEdge
  document : Document
  input : OutputLayout (document.source.getD "")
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
  rows : Array Read := #[]
  unsupported : Nat := 0
  unlocatedFileOwners : Nat := 0
  observations : Array Observation := #[]

def Plan.complete (plan : Plan) : Bool := plan.results.all (·.wholeComplete)

def Plan.documents (plan : Plan) : Array Document := plan.owners.map (·.document)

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

/-- Stored original rows are the only source of transport coordinates.
Neither a graph hint nor its priority may invent a range or an owner. -/
def build (prepared : Array Recommend.Prepared) (answers : Array (String × Nat))
    (owners : Array Owner) (query : String) (deadline : Nat) (limits : Limits := {})
    (preferDirect := false) : IO Plan := do
  let mut plan : Plan := {}
  let assessedUnixMs ← ObservationAge.now
  for source in prepared do
    let consumers := owners.flatMap fun owner =>
      if owner.database != source.source.head.identity then #[] else
      let priorities := answers.filterMap fun (key,priority) =>
        if key == Persistence.selectionKey owner.original.relation then some priority else none
      (Provenance.identities owner.original).flatMap fun occurrence =>
        priorities.map fun priority => (occurrence,priority)
    let result ← if preferDirect then do
        let direct ← source.collect answers query deadline limits (directOnly := true)
        if !direct.admitted.isEmpty || !direct.complete || !direct.available then pure direct
        else do
          let remaining := limits.after direct
          let expanded ← source.collect answers query deadline remaining consumers
          pure (expanded.afterProbe direct)
      else source.collect answers query deadline limits consumers
    plan := {plan with results := plan.results.push result}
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
      rows := plan.rows ++ rows
      unlocatedFileOwners := plan.unlocatedFileOwners +
        if !document.files.isEmpty && recorded.toOption.isNone then 1 else 0
      owners := plan.owners.push ⟨owner.original,document,input,located,outputs,originalRanges⟩}
  return plan

def Plan.presentation (plan : Plan) (text : String) (reuseLayouts : Bool) : Extraction.Presentation :=
  if reuseLayouts then
    let views := plan.owners.map fun owner => (⟨owner.document,owner.input⟩ : Extraction.DocumentView)
    Extraction.presentedUsing text views plan.rows
  else Extraction.presented text plan.documents plan.rows

theorem Plan.presentation_layouts_exact (plan : Plan) (text : String) :
    plan.presentation text true = plan.presentation text false := by
  simp [presentation,documents,Extraction.presentedUsing_exact,Array.map_map,Function.comp_def]

namespace ReceiptCoverage

def group (rows : List Range) : Std.HashMap Subject (List Range) :=
  rows.foldr (fun row buckets =>
    buckets.insert row.subject (row :: buckets.getD row.subject [])) {}

theorem group_exact (rows : List Range) (subject : Subject) :
    (group rows).getD subject [] = rows.filter (fun row => row.subject == subject) := by
  induction rows with
  | nil => simp [group]
  | cons row rest ih =>
    change ((group rest).insert row.subject (row :: (group rest).getD row.subject [])).getD subject [] = _
    rw [Std.HashMap.getD_insert, List.filter_cons]
    split
    · rename_i same
      have equal := eq_of_beq same
      rw [equal]
      simp [ih]
    · simpa only [if_neg (by assumption)] using ih

def order (rows : List Range) : List Range :=
  rows.mergeSort (fun a b => a.first ≤ b.first)

def prepare (rows : Array Range) : Std.HashMap Subject (List Range) :=
  (group rows.toList).map (fun _ values => order values)

theorem prepare_exact (rows : Array Range) (subject : Subject) :
    (prepare rows).getD subject [] =
      order ((rows.filter (fun row => row.subject == subject)).toList) := by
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
  simp only [covers,covered,prepare_exact,order]

inductive View where
  | original (shown : Array Range)
  | indexed (prepared : Std.HashMap Subject (List Range))

def View.contains (view : View) (wanted : Range) : Bool :=
  match view with
  | .original shown => covered wanted shown
  | .indexed prepared => covers prepared wanted

end ReceiptCoverage

/-- The published subject identity chooses a bucket, once per receipt. Its
sorted intervals are shared by the original, recommendation and bundle rows. -/
def receiptCoverage (shown : Array Range) (indexed : Bool) : ReceiptCoverage.View :=
  if indexed then .indexed (ReceiptCoverage.prepare shown) else .original shown

theorem receiptCoverage_exact (shown : Array Range) (indexed : Bool) :
    (receiptCoverage shown indexed).contains = fun wanted => covered wanted shown := by
  cases indexed
  · rfl
  · exact funext (ReceiptCoverage.covers_exact shown)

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

def Plan.receiptWithPresentation (plan : Plan) (text : String) (reuseLayouts := false) :
    Json × Extraction.Presentation :=
  let delivery := plan.presentation text reuseLayouts
  (plan.presentationReceipt delivery (receiptCoverage delivery.ranges false).contains,delivery)

def Plan.receipt (plan : Plan) (text : String) : Json :=
  (plan.receiptWithPresentation text).1

end Eggshell.Synapses.Transport
