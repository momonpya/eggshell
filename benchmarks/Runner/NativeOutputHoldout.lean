import benchmarks.Runner.OriginalEvidence

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Research

namespace Eggshell.Research.NativeOutputHoldout

structure Reference where
  name : String
  occurrence : Occurrence
  line : String
  deriving FromJson

structure Frozen where
  head : DB.PageMap.Head
  reads : Array Read
  required : RequiredDelivery.Frozen
  deriving FromJson, ToJson

def load [FromJson α] (path : FilePath) : IO α := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson?)

def findRead (database : String) (documents : Array Document) (reference : Reference) : IO Read := do
  let #[doc] := documents.filter fun doc => doc.native && doc.occurrences.contains reference.occurrence
    | throw (IO.userError s!"missing or ambiguous original for {reference.name}")
  let some prepared := ObservationContext.prepare? doc
    | throw (IO.userError s!"unreadable original for {reference.name}")
  let #[line] := prepared.lines.filter fun line =>
    !reference.line.trimAscii.isEmpty && line.text.trimAscii == reference.line.trimAscii
    | throw (IO.userError s!"missing or ambiguous output line for {reference.name}")
  let some first := prepared.view.offsets[line.first]?
    | throw (IO.userError "missing original line start")
  let some limit := prepared.view.offsets[line.first+line.text.length]?
    | throw (IO.userError "missing original line end")
  let read : Read := {
    occurrence := reference.occurrence
    source := Range.original prepared.identity first limit
    binding := ⟨database,doc.owner,doc.work,first,limit⟩ }
  unless read.valid do throw (IO.userError s!"invalid original-output binding for {reference.name}")
  return read

def freeze (database references destination : FilePath) : IO Unit := do
  let snapshot ← DB.PageMap.pin database
  let (documents, _) ← OriginalEvidence.loadEvidence snapshot
  let plan : Array Reference ← load references
  let reads ← plan.mapM (findRead snapshot.head.identity documents)
  let available := reads.map (·.source)
  let required ← IO.ofExcept (RequiredDelivery.freeze
    ((plan.zip reads).map fun (item, read) => ⟨item.name, #[read.source]⟩) available)
  unless !required.units.isEmpty && required.units.size == plan.size && required.initiallyUnavailable.isEmpty do
    throw (IO.userError "original-output evidence did not freeze one required line per item")
  let result : Frozen := ⟨snapshot.head,reads,required⟩
  IO.FS.writeFile destination (toJson result).compress

def audit (database frozen body : FilePath) : IO Unit := do
  let plan : Frozen ← load frozen
  let snapshot ← DB.PageMap.pin database
  unless snapshot.head == plan.head do throw (IO.userError "different original-output publication")
  let (documents, _) ← OriginalEvidence.loadEvidence snapshot
  for read in plan.reads do
    unless read.valid && read.binding.database == snapshot.head.identity &&
        documents.any (fun doc =>
          doc.owner == read.binding.owner && doc.work == read.binding.work && doc.native &&
          doc.occurrences.contains read.occurrence &&
          doc.source.any (fun raw => read.source.subject == .original (ObservationContext.originalSubject doc.work raw) &&
            read.binding.limit ≤ raw.length)) do
      throw (IO.userError "frozen line has lost its original output")
  let packet ← IO.FS.readFile body
  let shown := presented packet documents plan.reads
  IO.println (Json.mkObj [
    ("bodySha256",toJson (Sha256.hex packet.toUTF8)),
    ("coverage",toJson (RequiredDelivery.assess plan.required shown.ranges))]).compress

end Eggshell.Research.NativeOutputHoldout

def main : List String → IO Unit
  | ["init",database] => do
      let _ ← DB.PageMap.create ⟨database⟩ (Persistence.valueToJson (.text "native output survey")).compress
      pure ()
  | ["freeze",database,references,output] =>
      NativeOutputHoldout.freeze ⟨database⟩ ⟨references⟩ ⟨output⟩
  | ["audit",database,frozen,body] =>
      NativeOutputHoldout.audit ⟨database⟩ ⟨frozen⟩ ⟨body⟩
  | _ => throw (IO.userError "expected init DB, freeze DB REFERENCES FROZEN or audit DB FROZEN BODY")
