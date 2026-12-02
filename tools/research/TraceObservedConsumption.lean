import Eggshell.SynapseIndex
import Eggshell.SynapseBuild

open Lean System Eggshell Eggshell.Synapses

def main (args : List String) : IO Unit := do
  let [db,report] := args | throw (IO.userError "expected project DB and frozen audit")
  let source ← DB.PageMap.pin (← IO.FS.realPath (.mk db))
  let audit ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk report)))
  unless audit.getObjValD "accepted" == true && audit.getObjValD "head" == toJson source.head do
    throw (IO.userError "wrong recorded source")
  let some index ← Index.openShared? source | throw (IO.userError "no prepared shared index")
  let facts ← Index.allFacts index.index
  unless facts.size == index.manifest.facts do throw (IO.userError "incomplete preparation")
  Index.checkFacts source.head.identity .shared facts
  let nodes ← Persistence.Store.NodeReader.new source
  let mut docs : Std.HashMap Occurrence Extraction.Document := {}
  for entry in ← Build.entries source do
    let doc ← Build.document nodes entry.id
    if doc.native then
      for o in doc.occurrences do docs := docs.insert o doc
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let mut rows := #[]
  for topic in topics do
    for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
      let observation ← IO.ofExcept (b.getObjValAs? Read "read")
      let file ← IO.ofExcept (b.getObjValAs? Synapses.File "file")
      let start ← IO.ofExcept (b.getObjValAs? Nat "referenceFirst")
      let stop ← IO.ofExcept (b.getObjValAs? Nat "referenceLast")
      let target : Range := ⟨.file file,start,stop⟩
      let mut touching := #[]
      let mut matchedProducer := 0
      for fact in facts do
        let .consumed edge := fact | continue
        let spans := edge.rows.filterMap (·.intersection? target)
        if edge.producer == observation.occurrence then matchedProducer := matchedProducer+1
        if spans.isEmpty then continue
        let consumer := docs[edge.consumer]?.bind (·.workText)
        let producer := docs[edge.producer]?.bind (·.workText)
        touching := touching.push (Json.mkObj [("term",toJson edge.term),("kind",toJson edge.kind),("rows",toJson spans),
          ("producer", toJson (producer.bind (fun w => (Extraction.workCommand w).toOption))),
          ("consumer", toJson (consumer.bind (fun w => (Extraction.workCommand w).toOption)))])
      rows := rows.push (Json.mkObj [("topic",topic.getObjValD "topic"),("item",b.getObjValD "name"),
        ("issuer",toJson observation.occurrence),("boundProducerTotal",toJson matchedProducer),("exactTouches",toJson touching)])
  IO.println (toJson rows).pretty
