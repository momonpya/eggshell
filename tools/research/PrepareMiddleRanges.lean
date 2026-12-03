import Eggshell.ConsumerAliasRows
import tools.research.RepeatedSourceRuns

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.Extraction

namespace Eggshell.Research.MiddleRanges

private def witnessBounds (view : ObservationContext.Prepared doc) (edge : Consumption) : Option (Nat × Nat) := do
  if edge.outputFormat == .json then
    guard (Extraction.literal view.rawChars edge.outputFirst edge.outputLimit edge.term)
    return (edge.outputFirst,edge.outputLimit)
  guard (Extraction.literal view.viewChars edge.outputFirst edge.outputLimit edge.term)
  return (← view.view.offsets[edge.outputFirst]?, ← view.view.offsets[edge.outputLimit]?)

def whole (file : File) (observed : Std.HashSet Key) (span : Nat × Nat) : Bool :=
  span.1 ≤ span.2 && span.2-span.1 < observed.size &&
    (List.range' span.1 (span.2-span.1+1)).all (fun n => observed.contains ⟨file,n⟩)

theorem whole_witnessed (observed : Std.HashSet Key) (file : File) (span : Nat × Nat)
    (accepted : whole file observed span = true) (line : Nat)
    (inside : line ∈ List.range' span.1 (span.2-span.1+1)) :
    observed.contains ⟨file,line⟩ = true := by
  simp only [whole, Bool.and_eq_true, List.all_eq_true] at accepted
  exact accepted.2 line inside

def prepare (database workspace : FilePath) : IO Json := do
  let source ← PageMap.pin database
  let some graph ← Index.openShared? source | throw (IO.userError "missing checked synapses")
  let some cache ← Cache.openShared? source | throw (IO.userError "missing checked file rows")
  let path ← ConsumerAliasRows.directory source .database .middle
  if ← path.pathExists then throw (IO.userError "destination exists")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let (aliases,skipped) ← RepeatedSourceRuns.corroboratedBindings source.head.identity docs cache.registry workspace
  let mut outgoing : Std.HashMap Occurrence (Array Consumption) := {}
  for fact in ← Index.allFacts graph.index do
    if let .consumed edge := fact then
      outgoing := outgoing.insert edge.producer ((outgoing.getD edge.producer #[]).push edge)
  let mut native : Std.HashMap (String × Occurrence) (Array (Key × Nat × Nat)) := {}
  for (key,atom) in cache.registry.atoms do
    for origin in atom.origins do
      let b := origin.binding
      if b.database == source.head.identity then
        let id := (b.owner,origin.occurrence)
        native := native.insert id ((native.getD id #[]).push (key,b.first,b.limit))
  let mut postings : Std.HashMap Occurrence (Std.HashSet Key) := {}
  let mut spans : Std.HashMap Key (Array (Nat × Nat)) := {}
  let mut anchors := 0
  let mut located := 0
  let mut candidates := 0
  for doc in docs do
    let some view := ObservationContext.prepare? doc | continue
    for occurrence in doc.occurrences do
      let some edges := outgoing[occurrence]? | continue
      if postings.contains occurrence then throw (IO.userError "ambiguous middle occurrence")
      let bindings := native.getD (doc.owner,occurrence) #[] ++ aliases.getD doc.owner #[]
      let observed := Std.HashSet.ofArray (bindings.map Prod.fst)
      let mut seeds : Std.HashSet Key := {}
      for edge in edges do
        candidates := candidates+1
        let mut matched := false
        if let some (lo,hi) := witnessBounds view edge then
          for (key,first,limit) in bindings do
            if first ≤ lo && lo < hi && hi ≤ limit then
              seeds := seeds.insert key
              matched := true
        for ref in edge.rows do
          let some file := ref.file? | continue
          if whole file observed (ref.first,ref.last) then
            for line in [ref.first:ref.last+1] do seeds := seeds.insert ⟨file,line⟩
            matched := true
        if matched then located := located+1
      let mut rows := seeds
      for key in seeds do
        if !spans.contains key then
          let blocks ← cache.blocks.enclosing key.file key.line key.line
          spans := spans.insert key (blocks.qsort fun (a,b) (c,d) => b-a < d-c || (b-a == d-c && a < c))
        if let some (first,last) := (spans.getD key #[]).find? (whole key.file observed) then
          for n in [first:last+1] do rows := rows.insert ⟨key.file,n⟩
      anchors := anchors+seeds.size
      postings := postings.insert occurrence rows
  let table ← PageMap.create path (ConsumerAliasRows.authority source .middle)
  let _ ← PageMap.withWriter table fun writer => do
    for (middle,rows) in postings do
      let stem := Index.contentKey middle ++ ":"
      for page in ConsumerAliasRows.pages rows do
        writer.put (stem ++ Index.contentKey page.file ++ ":" ++ toString page.page) (some (toJson page).compress.toUTF8)
    unless (← PageMap.pin database).head == source.head do throw (IO.userError "publication changed")
    writer.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),("occurrences",toJson postings.size),
    ("outgoing",toJson candidates),("withMappedSource",toJson located),("anchorMemberships",toJson anchors),
    ("rangeMemberships",toJson (postings.values.map (·.size)).sum),("unavailableImages",toJson skipped)]

end Eggshell.Research.MiddleRanges

def main (args : List String) : IO Unit := do
  let [db,workspace] := args | throw (IO.userError "prepare_middle_ranges STUDY-DB IMMUTABLE-WORKSPACE")
  IO.println (← Eggshell.Research.MiddleRanges.prepare (.mk db) (.mk workspace)).compress
