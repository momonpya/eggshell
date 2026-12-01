import Eggshell.SynapseJournal

open Lean Eggshell Eggshell.Synapses

/-- Compare every original invocation in the pinned DB, including negative lookups,
against an exhaustive independent scan. The timed section only does point queries. -/
def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "expected a prepared project DB")
  let source ← DB.PageMap.pin path
  let some shared ← Index.openShared? source | throw (IO.userError "shared index unavailable")
  if ← Journal.required source then throw (IO.userError "unprocessed journal entries")
  let facts ← Index.allFacts shared.index
  Index.checkFacts source.head.identity .shared facts
  let mut expected : Std.HashMap Occurrence (Std.HashSet Fact) := {}
  let mut queries : Std.HashSet Occurrence := {}
  let reader ← Persistence.Store.NodeReader.new source
  for entry in ← Build.entries source do
    for occurrence in (← Build.document reader entry.id).occurrences do
      queries := queries.insert occurrence
  for fact in facts do
    if let .consumed edge := fact then
      queries := queries.insert edge.producer
      expected := expected.insert edge.producer ((expected.getD edge.producer {}).insert fact)
  let mut nanos := 0
  let mut maxNanos := 0
  let mut edges := 0
  let mut pages := 0
  for occurrence in queries do
    let start ← IO.monoNanosNow
    let found ← shared.lookup (.producer occurrence) (facts.size+1) ((← IO.monoMsNow)+30000)
    let elapsed := (← IO.monoNanosNow)-start
    let oracle := expected.getD occurrence {}
    unless found.complete && found.index == shared.index.head && found.checked.size == oracle.size &&
        found.facts.all oracle.contains do throw (IO.userError "producer lookup differs from full scan")
    edges := edges+found.checked.size
    pages := pages+found.postingPages
    nanos := nanos+elapsed
    maxNanos := max maxNanos elapsed
  unless (← DB.PageMap.pin path).head == source.head do throw (IO.userError "source changed")
  IO.println (Json.mkObj [("source",toJson source.head.root),("revision",toJson source.head.revision),
    ("checkedFacts",toJson facts.size),("queries",toJson queries.size),("positive",toJson expected.size),
    ("consumptionEdges",toJson edges),("postingPages",toJson pages),("totalQueryNanos",toJson nanos),
    ("slowestQueryNanos",toJson maxNanos)]).compress
