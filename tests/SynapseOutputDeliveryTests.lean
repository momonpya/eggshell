import Eggshell.Handoff
import Eggshell.SynapseJournal

open Lean Eggshell Eggshell.Plugin Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Synapses.Journal Eggshell.Persistence.Store

private def check (value : Bool) (message : String) : IO Unit :=
  unless value do throw (IO.userError message)

private def publish (source : DB.PageMap.Snapshot) (tool : ToolEvent) :
    IO (DB.PageMap.Snapshot × Synapses.Transport.Owner) := do
  let relation := (compileOperationOutcomes (.text "mcp-session") (.text "turn") tool).2
  let some owner := OutcomeEdge.fromValue? relation | throw (IO.userError "invalid native outcome")
  let _ ← DB.PageMap.withWriter source fun writer => do
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let id ← intern.root relation
    writeChange writer ⟨[id],[],false⟩
  return (← DB.PageMap.pin source.directory,⟨source.head.identity,owner,[]⟩)

private def packet (slices : List TransportSlice) : String :=
  "EGGSHELL\n" ++ "\n".intercalate (slices.map (·.text)) ++ "\nEND EGGSHELL"

private def cost (slices : List TransportSlice) : Nat × Nat :=
  (packet slices |>.length,packet slices |>.utf8ByteSize)

private def testRefillUsesRenderedBudget : IO Unit := do
  let tool : ToolEvent := {
    name := "mcp__catalog__lookup",useId := "new-owner",input := "{}",response := (toJson "東京").compress}
  let relation := (compileOperationOutcomes (.text "refill") (.text "turn") tool).2
  let some owner := OutcomeEdge.fromValue? relation | throw (IO.userError "invalid refill owner")
  let current : TransportSlice := {text := "already fitted",keys := [],members := [],visibleKeys := []}
  let offered : TransportSlice := {current with owner := some relation,text := "東京"}
  let family : SharedRangeAdapter.Family := {owner,template := offered,windows := [],refillRoot := true}
  let units : Array SharedRangeAdapter.UnitPlan := #[⟨0,offered,[(0,2)]⟩]
  let ceiling := cost [current,offered]
  let forecast : SharedCoverage.Problem := {
    costs := #[(1,1)], weights := #[1], offers := #[{closure := [0],covers := [0]}],limit := ceiling}
  let fill := fun budget families base =>
    SharedRangeAdapter.refillAdvisoryRoots budget cost families units forecast [] [] base
  let full := fill ceiling [family] [current]
  check (full.2 == [0] && packet full.1 == packet [current,offered]) "a missing nominated original was not appended"
  let tightChars := fill (ceiling.1-1,ceiling.2) [family] [current]
  let tightBytes := fill (ceiling.1,ceiling.2-1) [family] [current]
  check (tightChars.2.isEmpty && tightBytes.2.isEmpty &&
      packet tightChars.1 == packet [current] && packet tightBytes.1 == packet [current])
    "the refill exceeded a real character or byte limit"
  check ((fill ceiling [{family with refillRoot := false}] [current]).2.isEmpty &&
      (fill ceiling [family] [current,offered]).2.isEmpty)
    "the refill added an unrequested or already presented original"

private def trial (rootPath : System.FilePath) (description : String)
    (consumeDescription : Bool := false) (consumeBoth : Bool := false) : IO Unit := do
  let base ← DB.PageMap.create rootPath "native-output-delivery"
  let record := Json.mkObj [("id",toJson "RECORD_42"),("description",toJson description)]
  let field := if consumeDescription then "description" else "id"
  let value := if consumeDescription then description else "RECORD_42"
  let expected := if consumeBoth then "\"description\":" ++ (toJson description).compress ++ "\"id\":\"RECORD_42\""
    else (toJson field).compress ++ ":" ++ (toJson value).compress
  let producer : ToolEvent := {
    name := "mcp__catalog__lookup",useId := "producer",input := "{}"
    response := (toJson #[record,Json.mkObj [("unrelated",toJson "UNSELECTED_SIBLING")]]).compress}
  let consumer : ToolEvent := {
    name := "mcp__catalog__inspect",useId := "consumer"
    input := (Json.mkObj [("selected",if consumeBoth then toJson #[description,"RECORD_42"] else toJson value)]).compress
    response := "null"}
  let (source,original) ← publish base producer
  let (source,used) ← publish source consumer
  let occurrence := fun (tool : ToolEvent) => Occurrence.mk "mcp-session" "turn" tool.useId
  let _ ← Build.refresh source .database
  let known ← knowledge source [] false
  let domain := String.ofList (List.replicate 64 'a')
  let query := String.ofList (List.replicate 64 'b')
  let events := #[
    Entry.mk ⟨domain,10⟩ (.start (occurrence producer) (canonicalToolWork producer) query known) none,
    Entry.mk ⟨domain,20⟩ (.finish (occurrence producer) producer.name producer.input producer.response none) none,
    Entry.mk ⟨domain,30⟩ (.start (occurrence consumer) (canonicalToolWork consumer) query known) none,
    Entry.mk ⟨domain,40⟩ (.finish (occurrence consumer) consumer.name consumer.input consumer.response none) none]
  let replayed ← replay source events ((← IO.monoMsNow)+5000)
  check (replayed.consumed.size == (if consumeBoth then 2 else 1) && replayed.pending == 0 && replayed.unknown == 0)
    "native pre/post events did not form their exact consumption edge"
  check (replayed.consumed.all fun fact => match fact with
    | .consumed edge => !edge.rows.isEmpty
    | _ => false) "live generic replay lost its original row coordinates"
  -- Exercise the still-supported unlocated-witness lane explicitly. The
  -- automatic located lane and DB-only reconstruction have a separate test.
  let unlocated := replayed.consumed.map fun fact => match fact with
    | .consumed edge => .consumed {edge with rows := #[]}
    | other => other
  let _ ← Index.replace source .database .shared unlocated
  let prepared ← Recommend.prepare source
  let before := source.head
  let plan ← Synapses.Transport.build #[prepared] #[(Persistence.selectionKey used.original.relation,0)]
    #[original,used] "" ((← IO.monoMsNow)+5000)
  check (plan.complete && plan.rows.isEmpty && plan.unsupported == 0)
    "non-source MCP output required file metadata"
  let mut families := []
  for owner in plan.owners do
    let ranges := (plan.outputRanges.find? (·.1 == owner.owner.relation)).map Prod.snd |>.getD []
    if ranges.isEmpty then continue
    let some raw := Matcher.atomText? owner.owner.outcome | throw (IO.userError "lost original output")
    let original : TransportSlice := {
      owner := some owner.owner.relation
      keys := ["g:" ++ relationKey owner.owner.relation ++ ":" ++ relationKey owner.owner.outcome]
      text := raw,members := [],visibleKeys := []}
    let some whole := (prepareContextualOwnerPlan [] [] owner.owner "" [] original).eval 120000 |
      throw (IO.userError "production whole-output planner rejected its original")
    check whole.context.isNone "fixture did not exercise the production whole-output branch"
    let template := {original with keys := whole.keys,text := whole.text,context := whole.context}
    families := families ++ [{owner := owner.owner,template,windows := [],outputRanges := ranges}]
  check (families.length == 1) "the producer did not reach the actual selector"
  let some selected := SharedRangeAdapter.fit (120000,480000) cost families |
    throw (IO.userError "native original output failed the real packet cost")
  let body := packet selected.val
  let shown := presented body plan.documents plan.rows
  check (plan.owners.all fun owner => owner.outputs.all fun output =>
      shown.coversBinding output.fragment.binding && output.fragment.address.any (fun address =>
        shown.coversAddress output.fragment.binding address.path))
    "the selected MCP field was not acknowledged with its original bytes and ancestor path"
  check ((body.splitOn "UNSELECTED_SIBLING").length == 1 &&
      selected.val.all (fun slice => slice.members.isEmpty))
    "unrelated sibling data or new completion authority was introduced"
  let fragments := selected.val.flatMap fun slice => (slice.context.map (·.fragments)).getD []
  check (("".intercalate (fragments.map (·.original))) == expected &&
      fragments.all (fun fragment => fragment.original.length ≤ 2048))
    "unrelated fields were included, or a long selected value was truncated"
  if !consumeDescription && !consumeBoth then
    check ((body.splitOn "description").length == 1 && body.length < 1024)
      "a large irrelevant field entered the actual selected packet"
  let wrong := body.replace ((JsonScalars.pathJson [.index 0,.key field]).compress)
    ((JsonScalars.pathJson [.index 1,.key field]).compress)
  let wrong := presented wrong plan.documents plan.rows
  check (plan.owners.all fun owner => owner.outputs.all fun output => !wrong.coversBinding output.fragment.binding)
    "unchanged field bytes were acknowledged under a different JSON ancestor"
  let withoutAddress := "\n".intercalate ((body.splitOn "\n").filter (!·.startsWith "  JSON PATH "))
  let withoutAddress := presented withoutAddress plan.documents plan.rows
  check (plan.owners.all fun owner => owner.outputs.all fun output =>
      withoutAddress.coversBinding output.fragment.binding && output.fragment.address.all (fun address =>
        !withoutAddress.coversAddress output.fragment.binding address.path))
    "original bytes and missing structural context were conflated in the receipt"
  check (selected.val.all fun slice =>
      (({keys := slice.keys,text := slice.text,context := slice.context} : DeliveryPart).remaining []).isSome)
    "the actual receipt reconciliation rejected an unacknowledged native fragment"
  check (selected.val.all fun slice =>
      (({keys := slice.keys,text := slice.text,context := slice.context} : DeliveryPart).remaining slice.keys).isNone)
    "acknowledged native output was offered again"
  check ((SharedRangeAdapter.fit (100,400) cost families).all (fun chosen => chosen.val.isEmpty))
    "insufficient budget split a selected native JSON member"
  check ((← DB.PageMap.pin source.directory).head == before) "selection changed the semantic graph"
  IO.FS.writeFile (rootPath.addExtension "delivery.txt") body
  IO.FS.writeFile (rootPath.addExtension "receipt.json") (plan.receipt body).pretty

private def testDefinitionExtension : IO Unit := do
  let payload := "pré\\n{\\n  x;\\n}\\nnext"
  let extent := Synapses.Range.original (ObservationContext.originalSubject "sample" payload) 5 17
  let visible : DeliveryFragment := {first := 0, original := "pré\\n{\\n  x;\\n", decoded := true}
  let some extended := visible.extendDefinition payload extent |
    throw (IO.userError "missing suffix of a visible original definition")
  check (extended.val.first == 0 && extended.val.presentation == ("pré\n{\n  x;\n}\n",true))
    "definition extension changed the start or decoded original"
  let foreign := {visible with original := "wrong source"}
  check ((foreign.extendDefinition payload extent).isNone &&
      (visible.extendDefinition payload {extent with last := 100}).isNone &&
      (visible.extendDefinition payload {extent with first := 20}).isNone &&
      (visible.extendDefinition payload {extent with last := 16}).isNone)
    "foreign or out-of-range original or partial JSON escape was delivered"

private def testOriginalWithoutGraph : IO Unit := do
  let content := "if (mode) {\n  return 東京;\n}"
  let file : File := ⟨"example.cpp",Sha256.hex content.toUTF8,content.utf8ByteSize⟩
  let occurrence : Occurrence := ⟨"session","turn","observation"⟩
  let rows : Array CanonicalSource.StoredRow :=
    (content.splitOn "\n").toArray.zipIdx.map fun (code,index) =>
      ⟨⟨file,index+1⟩,code,#[⟨occurrence,⟨"project","owner","work",4*index,4*index+3⟩⟩]⟩
  let owners : ObservedBlocks.Owners :=
    ({} : ObservedBlocks.Owners).insert ("project","owner") ⟨"work",#[file],[SourceEvidence.unverified]⟩
  let some delivery := originalAdvisoryDelivery owners rows [] 4096 4096 |
    throw (IO.userError "verified original rows required an existing graph packet")
  let handoff := delivery.val.handoff
  check (handoff.packet.any (fun packet => packet.sharedRows == rows) &&
    handoff.text.contains "  return 東京;" && handoff.advisory == 1 &&
    !handoff.carriesControl && handoff.sourceUses.all (! ·.completed))
    "an independent packet changed the original or acquired completion authority"
  let reserve := ownerStatusReserve ["owner"]
  let chars := handoff.text.length + reserve.1
  let bytes := handoff.text.utf8ByteSize + reserve.2
  check ((originalAdvisoryDelivery owners rows [] chars bytes).isSome &&
    (originalAdvisoryDelivery owners rows [] (chars-1) bytes).isNone &&
    (originalAdvisoryDelivery owners rows [] chars (bytes-1)).isNone)
    "the independent packet did not fit both budgets and the source status reserve atomically"
  let first := CanonicalSource.Delivery.rowKey ⟨file,1⟩
  let some remaining := originalAdvisoryDelivery owners rows [first] chars bytes |
    throw (IO.userError "acknowledging one row removed the remaining original")
  check (remaining.val.handoff.packet.any (fun packet => packet.sharedRows == rows.extract 1 rows.size) &&
    (originalAdvisoryDelivery owners rows handoff.deliveredGraphs chars bytes).isNone)
    "the independent packet ignored confirmed delivery keys"
  check ((originalAdvisoryDelivery {} rows [] chars bytes).isNone)
    "an independent packet admitted an owner outside its authorized source view"

private def testInferredOriginalScope : IO Unit := do
  let file : File := ⟨"project/record.txt",Sha256.hex "old".toUTF8,3⟩
  let revision := {file with fingerprint := Sha256.hex "new".toUTF8}
  let owner (work : String) (file : File) : ObservedBlocks.Owner := ⟨work,#[file],[]⟩
  let one : ObservedBlocks.Owners := ({} : ObservedBlocks.Owners).insert ("project","one") (owner "A" file)
  let duplicate := one.insert ("project","again") (owner "A" file)
  check ((ObservedBlocks.inferredScope? duplicate ["one","again"]).isNone)
    "repeated nominations of the same Work supplied multiple votes"
  let two := duplicate.insert ("project","two") (owner "B" file)
  let scope := ObservedBlocks.inferredScope? two ["one","again","two"]
  check (scope.any fun inferred => inferred.database == "project" && inferred.file == file && inferred.works.size == 2)
    "the checked original file lost its distinct native Work votes"
  let changed := two.insert ("project","new") (owner "C" revision)
  check ((ObservedBlocks.inferredScope? changed ["one","two"]).isNone)
    "ambiguous revisions of the same file permitted an inferred scope"
  let elsewhere := one.insert ("other","two") (owner "B" file)
  check ((ObservedBlocks.inferredScope? elsewhere ["one","two"]).isNone)
    "votes for two different projects were combined"
  let tied := (two.insert ("other","three") (owner "C" file)).insert ("other","four") (owner "D" file)
  check ((ObservedBlocks.inferredScope? tied ["one","two","three","four"]).isNone)
    "equally corroborated projects were resolved arbitrarily"

private def testCheckedSharedRefill : IO Unit := do
  let content := "base\n一\n二"
  let file : File := ⟨"example.txt",Sha256.hex content.toUTF8,content.utf8ByteSize⟩
  let origins : Array CanonicalSource.Origin := #[⟨⟨"session","turn","read"⟩,⟨"project","owner","work",0,1⟩⟩]
  let row := fun line code => (⟨⟨file,line⟩,code,origins⟩ : CanonicalSource.StoredRow)
  let initial : CanonicalSource.Delivery.Part := {rows := #[row 1 "base"]}
  let packet : DeliveryPacket := {header := "recorded",footer := "",parts :=
    [{keys := initial.keys,text := initial.render,shared := some initial}]}
  let request := {sourceRefresh [] with
    packet := some packet
    text := packet.render
    deliveredGraphs := initial.keys
    sharedRefill := #[#[row 2 "一"],#[row 2 "一",row 3 "二"]]}
  let current : SourceEvidence.File := ⟨file.relative,some ⟨file.bytes,file.fingerprint⟩⟩
  let ledger : SourceEvidence.Ledger := ({} : SourceEvidence.Ledger).insert file.relative (some current)
  let ready := request.checkSharedRefill ledger
  check (ready.size == 2 && (request.checkSharedRefill {}).isEmpty &&
    (request.checkSharedRefill (ledger.insert file.relative (some {current with content := none}))).isEmpty)
    "shared refill accepted an unavailable or changed fingerprint"
  let checked := {request with sharedRefill := #[],checkedSharedRefill := ready}
  let (filled,ranks) := checked.applySharedRefill [] 4096 4096
  check (ranks == [1,2] && filled.packet.any (fun packet =>
      packet.parts.length == 2 && packet.sharedRows == #[row 1 "base",row 2 "一",row 3 "二"]) &&
      !filled.carriesControl && filled.checkedSharedRefill.isEmpty)
    "shared refill repeated a row, split its frame or gained native authority"
  let (tightChars,_) := checked.applySharedRefill [] (filled.text.length-1) 4096
  let (tightBytes,_) := checked.applySharedRefill [] 4096 (filled.text.utf8ByteSize-1)
  check (!tightChars.text.contains "二" && !tightBytes.text.contains "二" &&
    tightChars.text.contains "一" && tightBytes.text.contains "一")
    "shared refill exceeded a rendered character or byte limit"
  let claim := CanonicalSource.Delivery.rowKey ⟨file,3⟩
  let (withoutClaim,ranks) := checked.applySharedRefill [claim] 4096 4096
  check (ranks == [1] && !withoutClaim.text.contains "二" &&
    !withoutClaim.deliveredGraphs.contains claim)
    "shared refill reintroduced an active delivery claim"

def main (args : List String) : IO Unit := do
  let [rootPath] := args | throw (IO.userError "SynapseOutputDeliveryTests NEW-DIRECTORY")
  let root := System.FilePath.mk rootPath
  check (!(← root.pathExists)) "new fixture directory required"
  IO.FS.createDirAll root
  testDefinitionExtension
  testOriginalWithoutGraph
  testInferredOriginalScope
  testRefillUsesRenderedBudget
  testCheckedSharedRefill
  trial (root / "small.egg") "東京 } [ \" quoted"
  trial (root / "irrelevant-large.egg") (String.ofList (List.replicate 5000 'x'))
  trial (root / "selected-large.egg") (String.ofList (List.replicate 5000 'x')) true
  trial (root / "two-fields.egg") "東京 } [ \" quoted" true true
  IO.println "native MCP delivery passed: exact field selection without large sibling data, checked ancestor paths, long requested values, receipts, atomic budgets and unchanged authority"
