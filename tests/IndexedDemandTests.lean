module

public import Eggshell.DB.Views

public section
namespace IndexedDemandTests
open Eggshell Eggshell.Storage

private def requireDemand (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def run (directory : System.FilePath) : IO Unit := do
  DB.Database.withOpen (directory / "demands.db") fun db => do
    let _ ← db.create
    let first ← DB.putBytes db.objects.store "first".toUTF8
    let second ← DB.putBytes db.objects.store "second".toUTF8
    let tx ← (DB.Transaction.begin (← db.snapshot)).set "a" (some first)
    let initial ← (← tx.set "b" (some second)).commit
    let a ← DB.Demand.create (DB.Query.Plan.read "a" DB.Query.Plan.done)
    let b ← DB.Demand.create (DB.Query.Plan.read "b" DB.Query.Plan.done)
    let left ← a.map fun value => (value.map (·.bytes)).getD 0
    let right ← b.map fun value => (value.map (·.bytes)).getD 0
    let total ← left.combine right (· + ·)
    let result ← total.evaluateDetailed initial
    requireDemand (result.value == 11 && result.computations == 5 && !result.reused)
      "initial demanded graph was not evaluated exactly once"
    let repeatResult ← total.evaluateDetailed initial
    requireDemand (repeatResult.value == 11 && repeatResult.computations == 0 && repeatResult.reused)
      "unchanged demand recomputed its intermediate values"
    let changed ← (← (DB.Transaction.begin initial).set "a" (some second)).commit
    let shared ← a.evaluateDetailed changed
    requireDemand (shared.computations == 1) "shared child did not observe changed source"
    let result ← total.evaluateDetailed changed
    requireDemand (result.value == 12 && result.computations == 2 && !result.reused)
      "parent accepted a shared child's reused flag despite its newer generation"
    let changedAgain ← (← (DB.Transaction.begin changed).set "b" (some first)).commit
    let result ← total.evaluateDetailed changedAgain
    requireDemand (result.value == 11 && result.computations == 3 && !result.reused)
      "changed branch recomputed the independent branch or left the parent stale"
    let historical ← total.evaluateDetailed initial
    requireDemand (historical.value == 11) "demand mixed values from different immutable snapshots"
    let doubled ← a.combine a fun x y => ((x.map (·.bytes)).getD 0) + ((y.map (·.bytes)).getD 0)
    requireDemand ((← doubled.evaluateDetailed changed).value == 12)
      "shared-node composition lost one input or deadlocked"
    IO.println "PASS demanded computation graph: unchanged branches, shared-child invalidation and snapshot isolation"

end IndexedDemandTests
