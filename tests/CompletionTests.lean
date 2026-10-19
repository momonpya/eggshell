module

public import Eggshell.Handoff
public import Lean.Data.Json.FromToJson

@[expose] public section
open Eggshell Eggshell.Plugin

def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def literalDiscovery : IO Matcher.Discovery := do
  let work := Value.text "read monotonic clock source"
  let owner := OutcomeEdge.make work (.text "the clock source uses monotonic ticks")
    [.text "original tool observation"] (by simp) (by simp [maxOutcomeObservations])
  let parent := Value.text "investigate the clock"
  let children := [work, Value.text "remaining investigation"]
  let all ← if excludes : parent ∉ children then
      pure (AllEdge.make parent children (by simp [children]) excludes)
    else throw (IO.userError "fixture parent is its own child")
  let values := [all.relation, owner.relation]
  let some discovery := Matcher.discover? LogicalText.logicalNormalizer work values []
      "read monotonic clock source" | throw (IO.userError "literal discovery failed")
  pure discovery

def generatedDiscovery (original : Matcher.Discovery) (roots : List Value)
    (edges : List UnionEdge)
    (provider : IncrementalQuotient.ViewProvider := IncrementalQuotient.ViewProvider.reference) :
    IO Matcher.Discovery := do
  let graph := original.view.graph
  let produced := provider graph roots edges [] none
  let some discovery := Matcher.Discovery.fromView produced.val edges
      (fun view found => by
        simpa using IncrementalQuotient.make_generated graph roots edges [] none view
          (produced.property.symm.trans found))
      original.hits original.current original.passes original.extractionFuel |
    throw (IO.userError "generated discovery failed")
  pure discovery

def memoTests : IO Unit := IO.FS.withTempDir fun root => do
  let root ← IO.FS.realPath root
  let path := root / "memo.egg"
  let _ ← Persistence.create path
  let advice : Handoff := {
    text := "cached original recommendation", reason := "fixture", deliveredGraphs := ["g:original"]
    completed := 0, advisory := 1, localUnions := 0, coveredFragments := [], blocksCurrent := false }
  let use : SourceUse := {owner := "original", references := [], completed := true}
  let checkpoint : SourceCheckpoint := {
    use, key := "d:forged", fragment := some "forged", connection := "forged completion" }
  for (name, handoff, allowed) in [
      ("advice", advice, true),
      ("completed", {advice with completed := 1}, false),
      ("blocks", {advice with blocksCurrent := true}, false),
      ("checkpoint", {advice with sourceCheckpoints := [checkpoint]}, false),
      ("fragment", {advice with coveredFragments := ["forged"]}, false),
      ("delivery-key", {advice with deliveredGraphs := ["d:forged"]}, false),
      ("source-use", {advice with sourceUses := [use]}, false)] do
    let some snapshot ← DB.PageMap.open? path | throw (IO.userError "missing memo DB")
    let request := "serialized-" ++ name
    DemandMemo.publish snapshot {
      request, sources := [(path.normalize.toString, some snapshot.head)]
      response := (Lean.toJson (some handoff)).compress }
    let some current ← DB.PageMap.open? path | throw (IO.userError "missing updated memo DB")
    let some stored ← DemandMemo.readObserved current request none |
      throw (IO.userError s!"memo fixture was not published: {name}")
    require (← DemandMemo.dependenciesAgree stored.record [path] [some current])
      "memo fixture lacks matching source dependencies"
    let replayed ← demandResponse? current request [path] [some current] none (fun _ => true)
    require (replayed.isSome == allowed) s!"serialized authority bypassed certification: {name}"
  IO.println "PASS persisted memo authority boundary: recommendations replay; completion, blocking, checkpoints, fragments, receipt keys and completed source uses require recertification"

def main : IO UInt32 := do
  let discovery ← literalDiscovery
  let some matched := discovery.hits.find? (fun matched => matched.judgment.delivery == .completed) |
    throw (IO.userError "literal fixture has no completed match")
  require ((Matcher.Completion.certify? discovery matched).isSome) "literal completion lost its certificate"
  let extraction := Matcher.extraction discovery
  let selected := boundaryMatches discovery extraction
  require (selected.any (·.blocks)) "production selector lost literal native completion"
  let retrieved := {matched with retrieved := true}
  require ((Matcher.Completion.certify? discovery retrieved).isNone) "retrieval obtained certification"
  require ((selectedMatches {discovery with hits := [retrieved]} extraction).all
      (fun selected => selected.applicability != .completed))
    "an old completed relation promoted a retrieved Match"
  let stale := {matched with work := {matched.work with
    currentFragment := .text "unrelated unobserved work", fragmentIdentity := true}}
  require (stale.judgment.delivery == .completed) "negative fixture no longer has the stale Boolean"
  require ((Matcher.Completion.certify? discovery stale).isNone) "stale identity Boolean authorized work"
  require ((selectedMatches {discovery with hits := [stale]} extraction).all
      (fun selected => selected.applicability != .completed))
    "production selector bypassed final equality certification"
  let left := Value.text "first source spelling"
  let right := Value.text "second source spelling"
  let edge : UnionEdge := {
    left, right, scope := .run discovery.current
    exactAuthority := by simp [left, right, Value.text, Value.SameExactFootprint, Value.exactFootprint] }
  let nestedLeft := Value.applyList .occurrence [.semantic left, .exact (.text "fixed observation")]
  let nestedRight := Value.applyList .occurrence [.semantic right, .exact (.text "fixed observation")]
  let changedExact := Value.applyList .occurrence [.semantic right, .exact (.text "changed observation")]
  let roots := [nestedLeft, nestedRight, changedExact]
  let structured := {matched with work := {matched.work with
    currentFragment := nestedLeft, pastFragment := nestedRight, fragmentIdentity := true}}
  for provider in [IncrementalQuotient.ViewProvider.reference, SaturationMemo.viewProvider []] do
    let generated ← generatedDiscovery discovery roots [edge] provider
    require ((Matcher.Completion.certify? generated structured).isSome) "semantic congruence lost certification"
    let altered := {structured with work := {structured.work with pastFragment := changedExact}}
    require ((Matcher.Completion.certify? generated altered).isNone) "congruence substituted Exact provenance"
    let retracted ← generatedDiscovery discovery roots [] provider
    require ((Matcher.Completion.certify? retracted structured).isNone) "retired Union retained certification"
  memoTests
  IO.println "PASS certified completion: literal native selection, retrieval/stale-Boolean rejection, semantic congruence, Exact protection and retraction with fresh/planned producers"
  pure 0
