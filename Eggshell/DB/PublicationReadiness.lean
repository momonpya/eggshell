module

public import Eggshell.DB.Warm
public import Eggshell.Retrieval.Vector.KeyedSearchProvider
public import Eggshell.Util.ObservationAge
public import Eggshell.Codex.Receipt

@[expose] public section

namespace Eggshell.Plugin.PublicationReadiness
open Lean DB

def waitLimit (now nominationDeadline : Nat) : Nat :=
  min (now+7000) (nominationDeadline-3000)

theorem wait_limit_is_bounded (now nominationDeadline : Nat) :
    waitLimit now nominationDeadline ≤ now+7000 :=
  Nat.min_le_left _ _

theorem wait_limit_reserves_nomination (now nominationDeadline : Nat) :
    waitLimit now nominationDeadline ≤ nominationDeadline-3000 :=
  Nat.min_le_right _ _

structure Pending where
  source : PageMap.Snapshot
  target : IndexTarget

def Pending.ready (pending : Pending) : IO Bool := do
  unless !(← Warm.required pending.target pending.source) do return false
  return !(← Synapses.Build.required pending.source .database)

/-- A recently advanced source with a checked prepared ancestor can be a
publication transition. Older or unprepared imported sources keep the ordinary
fallback. This only examines metadata belonging to the captured source. -/
def transition? (command : List String) (source : PageMap.Snapshot) : IO (Option Pending) := do
  try
    let target : IndexTarget := ⟨Sidecar.Owner.ofSnapshot source,command,.database⟩
    let path ← Warm.checkpointPath target source
    unless ← path.pathExists do return none
    let previous ← (readBoundedJson path 65536 : IO Warm.Checkpoint)
    unless previous.candidates > 0 && previous.source.revision < source.head.revision &&
        source.head.revision-previous.source.revision ≤ PreparedRoot.capacity do return none
    let some metadata ← FileSystem.regularMetadata? (source.directory / "head") | return none
    let epoch := metadata.modified.sec*1000 + (metadata.modified.nsec.toNat/1000000 : Nat)
    unless (ObservationAge.assess (← ObservationAge.now) (some epoch.toNat) 15000).status == .recent do
      return none
    unless (← SourceDelta.read? source previous.source).isSome do return none
    let pending : Pending := ⟨source,target⟩
    if ← pending.ready then return none
    let options ← Warm.options source command .database
    if (← KeyedSearchProvider.priorView source options true).isSome then return none
    return some pending
  catch _ => pure none

partial def remaining (pending : List Pending) (limit : Nat) : IO (List Pending) := do
  let now ← IO.monoMsNow
  if pending.isEmpty || now ≥ limit then return pending
  IO.sleep (UInt32.ofNat (min 100 (limit-now)))
  if (← IO.monoMsNow) ≥ limit then return pending
  let pending ← pending.filterM fun item => try pure (!(← item.ready)) catch _ => pure true
  remaining pending limit

/-- Wait on published component metadata for the same immutable source cut.
The publisher owns preparation; the reader never starts or claims an index job. -/
def await (command : List String) (nominationDeadline : Nat) (receipt : Option String)
    (sources : List PageMap.Snapshot) : IO Unit := do
  let _ :: "search-provider" :: _ := command | return
  if Warm.lexicalOnly command then return
  let started ← IO.monoMsNow
  let limit := waitLimit started nominationDeadline
  if started ≥ limit then return
  let pending ← sources.filterMapM (transition? command)
  if pending.isEmpty then return
  let missing ← remaining pending limit
  Receipt.observe receipt "publication-readiness" (Json.mkObj [
    ("sources",toJson (pending.map (·.source.head))),
    ("remaining",toJson (missing.map (·.source.head))),
    ("elapsedMs",toJson ((← IO.monoMsNow)-started)),("limitMs",toJson limit)])

end Eggshell.Plugin.PublicationReadiness
