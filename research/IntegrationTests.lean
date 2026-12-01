module

public import Eggshell.Handoff
public import research.AllUnion

@[expose] public section
open Eggshell Lean
open Eggshell.Research

def require (valid : Bool) (message : String) : IO Unit :=
  unless valid do throw (IO.userError message)

def originalAll (parent : Value) (children : List Value) : IO AllEdge := do
  let relation := Value.applyList .all ((.semantic, parent) :: children.map Ref.semantic)
  let some edge := AllEdge.fromValue? relation | throw (IO.userError "invalid source All fixture")
  pure edge

/-- Exercise real DB publication and the same typed source-owned pull used by
Provider. Affinities are explicit test inputs, not claims about MiniLM quality. -/
def main : IO Unit := do
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    let database := directory / "source-all.egg"
    let query := Value.text "first complete investigation"
    let other := Value.text "second complete investigation"
    let a := Value.text "read configuration"
    let b := Value.text "check downstream behavior"
    let c := Value.text "inspect settings"
    let d := Value.text "examine affected callers"
    let first ← originalAll query [a, b]
    let second ← originalAll other [d, c]
    let one := OutcomeEdge.make query (.text "original evidence A") [] (by simp) (by decide)
    let two := OutcomeEdge.make other (.text "original evidence B") [] (by simp) (by decide)
    let graph := Graph.empty (.text "source-all-native-fixture")
    let some transaction := (Transaction.begin graph).stageValues?
        [first.relation, second.relation, one.relation, two.relation] |
      throw (IO.userError "source fixture did not pass publication types")
    let some graph := Transaction.commitIfCurrent graph transaction |
      throw (IO.userError "source fixture changed publication authority")
    Persistence.saveAtomic database graph
    let before ← IO.FS.readBinFile (database / "head")
    let snapshot ← DB.PageMap.pin database
    let documents ← Persistence.Store.searchDocuments snapshot
    require (documents.length == 2) "real source owners were not indexed"
    let response : SemanticMatcher.IndexedResponse := {related := [0, 1], ranked := [0, 1]}
    let pull ← IO.ofExcept (SemanticMatcher.SelectedWorkPull.check? documents response [0, 1])
    let sources := documents.toArray.map Plugin.IndexedSemanticSource.stored
    let json ← Plugin.readSelectedSemanticGraph snapshot sources documents [] pull
    let encoded ← IO.ofExcept (json.getObjValAs? (List Json) "all")
    let all ← encoded.mapM fun row => do
      let value ← IO.ofExcept (Persistence.valueFromJson (row.compress.length + 1) row)
      let some edge := AllEdge.fromValue? value | throw (IO.userError "source All became partial")
      pure edge
    require (all.length == 2 && all.contains first && all.contains second)
      "typed pull changed a parent, omitted a child or fabricated a source relation"
    let some ac := WeightedUnion.hypothesis? query a c 800 |
      throw (IO.userError "first source hypothesis rejected")
    let some bd := WeightedUnion.hypothesis? query b d 700 |
      throw (IO.userError "second source hypothesis rejected")
    let roots := [query, other, a, b, c, d]
    let some complete := AllUnion.saturate? roots all [ac, bd] |
      throw (IO.userError "source-backed complete saturation rejected")
    require (AllUnion.strength complete query other == 700)
      "real source pull did not activate parent correspondence at its bottleneck"
    let some missing := AllUnion.saturate? roots all [ac] |
      throw (IO.userError "source-backed partial matching rejected")
    require (AllUnion.strength missing query other == 0)
      "real source pull accepted an unmatched original child"
    require (before == (← IO.FS.readBinFile (database / "head")))
      "source-owned pull or saturation mutated authoritative evidence"
    IO.println "PASS: native DB publication → typed Work pull → complete original All → graded parent inference; unmatched child rejects; authoritative head unchanged"
  finally
    IO.FS.removeDirAll directory
