module

public import Eggshell.DB.CongruenceIndex
public import Eggshell.DB.SignatureModel

@[expose] public section
namespace Eggshell.DB.CongruenceWorker
open Lean Storage
open UnionFind (Node Root)
open CongruenceIndex (Frame Ticket)

def signaturesTable (scope : ObjectRef) : String :=
  (toJson ("congruence.signatures.v1", scope.id)).compress
def latestTable (scope : ObjectRef) : String :=
  (toJson ("congruence.latest-signatures.v1", scope.id)).compress
def progressKey (scope : ObjectRef) : String :=
  (toJson ("congruence.worker.v1", scope.id)).compress
def signatureKey (kind : UnionFind.Kind) (signature : ObjectRef) : String :=
  (toJson (kind, signature.id)).compress

def formatKey (scope : ObjectRef) : String := (toJson ("congruence.worker-format", scope.id)).compress

/-- Literal-key semantics changed with structural interning. An old local
signature cache is not silently accepted as a completed new closure. The
scope's old work remains intact for explicit rebuild/migration. -/
def requireFormat (tx : Transaction) (scope : ObjectRef) : IO Transaction := do
  let expected := Object.record
    (toJson ("eggshell.congruence.structural-literals.v2", tx.base.head.identity, scope)).compress []
  if let some ref ← tx.get (formatKey scope) then
    unless (← tx.base.db.objects.store.get ref) == expected do
      throw (IO.userError "congruence worker format or scope changed; explicit migration required")
    return tx
  unless (← tx.get (tableKey (signaturesTable scope))).isNone &&
      (← tx.get (tableKey (latestTable scope))).isNone && (← tx.get (progressKey scope)).isNone do
    throw (IO.userError "old congruence worker requires explicit structural-key rebuild")
  tx.set (formatKey scope) (some (← tx.base.db.objects.store.put expected))

structure Nomination where
  scope : ObjectRef
  node : Node
  signature : ObjectRef
  deriving Repr, DecidableEq, ToJson, FromJson

def Nomination.encode (entry : Nomination) : Object :=
  .record (toJson ("eggshell.congruence.signature.v2", entry)).compress
    [entry.node.reference, entry.signature]

def Nomination.decode (object : Object) : Except String Nomination := do
  let .record metadata dependencies := object | throw "invalid congruence signature row"
  let (format, entry) : String × Nomination ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.congruence.signature.v2" && entry.scope.valid &&
      dependencies == [entry.node.reference, entry.signature] do
    throw "invalid congruence signature dependencies"
  pure entry

def latest (tx : Transaction) (scope : ObjectRef) (node : Node) : IO (Option Nomination) := do
  let some ref ← tx.tableGet (latestTable scope) (CongruenceIndex.nodeKey node) | return none
  let entry ← IO.ofExcept (Nomination.decode (← tx.base.db.objects.store.get ref))
  unless entry.scope == scope && entry.node == node do
    throw (IO.userError "congruence signature owner changed")
  pure (some entry)

/-- A point lookup nominates just one owner. Full key metadata is checked;
the native signature and the owner's current dependencies are checked by the
worker before any equality is admitted. A miss is not semantic inequality. -/
def witness (tx : Transaction) (scope : ObjectRef) (kind : UnionFind.Kind)
    (signature : ObjectRef) : IO (Option Node) := do
  let some ref ← tx.tableGet (signaturesTable scope) (signatureKey kind signature) | return none
  let entry ← IO.ofExcept (Nomination.decode (← tx.base.db.objects.store.get ref))
  unless entry.scope == scope && entry.node.kind == kind && entry.signature == signature do
    throw (IO.userError "congruence signature key changed")
  pure (some entry.node)

/-- Sparse implementation of SignatureModel.Index.install. Removal is
conditional on current ownership, so an older owner cannot delete its
replacement. Only two signature keys and one reverse row can change. -/
def install (tx : Transaction) (scope : ObjectRef) (node : Node)
    (signature : ObjectRef) : IO Transaction := do
  CongruenceIndex.requireScope tx scope
  let tx ← requireFormat tx scope
  unless ← CongruenceIndex.member tx scope node do
    throw (IO.userError "signature owner is not a registered term")
  let _ ← IO.ofExcept (CongruenceIndex.decode node.kind (← tx.base.db.objects.store.get signature))
  let mut tx := tx
  if let some old ← latest tx scope node then
    if old.signature != signature then
      if SignatureModel.owns (← witness tx scope node.kind old.signature) node then
        tx ← tx.tableSet (signaturesTable scope) (signatureKey node.kind old.signature) none
  let entry ← tx.base.db.objects.store.put (Nomination.encode ⟨scope, node, signature⟩)
  tx ← tx.tableSet (latestTable scope) (CongruenceIndex.nodeKey node) (some entry)
  tx.tableSet (signaturesTable scope) (signatureKey node.kind signature) (some entry)

/-- At most two completed roots and one suspended walk, regardless of the
number of registered terms, aliases, arguments or clients. The same bounded
resolver serves frame dependencies and the two eventual union operands. -/
inductive Roots where
  | start (pending : Option UnionFind.Job := none)
  | one (first : Root) (pending : Option UnionFind.Job := none)
  | two (first second : Root)
  deriving Repr, DecidableEq, ToJson, FromJson

def Roots.completed : Roots → List Root
  | .start _ => []
  | .one first _ => [first]
  | .two first second => [first, second]

def Roots.pending : Roots → Option UnionFind.Job
  | .start job | .one _ job => job
  | .two .. => none

def Roots.accept : Roots → Root → Except String Roots
  | .start _, root => .ok (.one root)
  | .one first _, root => .ok (.two first root)
  | .two .., _ => .error "congruence root result exceeds the frame arity"

def Roots.suspend : Roots → UnionFind.Job → Except String Roots
  | .start _, job => .ok (.start (some job))
  | .one first _, job => .ok (.one first (some job))
  | .two .., _ => .error "congruence root continuation exceeds the frame arity"

theorem roots_bounded (roots : Roots) : roots.completed.length ≤ 2 := by
  cases roots <;> simp [Roots.completed]

theorem accept_prefix (before after : Roots) (root : Root)
    (accepted : before.accept root = .ok after) :
    after.completed = before.completed ++ [root] ∧ after.pending = none := by
  cases before <;> simp only [Roots.accept, Except.ok.injEq, reduceCtorEq] at accepted
  all_goals cases accepted <;> simp [Roots.completed, Roots.pending]

theorem suspend_keeps_prefix (before after : Roots) (job : UnionFind.Job)
    (accepted : before.suspend job = .ok after) :
    after.completed = before.completed ∧ after.pending = some job := by
  cases before <;> simp only [Roots.suspend, Except.ok.injEq, reduceCtorEq] at accepted
  all_goals cases accepted <;> simp [Roots.completed, Roots.pending]

def resolve (tx : Transaction) (scope : ObjectRef) (requests : List Node)
    (roots : Roots) : IO Roots := do
  unless requests.length ≤ 2 && roots.completed.length ≤ requests.length do
    throw (IO.userError "invalid congruence root requests")
  for (request, root) in requests.zip roots.completed do
    unless root.origin == request do throw (IO.userError "congruence root request changed")
    let header ← UnionFind.requireBinding tx.base.head tx.base.db.objects.store tx.get scope root.binding
    UnionFind.requireRoot tx.base.db.objects.store header root
  let remaining := requests.drop roots.completed.length
  let request :: _ := remaining | do
    unless roots.pending.isNone do throw (IO.userError "unexpected completed-root continuation")
    return roots
  let job ← match roots.pending with
    | some job => pure job
    | none => UnionFind.startWith tx.base.head tx.get scope request
  let page ← UnionFind.advanceWith tx.base.head tx.base.db.objects.store tx.get scope request job 1
  match page.result with
  | .pending job => IO.ofExcept (roots.suspend job)
  | .root root => IO.ofExcept (roots.accept root)

inductive Phase where
  | subject (roots : Roots)
  | candidate (signature : ObjectRef) (node : Node) (roots : Roots)
  | merge (signature : ObjectRef) (node : Node) (roots : Roots)
  deriving Repr, DecidableEq, ToJson, FromJson

structure Job where
  ticket : Ticket
  binding : UnionFind.Binding
  phase : Phase
  deriving Repr, DecidableEq, ToJson, FromJson

def Job.dependencies (job : Job) : List ObjectRef :=
  job.ticket.reference :: match job.phase with
    | .subject _ => []
    | .candidate signature node _ | .merge signature node _ => [signature, node.reference]

theorem job_fanout (job : Job) : job.dependencies.length ≤ 3 := by
  cases phase : job.phase <;> simp [Job.dependencies, phase]

/-- The old forest header is a validation token in metadata, not a retained
historical graph. Only the active term/candidate/signature are dependencies.
A newer forest restarts this active term, never acknowledges unfinished work. -/
def Job.encode (job : Job) : Object :=
  .record (toJson ("eggshell.congruence.worker.v2", job)).compress job.dependencies

def Job.decode (object : Object) : Except String Job := do
  let .record metadata dependencies := object | throw "invalid congruence worker checkpoint"
  let (format, job) : String × Job ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.congruence.worker.v2" && dependencies == job.dependencies do
    throw "invalid congruence worker checkpoint dependencies"
  pure job

def save (tx : Transaction) (scope : ObjectRef) (job : Job) : IO Transaction := do
  tx.set (progressKey scope) (some (← tx.base.db.objects.store.put job.encode))

def beginJob (tx : Transaction) (scope : ObjectRef) (ticket : Ticket) : IO Job := do
  let binding : UnionFind.Binding := ⟨tx.base.head.identity, scope, ← tx.get (UnionFind.scopeKey scope)⟩
  pure ⟨ticket, binding, .subject (.start none)⟩

def Job.forTicket (job : Job) (ticket : Ticket) : Bool := CongruenceIndex.acknowledges job.ticket ticket

theorem job_ticket_exact (job : Job) (ticket : Ticket) :
    job.forTicket ticket = true ↔ job.ticket = ticket :=
  CongruenceIndex.acknowledges_exact job.ticket ticket

def finish (tx : Transaction) (scope : ObjectRef) (ticket : Ticket)
    (signature : ObjectRef) : IO Transaction := do
  let tx ← install tx scope ticket.node signature
  let tx ← tx.set (progressKey scope) none
  CongruenceIndex.acknowledge tx scope ticket

inductive Event where
  | idle | branch | working | restarted
  | processed (ticket : Ticket) (merged : Bool)
  deriving Repr, DecidableEq

/-- One transition advances at most one parent-walk step, retaining at most two
completed roots. It never enumerates a signature bucket or all terms. All
derived unions, reverse-use notifications, signature updates and completion
acknowledgements are published by the caller in the same transaction. -/
def tick (tx : Transaction) (scope : ObjectRef) : IO (Transaction × Event) := do
  let tx ← requireFormat tx scope
  let (tx, next) ← CongruenceIndex.next tx scope
  match next with
  | .empty =>
    unless (← tx.get (progressKey scope)).isNone do
      throw (IO.userError "congruence checkpoint has no active task")
    pure (tx, .idle)
  | .branch => pure (tx, .branch)
  | .parent ticket =>
    let store := tx.base.db.objects.store
    let job ← match ← tx.get (progressKey scope) with
      | none => beginJob tx scope ticket
      | some ref => IO.ofExcept (Job.decode (← store.get ref))
    unless job.forTicket ticket && job.binding.source == tx.base.head.identity && job.binding.scope == scope do
      throw (IO.userError "congruence worker task binding changed")
    unless job.binding.agrees tx.base.head.identity scope (← tx.get (UnionFind.scopeKey scope)) do
      return (← save tx scope (← beginJob tx scope ticket), .restarted)
    match job.phase with
    | .subject roots =>
      let (tx, frame) ← CongruenceIndex.canonicalFrame tx ticket.node
      let some frame := frame | return (← save tx scope job, .working)
      let roots ← resolve tx scope frame.dependencies roots
      if roots.completed.length < frame.dependencies.length then
        return (← save tx scope {job with phase := .subject roots}, .working)
      let signature ← CongruenceIndex.normalized tx scope frame roots.completed
      let signature ← store.put signature.encode
      match ← witness tx scope ticket.node.kind signature with
      | none => pure (← finish tx scope ticket signature, .processed ticket false)
      | some candidate =>
        if candidate == ticket.node then
          return (← finish tx scope ticket signature, .processed ticket false)
        unless ← CongruenceIndex.member tx scope candidate do
          throw (IO.userError "congruence signature witness is unregistered")
        pure (← save tx scope {job with phase := .candidate signature candidate (.start none)}, .working)
    | .candidate signature candidate roots =>
      let (tx, frame) ← CongruenceIndex.canonicalFrame tx candidate
      let some frame := frame | return (← save tx scope job, .working)
      let roots ← resolve tx scope frame.dependencies roots
      if roots.completed.length < frame.dependencies.length then
        return (← save tx scope {job with phase := .candidate signature candidate roots}, .working)
      let current ← CongruenceIndex.normalized tx scope frame roots.completed
      let expected ← IO.ofExcept (CongruenceIndex.decode ticket.node.kind (← store.get signature))
      if current ≠ expected then
        -- A stale nomination is replaced, not trusted. Its changed parent
        -- is already in the reverse-use worklist. Conditional old-key
        -- removal will preserve this replacement when that parent resumes.
        return (← finish tx scope ticket signature, .processed ticket false)
      pure (← save tx scope {job with phase := .merge signature candidate (.start none)}, .working)
    | .merge signature candidate roots =>
      let roots ← resolve tx scope [ticket.node, candidate] roots
      match roots with
      | .two left right =>
        let (tx, joined) ← CongruenceIndex.link tx scope left right
        -- A cyclic congruence can change this term's own dependencies.
        -- link has already re-enqueued every affected parent atomically;
        -- the pre-union signature remains only a nomination until revisited.
        pure (← finish tx scope ticket signature, .processed ticket joined.isSome)
      | _ => pure (← save tx scope {job with phase := .merge signature candidate roots}, .working)

structure Page (budget : Nat) where
  ticks : Nat
  bounded : ticks ≤ budget
  idle : Bool

/-- Commit every bounded transition before attempting the next one. The
time budget is a scheduling deadline between transitions, not a promise
about OS IO latency; reaching it leaves durable unfinished work. -/
def advance (db : Database) (scope : ObjectRef) (budget : Nat := 64)
    (milliseconds : Nat := 25) : IO (Page budget) := do
  unless budget ≤ 256 do throw (IO.userError "congruence transition budget exceeds 256")
  let deadline := (← IO.monoMsNow) + milliseconds
  let mut page : Page budget := ⟨0, by omega, false⟩
  for _ in [:budget] do
    if (← IO.monoMsNow) ≥ deadline then break
    if room : page.ticks < budget then
      let (tx, event) ← tick (Transaction.begin (← db.snapshot)) scope
      let _ ← tx.commit
      page := ⟨page.ticks + 1, by omega, event == .idle⟩
      if page.idle then break
  pure page

theorem page_bounded (page : Page budget) : page.ticks ≤ budget := page.bounded

end Eggshell.DB.CongruenceWorker
