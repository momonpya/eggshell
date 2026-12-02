import Eggshell.SynapseJournal

open Lean System Eggshell Eggshell.Synapses

private def readJson (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def replayRecord (replay : Journal.Replay) : Json :=
  Json.mkObj [
    ("consumed", toJson replay.consumed), ("usage", toJson replay.usage),
    ("consumers", toJson replay.consumers), ("origins", toJson replay.origins),
    ("pending", toJson replay.pending), ("unknown", toJson replay.unknown),
    ("ambiguousNativeUses", toJson replay.ambiguousNativeUses)]

/-- Replay one accepted answering turn without warming or writing any index.
Compare the digests with the same captured inputs and pinned storage heads. -/
def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "journal_replay_audit TRIAL")
  let root ← IO.FS.realPath (.mk path)
  unless (← Paths.dataRoot) == root / "private" do
    throw (IO.userError "expected the trial's private root")
  let receipt ← readJson (root / "answer-run/usage.json")
  unless receipt.getObjValD "protocolPassed" == toJson true do
    throw (IO.userError "expected an accepted answering turn")
  let scope ← IO.ofExcept (receipt.getObjVal? "scope")
  let session ← IO.ofExcept (scope.getObjValAs? String "threadId")
  let turn ← IO.ofExcept (scope.getObjValAs? String "turnId")
  let source ← DB.PageMap.pin (root / "work.egg")
  let some journal ← Journal.open? source | throw (IO.userError "missing captured journal")
  let some index ← Index.open? source .database .shared | throw (IO.userError "missing warmed shared index")
  let entries ← Journal.turnEntries journal ⟨session, turn⟩
  let finishes := entries.filter fun entry => match entry.payload with
    | .finish .. => true
    | _ => false
  unless !finishes.isEmpty do throw (IO.userError "turn has no saved tool outputs")
  let started ← IO.monoMsNow
  let replay ← Journal.replay source entries (started+180000)
  let elapsed := (← IO.monoMsNow)-started
  unless (← DB.PageMap.pin source.directory).head == source.head &&
      (← DB.PageMap.pin journal.directory).head == journal.head &&
      (← DB.PageMap.pin index.index.directory).head == index.index.head do
    throw (IO.userError "replay inputs changed during the measurement")
  let report := Json.mkObj [
    ("source", toJson source.head), ("journal", toJson journal.head), ("index", toJson index.index.head),
    ("eventDigest", toJson (Index.contentKey entries)), ("events", toJson entries.size),
    ("finishes", toJson finishes.size), ("elapsedMs", toJson elapsed),
    ("resultDigest", toJson (Index.contentKey (replayRecord replay))),
    ("consumed", toJson replay.consumed.size), ("usage", toJson replay.usage.size),
    ("origins", toJson replay.origins.size), ("pending", toJson replay.pending),
    ("unknown", toJson replay.unknown), ("ambiguousNativeUses", toJson replay.ambiguousNativeUses)]
  IO.println report.compress
