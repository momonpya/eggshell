import tools.research.ObservedOptionInventory
import Eggshell.ObservedSpellingBridge

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.SpellingBridge
open Eggshell.Synapses.ObservedOptionState (Passage)

def main (args : List String) : IO Unit := do
  let [directory] := args | throw (IO.userError "expected writable study database")
  let db ← PageMap.pin (.mk directory)
  if (← at? db .database).isSome then IO.println "{\"ready\":true}"; return
  let some cache ← Cache.openShared? db | throw (IO.userError "warm original source rows first")
  let mut byFile : Std.HashMap File (Array (Nat × String)) := {}
  for (k,a) in cache.registry.atoms do byFile := byFile.insert k.file ((byFile.getD k.file #[]).push (k.line,a.code))
  let mut terms : Std.HashMap Word (Array Passage) := {}
  let mut symbols : Std.HashMap Symbol (Array Witness) := {}
  for (file,lines) in byFile.toArray do
    for group in PrepareObservedOptionState.groups file (lines.qsort fun a b => a.1 < b.1) do
      let words := QueryLiterals.query (String.intercalate " " group.text.toList)
      if words.isEmpty then continue
      let names := (group.text.toList.flatMap qualified).eraseDups
      for w in words do
        terms := terms.insert w ((terms.getD w #[]).push group.span)
        for tag in names do
          let parts := IdentifierParts.parts (fun _ => false) tag.2
          if w.length < parts.length && QueryLiterals.suffix w parts then
            symbols := symbols.insert tag ((symbols.getD tag #[]).push ⟨w,group.span⟩)
  let target ← path db .database
  let table ← match ← PageMap.open? target with
    | some t => pure t
    | none => PageMap.create target (authority db)
  unless table.head.authority == authority db do throw (IO.userError "foreign index")
  let _ ← PageMap.withWriter table fun writer => do
    for (term,hits) in terms.toArray do writer.put ("word:" ++ Index.contentKey term) (some (toJson hits).compress.toUTF8)
    for (tag,hits) in symbols.toArray do writer.put ("symbol:" ++ Index.contentKey tag) (some (toJson hits).compress.toUTF8)
    unless (← PageMap.pin db.directory).head == db.head do throw (IO.userError "project changed during preparation")
    writer.put "source" (some (toJson db.head).compress.toUTF8)
  IO.println (Json.mkObj [("source",toJson db.head),("symbols",toJson symbols.size),("words",toJson terms.size)]).compress
