import Eggshell.GraphStore

open Eggshell Persistence.Store DB.PageMap

private def check (condition : Bool) (message : String) : IO Unit := do
  unless condition do throw (IO.userError message)

private def addRoot (snapshot : DB.PageMap.Snapshot) (value : Value) : IO Unit := do
  let _ ← withWriter snapshot fun writer => do
    let intern : Intern := ⟨writer, ← IO.mkRef {}⟩
    intern.root value

private def compareLookup (reader : NodeReader snapshot) (value : Value) (present : Bool) : IO Unit := do
  let expected ← liveRoot? snapshot value
  check (expected.isSome == present) "fixture did not produce the requested membership"
  for _ in [:2] do
    check ((← reader.liveRoot? value) == expected) "reader differs from the original lookup"

def main (args : List String) : IO Unit := do
  let [output] := args | throw (IO.userError "expected a new fixture directory")
  let dir : System.FilePath := output
  IO.FS.createDir dir
  let a ← create (dir / "a.egg") "alpha"
  let b ← create (dir / "b.egg") "beta"
  let x := Value.text "first immutable root"
  let y := Value.text "second immutable root"
  let emptyReader ← NodeReader.new a
  compareLookup emptyReader x false
  addRoot a x
  addRoot b y
  let a₁ ← pin a.directory
  let b₁ ← pin b.directory
  let readerA ← NodeReader.new a₁
  let readerB ← NodeReader.new b₁
  compareLookup readerA x true
  compareLookup readerA y false
  compareLookup readerB y true
  compareLookup readerB x false
  compareLookup emptyReader x false
  let some (_,id) ← readerA.liveRoot? x | throw (IO.userError "missing live fixture root")
  let _ ← withWriter a₁ fun wr => removeRoot wr id
  let a₂ ← pin a.directory
  compareLookup (← NodeReader.new a₂) x false
  compareLookup readerA x true
  compareLookup readerB y true
  let exact := Value.apply .inquiry (.exact x .nil)
  let semantic := Value.apply .inquiry (.semantic x .nil)
  addRoot a₂ exact
  let afterExact ← pin a.directory
  let structural ← NodeReader.new afterExact
  compareLookup structural exact true
  compareLookup structural semantic false
  compareLookup readerB exact false
  IO.println "pinned root lookups agree across presence, absence, retraction, projects and reference authority"
