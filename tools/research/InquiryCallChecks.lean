import Eggshell.InquiryCallIndex

open Eggshell.Synapses InquiryCalls InquiryCallIndex

private theorem sharedPrefix (a b : String) (len : 3 ≤ b.length) (prefixOk : a.startsWith b = true) :
    (a.take 3).toString = (b.take 3).toString := by
  apply String.toList_inj.mp
  change (a.take 3).copy.toList = (b.take 3).copy.toList
  rw [String.toList_copy_take, String.toList_copy_take]
  obtain ⟨tail, eq⟩ := String.startsWith_string_iff.mp prefixOk
  rw [← eq, List.take_append_of_le_length]
  simpa [String.length_toList] using len

private theorem swapBucket (a b : String) : bucket (a,b) = bucket (b,a) := by
  unfold bucket
  dsimp
  split <;> split <;> simp_all <;> grind

private theorem alignedBucket (a b x y : String) (hb : 3 ≤ b.length) (ha : 3 ≤ a.length)
    (hx : 3 ≤ x.length) (hy : 3 ≤ y.length) (ok : aligned a b x y = true) :
    bucket (a,b) = bucket (x,y) := by
  simp only [aligned, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq] at ok
  rcases ok with ⟨rfl, h|h⟩ | ⟨rfl, h|h⟩
  · simp only [bucket]; rw [sharedPrefix _ _ hy h]
  · simp only [bucket]; rw [sharedPrefix _ _ hb h]
  · simp only [bucket]; rw [sharedPrefix _ _ hx h]
  · simp only [bucket]; rw [sharedPrefix _ _ ha h]

/-- Publication may discard every other unordered bucket without losing an
    operation accepted by the full spelling comparison. -/
theorem matched_operation_in_query_bucket (a b x y : String) (ha : 3 ≤ a.length) (hb : 3 ≤ b.length)
    (hx : 3 ≤ x.length) (hy : 3 ≤ y.length) (ok : matchesPhrase (a,b) (x,y) = true) :
    bucket (a,b) = bucket (x,y) := by
  simp only [matchesPhrase, Bool.or_eq_true] at ok
  rcases ok with direct | reversed
  · exact alignedBucket a b x y hb ha hx hy direct
  · exact (alignedBucket a b y x hb ha hy hx reversed).trans (swapBucket y x)

open Lean System Eggshell Eggshell.DB Eggshell.Synapses.Extraction

/-- Exercise the actual prepared index against an exhaustive scan of checked
    native observations, including owner restrictions from each real hook. -/
def main (args : List String) : IO Unit := do
  let [trialName,workspace,cells] := args | throw (IO.userError "expected trial, source workspace and pinned reader cells")
  let trial : FilePath := .mk trialName
  let snapshot ← PageMap.pin (trial / "work.egg")
  let some table ← openAt? snapshot .database | throw (IO.userError "missing prepared index")
  let reader ← Persistence.Store.NodeReader.new snapshot
  let docs ← (← Build.entries snapshot).mapM fun e => Build.document reader e.id
  let (runs,skipped) ← ObservedFileRuns.runs snapshot.head.identity docs none (.mk workspace)
  let all := sites runs
  let mut report := #[]
  for t in [1:4] do
    let question ← IO.FS.readFile (trial / "questions" / s!"{t}.txt")
    let root := FilePath.mk cells / s!"probe-{t}-81"
    let result ← IO.ofExcept (Json.parse (← IO.FS.readFile (root / "result.json")))
    unless result.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) &&
        result.getObjValD "promptSha256" == toJson (Sha256.hex question.toUTF8) do throw (IO.userError "foreign hook")
    let mut matched := 0
    for dir in ← (root / "reader/receipts").readDir do
      let file := dir.path / "window-evidence.json"
      unless ← file.pathExists do continue
      matched := matched+1
      let data ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
      let rows ← IO.ofExcept ((data.getObjValD "data").getObjValAs? (Array (String × Array Nat)) "renderer")
      let allowed := Std.HashSet.ofArray (rows.map (·.1))
      let start ← IO.monoNanosNow
      let actual ← lookup table allowed (phrases question)
      let elapsed := (← IO.monoNanosNow)-start
      let expected := choose all (phrases question) allowed
      unless actual == expected do throw (IO.userError "index and exhaustive scan disagree")
      unless (← lookup table {} (phrases question)).isEmpty do throw (IO.userError "empty owner scope leaked a site")
      report := report.push (Json.mkObj [("topic",toJson t),("admittedOwners",toJson allowed.size),
        ("matchingSites",toJson actual.size),("lookupNs",toJson elapsed),
        ("siteDigest",toJson (Sha256.hex (toJson actual).compress.toUTF8))])
    unless matched == 1 do throw (IO.userError "ambiguous renderer")
  IO.println (Json.mkObj [("sourceRoot",toJson snapshot.head.root),("observedSites",toJson all.size),
    ("skippedDependencyOwners",toJson skipped),("comparisons",toJson report)]).compress
