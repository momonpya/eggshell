import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery
import Eggshell.ObservedDefinitions

open Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Lean Eggshell.DB Eggshell.Persistence.Store

private def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def sample (file : File) (base : Nat) : Array StoredRow :=
  #["", "entry", "  a", "  b", ""].zipIdx.map fun (code, offset) =>
    ⟨⟨file,base+offset⟩,code,#[]⟩

private def alternatives (file : File) : Array StoredRow :=
  #["previous","first:","second:","  value","  result","following:"].zipIdx.map fun (code,i) =>
    ⟨⟨file,254+i⟩,code,#[⟨⟨"chat","turn","read"⟩,⟨"project","owner","work",20*i,20*i+10⟩⟩]⟩

private def checkPackedRows (file other : File) : IO Unit := do
  let rows : Array StoredRow := (Array.range 16).map fun i =>
    let session := s!"workspace session {i % 2}"
    let origin : Origin := ⟨⟨session,"turn","read"⟩,⟨"project","owner","work",200*i,200*i+10⟩⟩
    ⟨⟨file,256+i⟩,"  原文\tcode",#[origin]⟩
  let checked ← IO.ofExcept (RowWire.packExact rows)
  let bytes := (RowWire.codec.encode checked.val).toByteArray
  require (checked.val.heads.length == 2 && bytes.size < (toJson rows).compress.utf8ByteSize &&
    (← IO.ofExcept (RowWire.read bytes)) == rows)
    "packed rows changed code, repeated origin identities or source offsets"
  require (!(RowWire.read (bytes.push 0)).isOk) "accepted trailing bytes in a row bucket"
  let bad := {checked.val with heads := []}
  require (!(RowWire.read (RowWire.codec.encode bad).toByteArray).isOk) "resolved an unknown origin"
  let mixed := rows.modify 0 (fun r => {r with key := {r.key with file := other}})
  require (!(RowWire.packExact mixed).isOk) "packed more than one source fingerprint"

private def checkObservedDefinitionEntry (file : File) : IO Unit := do
  let lines := #["static void runStage(Foo &foo,", "                     Bar &bar) {",
    "  applyOptions(foo, bar);", "", "  " ++ String.ofList (List.replicate 2048 'x') ++ ";", "}"]
  let content := "\n".intercalate lines.toList
  let subject := Synapses.ObservationContext.originalSubject "work" content
  let mut offset := 0
  let mut run : Array ObservedFileRuns.Row := #[]
  for (code,index) in lines.zipIdx do
    run := run.push ⟨⟨file,index+1⟩,"owner",#[Range.original subject offset (offset+code.length)],code⟩
    offset := offset+code.length+1
  let #[definition] := ObservedDefinitions.definitions #[run] |
    throw (IO.userError "multiline definition was not indexed")
  let entry := definition.deliveryExtent.val
  require (definition.name == "runStage" && definition.first == 1 && definition.last == 6 &&
    entry.first == 1 && entry.last == (lines.extract 0 3).foldl (fun n line => n+line.length+1) 0 - 1)
    "a large definition should deliver its recorded bounded entry"
  let split := run.modify 1 (fun row => {row with owner := "other"})
  require ((ObservedDefinitions.definitions #[split]).isEmpty) "joined the declarations of two different reads"

private def checkDefinitionWrites (directory : System.FilePath) (file other : File) : IO Unit := do
  let original ← PageMap.create (directory / "each.egg") "definitions written per owner"
  let batched ← PageMap.create (directory / "batch.egg") "definitions written per batch"
  let read := fun (snapshot : PageMap.Snapshot) target =>
    readChunks snapshot snapshot.get (Index.contentKey target) 0
  let write := fun (snapshot : PageMap.Snapshot) (staged remove : Bool) => do
    let (_,_,bytes) ← PageMap.withWriter snapshot fun writer => do
      let batch ← IO.mkRef {}
      for owner in List.range 16 do
        let name := s!"owner-{owner}"
        let subject := ObservationContext.originalSubject name s!"original read {owner}"
        let target := if owner < 12 then file else other
        let additions : Array ObservedDefinitions.Definition := (Array.range 12).map fun i =>
          ⟨target,3*i+1,3*i+3,s!"function_{i}",name,Range.original subject (80*i) (80*i+39),none⟩
        let edit := fun (rows : Array ObservedDefinitions.Definition) =>
          if remove then rows.filter (·.owner != name)
          else (rows ++ additions).qsort ObservedDefinitions.prefer
        if staged then
          ObservedOperationCache.editDefinitions writer batch target edit
        else
          let tag := Index.contentKey target
          ObservedOperationCache.storeRows writer tag (edit (← ObservedOperationCache.getRows writer tag))
      if staged then ObservedOperationCache.publishDefinitions writer batch
    return (← PageMap.pin snapshot.directory,bytes)
  let (each,eachBytes) ← write original false false
  let (once,onceBytes) ← write batched true false
  require ((← read each file) == (← read once file) && (← read each other) == (← read once other))
    "batching changed exact prepared definitions or crossed file fingerprints"
  require (onceBytes < eachBytes) "batching did not reduce physical index appends"
  let old ← read once file
  let (next,_) ← write once true true
  require ((← next.get (key (Index.contentKey file) 0)).isNone &&
    (← next.get (key (Index.contentKey other) 0)).isNone && (← read once file) == old)
    "retractions hid another file or changed a pinned definition reader"
  IO.println s!"Definition append bytes for repeated reads: per owner {eachBytes}, per batch {onceBytes}."

private def checkTerminators (file other : File) : IO Unit := do
  let rows (last : File) (opening closing : String) : Array StoredRow :=
    #[⟨⟨file,10⟩,"prior",#[]⟩, ⟨⟨file,11⟩,opening,#[]⟩,
      ⟨⟨file,12⟩,"  data",#[]⟩, ⟨⟨last,13⟩,closing,#[]⟩]
  for (opening,closing) in [("entry {","}"),("entry [","],"),("entry (",");")] do
    let original := rows file opening closing
    require (Blocks.intervals original == #[(11,13)]) "the published block lost its terminator"
    let witness : Fin original.size := ⟨2,by simp [original,rows]⟩
    require ((Records.close original (Records.prepare original) [witness]).map (·.key.line) == #[12,11,13])
      "delivery omitted an observed terminator"
  require (Blocks.intervals (rows file "entry {" "} else {") == #[(11,12)] &&
    Blocks.intervals (rows file "entry {" "]") == #[(11,12)] &&
    (Blocks.intervals (rows other "entry {" "}")).isEmpty)
    "an unrelated or foreign boundary was admitted"

private def pagedRows (directory : System.FilePath) (a b : File) : IO Unit := do
  let left := alternatives a
  let right := (alternatives b).map fun row =>
    {row with origins := row.origins.map fun o => {o with binding := {o.binding with owner := "other"}}}
  let both := left ++ right
  let reference ← IO.ofExcept (load "project" both)
  let root ← Blocks.publish directory "project" both none fun writer space _ =>
    Rows.stage writer space both none
  let openRoot := fun root => do
    let some reader ← Blocks.open? directory "project" root | throw (IO.userError "missing row root")
    return reader
  let old ← openRoot root
  let all ← IO.ofExcept (load "project" (← Rows.readAll old))
  require (all.store == reference.store) "paged registry disagrees with the flat row oracle"
  let requested := Std.HashSet.ofList ["owner", "missing"]
  let selectOwner := fun registry =>
    (Delivery.byOwner registry (Std.HashSet.ofList [("project","owner")])).getD "owner" #[]
  let selected ← IO.ofExcept (load "project" (← Rows.readOwners old requested))
  require (orderFileRows (selectOwner selected) == orderFileRows (selectOwner reference))
    "owner projection differs from the full reader"
  require (selected.store.all (·.key.file == a)) "owner reader opened an unrelated file bucket"
  let scope : Range := ⟨.file a,255,257⟩
  let paged ← IO.ofExcept (load "project" ((← Rows.readFileBucket old a 1) ++
    (← Rows.readFileBucket old a 2)))
  require ((paged.resolve? scope).map (·.rows) == (reference.resolve? scope).map (·.rows))
    "file range disagrees across adjacent pages"
  require ((← Rows.readOwners old (Std.HashSet.ofList ["missing"])).isEmpty)
    "missing owner read an unrelated bucket"
  let replacement := right.map fun row => if row.key.line == 254 then {row with code := "new"} else row
  let latest ← Blocks.publish directory "project" replacement (some (root,Std.HashSet.ofList [a,b])) fun writer space delta =>
    Rows.stage writer space replacement (if delta then some (old,Std.HashSet.ofList [a,b]) else none)
  let current ← openRoot latest
  require ((← Rows.readOwners current requested).isEmpty) "delta retained a retired owner posting"
  require ((← Rows.readOwners old requested).size == left.size) "delta invalidated a pinned posting"
  let changed ← IO.ofExcept (load "project" (← Rows.readAll current))
  let expected ← IO.ofExcept (load "project" replacement)
  require (changed.store == expected.store) "delta disagrees with a clean original row projection"

private def wideRows (directory : System.FilePath) : IO Unit := do
  let text := String.ofList (List.replicate 12288 'b')
  let mut rows := #[]
  for index in [:23] do
    let file : File := ⟨s!"component-{index}", Sha256.hex (toString index).toUTF8, 2097152⟩
    for line in [1:123] do
      let offset := (line-1)*text.length
      let owner := s!"reader-{index}"
      let origin : Origin := ⟨⟨"chat","turn",owner⟩,⟨"project",owner,"work",offset,offset+text.length⟩⟩
      rows := rows.push (⟨⟨file,line⟩,text,#[origin]⟩ : StoredRow)
  let bodyBytes : Nat := rows.foldl (fun n row => n + row.code.utf8ByteSize) 0
  require (bodyBytes > 32*1024*1024) "expected a corpus exceeding the old aggregate ceiling"
  let root ← Blocks.publish directory "project" #[] none fun writer space _ =>
    Rows.stage writer space rows none
  let some reader ← Blocks.open? directory "project" root | throw (IO.userError "wide row store did not open")
  let found ← Rows.readOwners reader (Std.HashSet.ofList ["reader-22"])
  require (found.size == 122 && found.all (fun row => row.key.file.relative == "component-22"))
    "wide store returned an incomplete or foreign owner projection"
  let some first := rows[0]? | throw (IO.userError "missing wide fixture rows")
  require ((← Rows.readFileBucket reader first.key.file 0).size == 122)
    "wide store lost the first original file bucket"
  IO.println s!"Opened {bodyBytes} original bytes, with {found.size} rows for the selected owner."

private def compareRows (db oldRows : System.FilePath) : IO Unit := do
  let snapshot ← Eggshell.DB.PageMap.pin db
  let some pin ← Cache.pin? snapshot .database | throw (IO.userError "missing candidate publication")
  let flat ← Cache.decode (α := Array StoredRow) (← FileSystem.boundedBytes oldRows (32*1024*1024))
  let expected ← IO.ofExcept (load snapshot.head.identity flat)
  let materialized ← pin.materialize
  require (materialized.registry.store == expected.store) "published rows differ from the flat oracle"
  let knownOwners := Rows.owners flat
  for owner in knownOwners do
    let requested : Std.HashSet (String × String) := Std.HashSet.ofList [(snapshot.head.identity,owner)]
    let selected ← pin.registryForOwners (Std.HashSet.ofList [owner])
    let project := fun registry => orderFileRows ((Delivery.byOwner registry requested).getD owner #[])
    require (project selected == project expected) "indexed owner projection differs from the flat oracle"
  for row in flat do
    let some atom ← pin.atom? row.key | throw (IO.userError "missing original point")
    require ((expected.atoms[row.key]?).any (fun old =>
      old.code == atom.code && old.origins.toArray == atom.origins.toArray))
      "indexed original point differs from the flat oracle"
  IO.println s!"Flat oracle matched {flat.size} original rows and {knownOwners.size} owner projections."

private def canonicalRead (file tag : String) (first last : Nat)
    (fingerprint := 'a') (conflict := false) : List Value := Id.run do
  let work := Value.text ("shell\n" ++ (Json.mkObj [
    ("command",toJson s!"nl -ba {file} | sed -n '{first},{last}p'")]).compress)
  let content := "\n".intercalate ((List.range (last+1-first)).map fun i =>
    s!"  {first+i}\t" ++ (if conflict then "conflict" else s!"row-{first+i}")) ++ "\n"
  let output := Value.text content
  let event := Value.applyList .occurrence [Ref.semantic output,Ref.semantic work,
    Ref.exact (.text "session"),Ref.exact (.text "turn"),Ref.exact (.text tag)]
  let outcome := OutcomeEdge.make work output [event] (by simp) (by simp [maxOutcomeObservations])
  let evidence := SourceEvidence.receipt (.text "session") (.text "turn") (.text tag) outcome.relation {
    workspace := "/fixture", complete := true,
    files := [⟨file,some ⟨100000,String.ofList (List.replicate 64 fingerprint)⟩⟩] }
  return [outcome.relation,evidence]

private def publishOriginals (source : PageMap.Snapshot) (added : List Value)
    (removed : List Nat := []) : IO (PageMap.Snapshot × List Nat) := do
  let (ids,_,_) ← PageMap.withWriter source fun writer => do
    for owner in removed do removeRoot writer owner
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let ids ← added.mapM intern.root
    writeChange writer ⟨ids,removed,false⟩
    return ids
  return (← PageMap.pin source.directory,ids)

private def mixedRead (file tag : String) (occurrence := tag) : List Value × String × File := Id.run do
  let lines := [s!"void {tag}() " ++ "{", s!"  use_{tag}();", "}", ""]
  let text := "\n".intercalate lines
  let fingerprint := ObservedSourceImage.fingerprint text.toUTF8
  let dependency : File := ⟨file,fingerprint,text.utf8ByteSize⟩
  let work := Value.text ("shell\n" ++ (Json.mkObj [
    ("command",toJson s!"rg -n name {file}\nnl -ba {file}")]).compress)
  let content := "\n".intercalate ("search output" :: (lines.take 3).zipIdx.map (fun (line,i) =>
    s!"  {i+1}\t{line}")) ++ "\n"
  let output := Value.text content
  let event := Value.applyList .occurrence [Ref.semantic output,Ref.semantic work,
    Ref.exact (.text "session"),Ref.exact (.text "turn"),Ref.exact (.text occurrence)]
  let outcome := OutcomeEdge.make work output [event] (by simp) (by simp [maxOutcomeObservations])
  let evidence := SourceEvidence.receipt (.text "session") (.text "turn") (.text occurrence) outcome.relation {
    workspace := "/fixture", complete := true, files := [⟨file,some ⟨text.utf8ByteSize,fingerprint⟩⟩] }
  return ([outcome.relation,evidence],text,dependency)

private def operationRows (directory : System.FilePath) : IO Unit := do
  IO.FS.createDirAll directory
  let source ← PageMap.create (directory / "project.egg") (Eggshell.Persistence.valueToJson (.text "observed-rows")).compress
  let (a,text,aFile) := mixedRead "a.cpp" "first"
  let (b,later,bFile) := mixedRead "b.cpp" "second"
  let (c,further,_) := mixedRead "c.cpp" "third"
  IO.FS.writeFile (directory / "a.cpp") text
  let (first,aIds) ← publishOriginals source a
  let portable ← Cache.refresh first .database
  require (portable.metadata.rows == 0) "fixture acquired portable positions before matching the file"
  let publish ← ObservedOperationCache.refresh first .database directory
  require (publish.pendingOwners == 0) "operation preparation failed"
  require (!(← Cache.ready first)) "portable view hid ready operation rows at the same source cut"
  let merged ← Cache.refresh first .database
  require (merged.metadata.rows == 3 && merged.metadata.witnesses == 3 && merged.metadata.operations.isSome)
    "checked operator rows did not reach the canonical view"
  let some retained ← Cache.pin? first .database | throw (IO.userError "missing first view")
  let (second,_) ← publishOriginals first b
  let before ← Cache.refresh second .database
  require (before.mode == "publication-delta" && before.metadata.rows == 3 &&
    before.metadata.operations == merged.metadata.operations) "portable progress erased an unchanged witness"
  let ops ← ObservedOperationCache.refresh second .database directory
  require (ops.mode == "publication-delta" && ops.ownersExamined == 1 && ops.pendingOwners == 1)
    "operation preparation revisited unchanged owners"
  let partialView ← Cache.refresh second .database
  require (partialView.metadata.rows == 3 && partialView.metadata.operations != merged.metadata.operations)
    "one unavailable file hid usable observed rows"
  IO.FS.writeFile (directory / "c.cpp") further
  IO.FS.writeFile (directory / "b.cpp") later
  let (third,cIds) ← publishOriginals second c
  let online ← ObservedOperationCache.refresh third .database directory (retryPending := false)
  require (online.mode == "publication-delta" && online.ownersExamined == 1 && online.pendingOwners == 1)
    "online index preparation retried unrelated pending owners"
  let carried ← Cache.refresh third .database
  require (carried.mode == "publication-delta" && carried.changedOwners == 1 && carried.metadata.rows == 6)
    "online preparation hid original rows already located"
  let recovered ← ObservedOperationCache.refresh third .database directory
  require (recovered.mode == "retry" && recovered.ownersExamined == 1 && recovered.pendingOwners == 0)
    "retry did not publish only the now available observation"
  let updated ← Cache.refresh third .database
  require (updated.mode == "publication-delta" && updated.changedOwners == 1 &&
    updated.changedFiles == 1 && updated.metadata.rows == 9 && updated.metadata.witnesses == 9)
    "same-cut recovery did not update exactly the affected original"
  let (last,_) ← publishOriginals third [] (aIds ++ cIds)
  discard <| ObservedOperationCache.refresh last .database directory
  let latest ← Cache.refresh last .database
  let some pin ← Cache.pin? last .database | throw (IO.userError "missing latest view")
  let some operations ← ObservedOperationCache.shared? last | throw (IO.userError "missing operation view")
  let (expected,_) ← CanonicalSource.build last (Cache.incorporateOperations last (some operations))
  let actual ← pin.materialize
  require (latest.mode == "publication-delta" && latest.changedFiles == 2 &&
    actual.registry.store == expected.store && actual.metadata.witnesses == 3 &&
    (← pin.atom? ⟨aFile,1⟩).isNone && (← pin.atom? ⟨bFile,1⟩).isSome &&
    (← retained.atom? ⟨aFile,1⟩).isSome) "revocation changed a retained reader or the wrong file"

private def repeatedDefinitionObservations (directory : System.FilePath) : IO Unit := do
  IO.FS.createDirAll directory
  let source ← PageMap.create (directory / "project.egg") (Eggshell.Persistence.valueToJson (.text "repeated-definitions")).compress
  let (a,text,file) := mixedRead "same.cpp" "entry_point"
  let repeats := (List.range 16).flatMap fun i =>
    (mixedRead "same.cpp" "entry_point" s!"repeated-entry-{i}").1
  IO.FS.writeFile (directory / "same.cpp") text
  let (before,ids) ← publishOriginals source (a ++ repeats)
  discard <| ObservedOperationCache.refresh before .database directory
  let some old ← ObservedOperationCache.shared? before | throw (IO.userError "first definition publication missing")
  let read := fun (view : ObservedOperationCache.Ready) => do
    let bytes ← readChunks view.index view.index.get (Index.contentKey file) 0
    ObservedOperationCache.decode (α := Array ObservedDefinitions.Definition) bytes
  let published ← read old
  require (published.size == 17 && published.all (fun d => d.file == file && d.name == "entry_point") &&
    (Std.HashSet.ofArray (published.map (·.owner))).size == 17)
    "warm lost a definition across two batches of original observations of the same file"
  let (after,_) ← publishOriginals before [] (ids.take a.length)
  discard <| ObservedOperationCache.refresh after .database directory
  let some next ← ObservedOperationCache.shared? after | throw (IO.userError "second definition publication missing")
  let remaining ← read next
  require (remaining.size == 16 && remaining.all (fun d => published.contains d) && (← read old) == published)
    "one owner's retraction affected the other owner or a pinned publication"

private def checkPublication (source : PageMap.Snapshot) (mode : String)
    (files rows : Nat := 0) : IO Cache.Pinned := do
  let result ← Cache.refresh source .database
  require (result.mode == mode && result.changedFiles == files && result.priorRows == rows)
    s!"unexpected preparation scope {result.mode} with {result.changedFiles} files and {result.priorRows} prior rows"
  let some ready ← Cache.pin? source .database | throw (IO.userError "canonical cache unavailable")
  let (expected,statistics) ← CanonicalSource.build source
  let actual ← ready.materialize
  require (actual.registry.store == expected.store && actual.metadata.statistics == statistics &&
    actual.metadata.rows == expected.atoms.size) "scoped publication differs from full extraction"
  require ((← PageMap.pin source.directory).head == source.head) "preparation wrote original source"
  return ready

private def cacheDelta (directory : System.FilePath) : IO Unit := do
  let source ← PageMap.create directory (Eggshell.Persistence.valueToJson (.text "canonical-file-delta")).compress
  let a := canonicalRead "src/core.cpp" "first" 126 128
  let b := canonicalRead "src/core.cpp" "second" 128 130
  let unchanged := canonicalRead "src/independent.cpp" "untouched" 1 130
  let (first,aIds) ← publishOriginals source (a ++ unchanged)
  let old ← checkPublication first "rebuilt"
  let (second,bIds) ← publishOriginals first b
  let overlap ← checkPublication second "publication-delta" 1 3
  require ((← overlap.materialize).registry.store.any
    (fun row => row.key.file.relative == "src/core.cpp" && row.key.line == 128 && row.origins.size == 2))
    "a surviving owner lost the shared original"
  let (retired,_) ← publishOriginals second [] (aIds.take 1)
  let current ← checkPublication retired "publication-delta" 1 5
  require (current.metadata.rows == 133 && (← old.materialize).registry.store.size == 133)
    "removing an owner changed an independent file or the old pinned view"
  let (noReceipt,_) ← publishOriginals retired [] (bIds.drop 1)
  let stripped ← checkPublication noReceipt "publication-delta" 1 3
  require (stripped.metadata.rows == 130) "receipt removal left source bindings"
  let (restored,_) ← publishOriginals noReceipt (b.drop 1)
  discard <| checkPublication restored "publication-delta" 1 0
  let variant := canonicalRead "src/core.cpp" "variant" 128 129 'b'
  let (distinct,_) ← publishOriginals restored variant
  let separate ← checkPublication distinct "publication-delta" 1 0
  require (separate.metadata.rows == 135) "two source fingerprints were merged"
  let path ← Cache.directory distinct .database
  let manifest ← IO.FS.readBinFile (path / "manifest.json")
  let (conflict,badIds) ← publishOriginals distinct (canonicalRead "src/core.cpp" "conflict" 129 129 'a' true)
  let rejected ← try
    discard <| Cache.refresh conflict .database
    pure false
  catch error => pure (error.toString.contains "conflicting canonical source row")
  require (rejected && (← IO.FS.readBinFile (path / "manifest.json")) == manifest)
    "a conflicting update changed the prior manifest"
  let (recovered,_) ← publishOriginals conflict [] badIds
  discard <| checkPublication recovered "publication-delta"
  -- A crash may leave an advanced block head behind the prior manifest.
  let blocks ← PageMap.pin (path / "blocks")
  discard <| PageMap.withWriter blocks (fun writer =>
    writer.put "fixture:unpublished" (some "orphaned block publication".toUTF8))
  let (latest,_) ← publishOriginals recovered (canonicalRead "src/add.cpp" "after-crash" 1 2)
  discard <| checkPublication latest "rebuilt"
  require ((← old.materialize).registry.store.size == 133) "recovery invalidated an old page root"
  IO.println "File-scoped canonical publication matched full extraction across overlap, receipt removal, conflicts, and interrupted publication."

private def measureDelta (db : System.FilePath) : IO Unit := do
  let base ← PageMap.pin db
  let _ ← Cache.refresh base .database
  let file := "src/CanonicalUpdateProbe.cpp"
  let (one,_) ← publishOriginals base (canonicalRead file "probe-first" 124 131)
  let initial ← Cache.refresh one .database
  require (initial.mode == "publication-delta" && initial.priorRows == 0 && initial.changedFiles == 1)
    "new file update read existing rows"
  let some prior ← Cache.pin? one .database | throw (IO.userError "missing baseline row pin")
  let (two,_) ← publishOriginals one (canonicalRead file "probe-overlap" 128 135)
  let some plan ← planRebase two prior.metadata.source prior.metadata.statistics
    | throw (IO.userError "missing source rebase plan")
  let scopedStart ← IO.monoMsNow
  let some update ← prior.prepareFiles plan | throw (IO.userError "missing scoped row replacement")
  let scopedMs := (← IO.monoMsNow)-scopedStart
  let fullStart ← IO.monoMsNow
  let all ← prior.materialize
  let full ← IO.ofExcept (plan.applyTo all.registry)
  let fullMs := (← IO.monoMsNow)-fullStart
  require (update.previousRows == 8 && update.files.size == 1 && update.registry.atoms.size == 12 &&
    full.atoms.size == all.registry.atoms.size + 4) "unexpected affected source row count"
  let delta ← Cache.refresh two .database
  require (delta.mode == "publication-delta" && delta.priorRows == 8 && delta.changedFiles == 1)
    "existing file update did not stay within its file"
  let some latest ← Cache.open? two .database | throw (IO.userError "missing updated original rows")
  let (oracle,stats) ← CanonicalSource.build two
  require (latest.registry.store == oracle.store && latest.registry.store == full.store &&
    latest.metadata.statistics == stats) "scoped rows differ from a full rebase or fresh extraction"
  IO.println (Json.mkObj [
    ("earlierRows", toJson all.registry.atoms.size), ("scopedPriorRows", toJson update.previousRows),
    ("changedFiles", toJson update.files.size), ("replacementRows", toJson update.registry.atoms.size),
    ("fullRebaseMs", toJson fullMs), ("prepareFilesMs", toJson scopedMs),
    ("publishedDelta", toJson delta), ("matchesFullExtraction", toJson true)]).compress

def main (args : List String) : IO Unit := do
  if let ["--wide",path] := args then return ← wideRows (.mk path)
  if let ["--compare",db,oldRows] := args then return ← compareRows (.mk db) (.mk oldRows)
  if let ["--measure-delta",path] := args then return ← measureDelta (.mk path)
  let [path] := args | throw (IO.userError "source_block_publication_tests NEW-DIRECTORY")
  let directory := System.FilePath.mk path
  require (!(← directory.pathExists)) "expected a new store"
  let a : File := ⟨"source", Sha256.hex "first".toUTF8, 1000⟩
  let b : File := ⟨"source", Sha256.hex "second".toUTF8, 1000⟩
  let c : File := ⟨"other", a.fingerprint, a.bytes⟩
  checkPackedRows a b
  checkObservedDefinitionEntry a
  checkTerminators a b
  let labels := alternatives a
  let original := sample a 126 ++ sample b 40 ++ labels
  let root ← Blocks.publish directory "project" original none
  let openRoot := fun (r : Blocks.Root) => do
    let some reader ← Blocks.open? directory "project" r | throw (IO.userError "missing pinned root")
    return reader
  let old ← openRoot root
  let g : AlternativeEntries.Group := ⟨255,256,258⟩
  require ((← old.alternatives a #[255]) == #[g] && (← old.alternatives a #[256,255]) == #[g])
    "both entry pages, unique group"
  require ((← old.alternatives a #[257,258]).isEmpty && (← old.alternatives b #[255]).isEmpty)
    "an interior row or foreign fingerprint cannot activate an alternative"
  let registry ← IO.ofExcept (load "project" labels)
  let #[offer] ← old.alternativeOffers registry (labels.extract 1 2) | throw (IO.userError "missing original group")
  require (offer.additions == labels.extract 2 5) "whole original body and second label"
  let #[inverse] ← old.alternativeOffers registry (labels.extract 2 5) | throw (IO.userError "missing first label")
  require (inverse.additions == labels.extract 1 2) "only omitted first label"
  let split := labels.map fun r => if r.key.line != 257 then r else
    {r with origins := r.origins.map fun o => {o with occurrence := {o.occurrence with useId := "other"}}}
  require ((← old.alternativeOffers (← IO.ofExcept (load "project" split)) (labels.extract 1 2)).isEmpty)
    "a different tool occurrence cannot complete a read"
  require ((AlternativeEntries.groups (labels.filter (fun r => r.key.line != 257))).isEmpty &&
    (AlternativeEntries.groups (labels.extract 0 5)).isEmpty) "missing original row or end boundary"
  require ((← old.enclosing a 128 129) == #[(127,129)]) "cross-page block"
  require ((← old.enclosing a 127 130).isEmpty) "range extends past block"
  require ((← old.enclosing b 128 129).isEmpty && (← old.enclosing c 128 129).isEmpty) "foreign file"
  let next ← Blocks.publish directory "project" (sample b 40 ++ sample c 126)
    (some (root,Std.HashSet.ofArray #[a,c]))
  let current ← openRoot next
  require ((← current.alternatives a #[255]).isEmpty && (← old.alternatives a #[255]) == #[g])
    "deleting alternatives preserves the old reader"
  require ((← current.enclosing a 128 129).isEmpty && (← current.enclosing c 128 129) == #[(127,129)]) "delta"
  require ((← current.enclosing b 42 43) == #[(41,43)]) "untouched file"
  require ((← (← openRoot root).enclosing a 128 129) == #[(127,129)]) "old root after update"
  let retry ← Blocks.publish directory "project" original (some (root,{}))
  let recovered ← openRoot retry
  require ((← recovered.enclosing a 128 129) == #[(127,129)] && (← recovered.enclosing c 128 129).isEmpty)
    "stale-base rebuild"
  require ((← Blocks.open? directory "different" root).isNone) "foreign project"
  pagedRows (directory / "rows") a b
  cacheDelta (directory / "cache-delta.egg")
  operationRows (directory / "operation-rows")
  repeatedDefinitionObservations (directory / "repeated-definitions")
  checkDefinitionWrites (directory / "definition-writes") a b
  IO.println "Source block publication, exact range lookup, delta and pinned reader checks passed."
