import Eggshell.Retrieval.Handoff.EvidenceGaps

open Lean Eggshell Eggshell.Synapses
open Eggshell.Synapses.Extraction

private def check (value : Bool) (message : String) : IO Unit :=
  unless value do throw (IO.userError message)

private def query : String := String.ofList (List.replicate 64 'b')
private def file : File := ⟨"src/source.cpp", String.ofList (List.replicate 64 'c'), 1000⟩
private def occurrence (name : String) : Occurrence := ⟨"test", "turn", name⟩

private def owner (name : String) (line : Nat) : OutcomeEdge := Id.run do
  let work := Value.text ("shell\n" ++ (Json.mkObj [
    ("command", toJson s!"nl -ba src/source.cpp | sed -n '{line},{line}p'")]).compress)
  let output := Value.text s!"  {line}\tSYMBOL_{name}\n"
  let identity := Value.applyList .occurrence [Ref.semantic output, Ref.semantic work,
    Ref.exact (.text "test"), Ref.exact (.text "turn"), Ref.exact (.text name)]
  return OutcomeEdge.make work output [identity] (by simp) (by simp [maxOutcomeObservations])

private def provenance : List SourceEvidence.Record := [{
  workspace := "/fixture", complete := true
  files := [⟨file.relative, some ⟨file.bytes, file.fingerprint⟩⟩]}]

private def nativeOwner (database name : String) (line : Nat) : Transport.Owner :=
  ⟨database, owner name line, provenance⟩

private def row (original : Transport.Owner) : IO Read := do
  let doc ← IO.ofExcept original.document
  let reads ← IO.ofExcept (recordedRows original.database doc)
  let some read := reads[0]? | throw (IO.userError "fixture source has no original row")
  return read

private def usage (name : String) (source : Range) (kind : UsageKind) : Fact :=
  .used ⟨⟨occurrence name, 0, none⟩, query, source, kind⟩

section
open Eggshell.Plugin Eggshell.Plugin.EvidenceGaps CanonicalSource

private def sourceGaps : IO Unit := do
  let file : File := ⟨"notes/ledger.txt", String.ofList (List.replicate 64 'a'), 1024⟩
  let entry := fun (n : Nat) (s : String) =>
    ({key := ⟨file,n⟩, code := s, origins := #[⟨occurrence "read",⟨"db","item","work",n*64,n*64+s.length⟩⟩]} : StoredRow)
  let left := entry 1 "price 10"
  let right := entry 5 "posted 12"
  let gap := entry 3 "ExchangeRate = 1.20"
  let inputs := #[left, gap, right, entry 30 "unrelated meeting"]
  let part := fun (r : StoredRow) (plan : String) =>
    let shared : Delivery.Part := {rows := #[r], plan}
    ({text := shared.render, shared := some shared, keys := shared.keys} : DeliveryPart)
  let packet : DeliveryPacket := {header := "",footer := "",parts := [part left "p",part right "p"]}
  let fused := consolidate packet
  check (fused.parts.length == 1 && fused.sharedRows == #[left,right] &&
    (consolidate {packet with parts := [part left "p",part right "q"]}).parts.length == 2)
    "read grouping lost original rows or crossed a receipt plan"
  let allowed : ObservedBlocks.Owners := ({} : ObservedBlocks.Owners).insert ("db","item") ⟨"work",#[file],[]⟩
  let catalog := ({} : Std.HashMap String (Array StoredRow)).insert "item" inputs
  let find := fun allowed cues text seen => proposeGaps fused allowed catalog cues text seen
  let hints : Std.HashMap Address Nat := ({} : Std.HashMap Address Nat).insert ("db",gap.key) 0
  let word := "exchange rate"
  check ((find allowed {} word [] |>.map (·.rows)) == #[#[gap]])
    "compound match failed or the supplement crossed a missing row"
  check ((find allowed hints "" [] |>.map (·.rows)) == #[#[gap]] &&
    (find allowed {} "" []).isEmpty && (find {} hints word []).isEmpty &&
    (find allowed hints word [Delivery.rowKey gap.key]).isEmpty)
    "unmatched, excluded or acknowledged sources entered the supplement"
  let other := ({} : Std.HashMap Address Nat).insert ("other",gap.key) 0
  check ((find allowed other "" []).isEmpty && !(symbols "a different year").contains "+differentyear")
    "another database or plain adjacent prose supplied a false link"
  let one := entry 6 "cancelled by ReconcileQueue"
  let two := entry 8 "resumed by ReconcileQueue"
  let opening := entry 20 "ReconcileQueue"
  let detail := entry 21 "  retry delay"
  let reference := fun (a b : StoredRow) (rows : Array StoredRow) cues text ack =>
    continuations {packet with parts := [part a "a",part b "b"]} allowed
      (catalog.insert "item" rows) cues text ack
  let pending := #[opening,detail]
  let resolve := fun rows => reference one two rows {} "retry" []
  check (((resolve pending).map (·.rows)) == #[pending] &&
      (reference one one pending {} "retry" []).isEmpty &&
      (reference one two pending {} "something else" []).isEmpty &&
      (reference one two pending {} "retry" [Delivery.rowKey opening.key]).isEmpty &&
      (reference one two pending {} "retry" [Delivery.rowKey detail.key]).isEmpty &&
      (resolve #[opening,entry 21 "retry delay"]).isEmpty &&
      (resolve (pending.push (entry 60 "ReconcileQueue"))).isEmpty)
    "partial records require distinct references, a unique site and independent support"
  let blank := entry 22 ""
  let condition := entry 23 "  retry requires approval"
  let effect := entry 24 "    postpone"
  let boundary := entry 25 "New assignment"
  let linked := pending ++ #[blank,condition,effect,boundary]
  check ((resolve linked).map (·.rows) == #[pending,pending ++ #[condition,effect]] &&
      (resolve (linked.pop)).map (·.rows) == #[pending] &&
      (resolve (linked.set! 2 (entry 22 "independent"))).all
        (fun o => !o.rows.contains effect || o.rows.contains (entry 22 "independent")) &&
      (resolve (linked.set! 3 (entry 23 "  other"))).map (·.rows) == #[pending] &&
      (resolve (linked.set! 3 (entry 23 "retry"))).map (·.rows) == #[pending] &&
      (resolve (linked.set! 4 (entry 26 "    postponed"))).map (·.rows) == #[pending])
    "linked detail must stay in the same recorded scope and end at a witnessed boundary"
  let edge := ({} : Std.HashMap Address Nat).insert ("db",detail.key) 1
  let already : ObservedBlocks.Fragment := ⟨"item",20*64,21*64,"escaped"⟩
  check (coveredBy #[already] opening && !coveredBy #[already] detail &&
      !coveredBy #[{already with owner := "other"}] opening &&
      !coveredBy #[{already with first := 20*64+1}] opening)
    "coverage requires a complete span of the original, including in an escaped fragment"
  let foreign := ({} : Std.HashMap Address Nat).insert ("foreign",detail.key) 1
  let moved := {two with key := {two.key with file := {file with bytes := 2048}}}
  let wrong := {detail with origins := #[⟨occurrence "other",⟨"db","item","work",1,50⟩⟩]}
  check (((reference one two pending edge "" []).map (·.rows)) == #[pending] &&
      (reference one two pending foreign "" []).isEmpty &&
      (reference one moved pending edge "" []).isEmpty &&
      (resolve #[opening,wrong]).isEmpty &&
      (resolve #[opening,entry 23 "  retry delay"]).isEmpty)
    "an unrelated DB, a changed file, a different read or a hole supplied an original"
  let positions := #[Synapses.Range.mk file 20 21, Synapses.Range.mk file 30 38]
  let frame : DeliveryFrame := {
    key := "index",canonicalPositions := positions,
    text := "prefix" ++ Delivery.renderLocators positions true}
  let packed := packPositions frame
  check (packed.text.length < frame.text.length && packed.text.startsWith "prefix" &&
      packed.canonicalPositions == positions && packed.key == frame.key &&
      (packPositions {frame with text := "unrelated"}).text == "unrelated")
    "a position table lost its coordinates or changed an unrelated frame"
end

private def privateIndexAfterIncompleteSharedCache (root : System.FilePath) : IO Unit := do
  let source ← DB.PageMap.create (root / "read-only.egg")
    (Persistence.valueToJson (.text "authority")).compress
  let project ← Index.directory source .database .shared
  IO.FS.createDirAll project
  let strictRejects ← try
    let _ ← DB.PageMap.open? project
    pure false
  catch _ => pure true
  check strictRejects "an authoritative database accepted a directory without a head"
  let privateHead ← Index.replace source .user .shared #[]
  let prepared ← Recommend.prepare source
  check (prepared.failure.isNone && (prepared.shared.map (·.index.head)) == some privateHead)
    "an unpublished shared directory obscured the prepared private index"
  IO.FS.writeFile (project / "head") "invalid"
  let damaged ← Recommend.prepare source
  check (damaged.failure.isSome && damaged.shared.isNone)
    "a malformed published head was treated as absent"

private def scenario (root : System.FilePath) : IO Unit := do
  let source ← DB.PageMap.create (root / "source.egg") (Persistence.valueToJson (.text "authority")).compress
  let database := source.head.identity
  let owners := #[nativeOwner database "A" 11, nativeOwner database "B" 21,
    nativeOwner database "C" 31, nativeOwner database "D" 41, nativeOwner database "E" 51]
  let a ← row (nativeOwner database "A" 11)
  let b ← row (nativeOwner database "B" 21)
  let c ← row (nativeOwner database "C" 31)
  let d ← row (nativeOwner database "D" 41)
  let e ← row (nativeOwner database "E" 51)
  let claim : Claim := ⟨database, "answer", 1, 10⟩
  let support ← IO.ofExcept (Support.checked a a.source claim)
  let consumption : Consumption := {
    producer := b.occurrence, consumer := a.occurrence
    producerFinish := 10, consumerStart := 20, kind := .identifier, term := "SYMBOL_B"
    inputFirst := 1, inputLimit := 9, outputFirst := 1, outputLimit := 9, rows := #[b.source] }
  let group := Group.answer database "other-answer"
  let wider ← IO.ofExcept (Support.checked a a.source {claim with answer := "wide"}
    (cited := {a.source with last := b.source.last}))
  let _ ← Index.replace source .database .shared #[.read a, .read b, .read c, .read d, .read e,
    .supports support, .supports wider, .consumed consumption,
    .coquoted (Group.claim claim) a.source, .coquoted (Group.claim claim) c.source,
    .coquoted group a.source, .coquoted group c.source]
  let _ ← Index.replace source .user .usage #[usage "missing" d.source .omittedThenRead,
    usage "positive-same" d.source .deliveredThenCited, usage "positive" e.source .deliveredThenCited,
    usage "reread" c.source .reread, usage "changed" c.source .sourceChanged]
  let prepared ← Recommend.prepare source
  let catalog := ({} : Std.HashMap String (Array CanonicalSource.StoredRow)).insert a.binding.owner
    #[⟨⟨file,11⟩,"SYMBOL_A",#[⟨a.occurrence,a.binding⟩]⟩]
  let indexed := Transport.fileRows database catalog
  check (indexed.covers a.occurrence a.source &&
    !(indexed.covers b.occurrence a.source) &&
    !((Transport.fileRows "other" catalog).covers a.occurrence a.source) &&
    !(indexed.covers a.occurrence {a.source with last := 12}) &&
    !(indexed.covers a.occurrence {a.source with subject := .file {file with bytes := file.bytes+1}}))
    "citation crossed a database, read, missing line or changed file"
  let direct ← prepared.collect #[("answer", 7)] "" ((← IO.monoMsNow)+3000)
    {requests := 1} #[(a.occurrence,7)] indexed
  let some idx := prepared.shared | throw (IO.userError "no index")
  let key := (database,idx.index.head.root.map (·.checksum),"answer")
  check (direct.complete && direct.requests == 1 && direct.directFiles == 1 &&
    direct.deferredReads == 1 && direct.postings[key]? == some #[support] && direct.offers.isEmpty)
    "a checked file citation should reach the file renderer without traversing its neighbors"
  let cut ← prepared.collect #[("answer", 7)] "" ((← IO.monoMsNow)+3000) {bytes := 1} #[] indexed
  check (!cut.complete && cut.postings.isEmpty && cut.admitted.isEmpty)
    "an incomplete answer posting was cached as a citation"
  let feedback ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000) {} #[] indexed
  check (feedback.complete && feedback.offers.any (·.kind == "omitted_then_read"))
    "a checked citation hid private evidence of a previous omission"
  let other := ({} : Recommend.FileRows).insert a.occurrence ⟨file,12⟩
  let unresolved ← prepared.collect #[("answer", 7)] "" ((← IO.monoMsNow)+3000)
    {} #[(a.occurrence,7)] other
  check (unresolved.complete && unresolved.directFiles == 0 &&
    unresolved.admitted.isEmpty && !unresolved.fileHints.any (·.kind == "consumption") &&
    unresolved.fileHints.any (·.kind == "coquotation"))
    "unresolved citation lost its claim or included an unrelated producer range"
  let extended ← prepared.collect #[("wide", 7)] "" ((← IO.monoMsNow)+3000)
    {} #[(a.occurrence,7)] indexed
  check (extended.complete && extended.admitted.isEmpty && extended.fileHints.any (fun o =>
    o.kind == "consumption" && o.target == .range b.source && o.priority == 7))
    "a partly covered citation lost the upstream row in the gap"
  let otherTurn := {a.occurrence with turn := "another"}
  let otherSession := {a.occurrence with session := "another"}
  let roots := indexed.anchors #[(a.occurrence,0),(otherTurn,1),(otherSession,2)]
  check (roots.size == 1 && roots.contains (a.occurrence.session,a.occurrence.turn))
    "a file read suppressed another session or turn"
  let result ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000)
  check (result.complete && result.offers.any (·.kind == "support") &&
    result.offers.any (·.kind == "consumption") && result.offers.any (·.kind == "coquotation") &&
    result.offers.any (·.kind == "omitted_then_read") && result.offers.any (·.kind == "delivered_then_cited"))
    "one of the three recommendation relations was not used"
  check (result.offers.all (fun offer => offer.kind != "reread" && offer.kind != "source_changed") &&
    !(result.offers.any (fun offer => offer.target == .range d.source && offer.kind == "delivered_then_cited")))
    "ordinary reread or positive exposure overrode checked omission"
  check (result.offers.all (fun offer => match offer.fact with
    | .used _ => true | _ => offer.priority == 7)) "original nomination priority was lost"
  let limited ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000) {requests := 0}
  let bytes ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000) {bytes := 1}
  let frontier ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000) {requests := 2}
  check (!frontier.complete && frontier.admitted.isEmpty && frontier.fileHints.any (·.kind == "support") &&
    frontier.fileHints.any (·.kind == "omitted_then_read") && bytes.fileHints.isEmpty &&
    ({frontier with failure := some "unverified"} : Recommend.Result).fileHints.isEmpty)
    "failed lookup provided hints, or completed direct references were discarded"
  check (!limited.complete && limited.admitted.isEmpty && !bytes.complete && bytes.admitted.isEmpty && bytes.bytes == 0)
    "partial or byte-limited traversal changed the packet"
  let plan ← Transport.build #[prepared] #[("answer", 7)] owners query ((← IO.monoMsNow)+3000)
  check (plan.complete && plan.owners.all (fun original => !original.located.isEmpty))
    "recommendations were not projected onto all original owner rows"
  let wrong := {d.source with subject := .file {file with fingerprint := String.ofList (List.replicate 64 'd')}}
  let some offer := Recommend.Offer.check? (.range wrong) 0 (usage "wrong-fingerprint" wrong .omittedThenRead)
      ⟨Index.contentKey (usage "wrong-fingerprint" wrong .omittedThenRead), rfl⟩ |
    throw (IO.userError "invalid alternate fingerprint fixture")
  check ((Recommend.locate #[offer] #[d]).isEmpty) "a changed fingerprint acquired old source coordinates"
  let shared ← Index.prepare source .database .shared
  let some sharedReader ← Index.open? source .database .shared | throw (IO.userError "missing shared index")
  let oldHead := shared.head
  let oldIdentity := prepared.identity
  let _ ← Index.publishDelta source .user .usage none {added := #[usage "later-missing" c.source .omittedThenRead]}
  let fresh ← Recommend.prepare source
  check (fresh.identity != oldIdentity) "private feedback did not invalidate packet memo input"
  let pinned ← prepared.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000)
  check (!(pinned.offers.any (fun offer => offer.target == .range c.source && offer.kind == "omitted_then_read")))
    "a fixed request observed a later private index"
  let latest ← fresh.collect #[("answer", 7)] query ((← IO.monoMsNow)+3000)
  check (latest.offers.any (fun offer => offer.target == .range c.source && offer.kind == "omitted_then_read"))
    "the next request did not observe new feedback"
  check (sharedReader.index.head == oldHead && (← DB.PageMap.pin source.directory).head == source.head)
    "recommendation planning wrote the source graph"
  IO.FS.writeFile (root / "receipt.json") (plan.receipt "").compress
  -- A dangling optional posting is an unavailable recommendation, not an
  -- exception that may discard the independently computed original packet.
  let _ ← DB.PageMap.withWriter sharedReader.index fun writer =>
    writer.put (Index.factName (.supports support)) none
  let damaged ← Recommend.prepare source
  let failed ← damaged.collect #[("answer", 0)] query ((← IO.monoMsNow)+3000)
  check (!failed.complete && failed.failure.isSome && failed.admitted.isEmpty &&
    (failed.receipt.getObjVal? "requests").toOption == some Json.null)
    "broken optional evidence escaped as success, zero reads, or an exception"
  let noProjection ← Transport.build #[damaged] #[("answer", 0)] owners query ((← IO.monoMsNow)+3000)
  check (!noProjection.complete && noProjection.ranges.isEmpty && noProjection.rows.isEmpty)
    "failed optional evidence caused original-body hydration or transport"
  IO.println s!"Lean recommendation tests passed: offers={result.offers.size} requests={result.requests} bytes={result.bytes}; three relations, omitted feedback, original rows, private index pinning, bounds and no graph mutation"

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "SynapseRecommendTests NEW-DIRECTORY")
  let root := System.FilePath.mk path
  unless root.isAbsolute && !(← root.pathExists) do throw (IO.userError "new absolute fixture required")
  IO.FS.createDirAll root
  sourceGaps
  scenario root
  privateIndexAfterIncompleteSharedCache root
