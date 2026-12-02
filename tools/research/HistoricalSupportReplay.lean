import Eggshell.SynapseLive
import Eggshell.ObservedFileRuns
import tools.research.RequiredDelivery
import tools.research.RegionSimilarity

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Research

namespace HistoricalSupportReplay

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def json (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def documents (s : DB.PageMap.Snapshot) : IO (Array Document) := do
  let r ← Persistence.Store.NodeReader.new s
  (← Build.entries s).mapM fun e => Build.document r e.id

private structure Witness where
  owner : String
  raw : Range
  file : Option Range
  text : String
  deriving ToJson, FromJson, Inhabited

private structure Evidence where
  source : Range
  witnesses : Array Witness
  deriving ToJson, FromJson, Inhabited

private structure Link where
  claim : Nat
  evidence : Nat
  scope : String
  deriving BEq, Hashable, ToJson, FromJson, Inhabited

private structure Dataset where
  reference : String
  target : String
  claims : Array Claim
  texts : Array String
  evidence : Array Evidence
  links : Array Link
  supportFacts : Nat
  uncheckedOrder : Nat
  unmapped : Nat
  unavailableImages : Nat
  deriving ToJson, FromJson

private def slice (chars : Array Char) (first limit : Nat) : String :=
  String.ofList (chars.extract first limit).toList

private def extract (reference target workspace : FilePath) : IO Dataset := do
  let r ← DB.PageMap.pin reference
  let t ← DB.PageMap.pin target
  check (r.head.root.isSome && t.head.root.isSome && r.head.root != t.head.root) "expected two publications"
  let some index ← Index.openShared? r | throw (IO.userError "no checked reference synaptic index")
  let facts ← Index.allFacts index.index
  check (facts.size == index.manifest.facts) "incomplete reference fact set"
  let some journal ← Journal.open? r | throw (IO.userError "reference journal unavailable")
  let mut finishes : Std.HashMap Occurrence Journal.Clock := {}
  let mut answers : Std.HashMap (String × String × String) Journal.Clock := {}
  for i in [:← Persistence.Store.getNat journal.get "count"] do
    let e ← Journal.entry journal i
    match e.payload with
    | .finish occ _ _ _ _ => finishes := finishes.insert occ e.clock
    | .answer occ _ answer _ => answers := answers.insert (occ.session,occ.turn,answer) e.clock
    | _ => pure ()
  let refDocs := Std.HashMap.ofList ((← documents r).toList.map fun doc => (doc.owner,doc))
  let targetDocs := (← documents t).filter (·.native)
  let mut targetImages : Std.HashMap Original (String × Array Char) := {}
  let mut identities : Std.HashMap String Original := {}
  for doc in targetDocs do
    let some raw := doc.source | continue
    let identity := ObservationContext.originalSubject doc.work raw
    identities := identities.insert doc.owner identity
    if targetImages[identity]?.all (fun (other,_) => doc.owner < other) then
      targetImages := targetImages.insert identity (doc.owner,raw.toList.toArray)
  let (runs,skipped) ← ObservedFileRuns.runs targetDocs none workspace
  let mut rows : Std.HashMap CanonicalSource.Key Witness := {}
  for group in runs do
    for row in group do
      let some native := row.sources[0]? | throw (IO.userError "missing native row")
      let .original identity := native.subject | throw (IO.userError "foreign row kind")
      let owner := row.owner
      check (identities[owner]? == some identity && native.valid && native.last ≤ identity.chars)
        "target original does not match"
      let prev := rows[row.key]?
      if prev.any (·.text != row.code) then throw (IO.userError "conflicting source observations")
      if prev.all (fun p => owner < p.owner || (owner == p.owner && native.first < p.raw.first)) then
        rows := rows.insert row.key ⟨owner,native,some ⟨.file row.key.file,row.key.line,row.key.line⟩,row.code⟩
  let mut checked : Std.HashSet (Claim × Range × String) := {}
  let mut supportFacts := 0
  let mut uncheckedOrder := 0
  for f in facts do
    let .supports s := f | continue
    supportFacts := supportFacts+1
    check (s.valid && s.claim.database == r.head.identity && s.read.binding.database == r.head.identity) "invalid support"
    let some answer := refDocs[s.claim.answer]?.bind (·.source) | throw (IO.userError "missing original claim")
    let occ := s.read.occurrence
    let endRead := finishes[occ]?
    let endAnswer := answers[(occ.session,occ.turn,answer)]?
    unless (endRead.bind fun a => endAnswer.map fun b => a.domain == b.domain && a.nanos < b.nanos) == some true do
      uncheckedOrder := uncheckedOrder+1
      continue
    check (s.claim.limit ≤ answer.length) "claim extends beyond original answer"
    let closing := endAnswer.getD ⟨"",0⟩
    let scope := Index.contentKey (occ.session,occ.turn,closing.domain,closing.nanos,s.claim.answer)
    checked := checked.insert (s.claim,s.source,scope)
  let ordered := fun {α} [ToJson α] (a b : α) => decide ((toJson a).compress < (toJson b).compress)
  let allClaims := (Std.HashSet.ofArray (checked.toArray.map (·.1))).toArray.qsort ordered
  let texts := allClaims.map fun c => slice ((refDocs[c.answer]?.bind (·.source)).getD "").toList.toArray c.first c.limit
  let allSources := (Std.HashSet.ofArray (checked.toArray.map (·.2.1))).toArray.qsort ordered
  let mut evidence := #[]
  let mut ids : Std.HashMap Range Nat := {}
  for source in allSources do
    let mut hits : Array Witness := #[]
    match source.subject with
    | .original o =>
      if let some (owner,raw) := targetImages[o]? then
        check (source.valid && source.last ≤ raw.size) "unbound output extent"
        hits := #[⟨owner,source,none,slice raw (source.first-1) source.last⟩]
    | .file file =>
      for i in [source.first:source.last+1] do
        if let some row := rows[CanonicalSource.Key.mk file i]? then hits := hits.push row
    unless hits.isEmpty do
      ids := ids.insert source evidence.size
      evidence := evidence.push (⟨source,hits⟩ : Evidence)
  let claimIds := Std.HashMap.ofList allClaims.toList.zipIdx
  let links := (checked.toArray.filterMap fun (claim,src,scope) => do
    return (⟨← claimIds[claim]?,← ids[src]?,scope⟩ : Link)).qsort ordered
  check ((← DB.PageMap.pin reference).head == r.head && (← DB.PageMap.pin target).head == t.head) "publication changed"
  return ⟨(r.head.root.map (·.checksum)).getD "",(t.head.root.map (·.checksum)).getD "",allClaims,texts,evidence,links,supportFacts,
    uncheckedOrder,allSources.size-evidence.size,skipped⟩

private def passages (ds : Dataset) : Array RegionSimilarity.Passage :=
  let originalTexts := ds.evidence.map fun item =>
    String.intercalate "\n" (item.witnesses.map (·.text)).toList
  (ds.texts ++ originalTexts).mapIdx fun i text => ⟨i,i,text⟩

private def score (ds : Dataset) (installation lease : FilePath) (qs : Array String) : IO Json := do
  let scored ← RegionSimilarity.score installation lease (passages ds) qs
  return scored.setObjVal! "domain" (toJson (Index.contentKey ds))

private def kind (ds : Dataset) (i : Nat) :=
  (ds.evidence[i]!).source.file?.isSome

private def degrees (ds : Dataset) (links : Array Link) :=
  let left := links.map (fun l => (toJson (l.scope,l.claim,kind ds l.evidence)).compress)
  let right := links.map (fun l => (toJson (l.scope,l.evidence)).compress)
  (left.qsortOrd,right.qsortOrd)

private def shuffle (ds : Dataset) (seed : Nat) : IO (Array Link × Nat) := do
  let mut links := ds.links
  let mut present := Std.HashSet.ofArray links
  check (present.size == links.size) "duplicate original edge"
  let mut state := seed
  let mut switches := 0
  for _ in [:32*links.size] do
    state := (state*48271)%2147483647
    let i := state%links.size
    state := (state*48271)%2147483647
    let j := state%links.size
    let x := links[i]!
    let y := links[j]!
    unless x.scope == y.scope && x.claim != y.claim && x.evidence != y.evidence &&
        kind ds x.evidence == kind ds y.evidence do continue
    let a := {x with evidence := y.evidence}
    let b := {y with evidence := x.evidence}
    if present.contains a || present.contains b then continue
    present := ((present.erase x).erase y).insert a |>.insert b
    links := (links.set! i a).set! j b
    switches := switches+1
  check (degrees ds links == degrees ds ds.links && present.size == links.size &&
    (Std.HashSet.ofArray links).toArray.all present.contains) "rewire violated incidence"
  return (links,switches)

private def assessSet (ds : Dataset) (ids : Array Nat) (frozen : RequiredDelivery.Frozen) : Json := Id.run do
  let rows := ids.flatMap fun i => ds.evidence[i]!.witnesses
  let represented := rows.map (·.raw) ++ rows.filterMap (·.file)
  let got := RequiredDelivery.assess frozen represented
  return Json.mkObj [("distinctEvidence",toJson ids.size),("recoverable",toJson got.delivered),
    ("eligible",toJson got.eligible),("missing",toJson got.missing)]

private def assess (ds : Dataset) (scores audit : Json) (qs : Array String) : IO Json := do
  check (scores.getObjValD "domain" == toJson (Index.contentKey ds) &&
    audit.getObjValD "accepted" == toJson true &&
    ((audit.getObjValD "head").getObjValD "root").getObjValD "checksum" == toJson ds.target)
    "foreign or unaccepted snapshot"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  check (qs.size == topics.size) "question count differs"
  let authentic := Std.HashSet.ofArray ds.links
  let mut arms := #[("authentic",ds.links)]
  let mut controls := #[]
  for seed in [3,5,7,11,13] do
    let (ls,switches) ← shuffle ds seed
    let changed := ls.countP fun e => !authentic.contains e
    controls := controls.push (Json.mkObj [("seed",toJson seed),("changed",toJson changed),("switches",toJson switches)])
    if changed > 0 then arms := arms.push (s!"rewired-{seed}",ls)
  let mut cells := #[]
  for (q,j) in qs.zipIdx do
    let h := Sha256.hex q.toUTF8
    let scoresByKey := ((scores.getObjValD "byQuery").getObjValD h).getObjValD "scores"
    let vals ← (passages ds).mapM fun p => do
      let v ← IO.ofExcept (scoresByKey.getObjVal? p.key >>= SearchProvider.number)
      check v.isFinite "invalid cosine"
      return v
    let order := fun (ns : Array Nat) (off : Nat) => ns.qsort (fun a b =>
      if vals[off+a]! == vals[off+b]! then a < b else vals[off+a]! > vals[off+b]!)
    let cs := order (Array.range ds.claims.size) 0
    let raw := order (Array.range ds.evidence.size) ds.claims.size
    let topic := topics[j]!
    let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let mut measures := #[]
    for count in [1,2,4,8,ds.claims.size].eraseDups do
      let chosen := Std.HashSet.ofArray (cs.extract 0 count)
      for (arm,ls) in arms do
        let selected := (Std.HashSet.ofArray ((ls.filter fun e => chosen.contains e.claim).map (·.evidence))).toArray
        let result := assessSet ds selected frozen
        let direct := assessSet ds (raw.extract 0 selected.size) frozen
        measures := measures.push (Json.mkObj [("claims",toJson count),("links",toJson arm),
          ("transfer",result),("directAtSameCount",direct)])
    cells := cells.push (Json.mkObj [("topic",topic.getObjValD "topic"),("question",toJson h),("readout",toJson measures)])
  return Json.mkObj [("domain",scores.getObjValD "domain"),("reference",toJson ds.reference),
    ("target",toJson ds.target),("claims",toJson ds.claims.size),("uniqueEvidence",toJson ds.evidence.size),
    ("fileEvidence",toJson (ds.evidence.countP (·.source.file?.isSome))),("edges",toJson ds.links.size),
    ("supportFacts",toJson ds.supportFacts),("uncheckedOrder",toJson ds.uncheckedOrder),
    ("unmappedRanges",toJson ds.unmapped),("unavailableImages",toJson ds.unavailableImages),
    ("encoder",scores.getObjValD "model"),("encoderContract",scores.getObjValD "contract"),
    ("shuffles",toJson controls),("cells",toJson cells)]

/-- Inspect the gaps *after* freezing the candidate domain and its ranks. A
    mention in a historical answer is not itself a verified target original. -/
private def diagnose (ds : Dataset) (reference : FilePath) (prior current : Json) : IO Json := do
  let s ← DB.PageMap.pin reference
  let some index ← Index.openShared? s | throw (IO.userError "missing reference index")
  check (prior.getObjValD "head" == toJson s.head && prior.getObjValD "accepted" == toJson true &&
    current.getObjValD "accepted" == toJson true &&
    ((current.getObjValD "head").getObjValD "root").getObjValD "checksum" == toJson ds.target &&
    (s.head.root.map (·.checksum)) == some ds.reference) "unmatched frozen audits"
  let docs ← documents s
  let files := (Std.HashSet.ofArray (docs.flatMap (·.files))).toArray
  let some journal ← Journal.open? s | throw (IO.userError "missing source journal")
  let mut references := #[]
  for i in [:← Persistence.Store.getNat journal.get "count"] do
    let e ← Journal.entry journal i
    if let .answer _ _ answer _ := e.payload then
      check (docs.any fun doc => !doc.native && doc.source == some answer) "unattested historical answer"
      references := references ++ paragraphCitations answer files
  let supported := (← Index.allFacts index.index).filterMap fun f => match f with
    | .supports edge => some edge.source
    | _ => none
  let projected := ds.evidence.flatMap fun e => e.witnesses.flatMap fun w => #[w.raw] ++ w.file.toArray
  let oldTopics ← IO.ofExcept (prior.getObjValAs? (Array Json) "topics")
  let mut losses := #[]
  for topic in ← IO.ofExcept (current.getObjValAs? (Array Json) "topics") do
    let #[old] := oldTopics.filter (fun x => x.getObjValD "topic" == topic.getObjValD "topic")
      | throw (IO.userError "no unique matching task")
    let known ← IO.ofExcept (old.getObjValAs? RequiredDelivery.Frozen "items")
    let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    for u in frozen.units do
      if u.alternatives.any (fun r => covered r projected) then continue
      let available := known.units.any (fun unit => unit.names.any u.names.contains)
      let cited := u.alternatives.any (fun r => covered r references)
      let stored := u.alternatives.any (fun r => covered r supported)
      losses := losses.push (Json.mkObj [("topic",topic.getObjValD "topic"),("names",toJson u.names),
        ("alreadyObservedInReference",toJson available),("recognizedReferenceCitation",toJson cited),
        ("referenceSupportCoversTargetAlternative",toJson stored)])
  return Json.mkObj [("domain",toJson (Index.contentKey ds)),("losses",toJson losses)]

end HistoricalSupportReplay

open HistoricalSupportReplay in
def main (args : List String) : IO Unit := do
  let result ← match args with
    | ["extract",reference,target,workspace] => toJson <$> extract (.mk reference) (.mk target) (.mk workspace)
    | "score" :: data :: installation :: lease :: questions => do
      let ds ← IO.ofExcept (fromJson? (← json (.mk data)))
      score ds (.mk installation) (.mk lease) (← questions.toArray.mapM (fun f => IO.FS.readFile (.mk f)))
    | "assess" :: data :: scores :: audit :: questions => do
      let ds ← IO.ofExcept (fromJson? (← json (.mk data)))
      assess ds (← json (.mk scores)) (← json (.mk audit)) (← questions.toArray.mapM (fun f => IO.FS.readFile (.mk f)))
    | ["diagnose",data,db,prior,current] => do
      let ds ← IO.ofExcept (fromJson? (← json (.mk data)))
      diagnose ds (.mk db) (← json (.mk prior)) (← json (.mk current))
    | _ => throw (IO.userError "expected extract, score, assess or diagnose")
  IO.println result.compress
