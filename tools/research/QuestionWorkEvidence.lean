import Eggshell.ObservationContext
import Eggshell.SearchRank
import tools.IdentifierParts
import tools.SharedCoverage

namespace Eggshell.Research.QuestionWorkEvidence
open Lean Synapses Synapses.Extraction

/-- A complete native outcome witnesses a historical result. This alone
supplies no equality or authority to skip a current operation. -/
structure ResultWitness (doc : Document) (event : Occurrence) where
  raw : String
  original : doc.source = some raw
  native : doc.native = true
  occurrence : doc.occurrences.contains event = true
  nonempty : raw.isEmpty = false

def result? (doc : Document) (event : Occurrence) : Option (ResultWitness doc event) :=
  if native : doc.native = true then
    if occurrence : doc.occurrences.contains event = true then
      match original : doc.source with
      | none => none
      | some raw =>
        if nonempty : raw.isEmpty = false then some ⟨raw,original,native,occurrence,nonempty⟩ else none
    else none
  else none

/-- Both ends come from the same observed consumption. In particular, a
matching result from another attempt cannot complete this pair. -/
structure Witness (database : String) where
  edge : Consumption
  accepted : edge.valid = true
  producer : Document
  consumer : Document
  condition : ObservationContext.Fragment producer
  conditionEvent : condition.occurrence = edge.producer
  conditionDatabase : condition.binding.database = database
  result : ResultWitness consumer edge.consumer
  input : String
  invocation : invocationData (consumer.workText.getD "") = .ok (input,edge.inputFormat)
  used : literal input.toList.toArray edge.inputFirst edge.inputLimit edge.term = true

def witness? (database : String) (edge : Consumption) (producer consumer : Document)
    (prepared : ObservationContext.Prepared producer) : Option (Witness database) := do
  if accepted : edge.valid = true then
    let some condition := prepared.locate? database edge | none
    let some result := result? consumer edge.consumer | none
    match invocation : invocationData (consumer.workText.getD "") with
    | .ok (input,format) =>
      if same : format = edge.inputFormat then
        if event : condition.occurrence = edge.producer then
          if scope : condition.binding.database = database then
            if used : literal input.toList.toArray edge.inputFirst edge.inputLimit edge.term = true then
              some ⟨edge,accepted,producer,consumer,condition,event,scope,result,input,
                by simpa [same] using invocation,used⟩
            else none
          else none
        else none
      else none
    | .error _ => none
  else none

theorem Witness.conditions_are_original (witness : Witness database) :
    witness.producer.source = some witness.condition.raw ∧
    witness.consumer.source = some witness.result.raw ∧
    witness.condition.occurrence = witness.edge.producer ∧
    witness.consumer.occurrences.contains witness.edge.consumer = true :=
  ⟨witness.condition.original,witness.result.original,witness.conditionEvent,witness.result.occurrence⟩

structure PreparedDocument where
  doc : Document
  layout : Thunk (Option (ObservationContext.Prepared doc))

/-- Preparation enumerates already-authorized native observations once.
An ambiguous event cannot resolve to a different outcome. -/
def prepare (database : String) (docs : Array Document) (facts : Array Fact) :
    Array (Witness database) := Id.run do
  let mut directory : Std.HashMap Occurrence (Option PreparedDocument) := {}
  for doc in docs do
    if !doc.native then continue
    let prepared : PreparedDocument := ⟨doc,⟨fun _ => ObservationContext.prepare? doc⟩⟩
    for event in doc.occurrences do
      directory := directory.insert event (if directory.contains event then none else some prepared)
  let mut witnesses := #[]
  let mut seen : Std.HashSet (Binding × Occurrence) := {}
  for fact in facts do
    let .consumed edge := fact | continue
    let some (some producer) := directory[edge.producer]? | continue
    let some (some consumer) := directory[edge.consumer]? | continue
    let some source := producer.layout.get | continue
    let some witness := witness? database edge producer.doc consumer.doc source | continue
    let key := (witness.condition.binding,edge.consumer)
    if seen.contains key then continue
    seen := seen.insert key
    witnesses := witnesses.push witness
  return witnesses

structure Part where
  binding : Binding
  payload : String
  deriving BEq, ReflBEq, LawfulBEq, Hashable

def Witness.conditionPart (witness : Witness database) : Part :=
  ⟨witness.condition.binding,witness.condition.payload⟩

def Witness.resultPart (witness : Witness database) : Part :=
  ⟨⟨database,witness.consumer.owner,witness.consumer.work,0,witness.result.raw.length⟩,
    witness.result.raw⟩

def clauses (query : String) : Array String :=
  (hashDistinct ((query.splitToList (fun c => "?!;\n！？；。".contains c)).map
    (·.trimAscii.toString))).filter (!·.isEmpty) |>.toArray

structure Candidate (nodes slots : Nat) where
  condition : Fin nodes
  result : Fin nodes
  slot : Fin slots

/-- One cue per question clause. A proposal always pays for both historical
observations. Alternative receipts can share a byte span without creating
more than one vote for the clause. -/
def Candidate.offer (proposal : Candidate nodes slots) : SharedCoverage.Offer nodes slots :=
  ⟨[proposal.condition,proposal.result],[proposal.slot]⟩

theorem Candidate.offer_requires_both (proposal : Candidate nodes slots) :
    proposal.condition ∈ proposal.offer.closure ∧ proposal.result ∈ proposal.offer.closure := by
  simp [Candidate.offer]

theorem Candidate.selected_keeps_both (p : SharedCoverage.Problem) (selected : List (Fin p.offers.size))
    (index : Fin p.offers.size) (chosen : index ∈ selected)
    (proposal : Candidate p.costs.size p.weights.size) (describes : p.offers[index] = proposal.offer) :
    proposal.condition ∈ SharedCoverage.nodes p selected ∧ proposal.result ∈ SharedCoverage.nodes p selected := by
  have involved := proposal.offer_requires_both
  rw [← describes] at involved
  exact ⟨SharedCoverage.selected_closure_is_complete p selected index chosen _ involved.1,
    SharedCoverage.selected_closure_is_complete p selected index chosen _ involved.2⟩

private def terms (text : String) : List String :=
  hashDistinct (SearchRank.terms text ++
    (IdentifierParts.parts RetrievalResearch.script text).map ("P" ++ ·))

structure Catalogue (database : String) where
  witnesses : Array (Witness database)
  signatures : Array Original
  alternatives : Array (Array Nat)
  postings : Std.HashMap String (Array Nat)

/-- Prepare term postings over distinct literal conditions. Repeated
observations do not inflate document frequency. -/
def compile (witnesses : Array (Witness database)) : Catalogue database := Id.run do
  let mut conditions : Std.HashMap String Nat := {}
  let mut alternatives : Array (Array Nat) := #[]
  let mut postings : Std.HashMap String (Array Nat) := {}
  let mut signatures : Array Original := #[]
  let mut results : Std.HashMap Occurrence Original := {}
  for (witness,index) in witnesses.zipIdx do
    let text := witness.condition.payload
    if let some id := conditions[text]? then
      alternatives := alternatives.modify id (·.push index)
    else
      let id := alternatives.size
      alternatives := alternatives.push #[index]
      conditions := conditions.insert text id
      for term in terms text do
        postings := postings.insert term ((postings.getD term #[]).push id)
    let signature ← match results[witness.edge.consumer]? with
      | some signature => pure signature
      | none =>
        let signature := ObservationContext.originalSubject witness.consumer.work witness.result.raw
        results := results.insert witness.edge.consumer signature
        pure signature
    signatures := signatures.push signature
  return ⟨witnesses,signatures,alternatives,postings⟩

private def higher (a b : Float × Float) : Bool :=
  a.1 > b.1 || (a.1 == b.1 && a.2 > b.2)

/-- Match each clause independently against the observed conditions. A tie
between different Work/result identities remains unresolved. -/
private def Catalogue.choices (catalogue : Catalogue database) (questions : Array String) :
    Array (Array Nat) :=
  questions.map fun clause => Id.run do
    let mut scores : Std.HashMap Nat (Float × Float) := {}
    for term in terms clause do
      let some hits := catalogue.postings[term]? | continue
      let weight := SearchRank.log1p (catalogue.alternatives.size.toFloat / hits.size.toFloat)
      for id in hits do
        let (primary,auxiliary) := scores.getD id (0,0)
        scores := scores.insert id (if term.startsWith "P" then (primary+weight,auxiliary)
          else (primary,auxiliary+weight))
    let mut best : Float × Float := (0,0)
    let mut matching := #[]
    for (id,score) in scores do
      if higher score best then
        best := score
        matching := #[id]
      else if score == best && (best.1 > 0 || best.2 > 0) then matching := matching.push id
    let ranked := (matching.flatMap (fun id => catalogue.alternatives[id]?.getD #[])).qsort (· < ·)
    let some first := ranked[0]? | return #[]
    if ranked.all (fun index => catalogue.signatures[index]? == catalogue.signatures[first]?) then return ranked
    return #[]

structure Selection where
  parts : Array Part
  body : String
  clauses : Nat
  withWitness : Nat
  covered : Nat

private def identify (parts : Array Part) (known : Std.HashMap Part Nat) (part : Part) :
    Array Part × Std.HashMap Part Nat × Nat :=
  match known[part]? with
  | some index => (parts,known,index)
  | none => (parts.push part,known.insert part parts.size,parts.size)

/-- Only final original frames count against the two limits. Callers provide
an original-data renderer, with no extra budget assigned to candidate owners. -/
def select (catalogue : Catalogue database) (question : String)
    (render : Part → String) (limit : Nat × Nat) : Selection := Id.run do
  let questions := clauses question
  let choices := catalogue.choices questions
  let mut parts := #[]
  let mut known := {}
  let mut proposals := #[]
  for (options,slot) in choices.zipIdx do
    for index in options do
      let some w := catalogue.witnesses[index]? | continue
      let (extend,table,condition) := identify parts known w.conditionPart
      let (extend,table,result) := identify extend table w.resultPart
      parts := extend
      known := table
      proposals := proposals.push (condition,result,slot)
  let text := parts.map render
  let costs := text.map fun part => (part.length,part.utf8ByteSize)
  let weights := Array.replicate choices.size 1
  let offers := proposals.filterMap fun (a,b,slot) => do
    if ha : a < costs.size then
      if hb : b < costs.size then
        if hs : slot < weights.size then
          some (Candidate.mk (⟨a,ha⟩ : Fin costs.size) ⟨b,hb⟩ ⟨slot,hs⟩).offer
        else none
      else none
    else none
  let problem : SharedCoverage.Problem := {
    costs,weights,offers,limit}
  let some selected := SharedCoverage.choose? problem | return ⟨#[],"",questions.size,0,0⟩
  let nodes := SharedCoverage.nodes problem selected.selected
  let body := String.join (nodes.map fun i => text[i.val]!)
  let available := (choices.filter (!·.isEmpty)).size
  if body.length ≤ limit.1 && body.utf8ByteSize ≤ limit.2 then
    return ⟨nodes.toArray.map (fun i => parts[i.val]'(by simpa [problem,costs,text] using i.isLt)),
      body,questions.size,available,
      (SharedCoverage.cues problem selected.selected).length⟩
  return ⟨#[],"",questions.size,available,0⟩

end Eggshell.Research.QuestionWorkEvidence
