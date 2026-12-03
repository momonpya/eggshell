import Eggshell.ConsumerAliasRows
import tools.research.RepeatedSourceRuns

open Lean System Eggshell Eggshell.DB Eggshell.Synapses

def main (args : List String) : IO Unit := do
  let [database,workspace] := args | throw (IO.userError "expected study DB and immutable workspace")
  let db ← PageMap.pin (.mk database)
  let some cache ← CanonicalSource.Cache.openShared? db | throw (IO.userError "missing file rows")
  let path ← ConsumerAliasRows.directory db .database
  if ← path.pathExists then throw (IO.userError "index destination exists")
  let reader ← Persistence.Store.NodeReader.new db
  let docs ← (← Build.entries db).mapM fun entry => Build.document reader entry.id
  let (postings,skipped) ← Research.RepeatedSourceRuns.rowPostings db.head.identity docs cache.registry (.mk workspace)
  let table ← PageMap.create path (ConsumerAliasRows.authority db)
  let _ ← PageMap.withWriter table fun writer => do
    let mut written : Std.HashSet Occurrence := {}
    for doc in docs do
      let some rows := postings[doc.owner]? | continue
      let pages := (ConsumerAliasRows.pages rows).map fun p =>
        (Index.contentKey p.file ++ ":" ++ toString p.page,(toJson p).compress.toUTF8)
      for occurrence in doc.occurrences do
        if written.contains occurrence then throw (IO.userError "ambiguous source occurrence")
        written := written.insert occurrence
        let stem := Index.contentKey occurrence ++ ":"
        for (name,data) in pages do writer.put (stem ++ name) (some data)
    unless (← PageMap.pin (.mk database)).head == db.head do throw (IO.userError "publication moved")
    writer.put "source" (some (toJson db.head).compress.toUTF8)
  IO.println (Json.mkObj [("sourceRoot",toJson (db.head.root.map (·.checksum))),("owners",toJson postings.size),
    ("rows",toJson (postings.toArray.map (·.2.size)).sum),("unavailableDependencyOwners",toJson skipped)]).compress
