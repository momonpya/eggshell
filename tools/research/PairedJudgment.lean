import Lean.Data.Json.Parser
import Lean.Data.Json.FromToJson
import Eggshell.Sha256

open Lean System Eggshell

namespace Eggshell.Research.PairedJudgment

structure Question where
  prompt : String
  paraphrase : String
  deriving FromJson

structure Observation where
  args : Array String
  stdout : String
  deriving Inhabited, FromJson

structure Choice where
  left : Option Nat
  right : Option Nat
  deriving BEq, Inhabited, FromJson, ToJson

private def read (path : FilePath) : IO Json := IO.FS.readFile path >>= (IO.ofExcept ∘ Json.parse)

private def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def takeOriginal (atoms : Array String) (unit : Json) : IO String := do
  let alternatives ← IO.ofExcept (unit.getObjValAs? (Array Json) "alternatives")
  let #[range] := alternatives.filter fun range => (range.getObjValD "subject").getObjValD "original" != .null
    | throw (IO.userError "expected one frozen original")
  let original := (((range.getObjValD "subject").getObjValD "original").getObjValD "original")
  let digest ← IO.ofExcept (original.getObjValAs? String "content")
  let chars ← IO.ofExcept (original.getObjValAs? Nat "chars")
  let #[raw] := atoms.filter fun text => text.length == chars && Sha256.hex text.toUTF8 == digest
    | throw (IO.userError "the frozen original is absent from the checked graph")
  let first ← IO.ofExcept (range.getObjValAs? Nat "first")
  let last ← IO.ofExcept (range.getObjValAs? Nat "last")
  require (0 < first && first ≤ last && last ≤ chars) "invalid original interval"
  let excerpt := String.ofList (raw.toList.drop (first - 1) |>.take (last - first + 1))
  let decoded ← IO.ofExcept (Json.parse ("\"" ++ excerpt ++ "\""))
  IO.ofExcept (fromJson? (α := String) decoded)

private def choices (left right : Nat) : Array Choice :=
  (List.range left).toArray.flatMap (fun l => (List.range right).toArray.map fun r => ⟨some l,some r⟩) ++
    (List.range left).toArray.map (fun l => ⟨some l,none⟩) ++
    (List.range right).toArray.map (fun r => ⟨none,some r⟩)

private def arm (label : String) (left right : Array String) (questions : Array Question)
    (expected : Array Choice) : Array Json := Id.run do
  let orders := choices left.size right.size
  let mut cases := #[]
  for (q,i) in questions.zipIdx do
    for (prompt,wording) in #[(q.prompt,"original"),(q.paraphrase,"paraphrase")] do
      for reversed in #[false,true] do
        let order := if reversed then orders.reverse else orders
        let documents := order.map fun c =>
          (c.left.map (fun l => "First original:\n" ++ left[l]!)).getD "" ++
          (c.right.map (fun r => "\nSecond original:\n" ++ right[r]!)).getD ""
        let rep := if reversed then 2 else (1 : Nat)
        let name := s!"{label}-{i+1}-{wording}-{rep}"
        cases := cases.push <| Json.mkObj [("name",toJson name),("order",toJson order),
          ("correct",toJson expected[i]!),("body",Json.mkObj [("query",toJson prompt),
            ("documents",toJson documents),("top_n",toJson documents.size)])]
  return cases

private def prepare (graph freeze fixture toolStudy out : FilePath) : IO Unit := do
  let graph ← IO.ofExcept (← read graph).getArr?
  let stored := (← read freeze).getObjValD "storedOriginals"
  let revision := (stored.getObjValD "head").getObjValD "revision"
  require (graph[1]? == some revision) "different graph revision"
  let nodes ← IO.ofExcept (graph[2]!.getArr?)
  let atoms := nodes.filterMap fun node => do
    let values ← node.getArr?.toOption
    guard (values[0]? == some (toJson "atom"))
    values[1]?.bind (·.getStr?.toOption)
  let topics ← IO.ofExcept (stored.getObjValAs? (Array Json) "topics")
  let redisQuestions ← IO.ofExcept ((← read fixture).getObjValAs? (Array Question) "questions")
  require (topics.size == 3 && redisQuestions.size == topics.size) "expected three frozen source questions"
  let mut premises : Array String := #[]
  let mut results := #[]
  let mut expected := #[]
  for topic in topics do
    let #[l,r] ← IO.ofExcept ((topic.getObjValD "items").getObjValAs? (Array Json) "units")
      | throw (IO.userError "expected two source observations per question")
    let premise ← takeOriginal atoms l
    let result ← takeOriginal atoms r
    let index := (premises.findIdx? (· == premise)).getD premises.size
    if index == premises.size then premises := premises.push premise
    expected := expected.push ⟨some index,some results.size⟩
    results := results.push result
  let toolStudy ← read toolStudy
  let records ← IO.ofExcept (toolStudy.getObjValAs? (Array Observation) "requiredOriginals")
  let toolPrompts ← IO.ofExcept (toolStudy.getObjValAs? (Array String) "questions")
  let hidden ← IO.ofExcept (toolStudy.getObjValAs? String "hiddenAxisTemplate")
  require (records.size == 6 && toolPrompts.size == 3) "expected three real command pairs"
  let render := fun (record : Observation) => "pkg-config " ++ " ".intercalate record.args.toList ++ "\n" ++ record.stdout
  let toolQuestions := toolPrompts.mapIdx fun i prompt =>
    ⟨prompt, hidden.replace "{package}" records[i]!.args.back!⟩
  let gold := (List.range 3).toArray.map (fun i => (⟨some i,some i⟩ : Choice))
  let data := arm "source" premises results redisQuestions expected ++
    arm "command" (records[:3].toArray.map render) (records[3:].toArray.map render) toolQuestions gold
  IO.FS.writeFile out (toJson data).compress

private def gradeCase (case result : Json) : IO Json := do
  let order ← IO.ofExcept (case.getObjValAs? (Array Choice) "order")
  let correct ← IO.ofExcept (case.getObjValAs? Choice "correct")
  let rows ← IO.ofExcept ((result.getObjValD "response").getObjValAs? (Array Json) "results")
  let mut scores := Array.replicate order.size (0 : Float)
  for row in rows do
    let i ← IO.ofExcept (row.getObjValAs? Nat "index")
    let s ← IO.ofExcept (row.getObjValAs? Float "relevance_score")
    scores := scores.set! i s
  let score := fun choice => scores[(order.findIdx? (· == choice)).getD order.size]!
  let independent := fun (c : Choice) => min (score ⟨c.left,none⟩) (score ⟨none,c.right⟩)
  let incorrect := order.filter (· != correct)
  let paired := incorrect.filter (fun c => c.left.isSome && c.right.isSome)
  let singles := incorrect.filter (fun c => c.left.isNone || c.right.isNone)
  let maxOther := fun evaluate candidates => candidates.foldl (fun best c => max best (evaluate c)) (0 : Float)
  let fullMargin := score correct - maxOther score paired
  let partialMargin := score correct - maxOther score singles
  let independentMargin := independent correct - maxOther independent paired
  return Json.mkObj [("name",case.getObjValD "name"),("elapsedMs",result.getObjValD "elapsedMs"),
    ("correct",toJson correct),("trueScore",toJson (score correct)),("jointMargin",toJson fullMargin),
    ("partialMargin",toJson partialMargin),("independentMargin",toJson independentMargin),
    ("jointTop",toJson (decide (fullMargin > 0))),("aboveSingles",toJson (decide (partialMargin > 0))),
    ("independentTop",toJson (decide (independentMargin > 0)))]

private def grade (plan result : FilePath) : IO Unit := do
  let planned ← IO.ofExcept (← read plan).getArr?
  let result ← read result
  let measurements ← IO.ofExcept (result.getObjValAs? (Array Json) "measurements")
  require (planned.size == measurements.size) "missing a numerical request"
  let results ← (planned.zip measurements).mapM fun (c,row) => do
    require (c.getObjValD "name" == row.getObjValD "name") "different numerical request order"
    let digest := Sha256.hex (c.getObjValD "body").compress.toUTF8
    require (row.getObjValD "requestSha256" == toJson digest) "different scored evidence"
    gradeCase c row
  IO.println <| (Json.mkObj [("startupMs",result.getObjValD "startupMs"),("cases",toJson results)]).compress

end Eggshell.Research.PairedJudgment

def main (args : List String) : IO Unit := do
  match args with
  | ["prepare",graph,freeze,fixture,toolStudy,out] =>
    Eggshell.Research.PairedJudgment.prepare (.mk graph) (.mk freeze) (.mk fixture) (.mk toolStudy) (.mk out)
  | ["grade",plan,result] => Eggshell.Research.PairedJudgment.grade (.mk plan) (.mk result)
  | _ => throw (IO.userError "prepare GRAPH FREEZE SOURCE-QUESTIONS TOOL-STUDY OUTPUT or grade PLAN RESULT")
