import Eggshell.SynapseProvenance

open Lean Eggshell Eggshell.Synapses DB Persistence.Store

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def backwards : String := String.ofList (List.replicate 64 'a')

def makeOccurrence (work output : Value) (occurrence : Occurrence) : Value :=
  .applyList .occurrence [(.semantic,output),(.semantic,work),(.exact,.text occurrence.session),
    (.exact,.text occurrence.turn),(.exact,.text occurrence.useId)]

def fixture (directory : System.FilePath) (length : Nat)
    (mode := "normal") : IO (PageMap.Snapshot × Nat) := do
  let source ← PageMap.create directory (Persistence.valueToJson (.text "frame-origin-probe")).compress
  let work : Value := .text "read native telemetry"
  let body : Value := .atom ⟨Array.replicate length (254 : UInt8)⟩
  let identity : Occurrence := ⟨"native-session","native-turn","native-call"⟩
  let observed := if mode == "wrong-endpoint" then .text "another outcome" else body
  let edge := OutcomeEdge.make work body [makeOccurrence work observed identity] (by simp) (by simp [maxOutcomeObservations])
  let (owner, _, _) ← PageMap.withWriter source fun writer => do
    let intern : Intern := ⟨writer, ← IO.mkRef {}⟩
    let owner ← intern.root edge.relation
    let storedOwner := if mode == "wrong-owner" then owner + 1 else owner
    let origin : Provenance.Origin := ⟨storedOwner,identity,backwards,10,20,some 123⟩
    if mode == "normal" then
      let some checked := Provenance.Binding.check? edge origin |
        throw (IO.userError "native fixture lost its original identity")
      discard <| Provenance.stage intern #[checked]
    else
      -- Fault injection into a private fixture exercises the receiving checks.
      discard <| Provenance.appendRows writer #[origin]
    writeChange writer ⟨[owner], [], false⟩
    return owner
  return (← PageMap.pin directory, owner)

def compare (root : System.FilePath) (length : Nat) : IO Unit := do
  let (prepared, owner) ← fixture (root / s!"body-{length}.egg") length
  let old ← PageMap.pin prepared.directory
  let oldReader ← NodeReader.new old
  let edge ← oldReader.outcome (← oldReader.locateOutcome owner)
  let original ← ((Provenance.identities edge).toList.take 4).filterMapM (Provenance.lookup? old edge)
  let new ← PageMap.pin prepared.directory
  let header ← readOutcomeHeader prepared owner
  let shallow ← Provenance.originalOrigins new owner header.work 4
  require (original == shallow && shallow.length == 1 && (shallow.head?).any (·.receivedUnixMs == some 123))
    "frame lookup changed the original clock or occurrence"
  require (old.head == new.head) "native reads changed the pinned DB"
  let oldBytes ← old.readBytes.get
  let newBytes ← new.readBytes.get
  require (newBytes < 128 * 1024 && oldBytes >= length) "a lookup exceeded the declared read shape"
  IO.println (Json.mkObj [("bodyBytes",toJson length),("snapshot",toJson old.head.root),
    ("before",toJson oldBytes),("after",toJson newBytes),
    ("readCallsBefore",toJson (← old.reads.get)),("readCallsAfter",toJson (← new.reads.get)),
    ("equal",toJson (original == shallow))]).compress

def reject (action : IO α) : IO Bool := do
  try discard <| action; pure false catch _ => pure true

def negative (root : System.FilePath) : IO Unit := do
  let (foreign, id) ← fixture (root / "foreign.egg") 128 "wrong-owner"
  let header ← readOutcomeHeader foreign id
  require (← reject (Provenance.originalOrigins foreign id header.work 4))
    "foreign provenance supplied a clock"
  let (malformed, id) ← fixture (root / "malformed.egg") 128 "wrong-endpoint"
  let header ← readOutcomeHeader malformed id
  require (← (Provenance.originalOrigins malformed id header.work 4).map List.isEmpty)
    "non-native endpoints supplied a clock"
  require (← (Provenance.originalOrigins malformed id (header.work + 1) 4).map List.isEmpty)
    "a foreign Work was substituted"
  let (current, id) ← fixture (root / "retired.egg") 128
  let work := (← readOutcomeHeader current id).work
  let _ ← PageMap.withWriter current fun writer => do
    removeRoot writer id
    writeChange writer ⟨[], [id], false⟩
  let newer ← PageMap.pin current.directory
  require (← reject (Provenance.originalOrigins newer id work 4))
    "a retired original supplied a clock"
  require (← (Provenance.originalOrigins current id work 4).map (·.length == 1))
    "the earlier immutable head lost its observation"
  IO.println (Json.mkObj [("foreignOwnerRejected",toJson true),("wrongReferencesRejected",toJson true),
    ("newHeadRetired",toJson true),("earlierHeadRetained",toJson true)]).compress

def main : IO Unit := IO.FS.withTempDir fun root => do
  compare root 4096
  compare root (4 * 1024 * 1024)
  negative root
