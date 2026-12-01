module
public import Eggshell.DB.NativeChildren
public import Eggshell.DB.NativeWrite
public import Eggshell.DB.ReadView
public import Eggshell.DB.StructuralLookup
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace NativeChildrenTests
open Lean Eggshell Eggshell.Storage Eggshell.DB

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def atom (store : ObjectStore) (text : String) : IO ObjectRef := do
  store.put (GraphCodec.ValueFrame.atom (← store.putBytes text.toUTF8)).encode

def relation (store : ObjectStore) (parent : ObjectRef) (children : List ObjectRef) : IO ObjectRef :=
  NativeWrite.writeRelation store .all ((.semantic, parent) :: children.map (.semantic, ·))

def allWitnesses (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (child : ObjectRef) : IO (List NativeChildren.Witness) := do
  let mut lookup ← NativeChildren.lookupWith getKey child
  let mut result := []
  while !lookup.cursor.todo.isEmpty do
    let (found, next) ← NativeChildren.page store lookup 2
    result := result ++ found
    lookup := next
  pure result

def checkpointAndReplay (directory : System.FilePath) : IO Unit := do
  let (owner, children, head) ← Database.withOpen directory fun db => do
    let store := db.objects.store
    let parent ← atom store "parent"
    let children ← (List.range 65).mapM fun n => atom store s!"child {n}"
    let some first := children.head? | throw (IO.userError "missing first child")
    let owner ← relation store parent children
    let head ← db.head
    rejects (NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner fun job => do
      if job.count == 32 then throw (IO.userError "interrupted after durable child page")) "interrupted"
    check ((← db.head) == head && !(← RootCatalog.member (← db.snapshot) owner))
      "partial child index or parent was published"
    let lookup ← NativeChildren.lookupWith (← db.snapshot).get first
    check lookup.cursor.todo.isEmpty "partial reverse posting was visible"
    let some checkpoint ← db.progress (NativeChildren.progressKey head.identity owner) |
      throw (IO.userError "child progress was not durable")
    let frame ← NativeChildren.inspectProgress store checkpoint
    check (frame.count == 32 && !frame.ready) "wrong durable continuation"
    pure (owner, children, head)
  Database.withOpen directory fun db => do
    let resumed ← IO.mkRef ([] : List Nat)
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner
      (fun job => resumed.modify (· ++ [job.count]))
    check ((← resumed.get).head? == some 32) "restart began from the first cell"
    let tx ← RootCatalog.insert tx owner
    rejects (tx.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "commit interrupted")) "commit interrupted"
    check ((← db.head) == head) "failed publication changed the snapshot"
    let saved ← tx.commit
    NativeChildren.retire db owner
    check ((← db.progress (NativeChildren.progressKey head.identity owner)).isNone)
      "published child index leaked its restart root"
    let visited ← IO.mkRef false
    let replay ← NativeChildren.prepare (Transaction.begin saved) owner (fun _ => visited.set true)
    check (!(← visited.get) && (← replay.savedRoot) == saved.head.root) "replay rescanned all children"
    ReadView.withOpen directory fun view => do
      let metadata : ObjectStore := {view.store with get := fun ref => do
        let object ← view.store.get ref
        match object with
        | .record .. => pure object
        | _ => throw (IO.userError "child lookup opened body bytes") }
      for child in children do
        let result ← allWitnesses metadata view.get child
        check (result.length == 1 && result.all (·.owner == owner)) "resumed index omitted/duplicated a child"
    let header ← NativeChildren.loadHeader db.objects.store owner
    let initial : NativeChildren.Job := {tx := Transaction.begin saved, header, next := header.children}
    let zero ← IO.ofExcept (← NativeChildren.advanceDurable initial 0)
    check (zero.count == 0 && (← zero.tx.savedRoot) == (← initial.tx.savedRoot)) "zero budget advanced"
  IO.println "PASS child index: durable page restart, atomic publication, source-body-free read-only lookup, idempotent replay, zero budget"

def rebaseAndSupports (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let parent ← atom store "one parent"
    let another ← atom store "another parent"
    let children ← (List.range 33).mapM fun n => atom store s!"work {n}"
    let some first := children.head? | throw (IO.userError "missing first child")
    let owner ← relation store parent children
    let stale ← db.snapshot
    rejects (NativeChildren.prepare (Transaction.begin stale) owner fun job => do
      if job.count == 32 then throw (IO.userError "pause")) "pause"
    let concurrent ← (Transaction.begin stale).setCount "unrelated" 17
    let _ ← concurrent.commit
    let starts ← IO.mkRef ([] : List Nat)
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner
      (fun job => starts.modify (· ++ [job.count]))
    check ((← starts.get).head? == some 0) "stale private root was adopted"
    let tx ← RootCatalog.insert tx owner
    let _ ← tx.commit
    NativeChildren.retire db owner
    check ((← (← db.snapshot).count "unrelated") == 17) "rebase lost concurrent data"
    let second ← relation store another [first, first]
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) second
    let tx ← RootCatalog.insert tx second
    let saved ← tx.commit
    NativeChildren.retire db second
    let found ← allWitnesses store saved.get first
    check (found.length == 2 && found.any (·.owner == owner) && found.any (·.owner == second))
      "duplicate children lost independent supporting roots"
    let absent ← atom store "not previously a child"
    let before ← NativeChildren.lookupWith saved.get absent
    check before.cursor.todo.isEmpty "missing child invented a posting"
    let third ← relation store another [absent]
    let tx ← NativeChildren.prepare (Transaction.begin saved) third
    let tx ← RootCatalog.insert tx third
    let after ← tx.commit
    NativeChildren.retire db third
    let some negative := before.reads.head? | throw (IO.userError "missing negative dependency")
    check ((← after.get negative.key) != negative.value) "new child failed to invalidate negative lookup"
    check ((← allWitnesses store saved.get absent).isEmpty) "old snapshot changed underneath lookup"
    IO.println "PASS child index: stale-checkpoint rebase, independent roots, duplicate positions, negative dependency invalidation and stable snapshots"

def malformed (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let parent ← atom store "parent"
    let child ← atom store "child"
    let original ← db.head
    for refs in [[], [(.semantic, parent)], [(.exact, child)]] do
      let owner ← NativeWrite.writeRelation store .all ((.semantic, parent) :: refs)
      rejects (NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner) "All"
      check ((← db.head) == original) "malformed child chain was published"
      check ((← db.progress (NativeChildren.progressKey original.identity owner)).isNone)
        "permanently invalid All leaked a recovery root"
    let owner ← relation store parent [child]
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner
    let tx ← RootCatalog.insert tx owner
    let saved ← tx.commit
    NativeChildren.retire db owner
    let wrong ← atom store "another child"
    let lookup ← NativeChildren.lookupWith saved.get child
    rejects (NativeChildren.page store {lookup with child := wrong}) "key differs"
    IO.println "PASS child index: empty/self/Exact children rejected and substituted query binding rejected"

def killChild (directory marker : System.FilePath) (owner : ObjectRef) : IO Unit :=
  Database.withOpen directory fun db => do
    let _ ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner fun job => do
      if job.count == 32 then
        IO.FS.writeFile marker "durable"
        repeat IO.sleep 1000

def killedWriter (directory : System.FilePath) : IO Unit := do
  let owner ← Database.withOpen directory fun db => do
    let parent ← atom db.objects.store "killed writer parent"
    let children ← (List.range 33).mapM fun n => atom db.objects.store s!"interrupted child {n}"
    let owner ← relation db.objects.store parent children
    db.checkpoint "kill-source" owner
    pure owner
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-index", directory.toString, marker.toString, (toJson owner).compress],
    stdin := .null, stdout := .null, stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "child did not checkpoint its first index page"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "failed to kill owned child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  Database.withOpen directory fun db => do
    check (!(← RootCatalog.member (← db.snapshot) owner)) "killed writer exposed parent"
    let starts ← IO.mkRef ([] : List Nat)
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner
      (fun job => starts.modify (· ++ [job.count]))
    check ((← starts.get).head? == some 32) "SIGKILL restart lost durable page"
    let tx ← RootCatalog.insert tx owner
    let _ ← tx.commit
    NativeChildren.retire db owner
    db.retireProgress "kill-source"
  IO.println "PASS child index: actual SIGKILL after a durable page, unpublished root isolation and restart at the saved cell"

def measure (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let parent ← atom store "measurement parent"
    let shared := Value.text "shared child operation"
    let values := (List.range 6).map (fun n => Value.text s!"measured child {n}") ++
      [shared, Value.applyList .occurrence [.semantic shared, .exact (.text "version-1")],
       .atom (ByteArray.mk (Array.replicate 8192 97))]
    let memo ← IO.mkRef ({} : Std.HashMap Value ObjectRef)
    let children ← values.mapM (GraphCodec.writeValue store memo)
    let owner ← relation store parent children
    let before ← db.session.writer.written.get
    let started ← IO.monoMsNow
    let checkpoints ← IO.mkRef 0
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner
      (fun _ => checkpoints.modify (· + 1))
    let tx ← RootCatalog.insert tx owner
    let saved ← tx.commit
    NativeChildren.retire db owner
    let elapsed := (← IO.monoMsNow) - started
    let written := (← db.session.writer.written.get) - before
    for value in values do
      let key ← StructuralLookup.valueWith store saved.get value
      check key.isSome "measurement omitted an interned child"
    IO.println (Json.mkObj [
      ("children", toJson values.length), ("logicalBytes", toJson (values.map Value.structuralSize).sum),
      ("writtenBytes", toJson written), ("elapsedMs", toJson elapsed),
      ("checkpoints", toJson (← checkpoints.get))]).compress

def ownedReductionEquivalence (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let bytes := ByteArray.mk (Array.replicate 8192 97)
    let value := Value.applyList .occurrence [.semantic (.text "operation"), .exact (.atom bytes)]
    let inputs ← [257, 512].mapM fun block => do
      pure (StructuralIntern.Input.mk .value
        (← GraphCodec.writeValue {store with blockBytes := block} (← IO.mkRef {}) value))
    let snapshot ← db.snapshot
    let mut keyed := Transaction.begin snapshot
    let mut owned := Transaction.begin snapshot
    let mut steps := 0
    for input in inputs do
      let mut cursor := none
      repeat
        let (keyedNext, expected) ← db.session.stage fun session =>
          StructuralIntern.ensure {keyed with base := {keyed.base with db := {db with session}}} input
        keyed := {keyedNext with base := snapshot}
        let (ownedNext, actual) ← db.session.stage fun session =>
          StructuralIntern.ensureOwned {owned with base := {owned.base with db := {db with session}}} input cursor
        owned := {ownedNext with base := snapshot}
        check (actual.answer == expected) "owned interning changed a reducer decision"
        for table in [StructuralIntern.mappingTable, StructuralIntern.shapesTable, StructuralIntern.bytesTable] do
          check ((← keyed.get (tableKey table)) == (← owned.get (tableKey table)))
            "owned interning changed a complete structural table"
        check ((← owned.get (tableKey StructuralIntern.progressTable)).isNone)
          "owned reducer wrote the keyed progress directory"
        steps := steps + 1
        match actual with
        | .complete _ => break
        | .pending next =>
          check ((← keyed.tableGet StructuralIntern.progressTable input.key) == some next.encode.reference)
            "owned cursor differs from the keyed reducer's durable cursor"
          cursor := some next
    IO.println s!"PASS owned structural reducer: {steps} transitions match keyed decisions, cursors and all structural tables; no keyed progress writes"

def interruptedChild (directory : System.FilePath) : IO Unit := do
  let (owner, child, expected) ← Database.withOpen directory fun db => do
    let store := db.objects.store
    let parent ← atom store "mid-child checkpoint parent"
    let bytes := ByteArray.mk (Array.replicate 12288 97)
    let child ← GraphCodec.writeValue {store with blockBytes := 257} (← IO.mkRef {}) (.atom bytes)
    let owner ← relation store parent [child]
    let original ← db.head
    rejects (NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner fun job => do
      if job.count == 0 && job.intern.isSome then
        throw (IO.userError "interrupted inside one child")) "inside one child"
    check ((← db.head) == original) "partial child interning published a graph"
    let some ref ← db.progress (NativeChildren.progressKey original.identity owner) |
      throw (IO.userError "missing mid-child restart point")
    let frame ← NativeChildren.inspectProgress store ref
    let some cursor := frame.intern | throw (IO.userError "checkpoint lost the child reducer")
    check (frame.count == 0 && !frame.ready && frame.dependencies.contains cursor.encode.reference)
      "mid-child cursor is not owned by the durable checkpoint"
    pure (owner, child, (toJson cursor).compress)
  Database.withOpen directory fun db => do
    -- Collection runs after the writing operation has closed. Only the
    -- checkpoint, not that operation's temporary pins, protects its cursor.
    let _ ← db.session.writer.collectBatch 32
    let first ← IO.mkRef true
    let tx ← NativeChildren.prepare (Transaction.begin (← db.snapshot)) owner fun job => do
      if ← first.get then
        check (job.count == 0 && (job.intern.map (fun cursor => (toJson cursor).compress)) == some expected)
          "restart began again at the start of the large child"
        first.set false
    let tx ← RootCatalog.insert tx owner
    let saved ← tx.commit
    NativeChildren.retire db owner
    check ((← allWitnesses db.objects.store saved.get child).length == 1)
      "resuming inside one child lost or duplicated its witness"
  IO.println "PASS owned child checkpoint: interruption inside one multi-page child, closed-writer collection and exact cursor restart"

def run : IO Unit := do
  TestResources.requireFixture 32768 160
  let directory := (← IO.FS.realPath "/tmp") / s!"eggshell-native-children-{← IO.Process.getPID}"
  try
    checkpointAndReplay (directory / "checkpoint")
    rebaseAndSupports (directory / "rebase")
    malformed (directory / "malformed")
    killedWriter (directory / "killed")
    ownedReductionEquivalence (directory / "owned")
    interruptedChild (directory / "mid-child")
  finally
    if ← directory.pathExists then IO.FS.removeDirAll directory

end NativeChildrenTests
def main (args : List String) : IO Unit := do
  match args with
  | ["kill-index", directory, marker, owner] =>
    NativeChildrenTests.killChild directory marker (← IO.ofExcept (Lean.Json.parse owner >>= Lean.fromJson?))
  | [] => NativeChildrenTests.run
  | ["measure"] => do
    Eggshell.TestResources.requireFixture 16384 32
    let directory := (← IO.FS.realPath "/tmp") / s!"eggshell-child-measure-{← IO.Process.getPID}"
    try NativeChildrenTests.measure directory
    finally if ← directory.pathExists then IO.FS.removeDirAll directory
  | ["owned"] => do
    Eggshell.TestResources.requireFixture 32768 128
    let directory := (← IO.FS.realPath "/tmp") / s!"eggshell-child-owned-{← IO.Process.getPID}"
    try
      NativeChildrenTests.ownedReductionEquivalence (directory / "equivalence")
      NativeChildrenTests.interruptedChild (directory / "restart")
    finally if ← directory.pathExists then IO.FS.removeDirAll directory
  | _ => throw (IO.userError "unexpected native child test arguments")
