module
public import Eggshell.SynapseRecommend

@[expose] public section

namespace Eggshell.Synapses.Decision
open Lean Recommend Persistence.Store

/-- The model sees the recorded relationship and both endpoints, including
their roles. Occurrence keys are local to the pinned database. -/
structure Context where
  work : Std.HashMap (String × Occurrence) String := {}
  answers : Std.HashMap (String × String) String := {}

def Context.insert (ctx : Context) (db : String) (edge : OutcomeEdge) : Context := Id.run do
  let mut work := ctx.work
  if let some raw := text? edge.work then
    for occurrence in Provenance.identities edge do
      work := work.insert (db,occurrence) (raw.take 200).toString
  let answers := match text? edge.outcome with
    | some raw => ctx.answers.insert (db,Persistence.selectionKey edge.relation) raw
    | none => ctx.answers
  return ⟨work,answers⟩

def Context.claim (ctx : Context) (claim : Claim) : String := Id.run do
  let some raw := ctx.answers[(claim.database,claim.answer)]? | return ""
  return ((raw.drop claim.first).take (min 200 (claim.limit-claim.first))).toString

def describe (ctx : Context) (db : String) (offer : Offer) : Json := Id.run do
  let work := fun occurrence => ctx.work[(db,occurrence)]?.getD ""
  let fields := match offer.fact with
    | .consumed edge => [("earlier_operation",work edge.producer),("later_operation",work edge.consumer),
        ("output_used_as_input",(edge.term.take 120).toString)]
    | .supports s => [("claim",ctx.claim s.claim),("observation_made_by",work s.read.occurrence)]
    | .coquoted (.claim claim) _ => [("cited_together_to_support",ctx.claim claim)]
    | .coquoted (.answer _ _) _ => []
    | .used u => [("later_observation",work u.event.occurrence)]
    | .read _ => []
  let file := offer.target.source?.bind Range.file?
  return Json.mkObj ([("relation",toJson offer.kind)] ++
    file.toList.map (fun f => ("observed_file",toJson (f.relative.take 160).toString)) ++
    fields.map fun (k,v) => (k,toJson v))

/-- Priorities can change only on an existing witnessed recommendation. -/
def weight (offer : Offer) (penalty : Nat) : Offer :=
  {offer with priority := offer.priority + penalty}

theorem weight_preserves_witness (offer : Offer) (penalty : Nat) :
    (weight offer penalty).fact = offer.fact ∧ (weight offer penalty).target = offer.target ∧
    (weight offer penalty).identity = offer.identity := ⟨rfl,rfl,rfl⟩

def request (question : String) (descriptions : Array Json) : Json :=
  let decision := Json.mkObj [("type","noul"),("instructions",
    "Would this recorded relationship help answer the current question? Consider what the operation accomplished, which input produced which result, and what evidence the question needs. A shared topic alone is insufficient.")]
  Json.mkObj [("model","eggshell"),("max_len",384),("batch_size",1),
    ("states",toJson (descriptions.map fun d => Json.mkObj [("current_question",toJson question),("historical_relationship",d)])),
    ("questions",Json.mkObj [("relevant",decision)])]

def penalties? (response : Json) (expected : Nat) : Option (Array Nat) := do
  let rows ← (response.getObjVal? "results" >>= Json.getArr?).toOption
  guard (rows.size == expected)
  rows.mapM fun row => do
    let usage ← (row.getObjVal? "usage").toOption
    let dropped ← (usage.getObjValAs? Nat "state_tokens_dropped").toOption
    guard (dropped == 0)
    let number ← (row.getObjVal? "answers" >>= (·.getObjVal? "relevant") >>=
      (·.getObjVal? "noul") >>= Json.getNum?).toOption
    let p := number.toFloat
    guard (p.isFinite && 0 ≤ p && p ≤ 1)
    return ((1-p)*64).toUInt64.toNat

def port? : IO (Option Nat) := do
  let value ← IO.getEnv "EGGSHELL_SYNAPSE_DECISION_PORT"
  return (value.bind String.toNat?).filter fun n => 0 < n && n < 65536

def localScores (port : Nat) (question : String) (descriptions : Array Json) : IO (Option (Array Nat)) := do
  let output ← IO.Process.output {cmd := "/usr/bin/curl",args := #["-q","--silent","--fail",
    "--noproxy","*","--max-time","2","--max-filesize","65536","--header","Content-Type: application/json",
    "--data-binary","@-",s!"http://127.0.0.1:{port}/v1/systemone/batch"]}
    (some (request question descriptions).compress)
  if output.exitCode != 0 then return none
  return (Json.parse output.stdout).toOption.bind (penalties? · descriptions.size)

structure Review where
  status : String
  comparisons : Nat := 0
  penalties : Array Nat := #[]
  elapsedMs : Nat := 0
  deriving ToJson

/-- Only compare a complete small slate. On a miss or an oversized input the
baseline ranks remain intact, including evidence without a synaptic path. -/
def rerank (inputs : Array (String × Result)) (question : String) (context : Unit → Context)
    (score : String → Array Json → IO (Option (Array Nat))) : IO (Array Result × Review) := do
  let original := inputs.map Prod.snd
  let count := original.foldl (fun n r => n+r.admitted.size) 0
  if count == 0 then return (original,⟨"no-edges",0,#[],0⟩)
  if count > 64 || question.isEmpty || question.utf8ByteSize > 1600 then
    return (original,⟨"outside-bounds",0,#[],0⟩)
  let start ← IO.monoMsNow
  let ctx := context ()
  let descriptors := inputs.map fun (db,r) => r.admitted.map (describe ctx db)
  let unique := ((descriptors.flatMap id).toList.eraseDups).toArray
  if unique.size > 8 then return (original,⟨"outside-bounds",unique.size,#[],0⟩)
  let result ← try score question unique catch _ => pure none
  let elapsed := (← IO.monoMsNow)-start
  let some penalties := result | return (original,⟨"unavailable",unique.size,#[],elapsed⟩)
  if penalties.size != unique.size then return (original,⟨"invalid",unique.size,#[],elapsed⟩)
  let updated := original.zipWith (fun r ds =>
    if ds.isEmpty then r else
      {r with offers := r.offers.zipWith (fun o d => weight o (penalties[unique.idxOf d]?.getD 0)) ds}) descriptors
  return (updated,⟨"scored",unique.size,penalties,elapsed⟩)

end Eggshell.Synapses.Decision
