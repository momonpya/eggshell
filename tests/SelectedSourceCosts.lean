import Eggshell.Handoff

open Eggshell Eggshell.Plugin Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def row (file : File) (line : Nat) (read : String) : StoredRow :=
  ⟨⟨file,line⟩,"実測",#[⟨⟨"s","t",read⟩,⟨"project",read,"work",line,line+1⟩⟩]⟩

/-- Compare the production budget to independently serialized selected data,
including a repeated read, a shared row and the same read in another file. -/
def main : IO Unit := do
  let file : File := ⟨"例.cpp",Sha256.hex "contents".toUTF8,100⟩
  let other := {file with relative := "other.cpp"}
  let some owner := OutcomeEdge.fromValue? (.applyList .outcome
    [(.semantic,.text "work"),(.semantic,.text "result")]) | throw (IO.userError "invalid fixture")
  let slice : TransportSlice := {keys := [],text := "",members := [],visibleKeys := []}
  let observations := #[row file 1 "読み\"A",row file 1 "B",row file 2 "読み\"A",row other 1 "B"]
  let family : SharedRangeAdapter.Family := {owner,template := slice,windows := [],cached := observations}
  let units := observations.toList.map fun item =>
    ({family := 0,slice := {slice with shared := some {rows := #[item]}},ranges := []} : SharedRangeAdapter.UnitPlan)
  let packetFrame := Packet.wrapper ++ Packet.footer
  let some p := SharedRangeAdapter.problem [family] units [] (packetFrame.length,packetFrame.utf8ByteSize) (120000,480000) |
    throw (IO.userError "planner rejected checked rows")
  unless p.offers.size == observations.size do throw (IO.userError "lost source offer")
  let indexes := List.finRange p.offers.size
  for mask in [0:2^observations.size] do
    let selected := indexes.filter fun i => mask.testBit i.val
    let some items := selected.toArray.mapM (fun i => observations[i.val]?) |
      throw (IO.userError "missing fixture observation")
    let rows ← IO.ofExcept (Delivery.merge items)
    let body := (⟨rows,""⟩ : Delivery.Part).render
    unless SharedCoverage.cost p selected == (body.length,body.utf8ByteSize) do
      throw (IO.userError s!"wire and planner cost differ for subset {mask}")
  IO.println "All 16 selections match the rendered character and UTF-8 byte counts."
  let entry : Range := ⟨.file file,1,2⟩
  let candidates := [#[row file 1 "R"], #[row file 1 "R",row other 2 "R"],
    #[row file 1 "R",row file 2 "R"]]
  let family := {family with entryScopes := [entry], cached := candidates.toArray.flatten}
  let choices := candidates.map fun rows =>
    ({family := 0,slice := {slice with shared := some {rows}},ranges := []} : SharedRangeAdapter.UnitPlan)
  let pieces := [1,2].map fun n =>
    ({family := 0,first := n,last := n+1,baseWeight := 0,weight := 1,
      sourceKey := some ⟨file,n⟩} : SharedRangeAdapter.CuePiece)
  let some p := SharedRangeAdapter.problem [family] choices pieces (0,0) (120000,480000) |
    throw (IO.userError "missing scope fixture")
  let benefits := (List.finRange p.offers.size).map (fun i => SharedCoverage.benefit p [i])
  unless benefits == [0,0,2] do throw (IO.userError s!"incorrect scope benefits: {benefits}")
  IO.println "Only a complete same-file scope earned its entry evidence."

  let revised := {file with fingerprint := Sha256.hex "changed contents".toUTF8}
  let firstRead := row file 1 "first"
  let alternatives := #[row file 1 "second",row revised 1 "second",row file 2 "second"]
  let sharedFamilies := [{family with cached := #[firstRead]}, {family with cached := alternatives}]
  let firstOffer : SharedRangeAdapter.UnitPlan := ⟨0,{slice with shared := some {rows := #[firstRead]}},[(1,2)]⟩
  let offers := firstOffer :: alternatives.toList.map (fun item =>
    (⟨1,{slice with shared := some {rows := #[item]}},[(12,13)]⟩ : SharedRangeAdapter.UnitPlan))
  let cue : SharedRangeAdapter.CuePiece :=
    {family := 0,first := 1,last := 2,weight := 11,sourceKey := some firstRead.key}
  let some p := SharedRangeAdapter.problem sharedFamilies offers [cue] (0,0) (120000,480000) true |
    throw (IO.userError "missing shared cue fixture")
  let scores := (List.finRange p.offers.size).map (fun i => SharedCoverage.benefit p [i])
  unless scores == [11,11,0,0] && SharedCoverage.benefit p ((List.finRange p.offers.size).take 2) == 11 do
    throw (IO.userError s!"shared cue follows the wrong source: {scores}")
  IO.println "Two admitted reads of one immutable row satisfy the same cue once."

  let owners : ObservedBlocks.Owners :=
    ({} : ObservedBlocks.Owners).insert ("project","R") ⟨"work",#[file],[]⟩
  let witness := SelectedLocationEvidence.admittedWitness? owners
  let sameRead := #[row file 1 "R", row file 2 "R"]
  let otherRead := #[row file 1 "R", row file 2 "different-read"]
  let foreignRead := sameRead.map fun item => {item with origins := item.origins.map fun origin =>
    {origin with binding := {origin.binding with database := "other-project"}}}
  let changedWork := sameRead.map fun item => {item with origins := item.origins.map fun origin =>
    {origin with binding := {origin.binding with work := "different-work"}}}
  unless (witness "project" file sameRead).isSome && (witness "project" file otherRead).isNone &&
      (witness "other-project" file sameRead).isNone && (witness "project" file foreignRead).isNone &&
      (witness "project" file changedWork).isNone &&
      (witness "project" {file with fingerprint := Sha256.hex "unrelated contents".toUTF8} sameRead).isNone do
    throw (IO.userError "locator witness exceeded the admitted read")
  IO.println "Locator witnesses preserve the admitted project, Work, fingerprint and complete read."
