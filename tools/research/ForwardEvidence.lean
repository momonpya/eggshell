module
public import Eggshell.ObservationContext
public import Eggshell.SynapticTopology
public import Std.Data.HashMap.Lemmas
@[expose] public section
namespace Eggshell.Research.ForwardEvidence
open Lean Eggshell.Synapses

abbrev Root := String × Subject
structure Entry where
  private mk ::
  database : String
  cause : Consumption
  checked : cause.checked = .ok cause
  source : Range
  target : Range
  producerOwner : String
  consumerOwner : String
  originalSource : ∃ value, source.subject = .original value
  originalTarget : ∃ value, target.subject = .original value
  sourceValid : source.valid = true
  targetValid : target.valid = true

def Entry.key (entry : Entry) : Root := (entry.database,entry.source.subject)
def Entry.targetKey (entry : Entry) : Root := (entry.database,entry.target.subject)

theorem Entry.before (entry : Entry) : entry.cause.producerFinish < entry.cause.consumerStart :=
  Consumption.checked_before entry.checked

/-- Follow an actual recorded tool-input consumption to its actual native
Outcome. The producer's literal witness must resolve in its original bytes.
The destination is an advisory original, never a completion certificate. -/
def build? (database : String) (producer consumer : Extraction.Document)
    (edge : Consumption) : Option Entry := do
  if !digest database || !consumer.native || !consumer.occurrences.contains edge.consumer then none else do
    let prepared ← ObservationContext.prepare? producer
    let fragment ← prepared.locate? database edge
    let raw ← consumer.source
    let original := ObservationContext.originalSubject consumer.work raw
    let source := Range.original prepared.identity fragment.binding.first fragment.binding.limit
    let target := Range.original original 0 raw.length
    if checked : edge.checked = .ok edge then
      if a : source.valid = true then
        if b : target.valid = true then
          some ⟨database,edge,checked,source,target,producer.owner,consumer.owner,
            ⟨prepared.identity,rfl⟩,⟨original,rfl⟩,a,b⟩
        else none
      else none
    else none

def Entry.json (entry : Entry) : Json := Json.mkObj [
  ("database",toJson entry.database),("producer",toJson entry.cause.producer),
  ("consumer",toJson entry.cause.consumer),("kind",toJson entry.cause.kind),
  ("source",toJson entry.source),("target",toJson entry.target),
  ("producerOwner",toJson entry.producerOwner),("consumerOwner",toJson entry.consumerOwner)]

def at (entries : List Entry) (root : Root) : List Entry := entries.filter (·.key == root)

/-- The reference ledger is erased. A publication delta touches only its
producer's posting, using immutable cons cells rather than prefix copies. -/
structure Prepared (entries : List Entry) where
  postings : Std.HashMap Root (List Entry)
  exact : ∀ root, postings[root]?.getD [] = at entries root

def empty : Prepared [] := ⟨{},by intro root; simp [at]⟩

def add (prepared : Prepared entries) (entry : Entry) : Prepared (entry :: entries) :=
  ⟨prepared.postings.insert entry.key (entry :: prepared.postings[entry.key]?.getD []),by
    intro root
    by_cases same : entry.key = root
    · subst root
      simp only [Std.HashMap.getElem?_insert,beq_self_eq_true,↓reduceIte,Option.getD_some,
        at,List.filter_cons,beq_self_eq_true]
      rw [prepared.exact]
    · simp [Std.HashMap.getElem?_insert,same,at,List.filter_cons,prepared.exact]⟩

def extend (prepared : Prepared entries) : (delta : List Entry) → Prepared (delta.reverse ++ entries)
  | [] => by simpa using prepared
  | entry :: rest => by
      simpa only [List.reverse_cons,List.append_assoc,List.singleton_append] using extend (add prepared entry) rest

def prepare (entries : Array Entry) : Prepared entries.toList.reverse := by
  simpa using extend empty entries.toList

def lookup (prepared : Prepared entries) (root : Root) : List Entry := prepared.postings[root]?.getD []

theorem lookup_exact (prepared : Prepared entries) (root : Root) :
    lookup prepared root = at entries root := prepared.exact root

theorem add_other (prepared : Prepared entries) (entry : Entry) (root : Root)
    (different : entry.key ≠ root) : lookup (add prepared entry) root = lookup prepared root := by
  simp [lookup,add,Std.HashMap.getElem?_insert,different]

structure Walk where
  ranges : Array Range
  links : Array Json := #[]
  lookups : Nat := 0
  postings : Nat := 0
  complete : Bool := true

/-- A newly reached native Outcome may enable further recorded consumptions.
Re-enter a partial original when it becomes fully available; payload identity
sharing cannot create an endless loop. No source body or Fact scan is needed. -/
def walk (prepared : Prepared entries) (database : String) (initial : Array Range)
    (recursive : Bool) (limit : Nat) : Walk := Id.run do
  let mut result : Walk := ⟨initial⟩
  let mut queue := (initial.map fun source => (database,source.subject)).toList.eraseDups.toArray
  let mut position := 0
  let mut seen : Std.HashSet String := {}
  while position < queue.size do
    if result.postings ≥ limit then return {result with complete := false}
    let root := queue[position]!
    position := position+1
    result := {result with lookups := result.lookups+1}
    for entry in lookup prepared root do
      if result.postings ≥ limit then return {result with complete := false}
      result := {result with postings := result.postings+1}
      let identity := (toJson entry.cause).compress
      if seen.contains identity then continue
      let available := if recursive then result.ranges else initial
      if !covered entry.source available then continue
      seen := seen.insert identity
      result := {result with links := result.links.push entry.json}
      if !covered entry.target result.ranges then
        result := {result with ranges := result.ranges.push entry.target}
        if recursive then queue := queue.push entry.targetKey
  return result

end Eggshell.Research.ForwardEvidence
