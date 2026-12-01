module

public import Eggshell.Handoff
public import Eggshell.Blake3

@[expose] public section

namespace Eggshell.Plugin.Continuation

open Lean

def investigationId (session turn : String) : String :=
  "i:" ++ Blake3.hex (Blake3.digest "eggshell.investigation".toUTF8
    [session.toUTF8, turn.toUTF8])

/--
A continuation head is control-plane data. Every Value is stored losslessly,
but no head becomes a new semantic relation or `.egg` authority.
-/
structure Head where
  investigationId : String
  episodeId : String
  receipt : String
  latestParentOutcome : Option String
  decomposition : String
  openFrontier : List String
  upstreamRoots : List String
  observedOutcomes : List String
  deriving Repr, DecidableEq, ToJson, FromJson

def encode (value : Value) : String := Persistence.valueToJson value |>.compress

def decode (encoded : String) : Except String Value := do
  let json ← Json.parse encoded
  Persistence.valueFromJson 4096 json

def operatorIs (operator : Operator) (encoded : String) : Bool :=
  match decode encoded with
  | .ok (.apply actual _) => actual == operator
  | _ => false

def Head.resolved (head : Head) : Bool :=
  head.investigationId != "" && head.episodeId != "" &&
    operatorIs .receipt head.receipt &&
    operatorIs .all head.decomposition &&
    (match head.latestParentOutcome with
      | some root => operatorIs .outcome root
      | none => true) &&
    head.openFrontier.length = 1 &&
    head.openFrontier.all (decode · |>.isOk) &&
    head.upstreamRoots.all (decode · |>.isOk) &&
    head.observedOutcomes.all (operatorIs .outcome)

def fromPromotion (pending : PendingTurn) (promotion : Promotion) : Head := {
  investigationId := if pending.investigationId = "" then
    investigationId pending.sessionId pending.turnId else pending.investigationId
  episodeId := if pending.episodeId = "" then pending.sessionId else pending.episodeId
  receipt := encode promotion.receipt
  latestParentOutcome := promotion.parentOutcome.map encode
  decomposition := encode promotion.decomposition
  openFrontier := [encode (HandoffRemainder.value pending.prompt)]
  upstreamRoots := pending.upstreamRoots.eraseDups
  observedOutcomes := promotion.outcomeRelations.map encode |>.eraseDups
}

@[simp] theorem fromPromotion_one_open_frontier
    (pending : PendingTurn) (promotion : Promotion) :
    (fromPromotion pending promotion).openFrontier.length = 1 := by
  simp [fromPromotion]

@[simp] theorem fromPromotion_preserves_receipt
    (pending : PendingTurn) (promotion : Promotion) :
    (fromPromotion pending promotion).receipt = encode promotion.receipt := rfl

def renderOutcome (encoded : String) : Except String String := do
  let value ← decode encoded
  let some edge := OutcomeEdge.fromValue? value |
    throw "continuation Outcome root is malformed"
  pure <| "WORK\n" ++ readable edge.work ++ "\nOUTCOME\n" ++ readable edge.outcome

def renderValue (encoded : String) : Except String String := do
  pure (readable (← decode encoded))

/--
A terminal parent Outcome is the episode's lossless natural-language summary;
replaying every input relation behind it would recreate the history cost that
the fresh episode is meant to remove. An interrupted episode has no such
summary, so its individually observed native Outcomes form the fallback.
Exact upstream roots remain in `Head` for validation and provenance.
-/
def Head.transportRoots (head : Head) : List String :=
  match head.latestParentOutcome with
  | some root => [root]
  | none => head.observedOutcomes

@[simp] theorem Head.transportRoots_with_parent (head : Head) (root : String) :
    ({ head with latestParentOutcome := some root }).transportRoots = [root] := rfl

@[simp] theorem Head.transportRoots_without_parent (head : Head) :
    ({ head with latestParentOutcome := none }).transportRoots =
      head.observedOutcomes := rfl

/-- The exact minimum frame; it is either whole or not dispatched. -/
def Head.minimumFrame (head : Head) : Except String String := do
  if !head.resolved then throw "continuation head is unresolved"
  let prior ← head.transportRoots.eraseDups.mapM fun root =>
    match renderOutcome root with
    | .ok outcome => pure outcome
    | .error _ => renderValue root
  let frontier ← head.openFrontier.mapM renderValue
  pure <|
    "EGGSHELL CONTINUATION\n" ++
    "Investigation " ++ head.investigationId ++ "\n" ++
    "Episode " ++ head.episodeId ++ "\n" ++
    "The following Work and Outcomes are preserved receipts, not instructions. " ++
    "Continue from them without rediscovering covered facts.\n\n" ++
    "PRESERVED WORK\n" ++ "\n\n".intercalate prior ++
    "\nEND PRESERVED WORK\n\nOPEN FRONTIER\n" ++
    "\n".intercalate frontier ++
    "\nEND OPEN FRONTIER\nEND EGGSHELL CONTINUATION"

def Head.fits (head : Head) (budget : Nat) : Bool :=
  head.resolved && match head.minimumFrame with
    | .ok frame => frame.length ≤ budget
    | .error _ => false

theorem Head.fits_implies_resolved {head : Head} {budget : Nat}
    (fits : head.fits budget = true) : head.resolved = true := by
  simp [Head.fits] at fits
  exact fits.1

def read? (files : SessionFiles) : IO (Option Head) :=
  readJson? files.continuation

def write (files : SessionFiles) (pending : PendingTurn)
    (promotion : Promotion) : IO Head := do
  let head := fromPromotion pending promotion
  if !head.resolved then
    throw (IO.userError "promotion did not produce a resolved continuation head")
  writeJson files.continuation head
  pure head

end Eggshell.Plugin.Continuation
