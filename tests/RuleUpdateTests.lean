module
public import Eggshell.DB.RuleUpdate
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace RuleUpdateTests
open Lean Eggshell Eggshell.Storage Eggshell.DB
local instance : Inhabited ObjectRef := ⟨(Object.data ByteArray.empty).reference⟩

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def buildMap (store : ObjectStore) (entries : List (String × ObjectRef)) : IO (Option ObjectRef) := do
  let mut root := none
  for (key, value) in entries do root ← DB.edit store root (bits key.toUTF8) (some value)
  pure root

def collect (source : ObjectStore) (scratch : Database) (before after : Option ObjectRef)
    (budget : Nat) : IO (List RadixDiff.Change) := do
  let mut cursor ← RadixDiff.start scratch.objects.store "fixture" before after
  let mut changes := []
  while !cursor.complete do
    let page ← RadixDiff.advanceIn source scratch.session "fixture" before after cursor budget
    check (page.visits ≤ budget && page.changes.length ≤ page.visits) "diff slice exceeded its budget"
    changes := changes ++ page.changes
    let saved ← scratch.objects.store.put page.cursor.encode
    scratch.checkpoint "diff" saved
    cursor ← IO.ofExcept (RadixDiff.Cursor.decode (← scratch.objects.store.get saved))
  scratch.retireProgress "diff"
  pure changes

def compareMap (source : ObjectStore) (scratch : Database)
    (before after : List (String × ObjectRef)) (budget : Nat) : IO Unit := do
  let left ← buildMap source before
  let right ← buildMap source after
  let changes ← collect source scratch left right budget
  let keys := ((before ++ after).map (·.1)).eraseDups
  let expected := keys.filterMap fun key => RadixDiff.change
    ((before.find? (·.1 == key)).map (·.2)) ((after.find? (·.1 == key)).map (·.2))
  let unmatched := changes.foldl (fun remaining entry => remaining.erase entry) expected
  check (changes.length == expected.length && unmatched.isEmpty)
    "radix diff differs from complete key/value comparison"

def radix (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun source =>
    Database.withOpen (directory / "scratch") fun scratch => do
      let store := source.objects.store
      let refs ← (List.range 20).mapM fun n => store.put (.record s!"value:{n}" [])
      let keys := ["", "a", "ab", "abc", "abd", "b", "日本/ソース", "日本/版", "\u0000", "\u0000x"]
      let entries := keys.zip (refs.take keys.length)
      let changed := entries.filter (fun row => row.1 != "abc" && row.1 != "b")
        |>.map (fun row => if row.1 == "ab" then (row.1, refs[15]!) else row)
      let changed := changed ++ [("abc新", refs[16]!), ("z", refs[17]!)]
      for budget in [1, 3, 16] do
        compareMap store scratch [] entries budget
        compareMap store scratch entries [] budget
        compareMap store scratch entries changed budget
        compareMap store scratch changed entries budget
      compareMap store scratch entries entries.reverse 1
      compareMap store scratch [("a", refs[0]!), ("b", refs[0]!), ("c", refs[1]!)]
        [("d", refs[0]!), ("e", refs[1]!), ("f", refs[1]!)] 1
      let long := String.ofList (List.replicate 256 'q')
      compareMap store scratch [(long ++ "a", refs[0]!)]
        [(long ++ "b", refs[1]!)] 1
      compareMap store scratch [(long ++ "a", refs[0]!)]
        [(long, refs[2]!), (long ++ "a", refs[0]!), (long ++ "ab", refs[3]!)] 3
      -- A small edit in a common tree must skip at least one immutable
      -- subtree. Deny reading every payload: a diff reads index data only.
      let before ← buildMap store entries
      let after ← DB.edit store before (bits "zzz".toUTF8) (some refs[19]!)
      let reads ← IO.mkRef ([] : List ObjectRef)
      let counted : ObjectStore := {store with
        get := fun ref => do
          check (!refs.contains ref) "diff read a payload body"
          reads.modify (ref :: ·)
          store.get ref
        put := fun _ => throw (IO.userError "diff wrote source") }
      let changes ← collect counted scratch before after 1
      check (changes == [⟨none, some refs[19]!⟩]) "single insertion was not isolated"
      let diffReads := (← reads.get).eraseDups
      reads.set []
      let _ ← collect counted scratch none before 1
      check ((← reads.get).any (fun ref => !diffReads.contains ref)) "diff opened every old subtree"
      let denied : ObjectStore := {store with get := fun _ => throw (IO.userError "denied source read")}
      check ((← collect denied scratch before before 1).isEmpty) "equal roots were traversed"
      let cursor ← RadixDiff.start scratch.objects.store "fixture" before after
      let zero ← RadixDiff.advance denied denied "fixture" before after cursor 0
      check (zero.visits == 0 && toJson zero.cursor == toJson cursor) "zero diff budget performed work"
      rejects (RadixDiff.advance denied scratch.objects.store "fixture" before after cursor 1) "denied source read"
      rejects (RadixDiff.advance store scratch.objects.store "another" before after cursor 1) "source/roots changed"
      IO.println "PASS radix diff: 16 full-map comparisons; empty/prefix/Unicode keys, deletion/replacement, shared payload multiplicity, long stems and different construction order, bounded checkpoint pages, unchanged subtree skip, no body reads and explicit missing-source failure"

def finish (snapshot : Snapshot) (scratch : Database) (job : Saturation.Job) : IO Saturation.Job := do
  let mut job := job
  while !job.complete do
    job ← Saturation.advanceIn snapshot.head snapshot.db.objects.store snapshot.get scratch.session job 3
  pure job

def finishUpdate (snapshot : Snapshot) (scratch : Database)
    (update : RuleUpdate.Pending) : IO (Option Saturation.Job) := do
  let mut update := update
  repeat
    match ← RuleUpdate.advanceIn snapshot.head snapshot.db.objects.store snapshot.get scratch.session update 1 with
    | .invalidated => return none
    | .ready job => return some job
    | .pending next =>
      let saved ← RuleUpdate.save scratch.objects.store next
      scratch.checkpoint "update" saved
      update ← RuleUpdate.load scratch.objects.store saved

def oldRules : List (Delta.Rule Nat) := [⟨[0], 1⟩, ⟨[1], 2⟩, ⟨[2, 3], 4⟩,
  ⟨[4], 5⟩, ⟨[5], 4⟩, ⟨[8], 9⟩, ⟨[9], 8⟩]
def additions : List (Delta.Rule Nat) := [⟨[2], 3⟩, ⟨[], 6⟩, ⟨[6, 5], 7⟩]

def rules (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun db =>
    Database.withOpen (directory / "scratch") fun scratch => do
      let facts ← (List.range 12).mapM fun n => db.objects.store.put (.record s!"fact:{n}" [])
      let makeRule := fun rule : Delta.Rule Nat =>
        Delta.Rule.mk (rule.premises.map (facts[·]!)) facts[rule.conclusion]!
      let mut tx := Transaction.begin (← db.snapshot)
      for rule in oldRules do tx ← Saturation.insertRule tx "scope" (makeRule rule)
      let before ← tx.commit
      let old ← Saturation.startWith before.head before.get scratch.objects.store "scope" [facts[0]!]
      let old ← finish before scratch old
      let count := old.state.inspected
      tx := Transaction.begin before
      for rule in additions do tx ← Saturation.insertRule tx "scope" (makeRule rule)
      let after ← tx.commit
      let update ← RuleUpdate.startWith after.head after.get scratch.objects.store old
      -- A zero-budget diff must not authorize any reuse of a changed scope.
      match ← RuleUpdate.advanceIn after.head db.objects.store after.get scratch.session update 0 with
      | .pending _ => pure ()
      | _ => throw (IO.userError "zero-budget update was accepted")
      rejects (Saturation.containsWith after.head after.get scratch.objects.store old facts[1]!) "rules changed"
      let some job ← finishUpdate after scratch update | throw (IO.userError "additive rules invalidated closure")
      check (!job.complete && job.state.directRules) "new rules bypassed evaluation"
      rejects (Saturation.containsWith after.head after.get scratch.objects.store job facts[3]!) "not complete"
      let job ← finish after scratch job
      let expected := Delta.saturateFacts (oldRules ++ additions) [0]
      for n in [:12] do
        check ((← Saturation.containsWith after.head after.get scratch.objects.store job facts[n]!) == expected.contains n)
          s!"incremental rule closure disagrees on fact {n}"
      let fresh ← Saturation.startWith after.head after.get scratch.objects.store "scope" [facts[0]!]
      let fresh ← finish after scratch fresh
      check (job.state.inspected - count < fresh.state.inspected) "incremental rule update did not reduce rule visits"
      -- Unrelated scope changes do not invalidate a completed scope.
      let unrelated ← (← Saturation.insertRule (Transaction.begin after) "other" (makeRule ⟨[], 11⟩)).commit
      let noChange ← RuleUpdate.startWith unrelated.head unrelated.get scratch.objects.store job
      let denied : ObjectStore := {db.objects.store with get := fun _ => throw (IO.userError "unchanged scope read")}
      match ← RuleUpdate.advanceWith unrelated.head denied unrelated.get scratch.objects.store noChange 1 with
      | .ready same => check (same.complete && same.state.inspected == job.state.inspected) "unchanged closure was restarted"
      | _ => throw (IO.userError "unchanged scope not reused")
      -- Retraction must not preserve the old 4 <-> 5 self-supported cycle.
      let support ← Saturation.writeRule db.objects.store (makeRule ⟨[2], 3⟩)
      let removed ← (← Saturation.retractRule (Transaction.begin unrelated) "scope" support).commit
      let removal ← RuleUpdate.startWith removed.head removed.get scratch.objects.store job
      check ((← finishUpdate removed scratch removal).isNone) "retracted evidence retained closure reuse"
      let fresh ← Saturation.startWith removed.head removed.get scratch.objects.store "scope" [facts[0]!]
      let fresh ← finish removed scratch fresh
      check (!(← Saturation.containsWith removed.head removed.get scratch.objects.store fresh facts[5]!))
        "fresh demand retained unsupported cyclic evidence"
      rejects (RuleUpdate.advanceIn removed.head db.objects.store removed.get scratch.session update 1) "target changed"
      rejects (RuleUpdate.advanceIn {removed.head with identity := "foreign"} db.objects.store removed.get
        scratch.session removal 1) "source differs"
      scratch.retireProgress "update"
      IO.println s!"PASS rule updates: old-premise additions, new axioms, dependent old rules, exact fresh closure, {job.state.inspected - count} resumed rule visits; retraction/target/source rejection and unchanged scope reuse"

def finishPages (sourceDirectory : System.FilePath) (scratch : Database)
    (update : RuleUpdate.Pending) : IO Saturation.Job := do
  let mut update := update
  repeat
    match ← RuleUpdate.advancePage sourceDirectory scratch.session update 3 with
    | .invalidated => throw (IO.userError "additive program was invalidated")
    | .ready job =>
      let mut job := job
      while !job.complete do job ← Saturation.advancePage sourceDirectory scratch.session job 7
      return job
    | .pending next => update := next

def killChild (sourceDirectory scratchDirectory marker : System.FilePath) : IO Unit :=
  Database.withOpen scratchDirectory fun scratch => do
    let some saved ← scratch.progress "kill-update" | throw (IO.userError "missing rule update")
    let mut update ← RuleUpdate.load scratch.objects.store saved
    repeat
      match ← RuleUpdate.advancePage sourceDirectory scratch.session update 1 with
      | .ready _ => throw (IO.userError "update finished before partial additions were checkpointed")
      | .invalidated => throw (IO.userError "additive update rejected")
      | .pending next =>
        update := next
        scratch.checkpoint "kill-update" (← RuleUpdate.save scratch.objects.store update)
        if update.added.isSome then
          let staging := marker.withExtension "pending"
          IO.FS.writeFile staging (toJson update).compress
          IO.FS.rename staging marker
          repeat IO.sleep 1000

def killed (directory : System.FilePath) : IO Unit := do
  let sourceDirectory := directory / "source"
  let scratchDirectory := directory / "scratch"
  let facts ← Database.withOpen sourceDirectory fun source =>
    Database.withOpen scratchDirectory fun scratch => do
      let facts ← (List.range 12).mapM fun n => source.objects.store.put (.record s!"kill-fact:{n}" [])
      let makeRule := fun rule : Delta.Rule Nat =>
        Delta.Rule.mk (rule.premises.map (facts[·]!)) facts[rule.conclusion]!
      let mut tx := Transaction.begin (← source.snapshot)
      for rule in oldRules do tx ← Saturation.insertRule tx "scope" (makeRule rule)
      let previous ← tx.commit
      let job ← Saturation.startWith previous.head previous.get scratch.objects.store "scope" [facts[0]!]
      let job ← finish previous scratch job
      tx := Transaction.begin previous
      for rule in additions do tx ← Saturation.insertRule tx "scope" (makeRule rule)
      let current ← tx.commit
      let update ← RuleUpdate.startWith current.head current.get scratch.objects.store job
      scratch.checkpoint "kill-update" (← RuleUpdate.save scratch.objects.store update)
      -- The update and following closure can run while a source writer is
      -- active, without source inserts, pins, leases or head changes.
      let before ← Segment.readManifest source.directory
      try
        let result ← finishPages sourceDirectory scratch update
        check result.complete "held source writer blocked completion"
      finally source.session.check
      let after ← Segment.readManifest source.directory
      check (before == after && (← source.head) == current.head) "rule update mutated its source"
      pure facts
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-update", sourceDirectory.toString, scratchDirectory.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned child did not reach a durable partial rule diff"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not kill owned rule update worker"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected ← IO.ofExcept (Json.parse (← IO.FS.readFile marker))
  Database.withOpen scratchDirectory fun scratch => do
    let some saved ← scratch.progress "kill-update" | throw (IO.userError "lost durable rule update")
    let update ← RuleUpdate.load scratch.objects.store saved
    check (toJson update == expected && update.added.isSome && !update.cursor.complete)
      "restart changed the partial diff or lost collected rules"
    ReadView.withOpen sourceDirectory fun view =>
      rejects (Saturation.containsWith view.head view.get scratch.objects.store update.previous facts[2]!) "rules changed"
    let result ← finishPages sourceDirectory scratch update
    ReadView.withOpen sourceDirectory fun view => do
      let expected := Delta.saturateFacts (oldRules ++ additions) [0]
      for n in [:12] do
        check ((← Saturation.containsWith view.head view.get scratch.objects.store result facts[n]!) == expected.contains n)
          "restarted rule update differs from full recomputation"
    scratch.retireProgress "kill-update"
  IO.println "PASS rule update recovery: held source writer with unchanged objects/pins/leases/head; actual SIGKILL after partial additions, exact checkpoint restart, partial-result rejection and fresh-equivalent completion"

def run : IO Unit := do
  TestResources.requireFixture 32768 160
  let root := (← IO.FS.realPath "/tmp") / s!"eggshell-rule-updates-{← IO.Process.getPID}"
  try
    radix (root / "radix")
    rules (root / "rules")
    killed (root / "killed")
  finally
    if ← root.pathExists then IO.FS.removeDirAll root
end RuleUpdateTests

def main (args : List String) : IO Unit := do
  match args with
  | [] => RuleUpdateTests.run
  | ["kill-update", source, scratch, marker] => RuleUpdateTests.killChild source scratch marker
  | _ => throw (IO.userError "unexpected rule update test arguments")
