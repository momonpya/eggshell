module

public import research.ScoringHarness

@[expose] public section

open Lean Eggshell Eggshell.Plugin

namespace PublishedScoringProbe

open IndexedScoringProbe (Fixture)

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

structure Original where
  owner : String
  raw : String
  workChars : Nat
  presented : String
  interval : DeliveryInterval

structure EvidenceUnit where
  names : List String
  originals : List Original

structure Topic where
  number : Nat
  prompt : String
  units : List EvidenceUnit
  unavailable : List String

def originalSpelling (raw : String) (interval : DeliveryInterval) : String :=
  ((raw.drop interval.start).take (interval.stop - interval.start)).copy

def verifyExcerpt (raw entry : String) : Option DeliveryInterval := do
  let [bounds, suffix] := entry.splitOn ")" |>.take 2 | none
  let [start, stop] := bounds.splitOn "," | none
  let first ← start.toNat?
  let last ← stop.toNat?
  if ordered : first < last then
    guard (last ≤ raw.length)
    let interval := DeliveryInterval.mk first last ordered
    -- Split only the label. A closing parenthesis within source text is data.
    let tail := (entry.drop (bounds.length + 1)).copy
    let compact := suffix.startsWith " decoded\n"
    let plain := (tail.drop (if compact then " decoded\n".length else 1)).copy
    let decoded := compact || plain.startsWith "  DECODED JSON STRING DATA\n"
    let shown := if compact || !decoded then plain
      else (plain.drop "  DECODED JSON STRING DATA\n".length).copy
    let text := originalSpelling raw interval
    let expected ← if decoded then
        (Json.parse ("\"" ++ text ++ "\"")).toOption.bind (fun json => json.getStr?.toOption)
      else some text
    guard (!expected.isEmpty && (tail.startsWith "\n" || compact) && shown.startsWith expected)
    return interval
  else none

def deliveredIntervals (original : Original) (body : String) : List DeliveryInterval := Id.run do
  let blocks := (body.splitOn "\nWORK GRAPH ").drop 1
  let mut covered := []
  for block in blocks do
    if !block.startsWith (original.owner ++ "\n") then continue
    let some outcome := (block.splitOn "\n  GROUNDED OUTCOME\n").drop 1 |>.head? |
      continue
    let fields := outcome.splitOn "\n"
    if !(fields.head?.any (·.startsWith "  EVIDENCE ")) then continue
    let data := ("\n".intercalate fields.tail).splitOn "\n  TRACE\n" |>.head!
    if !original.presented.isEmpty && data.startsWith original.presented then
      if positive : 0 < original.raw.length then
        covered := ⟨0, original.raw.length, positive⟩ :: covered
    for marker in ["\n  ORIGINAL CHARS [", "\n  CHARS ["] do
      for interval in (("\n" ++ data).splitOn marker).tail.filterMap (verifyExcerpt original.raw) do
        covered := interval :: covered
  return covered

def delivers (body : String) (unit : EvidenceUnit) : Bool :=
  unit.originals.any fun original =>
    (original.interval.subtractAll (deliveredIntervals original body)).isEmpty

def missingChars (original : Original) (covered : List DeliveryInterval) : Nat :=
  ((original.interval.subtractAll covered).map (fun interval => interval.stop - interval.start)).sum

def traceIntervals (part : PacketRangeTrace) : List DeliveryInterval :=
  part.intervals.filterMap fun (start, stop) =>
    if ordered : start < stop then some ⟨start, stop, ordered⟩ else none

def explainMissing (positions : List (String × List Nat)) (packing : Option PacketPlanTrace) (body : String)
    (unit : EvidenceUnit) : Json :=
  Json.mkObj [("names", toJson unit.names), ("originals", toJson (unit.originals.map fun original =>
    let windows := (positions.find? (·.1 == original.owner)).map Prod.snd
    let cues := (rankedContextRanges original.raw original.workChars (windows.getD [])).map
      (fun (range : EvidenceRange original.raw) =>
        (⟨range.start, range.stop, range.ordered⟩ : DeliveryInterval))
    let shipped := deliveredIntervals original body
    let offers := (packing.bind fun plan => (plan.alternatives.find? (·.1 == original.owner)).map Prod.snd)
    let fitted := packing.map fun plan => plan.fitted.filter (·.owner == original.owner)
    Json.mkObj [("owner", toJson original.owner),
      ("required_chars", toJson (original.interval.stop - original.interval.start)),
      ("owner_had_cues", toJson windows.isSome),
      ("chars_outside_ranked_cues", toJson (missingChars original cues)),
      ("packing_offers", toJson (offers.map (·.map fun offer => Json.mkObj [
        ("missing", toJson (missingChars original (traceIntervals offer))),
        ("chars", toJson offer.chars), ("bytes", toJson offer.bytes)]))),
      ("chars_outside_fit", toJson (fitted.map fun parts =>
        missingChars original (parts.flatMap traceIntervals))),
      ("chars_outside_delivery", toJson (missingChars original shipped))]))]

def readTraceValue [FromJson α] (trace : System.FilePath) (event : String) : IO (Option α) := do
  if !(← trace.pathExists) then return none
  let lines := (← IO.FS.readFile trace).splitOn "\n"
  for line in lines do
    if let [_, payload] := line.splitOn (" " ++ event ++ " ") then
      return some (← IO.ofExcept ((Json.parse payload).bind fromJson?))
  pure none

def proofOwner (snapshot : Persistence.Store.Snapshot)
    (owners : List OutcomeEdge) (unit binding : Json) : IO (Option Original) := do
  let read := binding.getObjValD "read"
  let location := read.getObjValD "binding"
  let spelling ← IO.ofExcept (location.getObjValAs? String "owner")
  let some owner := owners.find? (fun owner => relationKey owner.relation == spelling) |
    throw (IO.userError "frozen owner is absent from the pinned publication")
  let first ← IO.ofExcept (location.getObjValAs? Nat "first")
  let last ← IO.ofExcept (location.getObjValAs? Nat "limit")
  let source := read.getObjValD "source"
  let original := ((source.getObjValD "subject").getObjValD "original").getObjValD "original"
  let choices ← IO.ofExcept (unit.getObjValAs? (List Json) "alternatives")
  if !choices.contains source || original == Json.null then return none
  let raw := readable owner.outcome
  let work := relationKey owner.work
  require (location.getObjValD "database" == toJson snapshot.head.identity &&
    location.getObjValD "work" == toJson work && original.getObjValD "work" == toJson work &&
    original.getObjValD "content" == toJson (Sha256.hex raw.toUTF8) &&
    original.getObjValD "chars" == toJson raw.length &&
    source.getObjValD "first" == toJson (first + 1) && source.getObjValD "last" == toJson last &&
    last ≤ raw.length) "frozen original differs from the pinned owner or recorded range"
  if ordered : first < last then
    let workChars := ((Persistence.Store.text? owner.work).getD "").length + 1
    return some ⟨spelling, raw, workChars, readableEvidence owner owner.outcome, ⟨first, last, ordered⟩⟩
  else throw (IO.userError "invalid original interval")

def prepareTopics (snapshot : Persistence.Store.Snapshot) (seed : System.FilePath)
    (frozen : Json) : IO (List Topic) := do
  let audit := frozen.getObjValD "audit"
  require (audit.getObjValD "accepted" == toJson true &&
    audit.getObjValD "contentVerified" == toJson true) "seed evidence audit did not pass"
  let prompts ← IO.ofExcept (frozen.getObjValAs? (List String) "followupPromptSha256")
  let topics ← IO.ofExcept (audit.getObjValAs? (List Json) "topics")
  for number in [1, 2, 3] do
    require ((topics.filter (fun topic => topic.getObjValD "topic" == toJson number)).length == 1)
      "frozen topics are incomplete"
  topics.mapM fun topic => do
    let number ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let prompt ← IO.FS.readFile (seed / "questions" / s!"{number}.txt")
    require (0 < number && prompts[number - 1]? == some (Sha256.hex prompt.toUTF8))
      "question no longer matches the frozen seed"
    let bindings ← IO.ofExcept (topic.getObjValAs? (List Json) "bindings")
    let ownerKeys ← IO.ofExcept <| bindings.mapM fun binding => do
      let spelling ← ((binding.getObjValD "read").getObjValD "binding").getObjValAs? String "owner"
      let some digest := (spelling.drop 1).copy.toNat? | throw "invalid frozen owner key"
      pure ("hash:" ++ toString digest)
    let graph ← Persistence.Store.owners snapshot ownerKeys.eraseDups
    let owners := graph.values.filterMap OutcomeEdge.fromValue?
    let items := topic.getObjValD "items"
    let rows ← IO.ofExcept (items.getObjValAs? (List Json) "units")
    let unavailable ← IO.ofExcept (items.getObjValAs? (List String) "initiallyUnavailable")
    let units ← rows.mapM fun row => do
      let names ← IO.ofExcept (row.getObjValAs? (List String) "names")
      let originals ← (bindings.filter fun binding =>
        ((binding.getObjValAs? String "name").toOption.any names.contains)).filterMapM
          (proofOwner snapshot owners row)
      require (!names.isEmpty && !originals.isEmpty) "a frozen unit lacks an independently checked binding"
      pure ({ names, originals } : EvidenceUnit)
    require (topic.getObjValD "eligible" == toJson units.length) "checked denominator differs from the frozen audit"
    return ⟨number, prompt, units, unavailable⟩

def probe (f : Fixture) (workspace db : System.FilePath) (topic : Topic)
    (arm : String) (binary : System.FilePath) (repetition client : Nat) : IO Json := do
  let session := s!"topic-{topic.number}-{arm}-{repetition}-{client}"
  let trace := f.root / s!"{session}.jsonl"
  let command := f.provider binary ++ ["--trace", trace.toString]
  IO.FS.writeFile (f.root / s!"{session}.toml") <|
    "semantic_matcher = " ++ (toJson command).compress ++
    "\ndefault = \"probe\"\n[eggs]\nwork = " ++ (toJson db.toString).compress ++
    "\n[profiles.probe]\nread = [\"work\"]\nhandoff_chars = 120000\n"
  try
    let _ ← f.hook binary session "SessionStart" workspace topic.prompt
    let start ← IO.monoMsNow
    let response ← f.hook binary session "UserPromptSubmit" workspace topic.prompt
    let elapsed := (← IO.monoMsNow) - start
    let body := ((response.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    IO.FS.writeFile (f.root / s!"{session}.txt") body
    let trace ← if ← trace.pathExists then
        pure ((← IO.FS.readFile trace).splitOn "\n" |>.filter (!·.isEmpty))
      else pure []
    let (rows, malformed) := trace.foldl (fun (rows, malformed) row =>
      match Json.parse row with
      | .ok parsed => (rows.push parsed, malformed)
      | .error _ => (rows, malformed + 1)) (#[], 0)
    let rankings := rows.filter fun row =>
      (row.getObjVal? "selected").isOk || (row.getObjVal? "evidence_windows").isOk
    let complete := !body.isEmpty && body != pendingSearch.text && !rankings.isEmpty && elapsed < 30000
    let missing := topic.units.filter fun unit => !delivers body unit
    let handoffTrace := f.root / s!"{session}.trace"
    let positions ← readTraceValue handoffTrace "evidence positions"
    let packing ← readTraceValue handoffTrace "evidence packing"
    return Json.mkObj [("topic", toJson topic.number), ("arm", toJson arm),
      ("repetition", toJson repetition), ("client", toJson client),
      ("scope", toJson (if repetition == 0 then "prepare" else
        if f.control == f.candidate then "load" else "paired")),
      ("elapsed_ms", toJson elapsed), ("complete", toJson complete),
      ("eligible", toJson topic.units.length), ("delivered", toJson (topic.units.length - missing.length)),
      ("missing", toJson (missing.flatMap (·.names))), ("unavailable", toJson topic.unavailable),
      ("missing_range_diagnostics", toJson (positions.map fun ranked =>
        missing.map (explainMissing ranked packing body))),
      ("body_sha256", toJson (Sha256.hex body.toUTF8)),
      ("ranking_sha256", toJson (Sha256.hex (toJson rankings).compress.toUTF8)),
      ("malformed_trace_rows", toJson malformed),
      ("documents", toJson (rows.filterMap fun row => (row.getObjValAs? Nat "candidate_count").toOption)),
      ("exchanges", toJson (rows.filterMap fun row => (row.getObjValAs? Nat "scoring_exchanges").toOption))]
  finally f.stop session

def run (f : Fixture) (seed manifest workspace : System.FilePath) (clients : Nat) : IO Unit := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let db := seed / "work.egg"
  let head := db / "head"
  let initial ← IO.FS.readBinFile head
  require (frozen.getObjValD "headFileSha256" == toJson (Sha256.hex initial)) "seed head digest mismatch"
  let snapshot ← DB.PageMap.pin db
  let topics ← prepareTopics snapshot seed frozen
  let readBefore ← snapshot.readBytes.get
  let catalogueStart ← IO.monoMsNow
  let documents ← Persistence.Store.searchDocuments snapshot
  let catalogueMs := (← IO.monoMsNow) - catalogueStart
  let catalogueBytes := (← snapshot.readBytes.get) - readBefore
  let prepareStart ← IO.monoMsNow
  let windows ← f.prepare snapshot documents (topics.map (·.prompt))
  IO.println (Json.mkObj [("head_sha256", toJson (Sha256.hex initial)),
    ("documents", toJson documents.length), ("windows", toJson windows),
    ("catalogue_ms", toJson catalogueMs), ("catalogue_bytes", toJson catalogueBytes),
    ("prepare_ms", toJson ((← IO.monoMsNow) - prepareStart))]).compress
  let arms := if f.control == f.candidate then [("candidate", f.candidate)]
    else [("control", f.control), ("candidate", f.candidate)]
  if f.vectorCache.isNone then
    for topic in topics do
      for (arm, binary) in arms do
        IO.println (← probe f workspace db topic arm binary 0 0).compress
  for repetition in [1, 2] do
    for (arm, binary) in (if repetition == 1 then arms else arms.reverse) do
      let start ← IO.monoMsNow
      let pending ← (List.range clients).mapM fun client => do
        let some topic := topics[client % topics.length]? |
          throw (IO.userError "frozen topic set is empty")
        IO.asTask (probe f workspace db topic arm binary repetition client) .dedicated
      let results ← pending.mapM (m := BaseIO) IO.wait
      for result in results do
        IO.println (← IO.ofExcept result).compress
      IO.println (Json.mkObj [("repetition", toJson repetition), ("arm", toJson arm),
        ("clients", toJson clients), ("wave_ms", toJson ((← IO.monoMsNow) - start))]).compress
    require (initial == (← IO.FS.readBinFile head)) "read-only probes changed the frozen publication"

end PublishedScoringProbe

def main (args : List String) : IO UInt32 := do
  let scratch :: seed :: manifest :: workspace :: controlPath :: candidatePath :: models :: count :: caches := args |
    throw (IO.userError "expected scratch, seed, manifest, source workspace, two binaries, models, clients, and optional prepared vector cache")
  let cache ← match caches with
    | [] => pure none
    | [path] => some <$> IO.FS.realPath (.mk path)
    | _ => throw (IO.userError "expected at most one prepared vector cache")
  let root := System.FilePath.mk scratch
  if !root.isAbsolute || (← root.pathExists) then throw (IO.userError "expected a new absolute scratch directory")
  let some clients := count.toNat? | throw (IO.userError "invalid client count")
  unless 3 ≤ clients && clients ≤ 16 do throw (IO.userError "expected between three and sixteen clients")
  IO.FS.createDir root
  PublishedScoringProbe.run ⟨root, ← IO.FS.realPath (.mk controlPath), ← IO.FS.realPath (.mk candidatePath),
    ← Paths.installRoot, .mk models, cache⟩ (.mk seed) (.mk manifest) (.mk workspace) clients
  pure 0
