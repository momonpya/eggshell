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
