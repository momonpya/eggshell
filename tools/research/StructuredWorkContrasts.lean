import Eggshell.ObservationContext
import Eggshell.SearchRank

namespace Eggshell.Research.StructuredWorkContrasts
open Lean Synapses Synapses.Extraction

/-- The source cut scopes every comparison. The original native Work and
Outcome remain separate witnesses, with the precise scalar addresses. -/
structure Observation where
  document : Document
  tool : String
  work : String
  invocation : document.workText = some work
  native : document.native = true
  input : String
  request : invocationInput work = .ok input
  arguments : JsonScalars.Index input
  output : String
  outcome : document.source = some output
  results : JsonScalars.Index output
  event : Occurrence
  observed : document.occurrences.contains event = true

private def observation? (doc : Document) : Option Observation := do
  if native : doc.native = true then
    let some event := doc.occurrences[0]? | none
    if observed : doc.occurrences.contains event = true then
      match invocation : doc.workText, outcome : doc.source with
      | some work, some output =>
        let tool ← (work.splitOn "\n").head?
        if work.utf8ByteSize > 4096 || output.utf8ByteSize > 16384 then none else
          match request : invocationInput work with
          | .error _ => none
          | .ok input =>
            let arguments ← JsonScalars.prepare? input
            let results ← JsonScalars.prepare? output
            if arguments.leaves.size > 32 || results.leaves.size > 64 then none else
              some ⟨doc,tool,work,invocation,native,input,request,arguments,output,outcome,results,event,observed⟩
      | _, _ => none
    else none
  else none

structure Axis where
  tool : String
  path : String
  leading : String
  trailing : String
  files : Array File
  deriving DecidableEq, BEq, Hashable

def Axis.fill (axis : Axis) (literal : String) := axis.leading ++ literal ++ axis.trailing

structure Run (database : String) where
  original : Observation
  argument : JsonScalars.Address original.input
  axis : Axis
  requestBytes : axis.fill argument.leaf.scalar.literal = original.input
  resourceTerms : List (List String)

def Run.value (run : Run database) : String := run.argument.leaf.scalar.literal

private def words (s : String) : List String :=
  SearchRank.terms (String.map (fun c =>
    if RetrievalResearch.Unicode.letterNumber c || RetrievalResearch.Unicode.mark c then c else ' ') s)

private def pathWords (path : List JsonScalars.Segment) : List String :=
  ((path.reverse.findSome? fun part => match part with
    | .key key => some key
    | .index _ => none).map words).getD []

private def runs (database : String) (observation : Observation) : Array (Run database) := Id.run do
  let mut result := #[]
  let files := observation.document.files.qsort fun a b => (toJson a).compress < (toJson b).compress
  for leaf in observation.arguments.leaves do
    let scalar := leaf.scalar
    if scalar.pathRev.isEmpty || scalar.literal.length > 128 ||
        scalar.text.any (fun text => text.isEmpty || text.toList.any Char.isWhitespace) then continue
    let address : JsonScalars.Address observation.input := ⟨observation.arguments.root,
      observation.arguments.characters,observation.arguments.parsed,observation.arguments.charactersExact,leaf⟩
    let leading := (observation.input.take scalar.first).toString
    let trailing := (observation.input.drop scalar.limit).toString
    let axis : Axis := ⟨observation.tool,address.label,leading,trailing,files⟩
    if original : axis.fill scalar.literal = observation.input then
      let terms := observation.arguments.leaves.toList.filterMap fun field => do
        if field.scalar.first == scalar.first then none else do
          let text ← field.scalar.text
          let names := words text
          if names.isEmpty then none else some names
      result := result.push ⟨observation,address,axis,original,terms⟩
  return result

structure Contrast (database : String) where
  left : Run database
  right : Run database
  leftEffect : JsonScalars.Address left.original.output
  rightEffect : JsonScalars.Address right.original.output
  sameAxis : left.axis = right.axis
  differentConditions : left.value ≠ right.value
  sameEffect : leftEffect.path = rightEffect.path
  differentEffects : leftEffect.leaf.value.compress ≠ rightEffect.leaf.value.compress

theorem Contrast.has_verified_originals (pair : Contrast database) :
    pair.left.original.document.source = some pair.left.original.output ∧
    pair.right.original.document.source = some pair.right.original.output ∧
    JsonScalars.resolve pair.leftEffect.root pair.leftEffect.path = .ok pair.leftEffect.leaf.value ∧
    JsonScalars.resolve pair.rightEffect.root pair.leftEffect.path = .ok pair.rightEffect.leaf.value := by
  refine ⟨pair.left.original.outcome,pair.right.original.outcome,pair.leftEffect.leaf.resolved,?_⟩
  rw [pair.sameEffect]
  exact pair.rightEffect.leaf.resolved

theorem Contrast.invocations_differ (pair : Contrast database) :
    pair.left.original.input ≠ pair.right.original.input := by
  intro same
  have forms := pair.left.requestBytes.trans (same.trans pair.right.requestBytes.symm)
  rw [pair.sameAxis] at forms
  exact pair.differentConditions (by simpa [Axis.fill,Run.value] using forms)

private def effects (run : Run database) : Std.HashMap String (JsonScalars.Address run.original.output) :=
  run.original.results.leaves.foldl (fun known leaf =>
    let index := run.original.results
    let address : JsonScalars.Address run.original.output := ⟨index.root,index.characters,
      index.parsed,index.charactersExact,leaf⟩
    if leaf.scalar.literal.length ≤ 768 && !address.path.isEmpty then known.insert address.label address
    else known) {}

private def stableEffect (repeats : Array (Run database)) (path : List JsonScalars.Segment)
    (value : Json) : Bool :=
  repeats.all fun run => (JsonScalars.resolve run.original.results.root path).toOption == some value

private def compare (left right : Run database) (leftRuns rightRuns : Array (Run database)) :
    Array (Contrast database) := Id.run do
  let leftEffects := effects left
  let rightEffects := effects right
  let mut result := #[]
  if sameAxis : left.axis = right.axis then
    if differentConditions : left.value ≠ right.value then
      for (label,leftEffect) in leftEffects do
        let some rightEffect := rightEffects[label]? | continue
        if sameEffect : leftEffect.path = rightEffect.path then
          if differentEffects : leftEffect.leaf.value.compress ≠ rightEffect.leaf.value.compress then
            if stableEffect leftRuns leftEffect.path leftEffect.leaf.value &&
                stableEffect rightRuns rightEffect.path rightEffect.leaf.value then
              result := result.push ⟨left,right,leftEffect,rightEffect,sameAxis,differentConditions,
                sameEffect,differentEffects⟩
  return result

structure Inventory (database : String) where
  observations : Nat
  axes : Nat
  comparableAxes : Nat
  contradictionsOrNoEffect : Nat
  contrasts : Array (Contrast database)

/-- Only exact argument slices are masked. One consistent observed value on
both sides of the same result path is required, even across repeated runs.
No pairs are imported across projects or conflicting file fingerprints. -/
def prepare (database : String) (documents : Array Document) : Inventory database := Id.run do
  let observations := documents.filterMap observation?
  let mut axes : Std.HashMap Axis (Std.HashMap String (Array (Run database))) := {}
  for observation in observations do
    for run in runs database observation do
      let variants := axes.getD run.axis {}
      axes := axes.insert run.axis (variants.insert run.value ((variants.getD run.value #[]).push run))
  let mut result := #[]
  let mut comparable := 0
  let mut rejected := 0
  for (_,variants) in axes do
    let #[(_,leftRuns),(_,rightRuns)] := variants.toArray.qsort (fun a b => a.1 < b.1) | continue
    let some left := leftRuns[0]? | continue
    let some right := rightRuns[0]? | continue
    comparable := comparable+1
    let pairs := compare left right leftRuns rightRuns
    if pairs.isEmpty then rejected := rejected+1
    result := result ++ pairs
  return ⟨observations.size,axes.size,comparable,rejected,result⟩

private def mentions (query : Std.HashSet String) (terms : List String) : Bool :=
  !terms.isEmpty && terms.all query.contains

/-- An unnamed condition is allowed when the resource and changed field are
named. Ambiguous resources or competing effect fields cause abstention. -/
def choose? (inventory : Inventory database) (question : String) : Option (Contrast database) := do
  let query := Std.HashSet.ofList (words question)
  let eligible := inventory.contrasts.filter fun pair =>
    pair.left.resourceTerms.any (mentions query) &&
      (mentions query (pathWords pair.left.argument.path) ||
        (mentions query (words (pair.left.argument.leaf.scalar.text.getD pair.left.value)) &&
         mentions query (words (pair.right.argument.leaf.scalar.text.getD pair.right.value))))
  let first ← eligible[0]?
  guard (eligible.all fun pair => pair.left.axis == first.left.axis)
  let focused := eligible.filter (fun pair => mentions query (pathWords pair.leftEffect.path))
  let #[single] := if focused.isEmpty then eligible else focused | none
  return single

def resultPiece (run : Run database) (effect : JsonScalars.Address run.original.output) : Binding × String :=
  let scalar := effect.leaf.scalar
  let binding : Binding := ⟨database,run.original.document.owner,run.original.document.work,
    scalar.contextFirst,scalar.limit⟩
  (binding,String.ofList ((effect.characters.extract binding.first binding.limit).toList))

end Eggshell.Research.StructuredWorkContrasts
