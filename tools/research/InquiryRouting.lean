import Eggshell.GraphCodec
import Eggshell.SearchRank
import Eggshell.Sha256

open Lean System Eggshell

namespace Eggshell.Research.InquiryRouting

private def text? : Value → Option String
  | .atom bytes => String.fromUTF8? bytes
  | .apply .. => none

private structure Turn where
  session : Value
  id : Value
  prompt : String
  decomposition : AllEdge

private def parentObserved (edge : OutcomeEdge) (session turn task result : Value) : Bool :=
  edge.work == task && edge.outcome == result && edge.observations.any fun observation =>
    match observation with
    | .apply .occurrence refs =>
      match Relation.splitOccurrence refs.toList with
      | some ([requested,answer],[chat,id,.atom _]) =>
        requested == task && answer == result && chat == session && id == turn
      | _ => false
    | _ => false

private def turn? (roots : Std.HashSet Value) (receipt : Value) : Option Turn := do
  let .apply .receipt refs := receipt | none
  let fields ← Relation.exactValues refs.toList
  let (session,id,task,rel) ← match fields with
    | [session,id,task,_,rel,_,.atom marker] =>
      if String.fromUTF8? marker == some "interrupted before final response" then
        some (session,id,task,rel)
      else do
        let [_,_,_,result,owner,rel,_] := fields | none
        guard (roots.contains owner)
        let parent ← OutcomeEdge.fromValue? owner
        guard (parentObserved parent session id task result)
        some (session,id,task,rel)
    | _ => none
  guard (roots.contains rel && (text? session).isSome && (text? id).isSome)
  let projection ← AllEdge.fromValue? rel
  guard (projection.parent == task)
  return ⟨session,id,← text? task,projection⟩

private def operationOccurrence (edge : OutcomeEdge) (s t : Value) (value : Value) : Bool :=
  match value with
  | .apply .occurrence refs =>
    match Relation.splitOccurrence refs.toList with
    | some ([output,work],[session,turn,.atom useId]) =>
      output == edge.outcome && work == edge.work && session == s && turn == t && !useId.isEmpty
    | _ => false
  | _ => false

private def includes (turn : Turn) (edge : OutcomeEdge) : Bool :=
  turn.decomposition.children.contains edge.work &&
    edge.observations.any (operationOccurrence edge turn.session turn.id)

private theorem included_work_is_child (turn : Turn) (edge : OutcomeEdge)
    (accepted : includes turn edge = true) : edge.work ∈ turn.decomposition.children := by
  have member := (Bool.and_eq_true_iff.mp accepted).1
  exact List.contains_iff_mem.mp member

private theorem included_has_original (turn : Turn) (edge : OutcomeEdge)
    (accepted : includes turn edge = true) :
    ∃ occurrence ∈ edge.observations, operationOccurrence edge turn.session turn.id occurrence = true := by
  exact List.any_eq_true.mp (Bool.and_eq_true_iff.mp accepted).2

private structure Original where
  owner : String
  work : String
  deriving BEq, ToJson

private structure Group where
  prompt : String
  children : Array Original
  deriving ToJson

private def groups (graph : Graph) : Array Group := Id.run do
  let roots := Std.HashSet.ofList graph.values
  let records := graph.values.filterMap OutcomeEdge.fromValue?
  let mut byWork : Std.HashMap Value (Array OutcomeEdge) := {}
  for edge in records do
    byWork := byWork.insert edge.work ((byWork.getD edge.work #[]).push edge)
  let turns := graph.values.filterMap (turn? roots)
  return turns.toArray.filterMap fun turn =>
    let owners := turn.decomposition.children.toArray.flatMap fun work =>
      ((byWork.getD work #[]).filter (includes turn)).map fun edge =>
        (⟨Persistence.selectionKey edge.relation,Persistence.selectionKey edge.work⟩ : Original)
    if owners.isEmpty then none else some ⟨turn.prompt,owners.toList.eraseDups.toArray⟩

private structure Question where
  prompt : String
  paraphrase : String
  deriving FromJson

private def read (p : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def route (graphFile questions : FilePath) : IO Unit := do
  let graph ← IO.ofExcept (Persistence.decode (← IO.FS.readFile graphFile))
  let queries ← IO.ofExcept ((← read questions).getObjValAs? (Array Question) "questions")
  let rows := groups graph
  let texts := rows.toList.map (·.prompt)
  let hits := queries.flatMap fun q => #[q.prompt,q.paraphrase].map fun query =>
    let ranked := SearchRank.referenceLexical query texts
    let first := ranked.head?.bind (rows[·]?)
    Json.mkObj [("promptSha256",toJson (Sha256.hex query.toUTF8)),
      ("selected",toJson first),("matchedGroups",toJson ranked.length)]
  IO.println (Json.mkObj [("revision",toJson graph.revision),
    ("groups",toJson rows),("cases",toJson hits)]).compress

private def similarity (a b : Array Float) : Float :=
  (a.zip b).foldl (fun total (x,y) => total + x*y) 0

private def score (query group : Array (Array Float)) : Float :=
  query.foldl (fun best q => group.foldl (fun best v => max best (similarity q v)) best) (-2)

private def rankVectors (inputs replies : FilePath) : IO Unit := do
  let inputs ← read inputs
  let groupCount ← IO.ofExcept (inputs.getObjValAs? Nat "groupCount")
  let texts ← IO.ofExcept (inputs.getObjValAs? (Array String) "texts")
  let reply ← read replies
  let vectors ← IO.ofExcept (reply.getObjValAs? (Array (Array (Array Float))) "vectors")
  let coverage ← IO.ofExcept (reply.getObjValAs? (Array Json) "coverage")
  unless groupCount > 0 && groupCount < texts.size && vectors.size == texts.size &&
      coverage.size == texts.size && vectors.all (fun segments => !segments.isEmpty &&
        segments.all (fun vector => vector.size == 384 && vector.all fun value =>
          value.isFinite && -2 ≤ value && value ≤ 2)) do
    throw (IO.userError "foreign or incomplete MiniLM vector domain")
  for (text,record) in texts.zip coverage do
    unless record.getObjValD "characters" == toJson text.length do
      throw (IO.userError "MiniLM reply covers another input")
  let candidates := vectors.extract 0 groupCount
  let queries := vectors.extract groupCount vectors.size
  let ranks := queries.map fun query =>
    (candidates.map (score query)).zipIdx.qsort (fun (a,i) (b,j) => a > b || (a == b && i < j))
  IO.println (toJson ranks).compress

end Eggshell.Research.InquiryRouting

def main (args : List String) : IO Unit := do
  match args with
  | ["groups",graphFile] =>
      let graph ← IO.ofExcept (Persistence.decode (← IO.FS.readFile (.mk graphFile)))
      IO.println (toJson (Eggshell.Research.InquiryRouting.groups graph)).compress
  | [graphFile,questions] => Eggshell.Research.InquiryRouting.route (.mk graphFile) (.mk questions)
  | ["vectors",inputs,replies] => Eggshell.Research.InquiryRouting.rankVectors (.mk inputs) (.mk replies)
  | _ => throw (IO.userError "usage: inquiry_routing GRAPH QUESTIONS | groups GRAPH | vectors INPUTS REPLIES")
