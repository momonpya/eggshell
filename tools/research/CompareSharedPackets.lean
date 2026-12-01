import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery
import Eggshell.SynapseUsage

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private abbrev Bindings := Std.HashSet (Key × Packet.ReadOrigin)

private def checked (registry : Registry) (text : String) : Except String Bindings := do
  let mut found : Bindings := {}
  for row in Extraction.sharedSpellings text do
    let key : Key := ⟨row.file,row.number⟩
    let some atom := registry.atoms[key]? | throw "displayed coordinate absent from publication"
    unless atom.code == row.code do throw "displayed source differs from publication"
    let origins := atom.origins.toArray.map Packet.readOrigin |>.filter row.origins.contains
    if origins.isEmpty then throw "displayed row has no matching original read"
    for origin in origins do found := found.insert (key,origin)
  if found.isEmpty then throw "packet has no checked shared source rows"
  return found

private def positions (body : String) : Except String (List Range) := do
  let mut found := #[]
  let mut inside := false
  for line in body.splitOn "\n" do
    if line == "SAVED SOURCE POSITIONS" then
      if inside then throw "nested position catalogue"
      inside := true
    else if line == "END SAVED SOURCE POSITIONS" then
      unless inside do throw "unexpected catalogue end"
      inside := false
    else if inside && !line.startsWith "Positions alone " then
      let value ← Json.parse line
      if let .ok group := fromJson? (α := Delivery.Locations.Group) value then
        found := found ++ (Delivery.Locations.expand [group]).toArray
      else found := found.push (← fromJson? (α := Range) value)
  if inside then throw "unclosed position catalogue"
  return found.toList

def main (args : List String) : IO Unit := do
  let [db,original,newPacket] := args | throw (IO.userError "expected DB and two captured body paths")
  let source ← DB.PageMap.pin db
  let some ready ← Cache.openShared? source | throw (IO.userError "canonical source cache unavailable")
  let parent ← IO.FS.readFile original
  let candidate ← IO.FS.readFile newPacket
  let before ← IO.ofExcept (checked ready.registry parent)
  let after ← IO.ofExcept (checked ready.registry candidate)
  let rows := fun (pairs : Bindings) => Std.HashSet.ofArray (pairs.toArray.map Prod.fst)
  let earlier := rows before
  let later := rows after
  let catalogue ← IO.ofExcept (positions parent)
  let next ← IO.ofExcept (positions candidate)
  IO.println (Json.mkObj [("revision",toJson source.head.revision),("parentRows",toJson earlier.size),
    ("candidateRows",toJson later.size),("lostRows",toJson (earlier.toArray.filter (!later.contains ·)).size),
    ("addedRows",toJson (later.toArray.filter (!earlier.contains ·)).size),
    ("lostReadBindings",toJson (before.toArray.filter (!after.contains ·)).size),
    ("positionRanges",toJson catalogue.length),("sameOrderedPositions",toJson (catalogue == next)),
    ("parentBodySha256",toJson (Sha256.hex parent.toUTF8)),
    ("candidateBodySha256",toJson (Sha256.hex candidate.toUTF8))]).compress
