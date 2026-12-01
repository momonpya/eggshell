module
public import Eggshell.DB.NativeTerms
public import Eggshell.DB.NativeWrite
public import Eggshell.Storage.GraphCodec
public import Eggshell.Quotient
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace CongruenceIndexTests
open Lean Eggshell Eggshell.Storage Eggshell.DB
open UnionFind (Node Root)
open CongruenceIndex (Frame)
local instance : Inhabited Node := ⟨⟨.value, (Object.data ByteArray.empty).reference⟩⟩
local instance : Inhabited Root := ⟨⟨⟨"fixture", (default : Node).reference, none⟩, default, default, 0⟩⟩
local instance : Inhabited Frame := ⟨.nil⟩
local instance : Inhabited Value := ⟨.text ""⟩

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def rootAt (snapshot : Snapshot) (scope : ObjectRef) (node : Node) : IO Root := do
  let mut job ← UnionFind.startWith snapshot.head snapshot.get scope node
  for _ in [:64] do
    match (← UnionFind.advanceWith snapshot.head snapshot.db.objects.store snapshot.get scope node job 1).result with
    | .root root => return root
    | .pending next => job := next
  throw (IO.userError "small congruence fixture did not find its root")

def signature (snapshot : Snapshot) (scope : ObjectRef) (node : Node) : IO Frame := do
  let form ← CongruenceIndex.frame snapshot.db.objects.store node
  let form ← match form.literal with
    | none => pure form
    | some literal => do
      let key ← StructuralIntern.lookup (Transaction.begin snapshot) literal
      pure (key.map form.withLiteral |>.getD form)
  let roots ← form.dependencies.mapM (rootAt snapshot scope)
  CongruenceIndex.normalized (Transaction.begin snapshot) scope form roots

def join (snapshot : Snapshot) (scope : ObjectRef) (left right : Node) : IO Snapshot := do
  let (tx, _) ← CongruenceIndex.link (Transaction.begin snapshot) scope
    (← rootAt snapshot scope left) (← rootAt snapshot scope right)
  tx.commit

def values : List Value :=
  let x := Value.text "alpha"
  let y := Value.text "beta"
  let z := Value.text "independent"
  let simple := fun x => Value.applyList .receipt [.semantic x]
  let nested := fun x => Value.applyList .occurrence [.semantic (simple x)]
  let exact := fun x => Value.applyList .receipt [.exact x]
  let mixed := fun x => Value.applyList .all [.semantic x, .exact z]
  [x, y, z, simple x, simple y, nested x, nested y, exact x, exact y, mixed x, mixed y]

structure Fixture where
  scope : ObjectRef
  roots : Array Node
  nodes : Array Node
  snapshot : Snapshot

def admitRoot (snapshot : Snapshot) (scope : ObjectRef) (node : Node) : IO (Snapshot × Nat) := do
  let mut snapshot := snapshot
  let mut added := 0
  for _ in [:4096] do
    let (tx, event) ← NativeTerms.tick (Transaction.begin snapshot) scope node
    snapshot ← tx.commit
    match event with
    | .ready => return (snapshot, added)
    | .registered _ => added := added + 1
    | _ => pure ()
  throw (IO.userError "small native term fixture did not complete")

def prepare (db : Database) : IO Fixture := do
  let store := db.objects.store
  let scope ← store.put (.record "congruence-fixture-scope" [])
  let memo ← IO.mkRef ({} : Std.HashMap Value ObjectRef)
  let roots ← values.toArray.mapM fun value => do
    pure (Node.mk .value (← GraphCodec.writeValue store memo value))
  let mut nodes := #[]
  let mut todo := roots.toList
  while !todo.isEmpty do
    let node :: rest := todo | break
    todo := rest
    if nodes.contains node then continue
    nodes := nodes.push node
    todo := (← CongruenceIndex.frame store node).dependencies ++ todo
  check (nodes.size ≤ 64) "fixture grew beyond its logical node budget"
  -- Enumeration above is only the test oracle. Production admission starts
  -- from the requested roots and discovers/checkpoints dependencies itself.
  let mut snapshot ← db.snapshot
  let mut registered := 0
  for node in roots do
    let (next, added) ← admitRoot snapshot scope node
    snapshot := next
    registered := registered + added
  check (registered == nodes.size) "incremental source admission differs from full dependency traversal"
  pure ⟨scope, roots, nodes, snapshot⟩

def drain (snapshot : Snapshot) (scope : ObjectRef) : IO (Snapshot × List Node) := do
  let mut snapshot := snapshot
  let mut found := []
  for _ in [:512] do
    let (tx, next) ← CongruenceIndex.next (Transaction.begin snapshot) scope
    match next with
    | .empty => return (snapshot, found.reverse)
    | .branch => snapshot ← tx.commit
    | .parent ticket =>
      found := ticket.node :: found
      snapshot ← (← CongruenceIndex.acknowledge tx scope ticket).commit
  throw (IO.userError "small congruence fixture did not drain")

def affected (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let (before, initial) ← drain fixture.snapshot fixture.scope
    check (initial.length == fixture.nodes.size && fixture.nodes.all initial.contains)
      "registration omitted a parent or queued duplicates"
    -- Replay has no work even when the caller has no old resolved roots.
    let mut replay := Transaction.begin before
    for node in fixture.nodes do replay ← CongruenceIndex.register replay fixture.scope node []
    check ((← replay.commit).head == before.head) "registration replay changed scope or queued work"
    let signatures ← fixture.nodes.mapM (signature before fixture.scope)
    let (tx, _) ← CongruenceIndex.link (Transaction.begin before) fixture.scope
      (← rootAt before fixture.scope fixture.roots[0]!) (← rootAt before fixture.scope fixture.roots[1]!)
    rejects (tx.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "publication interrupted")) "publication interrupted"
    check ((← db.head) == before.head && (← drain before fixture.scope).2.isEmpty)
      "unpublished class update exposed parent notifications"
    let after ← tx.commit
    let (after, queued) ← drain after fixture.scope
    let mut expected := []
    for i in [:fixture.nodes.size] do
      if (← signature after fixture.scope fixture.nodes[i]!) ≠ signatures[i]! then
        expected := fixture.nodes[i]! :: expected
    check (!expected.isEmpty && queued.eraseDups.length == expected.length &&
      queued.all expected.contains && expected.all queued.contains)
      "reverse uses disagree with the complete signature rescan"
    for node in [fixture.roots[7]!, fixture.roots[8]!] do
      let form ← CongruenceIndex.frame db.objects.store node
      for child in form.dependencies do
        check (!queued.contains child) "semantic union reprocessed an Exact head"
    let unchanged ← join after fixture.scope fixture.roots[0]! fixture.roots[1]!
    check (unchanged.head == after.head && (← drain unchanged fixture.scope).2.isEmpty)
      "idempotent union rediscovered affected parents"
    -- A newly registered parent of an already joined class must be present
    -- in the next class update, even though older queries never used it.
    let lateValue := Value.applyList .inquiry [.semantic values[1]!]
    let native ← GraphCodec.writeValue db.objects.store (← IO.mkRef {}) lateValue
    let node : Node := ⟨.value, native⟩
    let form ← CongruenceIndex.frame db.objects.store node
    let mut tx := Transaction.begin unchanged
    tx ← UnionFind.admit tx fixture.scope node
    for child in form.dependencies do tx ← UnionFind.admit tx fixture.scope child
    let admitted ← tx.commit
    let roots ← form.dependencies.mapM (rootAt admitted fixture.scope)
    let added ← (← CongruenceIndex.register (Transaction.begin admitted) fixture.scope node roots).commit
    let (added, queued) ← drain added fixture.scope
    check (queued.contains node) "new parent was invisible to the work index"
    let nil ← db.objects.store.put GraphCodec.RefFrame.nil.encode
    let other : Node := ⟨.refs, ← db.objects.store.put
      (GraphCodec.RefFrame.cons .semantic fixture.roots[2]!.reference nil).encode⟩
    let admitted ← (← UnionFind.admit (Transaction.begin added) fixture.scope other).commit
    let otherForm ← CongruenceIndex.frame db.objects.store other
    let otherRoots ← otherForm.dependencies.mapM (rootAt admitted fixture.scope)
    let registered ← (← CongruenceIndex.register (Transaction.begin admitted) fixture.scope other otherRoots).commit
    let (ready, _) ← drain registered fixture.scope
    let some argument := form.dependencies.head? | throw (IO.userError "late parent has no dependency")
    let changed ← join ready fixture.scope argument other
    let (_, newParents) ← drain changed fixture.scope
    check (newParents.contains node) "later class update missed a newly registered parent"
    IO.println s!"PASS congruence dependencies: {fixture.nodes.size} native frames, exact reverse-index vs full signature rescan, unchanged/Exact exclusions, replay and new-parent admission"

/-- Exercise the persistent production worker. No in-memory candidate map
or full signature scan participates in its decisions. -/
def close (snapshot : Snapshot) (scope : ObjectRef) : IO (Snapshot × Nat) := do
  let mut snapshot := snapshot
  let mut inspected := 0
  for _ in [:4096] do
    let (tx, event) ← CongruenceWorker.tick (Transaction.begin snapshot) scope
    snapshot ← tx.commit
    match event with
    | .idle => return (snapshot, inspected)
    | .processed .. => inspected := inspected + 1
    | _ => pure ()
  throw (IO.userError "small congruence closure did not terminate")

def closure (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let (before, _) ← close fixture.snapshot fixture.scope
    let added ← join before fixture.scope fixture.roots[0]! fixture.roots[1]!
    let (after, inspected) ← close added fixture.scope
    let edge : UnionEdge := {
      left := values[0]!, right := values[1]!, scope := .workspace (.text "fixture"),
      exactAuthority := by intro exact; rfl}
    let some expected := QuotientBuilder.build? values [edge] [] |
      throw (IO.userError "reference quotient rejected the test Union")
    let roots ← fixture.roots.mapM (rootAt after fixture.scope)
    for i in [:values.length] do
      for j in [:values.length] do
        check ((roots[i]!.node == roots[j]!.node) == expected.toEquality.same values[i]! values[j]!)
          s!"incremental parent closure differs from full quotient at {i},{j}"
    check (roots[5]!.node == roots[6]!.node && roots[7]!.node != roots[8]!.node)
      "nested congruence was missed or Exact heads were substituted"
    check (inspected < fixture.nodes.size) "single Union rescanned every frame"
    for node in fixture.nodes do
      let some latest ← CongruenceWorker.latest (Transaction.begin after) fixture.scope node |
        throw (IO.userError "processed term has no persistent signature")
      let current ← signature after fixture.scope node
      let stored ← IO.ofExcept (CongruenceIndex.decode node.kind (← db.objects.store.get latest.signature))
      check (current == stored) "quiescent signature is stale"
      let some witness ← CongruenceWorker.witness (Transaction.begin after) fixture.scope node.kind latest.signature |
        throw (IO.userError "quiescent term lost its signature witness")
      check ((← rootAt after fixture.scope node).node == (← rootAt after fixture.scope witness).node)
        "quiescent term is not covered by its signature witness"
    let stable ← CongruenceWorker.advance db fixture.scope 1 1000
    check (stable.idle && stable.ticks == 1 && (← db.head) == after.head)
      "completed worker rediscovered or rewrote work"
    IO.println s!"PASS persistent congruence cascade: 121 full-quotient comparisons; current signature coverage, nested Semantic propagation, Exact preservation and {inspected}/{fixture.nodes.size} reprocessed frames"

def guards (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let (before, _) ← drain fixture.snapshot fixture.scope
    let store := db.objects.store
    let work := Value.applyList .inquiry [.semantic values[0]!]
    let node : Node := ⟨.value, ← GraphCodec.writeValue store (← IO.mkRef {}) work⟩
    let prepared ← (← UnionFind.admit (Transaction.begin before) fixture.scope node).commit
    let form ← CongruenceIndex.frame store node
    let roots ← form.dependencies.mapM (rootAt prepared fixture.scope)
    let some root := roots.head? | throw (IO.userError "guard fixture needs a dependency")
    rejects (CongruenceIndex.register (Transaction.begin prepared) fixture.scope node []) "roots are incomplete"
    rejects (CongruenceIndex.register (Transaction.begin prepared) fixture.scope node
      [{root with origin := fixture.roots[0]!}]) "dependency request changed"
    check ((← db.head) == prepared.head && !(← CongruenceIndex.member (Transaction.begin prepared) fixture.scope node))
      "invalid dependency roots partially registered a term"
    let extra : Node := ⟨.value, ← GraphCodec.writeValue store (← IO.mkRef {}) (.text "new dependency epoch")⟩
    let newer ← (← UnionFind.admit (Transaction.begin prepared) fixture.scope extra).commit
    rejects (CongruenceIndex.register (Transaction.begin newer) fixture.scope node roots) "revision changed"
    let freshRoots ← form.dependencies.mapM (rootAt newer fixture.scope)
    let unrelated ← (← (Transaction.begin newer).setCount "unrelated" 1).commit
    let registered ← (← CongruenceIndex.register (Transaction.begin unrelated) fixture.scope node freshRoots).commit
    let (activated, active) ← CongruenceIndex.next (Transaction.begin registered) fixture.scope
    let .parent ticket := active | throw (IO.userError "registered leaf did not activate")
    let snapshot ← activated.commit
    let other ← store.put (.record "another-congruence-scope" [])
    let otherTx ← UnionFind.admit (Transaction.begin snapshot) other extra
    let corrupted ← otherTx.set (CongruenceIndex.activeKey other) (some ticket.reference)
    rejects (CongruenceIndex.next corrupted other) "active congruence task binding changed"
    let substituted := {fixture.scope with height := fixture.scope.height + 1}
    rejects (CongruenceIndex.next (Transaction.begin snapshot) substituted) "scope was substituted"
    check ((← db.head) == snapshot.head) "rejected foreign scope mutated the head"
    IO.println "PASS congruence guards: missing/wrong/stale dependency roots fail without partial registration, unrelated-head reuse, scope substitution and cross-scope active-ticket rejection"

def recoveryChild (directory marker : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let snapshot ← db.snapshot
    let some scope ← snapshot.get "fixture-scope" | throw (IO.userError "missing recovery scope")
    let mut snapshot := snapshot
    for _ in [:64] do
      let (tx, next) ← CongruenceIndex.next (Transaction.begin snapshot) scope
      snapshot ← tx.commit
      match next with
      | .empty => throw (IO.userError "no parent to interrupt")
      | .branch => pure ()
      | .parent ticket =>
        let staged := marker.withExtension "pending"
        IO.FS.writeFile staged (toJson ticket).compress
        IO.FS.rename staged marker
        repeat IO.sleep 1000

def recovery (directory : System.FilePath) : IO Unit := do
  let source := directory / "source"
  let (scope, nodeCount) ← Database.withOpen source fun db => do
    let fixture ← prepare db
    let tx ← (Transaction.begin fixture.snapshot).set "fixture-scope" (some fixture.scope)
    let _ ← tx.commit
    pure (fixture.scope, fixture.nodes.size)
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["interrupt", source.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned congruence child did not durably activate a parent"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not stop owned congruence child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected : CongruenceIndex.Ticket ← IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen source fun db => do
    let before ← db.snapshot
    let (tx, next) ← CongruenceIndex.next (Transaction.begin before) scope
    check (next == .parent expected && (← tx.savedRoot) == before.head.root) "restart lost/replaced the active parent"
    let otherKind := match expected.node.kind with | .value => UnionFind.Kind.refs | .refs => .value
    rejects (CongruenceIndex.acknowledge tx scope {expected with node := ⟨otherKind, expected.node.reference⟩})
      "active task changed"
    let (after, processed) ← drain before scope
    check (processed.head? == some expected.node && processed.length == nodeCount &&
      processed.eraseDups.length == nodeCount) "restart lost or duplicated registered work"
    check ((← CongruenceIndex.next (Transaction.begin after) scope).2 == .empty)
      "drained queue remained nonempty"
    let leaf ← db.objects.store.put (.record "sequence.leaf" [← db.objects.store.put expected.node.encode])
    let queued ← (← CongruenceIndex.enqueue (Transaction.begin after) scope (some leaf)).commit
    let (activated, again) ← CongruenceIndex.next (Transaction.begin queued) scope
    let .parent ticket := again | throw (IO.userError "reenqueued leaf was not activated")
    let current ← activated.commit
    check (ticket.node == expected.node && ticket.reference != expected.reference)
      "a repeated parent reused an old activation receipt"
    rejects (CongruenceIndex.acknowledge (Transaction.begin current) scope expected) "active task changed"
    let _ ← (← CongruenceIndex.acknowledge (Transaction.begin current) scope ticket).commit
  IO.println "PASS congruence recovery: actual SIGKILL after durable activation, exact unfinished-parent replay and acknowledgement binding; no lost/duplicated registered work"

def workerJob (snapshot : Snapshot) (scope : ObjectRef) : IO (Option CongruenceWorker.Job) := do
  let some ref ← snapshot.get (CongruenceWorker.progressKey scope) | return none
  some <$> IO.ofExcept (CongruenceWorker.Job.decode (← snapshot.db.objects.store.get ref))

def workerCheckpoint (snapshot : Snapshot) (scope : ObjectRef) : IO (Snapshot × CongruenceWorker.Job) := do
  let mut snapshot := snapshot
  for _ in [:256] do
    let (tx, event) ← CongruenceWorker.tick (Transaction.begin snapshot) scope
    snapshot ← tx.commit
    if event == .idle then break
    if let some job ← workerJob snapshot scope then
      match job.phase with
      | .merge _ _ (.one ..) => return (snapshot, job)
      | _ => pure ()
  throw (IO.userError "worker fixture did not reach a suspended two-root merge")

def signatureOwnership (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let (before, _) ← close fixture.snapshot fixture.scope
    let a := fixture.roots[0]!
    let b := fixture.roots[1]!
    let sigA ← db.objects.store.put (← signature before fixture.scope a).encode
    let sigB ← db.objects.store.put (← signature before fixture.scope b).encode
    let tx ← CongruenceWorker.install (Transaction.begin before) fixture.scope a sigA
    let tx ← CongruenceWorker.install tx fixture.scope b sigA
    let tx ← CongruenceWorker.install tx fixture.scope a sigB
    check ((← CongruenceWorker.witness tx fixture.scope a.kind sigA) == some b)
      "a delayed old owner removed its replacement"
    let tx ← CongruenceWorker.install tx fixture.scope b sigB
    check ((← CongruenceWorker.witness tx fixture.scope a.kind sigA).isNone &&
      (← CongruenceWorker.witness tx fixture.scope b.kind sigB) == some b)
      "obsolete signature key was retained or new owner missing"
    -- Discard that uncommitted synthetic index manipulation. A nomination
    -- can be stale/misdirected without authorizing a semantic union.
    let target := fixture.roots[3]!
    let unrelated := fixture.roots[2]!
    let targetSignature ← db.objects.store.put (← signature before fixture.scope target).encode
    let tx ← CongruenceWorker.install (Transaction.begin before) fixture.scope unrelated targetSignature
    let leaf ← db.objects.store.put (.record "sequence.leaf" [← db.objects.store.put target.encode])
    let badNomination ← (← CongruenceIndex.enqueue tx fixture.scope (some leaf)).commit
    let (after, count) ← close badNomination fixture.scope
    check (count == 1 && (← rootAt after fixture.scope target).node !=
      (← rootAt after fixture.scope unrelated).node)
      "an unverified signature nomination admitted an unrelated equality"
    check ((← CongruenceWorker.witness (Transaction.begin after) fixture.scope target.kind targetSignature) == some target)
      "worker failed to replace a stale signature nomination"
    let substituted := {targetSignature with height := targetSignature.height + 1}
    rejects (CongruenceWorker.witness (Transaction.begin after) fixture.scope target.kind substituted)
      "signature key changed"
    IO.println "PASS persistent signatures: conditional old-owner removal, obsolete-key reclamation, stale nomination revalidation and full-key substitution rejection"

def workerChanges (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let (before, _) ← close fixture.snapshot fixture.scope
    let added ← join before fixture.scope fixture.roots[0]! fixture.roots[1]!
    let (paused, job) ← workerCheckpoint added fixture.scope
    let zero ← CongruenceWorker.advance db fixture.scope 0 1000
    let deadline ← CongruenceWorker.advance db fixture.scope 64 0
    check (zero.ticks == 0 && !zero.idle && deadline.ticks == 0 && (← db.head) == paused.head)
      "zero scheduler budget lost or advanced pending work"
    let unrelated ← (← (Transaction.begin paused).setCount "worker-unrelated" 1).commit
    let (unpublished, event) ← CongruenceWorker.tick (Transaction.begin unrelated) fixture.scope
    check (event != .restarted) "unrelated DB update discarded the root-walk checkpoint"
    let _ ← (← (Transaction.begin unrelated).setCount "worker-concurrent" 1).commit
    rejects unpublished.commit "stale database transaction"
    let stillPending ← db.snapshot
    check ((← workerJob stillPending fixture.scope) == some job) "stale commit changed the durable worker state"
    let newer ← join stillPending fixture.scope fixture.roots[1]! fixture.roots[2]!
    let (restart, event) ← CongruenceWorker.tick (Transaction.begin newer) fixture.scope
    check (event == .restarted) "changed forest reused old resolved roots"
    let restarted ← restart.commit
    let some next ← workerJob restarted fixture.scope | throw (IO.userError "restart lost active work")
    check (next.ticket == job.ticket && next.phase == .subject (.start none) && next.binding != job.binding)
      "forest change acknowledged unfinished work or kept stale dependency roots"
    let (after, _) ← close restarted fixture.scope
    check ((← rootAt after fixture.scope fixture.roots[5]!).node ==
      (← rootAt after fixture.scope fixture.roots[6]!).node)
      "resumed worker lost a nested congruence"
    -- New registration after an idle closure must be seen even though the
    -- old signature computation did not depend on that new term.
    let alias : Node := ⟨.refs, ← db.objects.store.put
      (GraphCodec.RefFrame.cons .semantic fixture.roots[2]!.reference
        (← db.objects.store.put GraphCodec.RefFrame.nil.encode)).encode⟩
    let term : Node := ⟨.value, ← db.objects.store.put
      (GraphCodec.ValueFrame.apply .receipt alias.reference).encode⟩
    let mut tx := Transaction.begin after
    for node in [alias, term] do tx ← UnionFind.admit tx fixture.scope node
    let mut added ← tx.commit
    for node in [alias, term] do
      let form ← CongruenceIndex.frame db.objects.store node
      let roots ← form.dependencies.mapM (rootAt added fixture.scope)
      added ← (← CongruenceIndex.register (Transaction.begin added) fixture.scope node roots).commit
    let (completed, count) ← close added fixture.scope
    check (count > 0 && (← rootAt completed fixture.scope term).node ==
      (← rootAt completed fixture.scope fixture.roots[3]!).node)
      "newly matching term was invisible after an idle closure"
    IO.println "PASS persistent worker updates: zero/time budgets preserve work, unrelated commits reuse progress, stale CAS rejects, changed forest restarts and new matching terms participate"

def workerRecoveryChild (directory marker : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let snapshot ← db.snapshot
    let some scope ← snapshot.get "fixture-scope" | throw (IO.userError "missing worker recovery scope")
    let (_, job) ← workerCheckpoint snapshot scope
    let staged := marker.withExtension "pending"
    IO.FS.writeFile staged (toJson job).compress
    IO.FS.rename staged marker
    repeat IO.sleep 1000

def workerRecovery (directory : System.FilePath) : IO Unit := do
  let source := directory / "source"
  let (scope, left, right) ← Database.withOpen source fun db => do
    let fixture ← prepare db
    let (before, _) ← close fixture.snapshot fixture.scope
    let added ← join before fixture.scope fixture.roots[0]! fixture.roots[1]!
    let tx ← (Transaction.begin added).set "fixture-scope" (some fixture.scope)
    let _ ← tx.commit
    pure (fixture.scope, fixture.roots[5]!, fixture.roots[6]!)
  let marker := directory / "worker-ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["worker-interrupt", source.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned worker did not durably suspend its root walk"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not stop owned congruence worker"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected : CongruenceWorker.Job ← IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen source fun db => do
    let before ← db.snapshot
    check ((← workerJob before scope) == some expected) "SIGKILL lost persisted root resolution"
    let (tx, event) ← CongruenceWorker.tick (Transaction.begin before) scope
    check (event != .restarted && event != .idle) "reopen discarded valid progress or claimed completion"
    rejects (tx.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "worker publication interrupted")) "worker publication interrupted"
    check ((← db.head) == before.head && (← workerJob (← db.snapshot) scope) == some expected)
      "unpublished signature/union partially acknowledged its parent"
    let committed ← tx.commit
    let (after, _) ← close committed scope
    check ((← rootAt after scope left).node == (← rootAt after scope right).node &&
      (← workerJob after scope).isNone)
      "durable resume lost final nested equality or retained completed progress"
    -- Reusing a delayed worker record for a later activation of the same
    -- node must fail before any signature or union is installed.
    let leaf ← db.objects.store.put (.record "sequence.leaf" [← db.objects.store.put expected.ticket.node.encode])
    let queued ← CongruenceIndex.enqueue (Transaction.begin after) scope (some leaf)
    let (active, _) ← CongruenceIndex.next queued scope
    let injected ← CongruenceWorker.save active scope expected
    rejects (CongruenceWorker.tick injected scope) "worker task binding changed"
    check ((← db.head) == after.head) "rejected delayed worker mutated durable state"
  IO.println "PASS persistent worker recovery: actual SIGKILL during two-root resolution, exact checkpoint reuse, atomic publication interruption and delayed-activation rejection"

def checkedEdge (left right : Value) : Except String UnionEdge := do
  if admitted : Value.sameExactFootprint left right then
    pure {
      left, right, scope := .workspace (.text "fixture"),
      exactAuthority := Value.sameExactFootprint_sound admitted}
  else throw "test edge changes Exact authority"

def cyclicChanges (directory : System.FilePath) : IO Unit := do
  let orders : List (List (Nat × Nat)) :=
    [[(0, 1), (0, 3), (1, 2)], [(1, 2), (0, 3), (0, 1)]]
  for (order, number) in orders.zipIdx do
    Database.withOpen (directory / toString number) fun db => do
      let fixture ← prepare db
      let (initial, _) ← close fixture.snapshot fixture.scope
      let mut snapshot := initial
      let mut edges := []
      for (left, right) in order do
        edges := edges ++ [← IO.ofExcept (checkedEdge values[left]! values[right]!)]
        snapshot ← join snapshot fixture.scope fixture.roots[left]! fixture.roots[right]!
        snapshot := (← close snapshot fixture.scope).1
        let some expected := QuotientBuilder.build? values edges [] |
          throw (IO.userError "reference quotient rejected cyclic fixture")
        let roots ← fixture.roots.mapM (rootAt snapshot fixture.scope)
        for i in [:values.length] do
          for j in [:values.length] do
            check ((roots[i]!.node == roots[j]!.node) == expected.toEquality.same values[i]! values[j]!)
              s!"cyclic/order-dependent rebuild differs at order {number}, stage {edges.length}, pair {i},{j}"
        for node in fixture.nodes do
          let some entry ← CongruenceWorker.latest (Transaction.begin snapshot) fixture.scope node |
            throw (IO.userError "cyclic worker omitted a signature")
          let frame ← IO.ofExcept (CongruenceIndex.decode node.kind (← db.objects.store.get entry.signature))
          check (frame == (← signature snapshot fixture.scope node))
            "a self-affecting union acknowledged a stale signature without reenqueuing it"
  IO.println "PASS cyclic congruence: 726 full-quotient comparisons across two insertion orders and all intermediate closures; self-affecting unions retain current signatures"

def intern (snapshot : Snapshot) (input : StructuralIntern.Input) : IO (Snapshot × ObjectRef × Nat) := do
  let mut snapshot := snapshot
  for step in [:4096] do
    let (tx, result) ← StructuralIntern.ensure (Transaction.begin snapshot) input
    snapshot ← tx.commit
    if let some canonical := result then return (snapshot, canonical, step + 1)
  throw (IO.userError "small structural interning fixture failed to finish")

def testBytes (count : Nat) : ByteArray :=
  ByteArray.mk ((List.range count).toArray.map fun n => UInt8.ofNat (n % 251))

def internBytes (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let bytes := testBytes 8197
    let a ← GraphCodec.writeBytes {store with blockBytes := 1024} bytes
    let b ← GraphCodec.writeBytes {store with blockBytes := 1536} bytes
    check (a != b) "structural byte fixture has identical physical layouts"
    let (snapshot, first, _) ← intern (← db.snapshot) ⟨.bytes, a⟩
    let (snapshot, second, steps) ← intern snapshot ⟨.bytes, b⟩
    check (first == second && steps > 10) "different chunk layouts did not reuse the same checked byte key"
    let digest := StructuralHash.reference bytes.data.toList
    let page1 := StructuralHash.feed StructuralHash.start (bytes.extract 0 17).data.toList
    let page2 := StructuralHash.feed page1 (bytes.extract 17 5000).data.toList
    let page3 := StructuralHash.feed page2 (bytes.extract 5000 bytes.size).data.toList
    check (StructuralHash.finish page3 == digest && digest.bytes == bytes.size)
      "logical hash pages depend on source partition boundaries"
    let before := snapshot.head
    let (replay, key) ← StructuralIntern.ensure (Transaction.begin snapshot) ⟨.bytes, b⟩
    check (key == some first && (← replay.commit).head == before)
      "already interned bytes rewrote progress or changed their key"
    let empty ← GraphCodec.writeBytes store ByteArray.empty
    let (_, key, _) ← intern (← db.snapshot) ⟨.bytes, empty⟩
    check (key == empty) "empty structural byte stream did not finish"
    IO.println "PASS structural bytes: 8 KiB content across distinct layouts and restartable steps, logical-page hash invariance, stable replay and empty input"

def collisionAndNewMatch (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let bytes := "structural collision fixture".toUTF8
    let different := "structural collision fixturE".toUTF8
    let a ← GraphCodec.writeBytes {store with blockBytes := 7} bytes
    let b ← GraphCodec.writeBytes {store with blockBytes := 5} different
    check (a.bytes == b.bytes) "collision fixture sizes differ"
    let digest := StructuralHash.reference bytes.data.toList
    -- Inject a deliberately colliding nomination; no digest-injectivity
    -- assumption may let the different last byte become shared authority.
    let falseCandidate ← store.put (StructuralIntern.Bucket.encode ⟨digest, b, none⟩)
    let seeded ← (← (Transaction.begin (← db.snapshot)).tableSet StructuralIntern.bytesTable
      (StructuralIntern.bucketKey digest) (some falseCandidate)).commit
    let (snapshot, canonical, _) ← intern seeded ⟨.bytes, a⟩
    check (canonical == a && canonical != b) "hash nomination merged unequal bytes"
    rejects (StructuralIntern.publish (Transaction.begin snapshot) ⟨.bytes, a⟩ b) "canonical identity changed"
    let some head ← snapshot.tableGet StructuralIntern.bytesTable (StructuralIntern.bucketKey digest) |
      throw (IO.userError "checked byte bucket is missing")
    let entry ← IO.ofExcept (StructuralIntern.Bucket.decode (← store.get head))
    check (entry.value == a && entry.tail == some falseCandidate) "collision handling lost a bucket member"
    let fresh := "a new matching source arrives during a suspended miss".toUTF8
    let first ← GraphCodec.writeBytes {store with blockBytes := 9} fresh
    let later ← GraphCodec.writeBytes {store with blockBytes := 13} fresh
    let input : StructuralIntern.Input := ⟨.bytes, first⟩
    let mut paused ← db.snapshot
    let mut reached := false
    for _ in [:128] do
      let (tx, result) ← StructuralIntern.ensure (Transaction.begin paused) input
      paused ← tx.commit
      check result.isNone "new-match fixture finished before the intended suspension"
      let some ref ← paused.tableGet StructuralIntern.progressTable input.key | continue
      let job ← IO.ofExcept (StructuralIntern.Job.decode (← store.get ref))
      let some byteRef := job.bytes | continue
      let byteJob ← IO.ofExcept (StructuralIntern.BytesJob.decode (← store.get byteRef))
      match byteJob.phase with
      | .probing _ none none none => reached := true; break
      | _ => pure ()
    check reached "new-match fixture did not suspend after a negative membership read"
    let (updated, winner, _) ← intern paused ⟨.bytes, later⟩
    let (after, resumed, _) ← intern updated input
    check (winner == later && resumed == winner && resumed != first)
      "resumed negative lookup missed a newly matching byte stream"
    let wrong := {input with reference := {input.reference with height := input.reference.height + 1}}
    rejects (StructuralIntern.lookup (Transaction.begin after) wrong) "mapping request changed"
    let empty ← store.put (.data ByteArray.empty)
    let metadata ← store.put (.record "not-a-byte-stream" [])
    let badEmpty ← store.put (StructuralIntern.Bucket.encode ⟨Freshness.initial, metadata, none⟩)
    let bad ← (← (Transaction.begin after).tableSet StructuralIntern.bytesTable
      (StructuralIntern.bucketKey Freshness.initial) (some badEmpty)).commit
    rejects (intern bad ⟨.bytes, empty⟩) "empty structural candidate is not a byte stream"
    check ((← StructuralIntern.lookup (Transaction.begin (← db.snapshot)) ⟨.bytes, empty⟩).isNone)
      "invalid zero-byte candidate created structural authority"
    IO.println "PASS structural collisions/dependencies: unequal candidates stay distinct, late new matches are rechecked, canonical mappings stay immutable, full keys and zero-byte candidate types are validated"

def structuralCongruence (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let a := Value.text "same logical bytes across layouts"
    let b := Value.text "same logical bytes across layoutS"
    let wrap := fun (authority : Authority) (value : Value) => Value.applyList .receipt [(authority, value)]
    let cases := [a, a, b, wrap .exact a, wrap .exact a, wrap .exact b,
      wrap .semantic a, wrap .semantic a, wrap .semantic b]
    let scope ← store.put (.record "structural-congruence-scope" [])
    let roots ← cases.toArray.mapIdxM fun index value => do
      let ref ← GraphCodec.writeValue {store with blockBytes := if index % 2 == 0 then 5 else 7} (← IO.mkRef {}) value
      pure (Node.mk .value ref)
    let mut todo := roots.toList
    let mut nodes : List Node := []
    while !todo.isEmpty do
      let node :: rest := todo | break
      todo := rest
      if nodes.contains node then continue
      nodes := node :: nodes
      todo := (← CongruenceIndex.frame store node).dependencies ++ todo
    check (nodes.length < 64) "structural congruence fixture grew beyond its node budget"
    let mut snapshot ← db.snapshot
    let mut registered := 0
    for node in roots do
      let (next, added) ← admitRoot snapshot scope node
      snapshot := next
      registered := registered + added
    check (registered == nodes.length) "structural source admission lost or duplicated a native frame"
    let mut edges := []
    for stage in [:2] do
      if stage == 1 then
        snapshot ← join snapshot scope roots[0]! roots[2]!
        edges := [← IO.ofExcept (checkedEdge a b)]
      snapshot := (← close snapshot scope).1
      let some expected := QuotientBuilder.build? cases edges [] |
        throw (IO.userError "structural reference quotient rejected the fixture")
      let representatives ← roots.mapM (rootAt snapshot scope)
      for i in [:cases.length] do
        for j in [:cases.length] do
          check ((representatives[i]!.node == representatives[j]!.node) ==
            expected.toEquality.same cases[i]! cases[j]!)
            s!"structural interning/full quotient differs at {stage},{i},{j}"
      check (representatives[3]!.node == representatives[4]!.node &&
        representatives[3]!.node != representatives[5]!.node)
        "Exact identity followed physical layout or semantic Union"
    IO.println "PASS structural/congruence integration: 162 full-quotient comparisons across physical layouts, automatic byte aliases, Exact identity and semantic-only substitution"

def interningJob (snapshot : Snapshot) (input : StructuralIntern.Input) : IO (Option StructuralIntern.Job) := do
  let some ref ← snapshot.tableGet StructuralIntern.progressTable input.key | return none
  some <$> IO.ofExcept (StructuralIntern.Job.decode (← snapshot.db.objects.store.get ref))

def structuralRecoveryChild (directory marker : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let mut snapshot ← db.snapshot
    let some input ← snapshot.get "structural-recovery-input" | throw (IO.userError "missing structural recovery input")
    let request : StructuralIntern.Input := ⟨.bytes, input⟩
    for _ in [:256] do
      let (tx, result) ← StructuralIntern.ensure (Transaction.begin snapshot) request
      snapshot ← tx.commit
      if result.isSome then break
      let some job ← interningJob snapshot request | continue
      let some bytes := job.bytes | continue
      let bytes ← IO.ofExcept (StructuralIntern.BytesJob.decode (← db.objects.store.get bytes))
      match bytes.phase with
      | .hashing digest _ (some _) =>
        if digest.bytes ≥ 4096 then
          let staged := marker.withExtension "pending"
          IO.FS.writeFile staged (toJson job).compress
          IO.FS.rename staged marker
          repeat IO.sleep 1000
      | _ => pure ()
    throw (IO.userError "structural fixture did not suspend after a complete logical page")

def structuralRecovery (directory : System.FilePath) : IO Unit := do
  let source := directory / "source"
  let input ← Database.withOpen source fun db => do
    let input ← GraphCodec.writeBytes {db.objects.store with blockBytes := 1024} (testBytes 8197)
    let _ ← (← (Transaction.begin (← db.snapshot)).set "structural-recovery-input" (some input)).commit
    pure (StructuralIntern.Input.mk .bytes input)
  let marker := directory / "structural-ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["structural-interrupt", source.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned structural child did not save a completed logical page"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not stop owned structural child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected : StructuralIntern.Job ← IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen source fun db => do
    let before ← db.snapshot
    let some resumed ← interningJob before input | throw (IO.userError "structural checkpoint disappeared after SIGKILL")
    check ((toJson resumed).compress == (toJson expected).compress) "structural restart lost its prefix or worklist"
    let unrelated ← (← (Transaction.begin before).setCount "structural-unrelated" 1).commit
    let (tx, result) ← StructuralIntern.ensure (Transaction.begin unrelated) input
    check result.isNone "interrupted structural input prematurely completed"
    rejects (tx.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "structural publication interrupted")) "structural publication interrupted"
    check ((← db.head) == unrelated.head) "unpublished structural prefix escaped its transaction"
    let bad := {expected with source := "foreign-source"}
    let injected ← StructuralIntern.save (Transaction.begin unrelated) bad
    rejects (StructuralIntern.ensure injected input) "job source or request changed"
    let (after, canonical, _) ← intern unrelated input
    check (canonical == input.reference && (← interningJob after input).isNone)
      "resumed structural input lost its result or retained finished progress"
  IO.println "PASS structural recovery: actual SIGKILL after a saved logical page, exact prefix/worklist resume, unrelated-head reuse, interrupted publication and foreign-source rejection"

def structuralFormatGuard (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let fixture ← prepare db
    let legacy ← db.objects.store.put (.record "previous-signature-cache" [])
    let tx ← (Transaction.begin fixture.snapshot).tableSet
      (CongruenceWorker.signaturesTable fixture.scope) "legacy" (some legacy)
    let saved ← tx.commit
    rejects (CongruenceWorker.tick (Transaction.begin saved) fixture.scope) "explicit structural-key rebuild"
    check ((← db.head) == saved.head && (← saved.tableGet (CongruenceWorker.signaturesTable fixture.scope) "legacy") == some legacy)
      "format rejection overwrote legacy signatures or the active queue"
    IO.println "PASS structural format guard: old physical-literal cache cannot become a completed structural closure; original head and work remain intact"

def termJob (snapshot : Snapshot) (scope : ObjectRef) (request : Node) : IO (Option NativeTerms.Job) := do
  let some ref ← snapshot.tableGet (NativeTerms.progressTable scope) (CongruenceIndex.nodeKey request) |
    return none
  some <$> IO.ofExcept (NativeTerms.Job.decode (← snapshot.db.objects.store.get ref))

def termCheckpoint (snapshot : Snapshot) (scope : ObjectRef) (request : Node) :
    IO (Snapshot × NativeTerms.Job) := do
  let mut snapshot := snapshot
  for _ in [:512] do
    let (tx, event) ← NativeTerms.tick (Transaction.begin snapshot) scope request
    check (event != .ready) "native admission completed before its checkpoint"
    snapshot ← tx.commit
    let some job ← termJob snapshot scope request | continue
    if job.resolution.any (fun state => state.roots.completed.length == 1) then return (snapshot, job)
  throw (IO.userError "native admission did not suspend after its first resolved child")

def termsDAG (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let scope ← store.put (.record "native-terms-dag" [])
    let atom ← GraphCodec.writeValue store (← IO.mkRef {}) (.text "shared descendant")
    let mut value := atom
    for _ in [:12] do
      value ← NativeWrite.writeRelation store .all [(.semantic, value), (.semantic, value)]
    let request : Node := ⟨.value, value⟩
    let start ← db.snapshot
    check (!(← NativeTerms.advance db scope request 0 1000).ready &&
      !(← NativeTerms.advance db scope request 64 0).ready && (← db.head) == start.head)
      "zero scheduling budget changed source admission or claimed completion"
    let (after, count) ← admitRoot start scope request
    check (count == 38 && (← NativeTerms.known (Transaction.begin after) scope request))
      "shared DAG traversal expanded repeated subtrees or missed a native frame"
    let ready ← NativeTerms.advance db scope request 1 1000
    check (ready.ready && ready.ticks == 1 && ready.registered == 0 && (← db.head) == after.head)
      "completed request traversed its source again"
    let tail ← NativeWrite.writeRelation store .receipt [(.semantic, value)]
    let (next, added) ← admitRoot after scope ⟨.value, tail⟩
    check (added == 2 && (← termJob next scope request).isNone)
      "new parent re-registered old descendants or retained completed work"
    -- Registered terms still need signature processing. A term receipt is
    -- never a semantic fixed-point or absence certificate.
    let (_, pending) ← CongruenceIndex.next (Transaction.begin next) scope
    check (pending != .empty) "source admission discarded congruence work"
    IO.println "PASS native admission DAG: 12 shared layers, 38 unique frames, two-frame new-parent delta, one-tick replay, durable work and zero/time budgets"

def termsGuards (directory : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let store := db.objects.store
    let scope ← store.put (.record "native-terms-guards" [])
    let source ← GraphCodec.writeValue store (← IO.mkRef {})
      (.applyList .all [.semantic (.text "first"), .semantic (.text "second")])
    let request : Node := ⟨.value, source⟩
    let first ← (← UnionFind.admit (Transaction.begin (← db.snapshot)) scope request).commit
    check (!(← NativeTerms.known (Transaction.begin first) scope request))
      "forest member alone was accepted as subtree completeness"
    let early ← NativeTerms.prepend store [.finish request] none
    let injected ← NativeTerms.save (Transaction.begin first) ⟨first.head.identity, scope, request, early, none⟩
    rejects (NativeTerms.tick injected scope request) "child registration is incomplete"
    check ((← db.head) == first.head) "invalid traversal changed the source head"
    let (paused, job) ← termCheckpoint first scope request
    let unrelated ← (← (Transaction.begin paused).setCount "unrelated-term-work" 1).commit
    let (continued, event) ← NativeTerms.tick (Transaction.begin unrelated) scope request
    check (event != .restarted && event != .ready) "unrelated write invalidated native source progress"
    rejects (continued.commit fun boundary => do
      if boundary == .ready then throw (IO.userError "native terms publication interrupted"))
      "native terms publication interrupted"
    check ((← db.head) == unrelated.head && (← termJob (← db.snapshot) scope request) == some job)
      "unpublished admission partially acknowledged a source frame"
    let foreignJob ← NativeTerms.save (Transaction.begin unrelated) {job with source := "other-source"}
    rejects (NativeTerms.tick foreignJob scope request) "checkpoint source, scope or request changed"
    let changedRequest := {request with reference := {request.reference with height := request.reference.height + 1}}
    rejects (NativeTerms.tick (Transaction.begin unrelated) scope changedRequest) "checkpoint source, scope or request changed"
    let otherScope ← store.put (.record "different-native-terms-scope" [])
    let foreignScope ← (Transaction.begin unrelated).tableSet (NativeTerms.progressTable otherScope)
      (CongruenceIndex.nodeKey request) (← unrelated.tableGet (NativeTerms.progressTable scope)
        (CongruenceIndex.nodeKey request))
    rejects (NativeTerms.tick foreignScope otherScope request) "checkpoint source, scope or request changed"
    let extra : Node := ⟨.value, ← GraphCodec.writeValue store (← IO.mkRef {}) (.text "new member")⟩
    let changed ← (← UnionFind.admit (Transaction.begin unrelated) scope extra).commit
    let (restarted, event) ← NativeTerms.tick (Transaction.begin changed) scope request
    check (event == .restarted) "changed forest reused an obsolete root lookup"
    let restarted ← restarted.commit
    let some resumed ← termJob restarted scope request | throw (IO.userError "restart lost source work")
    check (resumed.todo == job.todo && resumed.resolution.isNone)
      "forest change restarted completed source traversal"
    let (complete, count) ← admitRoot restarted scope request
    check (count ≤ 3) "resume repeated registrations completed before suspension"
    let altered := {request with reference := {request.reference with height := request.reference.height + 1}}
    rejects (NativeTerms.known (Transaction.begin complete) scope altered) "receipt binding changed"
    let missing ← (Transaction.begin complete).tableSet (CongruenceIndex.termsTable scope)
      (CongruenceIndex.nodeKey request) none
    rejects (NativeTerms.known missing scope request) "registration is missing"
    let missingForest ← (Transaction.begin complete).set (UnionFind.scopeKey scope) none
    rejects (NativeTerms.known missingForest scope request) "forest member is missing"
    IO.println "PASS native admission guards: incomplete children, bound source/scope/request, unchanged-source reuse, changed-forest restart, atomic publication and missing/corrupt completion witnesses"

def termsRecoveryChild (directory marker : System.FilePath) : IO Unit :=
  Database.withOpen directory fun db => do
    let before ← db.snapshot
    let some scope ← before.get "native-terms-test-scope" | throw (IO.userError "missing native terms scope")
    let some ref ← before.get "native-terms-test-request" | throw (IO.userError "missing native terms request")
    let request ← IO.ofExcept (Node.decode (← db.objects.store.get ref))
    let (_, job) ← termCheckpoint before scope request
    let staged := marker.withExtension "pending"
    IO.FS.writeFile staged (toJson job).compress
    IO.FS.rename staged marker
    repeat IO.sleep 1000

def termsRecovery (directory : System.FilePath) : IO Unit := do
  let source := directory / "source"
  let (scope, request) ← Database.withOpen source fun db => do
    let scope ← db.objects.store.put (.record "native-terms-recovery-scope" [])
    let root ← GraphCodec.writeValue db.objects.store (← IO.mkRef {})
      (.applyList .all [.semantic (.text "first"), .semantic (.text "second")])
    let request : Node := ⟨.value, root⟩
    let tx ← (Transaction.begin (← db.snapshot)).set "native-terms-test-scope" (some scope)
    let tx ← tx.set "native-terms-test-request" (some (← db.objects.store.put request.encode))
    let _ ← tx.commit
    pure (scope, request)
  let marker := directory / "native-terms-ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["terms-interrupt", source.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned native admission child did not publish its checkpoint"
    let stopped ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (stopped.exitCode == 0) "could not stop owned native admission child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected : NativeTerms.Job ← IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen source fun db => do
    let before ← db.snapshot
    check ((← termJob before scope request) == some expected) "SIGKILL lost native source or root-lookup progress"
    let (complete, added) ← admitRoot before scope request
    check (added ≤ 3 && (← termJob complete scope request).isNone &&
      (← NativeTerms.known (Transaction.begin complete) scope request))
      "native source recovery lost registration, duplicated old work or retained completed progress"
    let (closed, _) ← close complete scope
    check ((← rootAt closed scope request).origin == request) "resumed source cannot participate in congruence"
  IO.println "PASS native admission recovery: actual SIGKILL during a persisted child-root lookup, exact stack/prefix recovery and completed congruence after reopen"

def run : IO Unit := do
  TestResources.requireFixture 32768 192
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    affected (directory / "affected")
    closure (directory / "closure")
    guards (directory / "guards")
    recovery (directory / "recovery")
    signatureOwnership (directory / "signatures")
    workerChanges (directory / "worker-changes")
    workerRecovery (directory / "worker-recovery")
    cyclicChanges (directory / "cyclic")
    internBytes (directory / "intern-bytes")
    collisionAndNewMatch (directory / "intern-collisions")
    structuralCongruence (directory / "structural-congruence")
    structuralRecovery (directory / "structural-recovery")
    structuralFormatGuard (directory / "structural-format")
    termsDAG (directory / "terms-dag")
    termsGuards (directory / "terms-guards")
    termsRecovery (directory / "terms-recovery")
  finally IO.FS.removeDirAll directory

def runTerms : IO Unit := do
  TestResources.requireFixture 32768 192
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    termsDAG (directory / "dag")
    termsGuards (directory / "guards")
    termsRecovery (directory / "recovery")
  finally IO.FS.removeDirAll directory
end CongruenceIndexTests

def main (args : List String) : IO Unit := do
  match args with
  | [] => CongruenceIndexTests.run
  | ["terms"] => CongruenceIndexTests.runTerms
  | ["interrupt", directory, marker] => CongruenceIndexTests.recoveryChild directory marker
  | ["worker-interrupt", directory, marker] => CongruenceIndexTests.workerRecoveryChild directory marker
  | ["structural-interrupt", directory, marker] => CongruenceIndexTests.structuralRecoveryChild directory marker
  | ["terms-interrupt", directory, marker] => CongruenceIndexTests.termsRecoveryChild directory marker
  | _ => throw (IO.userError "unexpected congruence test arguments")
