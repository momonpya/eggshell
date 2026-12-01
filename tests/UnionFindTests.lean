module
public import Eggshell.DB.UnionFind
public import Eggshell.DB.NativeSubwork
public import Eggshell.DB.NativeWrite
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace UnionFindTests
open Lean Eggshell Eggshell.Storage Eggshell.DB
open UnionFind

local instance : Inhabited Node := ⟨⟨.value, (Object.data ByteArray.empty).reference⟩⟩
local instance : Inhabited Root := ⟨⟨⟨"fixture", (default : Node).reference, none⟩, default, default, 0⟩⟩

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def finishWith (head : Head) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (job : Job) (budget : Nat := 1) : IO (Root × Nat) := do
  let request := job.cursor.origin
  let mut job := job
  let mut reads := 0
  for _ in [:64] do
    let page ← advanceWith head store getKey scope request job budget
    check (page.reads ≤ budget) "union-find exceeded its row budget"
    reads := reads + page.reads
    match page.result with
    | .root root => return (root, reads)
    | .pending next => job := next
  throw (IO.userError "small union-find fixture failed to terminate")

def rootAt (snapshot : Snapshot) (scope : ObjectRef) (node : Node) : IO Root := do
  let job ← startWith snapshot.head snapshot.get scope node
  pure (← finishWith snapshot.head snapshot.db.objects.store snapshot.get scope job).1

def join (snapshot : Snapshot) (scope : ObjectRef) (left right : Node) : IO (Snapshot × Option Link) := do
  let left ← rootAt snapshot scope left
  let right ← rootAt snapshot scope right
  let (tx, plan) ← link (Transaction.begin snapshot) scope left right
  pure (← tx.commit, plan)

def fixture (db : Database) (count : Nat) : IO (ObjectRef × Array Node × Snapshot) := do
  let scope ← db.objects.store.put (.record "fixture-workspace" [])
  let mut nodes := #[]
  let mut tx := Transaction.begin (← db.snapshot)
  for n in [:count] do
    let node : Node := ⟨.value, ← db.objects.store.put (.record s!"fixture-value-{n}" [])⟩
    nodes := nodes.push node
    tx ← admit tx scope node
  pure (scope, nodes, ← tx.commit)

def balanced (snapshot : Snapshot) (scope : ObjectRef) (nodes : Array Node) : IO Snapshot := do
  let mut snapshot := snapshot
  let mut stride := 1
  while stride < nodes.size do
    for n in [:nodes.size] do
      if n % (stride * 2) == 0 && n + stride < nodes.size then
        snapshot := (← join snapshot scope nodes[n]! nodes[n + stride]!).1
    stride := stride * 2
  pure snapshot

def unions (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let (scope, nodes, before) ← fixture db 16
    let sequence := [(0, 1), (2, 3), (0, 3), (4, 5), (6, 7), (5, 7), (0, 7),
      (8, 9), (10, 11), (12, 13), (13, 14), (8, 11), (8, 14), (0, 15), (2, 10), (1, 12)]
    let mut snapshot := before
    let mut labels := (Array.range nodes.size)
    let mut maxReads := 0
    for (a, b) in sequence do
      let oldRoots ← nodes.mapM (rootAt snapshot scope)
      let (next, plan) ← join snapshot scope nodes[a]! nodes[b]!
      let leftLabel := labels[a]!
      let rightLabel := labels[b]!
      labels := labels.map fun label => if label == leftLabel then rightLabel else label
      let (_, oldHeader) ← headerWith db.objects.store snapshot.get scope
      let (_, newHeader) ← headerWith db.objects.store next.get scope
      let mut changed := 0
      for node in nodes do
        if (← getRow db.objects.store oldHeader.members node) != (← getRow db.objects.store newHeader.members node) then
          changed := changed + 1
      if let some plan := plan then
        check (changed == plan.writes.length && changed ≤ 2) "union changed unrelated membership rows"
        check (plan.loser.rank ≤ plan.winner.rank) "union linked against rank order"
        rejects (link (Transaction.begin next) scope oldRoots[a]! oldRoots[b]!) "revision changed"
      else check (next.head == snapshot.head && changed == 0) "idempotent union changed the head"
      snapshot := next
      let mut roots : Array Root := #[]
      for node in nodes do
        let (root, reads) ← finishWith snapshot.head db.objects.store snapshot.get scope
          (← startWith snapshot.head snapshot.get scope node)
        maxReads := max maxReads reads
        roots := roots.push root
      for i in [:nodes.size] do
        for j in [:nodes.size] do
          check ((roots[i]!.node == roots[j]!.node) == (labels[i]! == labels[j]!))
            s!"sparse union differs from whole-class relabelling at {a},{b}: {i},{j}"
    -- Complete no-op replay does not allocate a new head or rank.
    let mut tx := Transaction.begin snapshot
    for node in nodes do tx ← admit tx scope node
    check ((← tx.commit).head == snapshot.head) "member replay changed the head"
    -- Frozen older scopes retain their original, separate classes.
    check ((← rootAt before scope nodes[0]!).node != (← rootAt before scope nodes[15]!).node)
      "new union mutated its historical snapshot"
    IO.println s!"PASS union-find: 4096 full-partition comparisons over 16 unions, rank-directed links, at most two changed rows, replay and historical snapshots; max {maxReads} member reads"

def isolation (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let (scope, nodes, initial) ← fixture db 8
    let before ← balanced initial scope nodes
    let other ← db.objects.store.put (.record "other-scope" [])
    let job ← startWith before.head before.get scope nodes[0]!
    let first ← advanceWith before.head db.objects.store before.get scope nodes[0]! job 1
    let .pending next := first.result | throw (IO.userError "fixture should have a multi-edge path")
    check (next.cursor.visited == 1 && next.cursor.current != next.cursor.origin) "slice lost its continuation"
    let unrelated ← (← admit (Transaction.begin before) other nodes[0]!).commit
    let denied : ObjectStore := {db.objects.store with
      get := fun ref => do
        check (!(nodes.any (·.reference == ref)) && ref != scope && ref != other) "find read a Value body"
        db.objects.store.get ref
      put := fun _ => throw (IO.userError "find attempted a source write")}
    let (resumed, reads) ← finishWith unrelated.head denied unrelated.get scope next
    let (fresh, freshReads) ← finishWith unrelated.head denied unrelated.get scope
      (← startWith unrelated.head unrelated.get scope nodes[0]!)
    check (resumed.node == fresh.node && reads + 1 == freshReads) "resume repeated a completed path prefix"
    let zero ← advanceWith unrelated.head denied unrelated.get scope nodes[0]! next 0
    check (zero.reads == 0 && zero.result == .pending next) "zero budget completed or advanced a search"
    rejects (advanceWith unrelated.head denied unrelated.get scope nodes[0]! next 257) "page budget exceeds"
    rejects (advanceWith unrelated.head denied unrelated.get scope nodes[1]! next 1) "request changed"
    rejects (advanceWith unrelated.head denied unrelated.get other nodes[0]! next 1) "scope or revision changed"
    rejects (advanceWith {unrelated.head with identity := "foreign"} denied unrelated.get scope nodes[0]! next 1)
      "source, scope or revision changed"
    let added : Node := ⟨.value, ← db.objects.store.put (.record "new-member" [])⟩
    let changed ← (← admit (Transaction.begin unrelated) scope added).commit
    rejects (advanceWith changed.head denied changed.get scope nodes[0]! next 1) "revision changed"
    -- Explicit membership and authority kind are mandatory.
    let missing : Node := ⟨.refs, nodes[0]!.reference⟩
    rejects (finishWith changed.head denied changed.get scope
      (← startWith changed.head changed.get scope missing)) "member is missing"
    let withRefs ← (← admit (Transaction.begin changed) scope missing).commit
    rejects (link (Transaction.begin withRefs) scope (← rootAt withRefs scope nodes[0]!)
      (← rootAt withRefs scope missing)) "node kinds differ"
    let unadmitted ← startWith withRefs.head withRefs.get other nodes[1]!
    rejects (advanceWith withRefs.head denied withRefs.get other nodes[1]! unadmitted 1) "member is missing"
    -- Concurrent source writer does not make read-only searches acquire a
    -- write lease or source pin; each page captures an immutable physical root.
    let currentJob ← startWith withRefs.head withRefs.get scope nodes[0]!
    let countsBefore ← Segment.readManifest db.directory
    try
      let mut current := currentJob
      let mut completed := false
      for _ in [:8] do
        match (← advancePage directory scope nodes[0]! current 1).result with
        | .root result =>
          check (result.node == fresh.node) "reader returned a different root"
          completed := true
          break
        | .pending next => current := next
      check completed "held source writer prevented bounded lookup completion"
    finally db.session.check
    check ((← Segment.readManifest db.directory) == countsBefore &&
      (← db.head) == withRefs.head) "read-only find changed objects/pins/leases/head"
    IO.println "PASS union-find isolation: slice resume without prefix/body reads, zero budget, foreign source/scope/revision rejection, unrelated commits, missing/kind separation, held writer with unchanged source objects/pins/leases/head"

def failures (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let (scope, nodes, before) ← fixture db 4
    let (_, header) ← headerWith db.objects.store before.get scope
    let malformed := fun rows : List (UnionFindModel.Row Node) => do
      let mut members := header.members
      for row in rows do members ← setRow db.objects.store members row
      publish (Transaction.begin before) {header with members, ceiling := 4}
    let cycle ← malformed [⟨nodes[0]!, nodes[1]!, 0⟩, ⟨nodes[1]!, nodes[0]!, 1⟩]
    rejects (finishWith before.head db.objects.store cycle.get scope
      (← startWith before.head cycle.get scope nodes[0]!)) "rank did not increase"
    let oversized ← malformed [⟨nodes[0]!, nodes[0]!, 5⟩]
    rejects (finishWith before.head db.objects.store oversized.get scope
      (← startWith before.head oversized.get scope nodes[0]!)) "rank exceeds"
    let wrong ← db.objects.store.put (UnionFind.Row.encode ⟨nodes[1]!, nodes[1]!, 0⟩)
    let members ← DB.edit db.objects.store header.members nodes[0]!.key (some wrong)
    let substituted ← publish (Transaction.begin before) {header with members}
    rejects (finishWith before.head db.objects.store substituted.get scope
      (← startWith before.head substituted.get scope nodes[0]!)) "belongs to another node"
    -- Competing valid transactions cannot overwrite each other.
    let a ← rootAt before scope nodes[0]!
    let b ← rootAt before scope nodes[1]!
    let c ← rootAt before scope nodes[2]!
    let d ← rootAt before scope nodes[3]!
    let (one, _) ← link (Transaction.begin before) scope a b
    let (two, _) ← link (Transaction.begin before) scope c d
    rejects (one.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "union publication interrupted")) "publication interrupted"
    check ((← db.head) == before.head) "unpublished parent/class changes became visible"
    let current ← one.commit
    rejects two.commit "stale database transaction"
    check ((← rootAt current scope nodes[0]!).node == (← rootAt current scope nodes[1]!).node &&
      (← rootAt current scope nodes[2]!).node != (← rootAt current scope nodes[3]!).node)
      "stale union leaked a partial update"
    IO.println "PASS union-find corruption/concurrency: rank cycles, ceiling violation, substituted rows and stale atomic publication fail explicitly"

def collectAliases (snapshot : Snapshot) (scratch : Database) (scope : ObjectRef)
    (root : Root) (forbidden : Array Node := #[]) : IO (Array Node) := do
  let source : ObjectStore := {snapshot.db.objects.store with
    get := fun ref => do
      check (!(forbidden.any (·.reference == ref))) "alias enumeration read a Value body"
      snapshot.db.objects.store.get ref
    put := fun _ => throw (IO.userError "alias enumeration wrote source")}
  let mut cursor ← startAliasesWith snapshot.head source scratch.objects.store snapshot.get scope root
  let mut found := #[]
  for _ in [:256] do
    if cursor.complete then return found
    let page ← aliasesWith snapshot.head source scratch.objects.store snapshot.get scope root.node cursor 1
    check (page.aliases.size ≤ page.visits && page.visits ≤ 1) "alias page exceeded its budget"
    found := found ++ page.aliases
    let saved ← scratch.objects.store.put page.next.encode
    scratch.checkpoint "alias-page" saved
    cursor ← IO.ofExcept (Aliases.decode (← scratch.objects.store.get saved))
  throw (IO.userError "small class failed to finish its alias enumeration")

def aliases (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun source =>
    Database.withOpen (directory / "scratch") fun scratch => do
      let (scope, nodes, initial) ← fixture source 9
      let singleton ← collectAliases initial scratch scope (← rootAt initial scope nodes[0]!) nodes
      check (singleton == #[nodes[0]!]) "singleton alias class was incomplete"
      let merged ← balanced initial scope (nodes.extract 0 8)
      let root ← rootAt merged scope nodes[0]!
      let cursor ← startAliasesWith merged.head source.objects.store scratch.objects.store merged.get scope root
      let first ← aliasesWith merged.head source.objects.store scratch.objects.store merged.get scope root.node cursor 1
      check (first.aliases.isEmpty && !first.next.complete) "branch-only alias page became an empty completed class"
      let zero ← aliasesWith merged.head source.objects.store scratch.objects.store merged.get scope root.node first.next 0
      check (zero.visits == 0 && zero.aliases.isEmpty && zero.next == first.next) "zero budget lost alias progress"
      let found ← collectAliases merged scratch scope root nodes
      check (found.size == 8 && found.toList.eraseDups.length == 8 &&
        (nodes.extract 0 8).all found.contains && !found.contains nodes[8]!)
        "joined class omitted, duplicated or invented an alias"
      let (_, header) ← headerWith source.objects.store merged.get scope
      rejects (getClass source.objects.store header.classes nodes[0]!) "class is missing"
      let unrelated ← (← (Transaction.begin merged).setCount "unrelated" 1).commit
      rejects (aliasesWith merged.head source.objects.store scratch.objects.store merged.get scope nodes[8]! first.next 1)
        "aliases request changed"
      let _ ← aliasesWith unrelated.head source.objects.store scratch.objects.store unrelated.get scope root.node first.next 1
      let changed := (← join unrelated scope nodes[0]! nodes[8]!).1
      rejects (aliasesWith changed.head source.objects.store scratch.objects.store changed.get scope root.node first.next 1)
        "revision changed"
      let all ← collectAliases changed scratch scope (← rootAt changed scope nodes[8]!) nodes
      check (all.size == 9 && nodes.all all.contains) "added union was missing from the alias class"
      -- The older source snapshot and its unfinished traversal remain valid.
      let old ← collectAliases merged scratch scope root nodes
      check (old == found) "later alias join mutated an old class tree"
      scratch.retireProgress "alias-page"
      IO.println "PASS union-find aliases: constant-fanout joins, exact 1/8/9-member classes, no duplicates/body reads, branch-only pending pages, checkpoint codecs, stale-scope rejection and historical tree reuse"

def nativeAlias (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source") fun source =>
    Database.withOpen (directory / "scratch") fun scratch => do
      let store := source.objects.store
      let work := Value.text "inspect the relevant source files for this operation"
      let current ← GraphCodec.writeValue {store with blockBytes := 3} (← IO.mkRef {}) work
      let historical ← GraphCodec.writeValue {store with blockBytes := 5} (← IO.mkRef {}) work
      check (current != historical) "alternate native encodings were not distinct"
      let parent ← GraphCodec.writeValue store (← IO.mkRef {}) (.text "a larger parent operation")
      let owner ← NativeWrite.writeRelation store .all [(.semantic, parent), (.semantic, historical)]
      let scope ← store.put (.record "alias-integration-scope" [])
      let tx ← NativeAll.prepare (Transaction.begin (← source.snapshot)) owner
      let tx ← RootCatalog.insert tx owner
      let tx ← admit tx scope ⟨.value, current⟩
      let tx ← admit tx scope ⟨.value, historical⟩
      let before ← tx.commit
      NativeAll.retire source owner
      -- Only the existing native structural checker authorizes this link.
      let request := DB.Equality.Task.value current historical
      let mut equality ← NativeEquality.start scratch.objects.store before.head.identity request
      let mut equal := false
      for _ in [:256] do
        match ← NativeEquality.advanceIn store scratch.session before.head.identity request equality 8 with
        | .pending next => equality := next
        | .complete same => equal := same; break
      check equal "native structural equality did not authorize the alias link"
      let after := (← join before scope ⟨.value, current⟩ ⟨.value, historical⟩).1
      let direct ← NativeSubwork.startWith after.head after.get current
      check direct.lookup.cursor.todo.isEmpty "current physical reference unexpectedly had a child posting"
      let aliases ← collectAliases after scratch scope (← rootAt after scope ⟨.value, current⟩)
        #[⟨.value, current⟩, ⟨.value, historical⟩]
      let mut supports := []
      for alias in aliases do
        let mut cursor ← NativeSubwork.startWith after.head after.get alias.reference
        while !cursor.lookup.cursor.todo.isEmpty do
          let page ← NativeSubwork.pageWith after.head store after.get cursor 1
          check (!page.unresolved) "published All admission became unresolved"
          supports := supports ++ page.supports.map (·.owner)
          cursor := page.next
      check (aliases.size == 2 && supports == [owner]) "native subwork missed the alternative encoding's support"
      scratch.retireProgress "alias-page"
      IO.println "PASS native integration: checked structural equality admits two chunk layouts; indexed aliases discover the accepted All/subwork support missed by a single physical-reference lookup, without graph reconstruction"

def killChild (sourceDirectory scratchDirectory marker : System.FilePath) : IO Unit :=
  Database.withOpen scratchDirectory fun scratch => do
    let some ref ← scratch.progress "walk" | throw (IO.userError "missing initial walk")
    let job ← IO.ofExcept (Job.decode (← scratch.objects.store.get ref))
    let .pending next := (← advancePage sourceDirectory job.binding.scope job.cursor.origin job 1).result |
      throw (IO.userError "walk finished before interruption")
    scratch.checkpoint "walk" (← scratch.objects.store.put next.encode)
    let some aliasesRef ← scratch.progress "aliases" | throw (IO.userError "missing initial aliases")
    let aliases ← IO.ofExcept (Aliases.decode (← scratch.objects.store.get aliasesRef))
    let page ← aliasesPage sourceDirectory scratch.objects.store job.binding.scope aliases.root aliases 1
    check (page.aliases.isEmpty && !page.next.complete) "alias tree should suspend on its first branch"
    scratch.checkpoint "aliases" (← scratch.objects.store.put page.next.encode)
    let staged := marker.withExtension "pending"
    IO.FS.writeFile staged (toJson (next, page.next)).compress
    IO.FS.rename staged marker
    repeat IO.sleep 1000

def killed (directory : System.FilePath) : IO Unit := do
  let sourceDirectory := directory / "source"
  let scratchDirectory := directory / "scratch"
  let (scope, expected, totalReads) ← Database.withOpen sourceDirectory fun source => do
    let (scope, nodes, initial) ← fixture source 8
    let before ← balanced initial scope nodes
    let job ← startWith before.head before.get scope nodes[0]!
    let (expected, total) ← finishWith before.head source.objects.store before.get scope job
    Database.withOpen scratchDirectory fun scratch => do
      scratch.checkpoint "walk" (← scratch.objects.store.put job.encode)
      let aliases ← startAliasesWith before.head source.objects.store scratch.objects.store before.get scope expected
      scratch.checkpoint "aliases" (← scratch.objects.store.put aliases.encode)
    pure (scope, expected.node, total)
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-walk", sourceDirectory.toString, scratchDirectory.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned child did not checkpoint a partial walk"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not kill owned union-find worker"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let (expectedJob, expectedAliases) : Json × Json ←
    IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen scratchDirectory fun scratch => do
    let some ref ← scratch.progress "walk" | throw (IO.userError "lost union-find checkpoint")
    let job ← IO.ofExcept (Job.decode (← scratch.objects.store.get ref))
    check (toJson job == expectedJob && job.cursor.visited == 1) "restart changed the durable cursor"
    let mut current := job
    let mut reads := 0
    let mut completed := false
    for _ in [:8] do
      let page ← advancePage sourceDirectory scope job.cursor.origin current 1
      reads := reads + page.reads
      match page.result with
      | .pending next => current := next
      | .root found =>
        check (found.node == expected && reads + 1 == totalReads) "restarted walk differs or repeats its prefix"
        completed := true
        break
    check completed "restarted walk failed to finish"
    let some savedAliases ← scratch.progress "aliases" | throw (IO.userError "lost union-find alias stack")
    let restored ← IO.ofExcept (Aliases.decode (← scratch.objects.store.get savedAliases))
    check (toJson restored == expectedAliases) "alias restart changed the durable disk stack"
    let mut cursor := restored
    let mut found := #[]
    let mut visits := 0
    for _ in [:32] do
      if cursor.complete then break
      let page ← aliasesPage sourceDirectory scratch.objects.store scope expected cursor 1
      found := found ++ page.aliases
      visits := visits + page.visits
      cursor := page.next
    check (cursor.complete && found.size == 8 && found.toList.eraseDups.length == 8 && visits == 14)
      "alias restart lost/duplicated members or repeated its saved branch"
    scratch.retireProgress "walk"
    scratch.retireProgress "aliases"
  IO.println "PASS union-find recovery: actual SIGKILL after durable root and alias walks, exact reopen/resume, no reread of completed prefixes or alias loss/duplication"

def run : IO Unit := do
  TestResources.requireFixture 16384 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    unions (directory / "unions")
    isolation (directory / "isolation")
    failures (directory / "failures")
    aliases (directory / "aliases")
    nativeAlias (directory / "native")
    killed (directory / "killed")
  finally IO.FS.removeDirAll directory
end UnionFindTests

def main (args : List String) : IO Unit := do
  match args with
  | [] => UnionFindTests.run
  | ["kill-walk", source, scratch, marker] => UnionFindTests.killChild source scratch marker
  | _ => throw (IO.userError "unexpected union-find test arguments")
