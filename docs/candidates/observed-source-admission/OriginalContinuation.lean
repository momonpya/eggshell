module

public import Eggshell.CanonicalSourceCache

public section

open Lean Eggshell Eggshell.DB Eggshell.Synapses.CanonicalSource

def sameObservation (a b : Origin) : Bool :=
  a.binding.database == b.binding.database && a.binding.owner == b.binding.owner &&
    a.binding.work == b.binding.work && a.occurrence == b.occurrence

/-- Follow one actual observation from the final visible line. A gap or a
different occurrence ends the prefix. The bound counts only additional rows. -/
def continuation (file : Synapses.File) (boundary : Nat) (rows : Array StoredRow) (cap : Nat) :
    Array StoredRow := Id.run do
  let some anchor := rows.find? (fun row => row.key == ⟨file,boundary⟩) | return #[]
  let mut witnesses := anchor.origins
  let mut next := #[]
  for line in [boundary+1:boundary+1+cap] do
    let some row := rows.find? (fun row => row.key == ⟨file,line⟩) | break
    witnesses := witnesses.filter (fun witness => row.origins.any (sameObservation witness))
    if witnesses.isEmpty then break
    next := next.push row
  return next

def main (args : List String) : IO Unit := do
  let [database,fileJson,frontierText] := args |
    throw (IO.userError "expected DB directory, immutable file identity and final visible line")
  let file ← IO.ofExcept (Json.parse fileJson >>= fromJson? (α := Synapses.File))
  let some frontier := frontierText.toNat? | throw (IO.userError "invalid visible line")
  let snapshot ← PageMap.pin (.mk database)
  let some original ← Cache.pin? snapshot .database |
    throw (IO.userError "original coordinate index is not ready for this publication")
  let cap := 32
  let firstPage := Blocks.page frontier
  let lastPage := Blocks.page (frontier+cap)
  let rows ← (List.range (lastPage+1-firstPage)).foldlM (fun rows n =>
    return rows ++ (← original.bucket file (firstPage+n))) #[]
  let extra := continuation file frontier rows cap
  let measured := extra.foldl (fun sum row => sum + row.code.utf8ByteSize) 0
  IO.println (Json.mkObj [("file",toJson file),("frontier",toJson frontier),("cap",toJson cap),
    ("root",toJson (snapshot.head.root.map (·.checksum))),("buckets",toJson (lastPage+1-firstPage)),
    ("extension",toJson (extra.map (·.key.line))),("codeBytes",toJson measured),
    ("owners",toJson (Rows.owners extra).toArray),
    ("capRespected",toJson (decide (extra.size ≤ cap)))]).compress
