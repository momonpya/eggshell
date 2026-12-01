module
public import Eggshell.DB.Saturation
public import Eggshell.DB.ReadView
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace PagedSaturationTests
open Lean Eggshell Eggshell.Storage Eggshell.DB
open Saturation

-- Only fixed, checked fixture indices use `getElem!` below; production
-- ObjectRef intentionally has no default instance.
local instance : Inhabited ObjectRef := ⟨(Object.data ByteArray.empty).reference⟩

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def rules : List (Delta.Rule Nat) := [⟨[], 0⟩, ⟨[1], 2⟩, ⟨[2, 3], 4⟩,
  ⟨[4], 5⟩, ⟨[5], 4⟩, ⟨[10], 11⟩, ⟨[11], 10⟩]

def prepare (db : Database) (longPremise : Bool := false) : IO (List ObjectRef) := do
  let facts ← (List.range 12).mapM fun n => db.objects.store.put (.record s!"fact:{n}" [])
  let fact := fun n => facts[n]?.getD (facts[0]!)
  let mut tx := Transaction.begin (← db.snapshot)
  for rule in rules do
    tx ← insertRule tx "a" ⟨rule.premises.map fact, fact rule.conclusion⟩
  tx ← insertRule tx "b" ⟨[fact 1], fact 9⟩
  if longPremise then
    tx ← insertRule tx "long" ⟨List.replicate 64 (fact 1) ++ [fact 3], fact 6⟩
  let _ ← tx.commit
  pure facts

def finish (head : Head) (source : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scratch : Database) (job : Job) (budgets : List Nat := [1, 7, 32]) : IO Job := do
  let mut job := job
  let mut page := 0
  while !job.complete do
    let budget := budgets[page % budgets.length]?.getD 1
    let denied : ObjectStore := {source with
      get := fun _ => throw (IO.userError "zero-step slice read source")
      put := fun _ => throw (IO.userError "source write") }
    let zero ← advanceSteps denied denied
      (fun _ => throw (IO.userError "zero-step slice read index")) job.scope job.rules 0 job.state
    check (zero.steps == 0 && toJson zero.state == toJson job.state) "zero-step slice changed state"
    job ← advanceIn head source getKey scratch.session job budget
    -- Persist each page and restore through the production codec. This also
    -- checks that foreign source references are not required in scratch.
    let saved ← saveJob scratch.objects.store job
    check ((toJson {job with scope := ""}).compress.utf8ByteSize < 8192)
      "saturation checkpoint retained an unbounded worklist"
    scratch.checkpoint "current-test-job" saved
    job ← loadJob scratch.objects.store saved
    page := page + 1
  scratch.retireProgress "current-test-job"
  pure job

def readOnly (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun db => do
    let facts ← prepare db true
    let snapshot ← db.snapshot
    let before ← Segment.readManifest db.directory
    Database.withOpen (directory / "scratch") fun scratch => do
      try
        ReadView.withOpen db.directory fun view => do
          let denied : ObjectStore := {view.store with
            put := fun _ => throw (IO.userError "saturation attempted a source write") }
          for seeds in [[], [1], [1, 3], [10], [1, 3, 10]] do
            let job ← startWith view.head view.get scratch.objects.store "a" (seeds.map (facts[·]!))
            rejects (containsWith view.head view.get scratch.objects.store job facts[0]!) "not complete"
            let job ← finish view.head denied view.get scratch job
            let expected := Delta.saturateFacts rules seeds
            for n in [:12] do
              check ((← containsWith view.head view.get scratch.objects.store job facts[n]!) == expected.contains n)
                s!"paged read-only closure differs for seed {seeds}, fact {n}"
            if seeds == [1] then
              let before := job.state.inspected
              let job ← addSeedsWith scratch.objects.store job [facts[3]!, facts[3]!]
              let job ← finish view.head denied view.get scratch job
              check (job.state.inspected - before == 3) "resumed delta rechecked unrelated rules"
              check (← containsWith view.head view.get scratch.objects.store job facts[5]!) "delta missed a conclusion"
          let long ← startWith view.head view.get scratch.objects.store "long" [facts[1]!]
          let long ← finish view.head denied view.get scratch long [1]
          check (!(← containsWith view.head view.get scratch.objects.store long facts[6]!))
            "a pending long premise scan became a completed conclusion"
      finally db.session.check
    let after ← Segment.readManifest db.directory
    check (before == after && (← db.head) == snapshot.head) "read-only saturation modified its source"
    IO.println "PASS paged saturation: five full-closure comparisons, varying/zero budgets, separate scratch under held source writer, unchanged source objects/pins/leases/head, 65-premise late failure and seed-only delta"

def scopeChanges (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun db =>
    Database.withOpen (directory / "scratch") fun scratch => do
      let facts ← prepare db
      let original ← db.snapshot
      let job ← startWith original.head original.get scratch.objects.store "a" [facts[1]!]
      let job ← advanceIn original.head db.objects.store original.get scratch.session job 4
      let unrelated ← (← insertRule (Transaction.begin original) "b" ⟨[facts[2]!], facts[8]!⟩).commit
      let unchanged ← finish unrelated.head db.objects.store unrelated.get scratch job
      check (← containsWith unrelated.head unrelated.get scratch.objects.store unchanged facts[2]!)
        "unrelated scope invalidated the old job"
      let changed ← (← insertRule (Transaction.begin unrelated) "a" ⟨[facts[2]!], facts[3]!⟩).commit
      rejects (advanceIn changed.head db.objects.store changed.get scratch.session job 1) "rules changed"
      rejects (containsWith changed.head changed.get scratch.objects.store unchanged facts[2]!) "rules changed"
      let newJob ← startWith changed.head changed.get scratch.objects.store "a" [facts[1]!]
      let newJob ← finish changed.head db.objects.store changed.get scratch newJob
      check (← containsWith changed.head changed.get scratch.objects.store newJob facts[5]!)
        "fresh query missed a newly enabled existing-premise rule"
      let ref ← writeRule db.objects.store ⟨[facts[2]!], facts[3]!⟩
      let removed ← (← retractRule (Transaction.begin changed) "a" ref).commit
      rejects (containsWith removed.head removed.get scratch.objects.store newJob facts[5]!) "rules changed"
      let clean ← startWith removed.head removed.get scratch.objects.store "a" [facts[1]!]
      let clean ← finish removed.head db.objects.store removed.get scratch clean
      check (!(← containsWith removed.head removed.get scratch.objects.store clean facts[5]!))
        "rule removal left self-supported cyclic evidence"
      rejects (advanceIn {removed.head with identity := "foreign"} db.objects.store removed.get scratch.session clean 1)
        "source differs"
      let scope := "team/" ++ String.ofList (List.replicate 9000 'x')
      let large ← (← insertRule (Transaction.begin removed) scope ⟨[facts[1]!], facts[2]!⟩).commit
      let job ← startWith large.head large.get scratch.objects.store scope [facts[1]!]
      let saved ← saveJob scratch.objects.store job
      let restored ← loadJob scratch.objects.store saved
      check (restored.scope == scope) "scope was truncated to fit a checkpoint metadata record"
      let done ← finish large.head db.objects.store large.get scratch restored [32]
      check (← containsWith large.head large.get scratch.objects.store done facts[2]!)
        "chunked scope could not resume"
      IO.println "PASS paged saturation: unrelated-scope reuse, new rule with old premises, retraction invalidates completed and pending jobs, unsupported cycles and foreign-source rejection"

def killChild (sourceDirectory scratchDirectory marker : System.FilePath) : IO Unit :=
  Database.withOpen scratchDirectory fun scratch => do
      let some saved ← scratch.progress "killed-job" | throw (IO.userError "missing kill job")
      let mut job ← loadJob scratch.objects.store saved
      let mut inPremises := 0
      repeat
        job ← advancePage sourceDirectory scratch.session job 1
        if job.state.phase == .premises then inPremises := inPremises + 1
        let saved ← saveJob scratch.objects.store job
        scratch.checkpoint "killed-job" saved
        if inPremises == 12 then
          IO.FS.writeFile marker (toJson job).compress
          repeat IO.sleep 1000
        if job.complete then throw (IO.userError "kill fixture finished before its checkpoint")

def killed (directory : System.FilePath) : IO Unit := do
  let sourceDirectory := directory / "source"
  let scratchDirectory := directory / "scratch"
  let facts ← Database.withOpen sourceDirectory fun source => do
    let facts ← prepare source true
    Database.withOpen scratchDirectory fun scratch => do
      let snapshot ← source.snapshot
      let job ← startWith snapshot.head snapshot.get scratch.objects.store "long" [facts[1]!, facts[3]!]
      scratch.checkpoint "killed-job" (← saveJob scratch.objects.store job)
    pure facts
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-job", sourceDirectory.toString, scratchDirectory.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned child did not reach its durable premise cursor"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not kill owned saturation worker"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected ← IO.ofExcept (Json.parse (← IO.FS.readFile marker))
  Database.withOpen scratchDirectory fun scratch => do
      let some saved ← scratch.progress "killed-job" | throw (IO.userError "lost durable saturation checkpoint")
      let mut job ← loadJob scratch.objects.store saved
      check (toJson job == expected && job.state.phase == .premises) "restart changed the premise continuation"
      ReadView.withOpen sourceDirectory fun source =>
        rejects (containsWith source.head source.get scratch.objects.store job facts[6]!) "not complete"
      while !job.complete do job ← advancePage sourceDirectory scratch.session job 7
      ReadView.withOpen sourceDirectory fun source => do
        check (← containsWith source.head source.get scratch.objects.store job facts[6]!) "resumed long rule was lost"
      scratch.retireProgress "killed-job"
  IO.println "PASS paged saturation: actual SIGKILL during a long premise scan, exact durable scratch restart, partial result isolation and final conclusion"

def run : IO Unit := do
  TestResources.requireFixture 32768 160
  let root := (← IO.FS.realPath "/tmp") / s!"eggshell-paged-saturation-{← IO.Process.getPID}"
  try
    readOnly (root / "readonly")
    scopeChanges (root / "scopes")
    killed (root / "killed")
  finally
    if ← root.pathExists then IO.FS.removeDirAll root
end PagedSaturationTests

def main (args : List String) : IO Unit := do
  match args with
  | [] => PagedSaturationTests.run
  | ["kill-job", source, scratch, marker] => PagedSaturationTests.killChild source scratch marker
  | _ => throw (IO.userError "unexpected paged saturation test arguments")
