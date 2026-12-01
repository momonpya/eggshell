import Eggshell.ConsumerAliasRows
import Eggshell.CanonicalSourceCache
import Eggshell.SynapseIndex

open Lean Eggshell Eggshell.Synapses

namespace Eggshell.Research.SourceClassPaths

/-- Distinct predecessor and successor operations of one recorded occurrence. -/
structure Degree where
  incoming : Nat := 0
  outgoing : Nat := 0
  deriving Inhabited

def witnessed (members : List Degree) : Nat :=
  (members.map fun m => m.incoming * m.outgoing).sum

def forgettingOccurrence (members : List Degree) : Nat :=
  (members.map Degree.incoming).sum * (members.map Degree.outgoing).sum

/-- Shared original rows permit sharing storage. Joining directed paths only
by row also produces pairs whose middle occurrences differ. Count those
cross terms without enumerating the pairs. -/
def crossTerms : List Degree → Nat
  | [] => 0
  | m :: tail => m.incoming * (tail.map Degree.outgoing).sum +
      (tail.map Degree.incoming).sum * m.outgoing + crossTerms tail

theorem count_paths (members : List Degree) :
    forgettingOccurrence members = witnessed members + crossTerms members := by
  induction members with
  | nil => simp [forgettingOccurrence, witnessed, crossTerms]
  | cons m tail ih =>
    unfold forgettingOccurrence witnessed at *
    simp only [List.map_cons, List.sum_cons, Nat.add_mul, Nat.mul_add, crossTerms]
    omega

def audit (database : System.FilePath) : IO Json := do
  let source ← DB.PageMap.pin database
  let some index ← Index.openShared? source | throw (IO.userError "missing shared synapses")
  let some cache ← CanonicalSource.Cache.openShared? source | throw (IO.userError "missing original rows")
  let mut edges : Std.HashSet (Occurrence × Occurrence) := {}
  for fact in ← Index.allFacts index.index do
    if let .consumed edge := fact then edges := edges.insert (edge.producer,edge.consumer)
  let mut degrees : Std.HashMap Occurrence Degree := {}
  for (producer,consumer) in edges do
    let p := degrees.getD producer {}
    degrees := degrees.insert producer {p with outgoing := p.outgoing + 1}
    let c := degrees.getD consumer {}
    degrees := degrees.insert consumer {c with incoming := c.incoming + 1}
  let mut originCount := 0
  let mut rows := 0
  let mut sharedRows := 0
  let mut crossSessionRows := 0
  let mut ambiguousRows := 0
  let mut projected := 0
  let mut retained := 0
  for (_,atom) in cache.registry.atoms do
    let mut members : Std.HashSet Occurrence := {}
    for origin in atom.origins do
      if origin.binding.database == source.head.identity then
        members := members.insert origin.occurrence
    if members.isEmpty then continue
    rows := rows + 1
    originCount := originCount + members.size
    if members.size > 1 then sharedRows := sharedRows + 1
    let occurrences := members.toList
    if (occurrences.map (·.session)).eraseDups.length > 1 then crossSessionRows := crossSessionRows + 1
    let ds := occurrences.map fun occurrence => degrees.getD occurrence {}
    let all := forgettingOccurrence ds
    let matched := witnessed ds
    if all > matched then ambiguousRows := ambiguousRows + 1
    projected := projected + all
    retained := retained + matched
  unless (← DB.PageMap.pin database).head == source.head do throw (IO.userError "publication changed")
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),
    ("uniqueDirectedOperationPairs",toJson edges.size),("rowClasses",toJson rows),
    ("distinctRowOccurrenceMemberships",toJson originCount),("multiOccurrenceRows",toJson sharedRows),
    ("multiSessionRows",toJson crossSessionRows),("rowsWithMixedMiddles",toJson ambiguousRows),
    ("rowIndexedTwoHopPairs",toJson projected),("sameOccurrencePairs",toJson retained),
    ("differentOccurrencePairs",toJson (projected-retained))]

private abbrev ClassRows := Std.HashMap Occurrence (Std.HashSet CanonicalSource.Key)
private abbrev Priorities := Std.HashMap CanonicalSource.Key Nat

def bestPriority (previous : Option Nat) (incoming : Nat) : Nat :=
  min incoming (previous.getD incoming)

/-- Replacing two offers at the same witnessed endpoint by their best rank
preserves every subsequent row's best rank, including a first insertion. -/
theorem bestPriority_pair (previous : Option Nat) (a b : Nat) :
    bestPriority (some (bestPriority previous a)) b = bestPriority previous (min a b) := by
  cases previous <;> simp [bestPriority, Nat.min_comm, Nat.min_left_comm]

private def classRows (source : DB.PageMap.Snapshot) (cache : CanonicalSource.Registry)
    (consumers : Std.HashSet Occurrence) : IO ClassRows := do
  let mut postings : ClassRows := {}
  for (key,atom) in cache.atoms do
    for origin in atom.origins do
      if origin.binding.database == source.head.identity then
        postings := add postings origin.occurrence key
  let some aliases ← ConsumerAliasRows.openAt? source | throw (IO.userError "missing checked aliases")
  for occurrence in consumers do
    let stem := Index.contentKey occurrence
    let rows ← aliases.foldRange ⟨stem ++ ":",stem ++ ";"⟩ (fun found (_,value) => do
      let some bytes := value | return found
      let page ← Index.decode (α := ConsumerAliasRows.RowPage) bytes
      let mut found := found
      for offset in page.offsets do
        let key := ⟨page.file,ConsumerAliasRows.lineAt page.page offset⟩
        unless cache.atoms.contains key do throw (IO.userError "alias without canonical row")
        found := found.insert key
      return found) (postings.getD occurrence {})
    postings := postings.insert occurrence rows
  return postings

private def credit (classes : ClassRows) (scores : Priorities) (occurrence : Occurrence)
    (priority : Nat) : Priorities :=
  (classes.getD occurrence {}).fold (fun result key =>
    result.insert key (bestPriority result[key]? priority)) scores

/-- Forward a question's best recorded consumption priority from an operation
to its checked original rows. Compare against scoring every individual fact.
The data contains one shared project and only consumption offers. -/
def score (database : System.FilePath) (receipts : List String) : IO Json := do
  let source ← DB.PageMap.pin database
  let some index ← Index.openShared? source | throw (IO.userError "missing shared synapses")
  let some cache ← CanonicalSource.Cache.openShared? source | throw (IO.userError "missing original rows")
  let mut consumers : Std.HashMap String Occurrence := {}
  for fact in ← Index.allFacts index.index do
    if let .consumed edge := fact then
      consumers := consumers.insert (Index.contentKey fact) edge.consumer
  let classes ← classRows source cache.registry (Std.HashSet.ofList consumers.values)
  let mut answers : Array Priorities := #[]
  let mut summary := #[]
  for path in receipts do
    let receipt ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk path)))
    let data := receipt.getObjValD "data"
    let #[db] ← IO.ofExcept (data.getObjValAs? (Array Json) "inputs") | throw (IO.userError "expected one database")
    unless receipt.getObjValD "stage" == toJson "synaptic-delivery" && data.getObjValD "complete" == toJson true &&
        db.getObjValD "index" == toJson index.index.head do throw (IO.userError "foreign or incomplete graph receipt")
    let offers ← IO.ofExcept (data.getObjValAs? (Array Json) "offers")
    let mut best : Std.HashMap Occurrence Nat := {}
    let mut scanned : Priorities := {}
    for entry in offers do
      let offer := entry.getObjValD "offer"
      unless offer.getObjValD "kind" == toJson "consumption" do throw (IO.userError "unmeasured edge kind")
      let id ← IO.ofExcept (offer.getObjValAs? String "evidence")
      let rank ← IO.ofExcept (offer.getObjValAs? Nat "priority")
      let some consumer := consumers[id]? | throw (IO.userError "unverified consumption offer")
      scanned := credit classes scanned consumer rank
      best := best.insert consumer (bestPriority best[consumer]? rank)
    let scores := best.fold (fun m c rank => credit classes m c rank) {}
    unless scores.size == scanned.size && scores.all (fun k v => scanned[k]? == some v) do
      throw (IO.userError "factoring by the witnessed consumer changed a class priority")
    let mut counts : Std.TreeMap Nat Nat := {}
    for (_,rank) in scores do counts := counts.insert rank (counts.getD rank 0 + 1)
    summary := summary.push (Json.mkObj [("facts",toJson offers.size),("consumers",toJson best.size),
      ("classes",toJson scores.size),("priorityCounts",toJson counts.toList)])
    answers := answers.push scores
  let all := answers.foldl (fun (found : Std.HashSet CanonicalSource.Key) a => found.union (Std.HashSet.ofList a.keys)) {}
  let common := all.filter fun key => answers.all (·.contains key)
  let varying := common.filter fun key => ((answers.map fun a => a[key]?).toList.eraseDups.length > 1)
  unless (← DB.PageMap.pin database).head == source.head do throw (IO.userError "publication changed")
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),("topics",toJson summary),
    ("unionOfClasses",toJson all.size),("commonClasses",toJson common.size),
    ("commonClassesWithDifferentPriority",toJson varying.size)]

end Eggshell.Research.SourceClassPaths

def main (args : List String) : IO Unit := do
  let report ← match args with
    | [db] => Eggshell.Research.SourceClassPaths.audit (.mk db)
    | ["priority",db,one,two,three] => Eggshell.Research.SourceClassPaths.score (.mk db) [one,two,three]
    | _ => throw (IO.userError "SourceClassPaths DB | priority DB TOPIC1-RECEIPT TOPIC2-RECEIPT TOPIC3-RECEIPT")
  IO.println report.compress
