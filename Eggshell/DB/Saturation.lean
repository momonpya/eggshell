module

public import Eggshell.DB.Delta
public import Eggshell.DB.Tables
public import Eggshell.Storage.Sequence
public import Eggshell.DB.ForeignStack
public import Eggshell.DB.SaturationModel
public import Eggshell.DB.ReadView
public import Eggshell.DB.Revocation

public section
namespace Eggshell.DB.Saturation
open Lean Storage

def rulesTable (scope : String) : String := (toJson ("rules", scope)).compress
def reverseTable (scope : String) (premise : ObjectRef) : String :=
  (toJson ("rule-users", scope, premise.id)).compress
def axiomsTable (scope : String) : String := (toJson ("rule-axioms", scope)).compress
def revokedTable (scope : String) : String := (toJson ("revoked-rules", scope)).compress

structure StoredRule where
  premises : ObjectRef
  conclusion : ObjectRef

def StoredRule.encode (rule : StoredRule) : Object :=
  .record "eggshell.rule.v1" [rule.premises, rule.conclusion]

def StoredRule.decode : Object → Except String StoredRule
  | .record "eggshell.rule.v1" [premises, conclusion] => .ok ⟨premises, conclusion⟩
  | _ => .error "invalid saturation rule"

theorem rule_roundtrip (rule : StoredRule) : StoredRule.decode rule.encode = .ok rule := by
  cases rule; rfl

/-- Rules and their reverse dependencies are atomically published together.
An unchanged rule is idempotent. A new rule changes the scope's membership
root even if all of its premises existed before the rule was introduced. -/
def writeRule (store : ObjectStore) (rule : Delta.Rule ObjectRef) : IO ObjectRef := do
  let premises ← Sequence.write store rule.premises
  store.put (StoredRule.encode ⟨premises, rule.conclusion⟩)

def insertRule (tx : Transaction) (scope : String) (rule : Delta.Rule ObjectRef) : IO Transaction := do
  let ref ← writeRule tx.base.db.objects.store rule
  if ← Revocation.contains tx (revokedTable scope) ref then
    throw (IO.userError "this rule was retracted; a new authority revision is required")
  if (← tx.tableGet (rulesTable scope) ref.id).isSome then return tx
  let mut tx ← tx.tableSet (rulesTable scope) ref.id (some ref)
  if rule.premises.isEmpty then
    tx ← tx.tableSet (axiomsTable scope) ref.id (some ref)
  for premise in rule.premises do
    tx ← tx.tableSet (reverseTable scope premise) ref.id (some ref)
  pure tx

/-- Rule retraction updates reverse dependencies atomically. Existing demand
snapshots retain their historical meaning; evaluating the current scope must
observe the changed rule-table root and start a new demanded closure. -/
def retractRule (tx : Transaction) (scope : String) (ref : ObjectRef) : IO Transaction := do
  if (← tx.tableGet (rulesTable scope) ref.id).isNone then return tx
  let store := tx.base.db.objects.store
  let rule ← IO.ofExcept (StoredRule.decode (← store.get ref))
  let mut tx ← tx.tableSet (rulesTable scope) ref.id none
  tx ← Revocation.insert tx (revokedTable scope) ref
  tx ← tx.tableSet (axiomsTable scope) ref.id none
  let mut cursor := [rule.premises]
  while !cursor.isEmpty do
    let page ← Sequence.readPage store cursor
    for premise in page.items do
      tx ← tx.tableSet (reverseTable scope premise) ref.id none
    cursor := page.next
  pure tx

/-- Scratch entries hold foreign references as metadata, not as local object
dependencies. No source insert, pin or lease is required by a search. -/
def factEntry (fact : ObjectRef) : Object :=
  .record (toJson ("eggshell.saturation.fact.v1", fact)).compress []

def decodeFact : Object → Except String ObjectRef
  | .record metadata [] => do
    let (format, fact) : String × ObjectRef ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.saturation.fact.v1" && fact.valid do
      throw "invalid saturation fact binding"
    pure fact
  | _ => throw "invalid saturation fact entry"

def present (scratch : ObjectStore) (root : Option ObjectRef) (fact : ObjectRef) : IO Bool := do
  let some entry ← DB.get scratch root (bits fact.id.toUTF8) | return false
  unless (← IO.ofExcept (decodeFact (← scratch.get entry))) == fact do
    throw (IO.userError "saturation fact key was substituted")
  pure true

def insert (scratch : ObjectStore) (root : Option ObjectRef) (fact : ObjectRef) : IO (Option ObjectRef) := do
  if ← present scratch root fact then return root
  some <$> DB.set scratch root (bits fact.id.toUTF8) (some (← scratch.put (factEntry fact)))

inductive Phase where
  | seeds | frontier | rules | premises | done
  deriving ToJson, FromJson, BEq, DecidableEq

structure State where
  phase : Phase := .seeds
  initializing : Bool := true
  /-- An additive program update enumerates direct rule refs once, against
  the frozen previous closure, before ordinary reverse-index delta rounds. -/
  directRules : Bool := false
  known : Option ObjectRef := none
  frozen : Option ObjectRef := none
  frontier : Option ObjectRef := none
  fresh : Option ObjectRef := none
  checked : Option ObjectRef := none
  factsTodo : Option ObjectRef := none
  rulesTodo : Option ObjectRef := none
  premisesTodo : Option ObjectRef := none
  /-- This reference belongs to the source; it is not a scratch dependency. -/
  conclusion : Option ObjectRef := none
  passes : Nat := 0
  inspected : Nat := 0
  deriving ToJson, FromJson

def State.dependencies (state : State) : List ObjectRef :=
  [state.known, state.frozen, state.frontier, state.fresh, state.checked,
    state.factsTodo, state.rulesTodo, state.premisesTodo].filterMap id

theorem state_fanout (state : State) : state.dependencies.length ≤ 8 :=
  List.length_filterMap_le _ _

structure Job where
  source : String
  scope : String
  rules : Option ObjectRef
  state : State
  deriving ToJson, FromJson

def Job.complete (job : Job) : Bool := job.state.phase == .done

def requireScope (head : Head) (getKey : String → IO (Option ObjectRef)) (job : Job) : IO Unit := do
  unless head.identity == job.source do throw (IO.userError "saturation source differs")
  unless (← getKey (tableKey (rulesTable job.scope))) == job.rules do
    throw (IO.userError "saturation rules changed; recomputation required")

def beginWalk (scratch : ObjectStore) (root : Option ObjectRef) : IO (Option ObjectRef) :=
  match root with
  | none => pure none
  | some ref => ForeignStack.push scratch ref none

def beginRound (scratch : ObjectStore) (state : State) (frontier : Option ObjectRef) : IO State := do
  if frontier.isNone then
    return {state with
      phase := .done, initializing := false, directRules := false, frozen := none,
      frontier := none, fresh := none, checked := none, factsTodo := none,
      rulesTodo := none, premisesTodo := none, conclusion := none}
  pure {state with
    phase := .frontier, initializing := false, directRules := false, frozen := state.known,
    frontier, fresh := none, checked := none, factsTodo := ← beginWalk scratch frontier,
    rulesTodo := none, premisesTodo := none, conclusion := none}

/-- One scheduler transition opens at most one traversal frame and one rule
header. Point lookups follow only their index paths. Premise scans,
frontiers and candidate enumeration never contain an unbounded inner loop. -/
def tick (source scratch : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : String) (rules : Option ObjectRef) (state : State) : IO State := do
  match state.phase with
  | .done => pure state
  | .seeds =>
    match ← ForeignStack.pop scratch state.factsTodo with
    | none =>
      if !state.initializing then return ← beginRound scratch state state.fresh
      pure {state with
        phase := .rules, frozen := none, factsTodo := none,
        rulesTodo := ← beginWalk scratch (← getKey (tableKey (axiomsTable scope)))}
    | some cell =>
      let state := {state with factsTodo := cell.tail}
      if ← present scratch state.known cell.node then return state
      pure {state with
        known := ← insert scratch state.known cell.node,
        fresh := ← insert scratch state.fresh cell.node}
  | .frontier =>
    if state.factsTodo.isNone then
      return ← beginRound scratch {state with passes := state.passes + 1} state.fresh
    let (entry, next) ← ForeignStack.step scratch scratch ForeignStack.radix state.factsTodo
    let state := {state with factsTodo := next}
    let some entry := entry | return state
    let fact ← IO.ofExcept (decodeFact (← scratch.get entry))
    pure {state with
      phase := .rules,
      rulesTodo := ← beginWalk scratch (← getKey (tableKey (reverseTable scope fact)))}
  | .rules =>
    if state.rulesTodo.isNone then
      if state.directRules then return ← beginRound scratch state state.fresh
      if state.initializing then return ← beginRound scratch state state.known
      return {state with phase := .frontier}
    let (candidate, next) ← if state.directRules then do
        let some cell ← ForeignStack.pop scratch state.rulesTodo |
          throw (IO.userError "saturation lost its added rule cursor")
        pure (some cell.node, cell.tail)
      else ForeignStack.step source scratch ForeignStack.radix state.rulesTodo
    let state := {state with rulesTodo := next}
    let some candidate := candidate | return state
    if ← present scratch state.checked candidate then return state
    unless (← DB.get source rules (bits candidate.id.toUTF8)) == some candidate do
      throw (IO.userError "reverse saturation index refers to an unadmitted rule")
    let rule ← IO.ofExcept (StoredRule.decode (← source.get candidate))
    let state := {state with
      checked := ← insert scratch state.checked candidate,
      inspected := state.inspected + 1}
    if ← present scratch state.known rule.conclusion then return state
    pure {state with
      phase := .premises, conclusion := some rule.conclusion,
      premisesTodo := ← ForeignStack.push scratch rule.premises none}
  | .premises =>
    let result ← SaturationModel.checkM
      (fun cursor => ForeignStack.step source scratch ForeignStack.sequence (some cursor))
      (present scratch state.frozen) state.premisesTodo
    match result with
    | .ready =>
      let some conclusion := state.conclusion | throw (IO.userError "saturation premise scan lost its rule")
      pure {state with
        phase := .rules, conclusion := none,
        known := ← insert scratch state.known conclusion,
        fresh := ← insert scratch state.fresh conclusion}
    | .failed => pure {state with phase := .rules, premisesTodo := none, conclusion := none}
    | .pending next => pure {state with premisesTodo := next}

structure Slice (budget : Nat) where
  state : State
  steps : Nat
  bounded : steps ≤ budget

@[expose] def advanceSteps (source scratch : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : String) (rules : Option ObjectRef) : (budget : Nat) → State → IO (Slice budget)
  | 0, state => pure ⟨state, 0, by omega⟩
  | budget + 1, state => do
    if state.phase == .done then return ⟨state, 0, by omega⟩
    let next ← tick source scratch getKey scope rules state
    let result ← advanceSteps source scratch getKey scope rules budget next
    pure ⟨result.state, result.steps + 1, by have := result.bounded; omega⟩

theorem advance_zero (source scratch : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : String) (rules : Option ObjectRef) (state : State) :
    advanceSteps source scratch getKey scope rules 0 state = pure ⟨state, 0, by omega⟩ := rfl

theorem slice_bound (slice : Slice budget) : slice.steps ≤ budget := slice.bounded

def startWith (head : Head) (getKey : String → IO (Option ObjectRef)) (scratch : ObjectStore)
    (scope : String) (seeds : List ObjectRef) : IO Job := do
  let mut todo := none
  for seed in seeds.reverse do todo ← ForeignStack.push scratch seed todo
  pure ⟨head.identity, scope, ← getKey (tableKey (rulesTable scope)), {factsTodo := todo}⟩

def advanceWith (head : Head) (source : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scratch : ObjectStore) (job : Job) (budget : Nat) : IO Job := do
  requireScope head getKey job
  pure {job with state := (← advanceSteps source scratch getKey job.scope job.rules budget job.state).state}

def advanceIn (head : Head) (source : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scratch : Packed.Session) (job : Job) (budget : Nat) : IO Job := do
  requireScope head getKey job
  if budget == 0 then return job
  scratch.stage fun session => do
    pure {job with state := (← advanceSteps source session.store getKey job.scope job.rules budget job.state).state}

/-- Hold the read transaction for one bounded slice only. The continuation
contains no live source connection and can be resumed after a process restart.
An unrelated source head change is allowed only while the rule scope agrees. -/
def advancePage (directory : System.FilePath) (scratch : Packed.Session)
    (job : Job) (budget : Nat) : IO Job :=
  ReadView.withOpen directory fun view => advanceIn view.head view.store view.get scratch job budget

def containsWith (head : Head) (getKey : String → IO (Option ObjectRef)) (scratch : ObjectStore)
    (job : Job) (fact : ObjectRef) : IO Bool := do
  requireScope head getKey job
  unless job.complete do throw (IO.userError "saturation result is not complete")
  present scratch job.state.known fact

/-- At most eight retained scratch roots are packed into two bounded records;
the scope label has its own chunked payload. Foreign source roots and the source identity remain metadata. The current
scope binding must be reacquired before reading or advancing a restored job. -/
def saveJob (scratch : ObjectStore) (job : Job) : IO ObjectRef := do
  let dependencies := job.state.dependencies
  let scope ← scratch.putBytes job.scope.toUTF8
  let first ← scratch.put (.record "eggshell.saturation.retained.v1" (dependencies.take 4))
  let rest ← scratch.put (.record "eggshell.saturation.retained.v1" (dependencies.drop 4))
  scratch.put (.record (toJson ("eggshell.saturation.job.v1", {job with scope := ""})).compress [scope, first, rest])

def loadJob (scratch : ObjectStore) (ref : ObjectRef) : IO Job := do
  let .record metadata [scope, first, rest] ← scratch.get ref | throw (IO.userError "invalid saturation checkpoint")
  let (format, job) : String × Job ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.saturation.job.v1" && job.scope.isEmpty do
    throw (IO.userError "unsupported saturation checkpoint")
  let .record "eggshell.saturation.retained.v1" a ← scratch.get first |
    throw (IO.userError "invalid saturation checkpoint roots")
  let .record "eggshell.saturation.retained.v1" b ← scratch.get rest |
    throw (IO.userError "invalid saturation checkpoint roots")
  unless a ++ b == job.state.dependencies do throw (IO.userError "saturation checkpoint roots differ")
  let some text := String.fromUTF8? (← readRange scratch scope 0 scope.bytes) |
    throw (IO.userError "invalid saturation scope encoding")
  pure {job with scope := text}

def addSeedsWith (scratch : ObjectStore) (job : Job) (added : List ObjectRef) : IO Job := do
  unless job.complete do throw (IO.userError "cannot resume an unfinished saturation round")
  if added.isEmpty then return job
  let mut todo := none
  for seed in added.reverse do todo ← ForeignStack.push scratch seed todo
  pure {job with state := {job.state with phase := .seeds, factsTodo := todo}}

/-- The existing API executes the same paged machine. Search callers use
`startWith`/`advanceIn` with a read-only source and a separate per-chat scratch
DB. No whole-round interpreter remains behind this wrapper. -/
structure Computation where
  private mk ::
  private snapshot : Snapshot
  private job : Job

def start (snapshot : Snapshot) (scope : String) (seeds : List ObjectRef) : IO Computation := do
  pure ⟨snapshot, ← startWith snapshot.head snapshot.get snapshot.db.objects.store scope seeds⟩

def Computation.complete (computation : Computation) : Bool := computation.job.complete

def Computation.contains (computation : Computation) (fact : ObjectRef) : IO Bool :=
  containsWith computation.snapshot.head computation.snapshot.get computation.snapshot.db.objects.store
    computation.job fact

def Computation.advance (computation : Computation) : IO Computation := do
  let job ← advanceIn computation.snapshot.head computation.snapshot.db.objects.store
    computation.snapshot.get computation.snapshot.db.session computation.job 32
  pure {computation with job}

def Computation.addSeeds (computation : Computation) (added : List ObjectRef) : IO Computation := do
  let scratch := computation.snapshot.db.objects.store
  let mut job ← addSeedsWith scratch computation.job added
  -- This wrapper eagerly consumes only the supplied seeds to preserve its
  -- historical no-op result for repeated seeds. Rule work stays paged.
  while job.state.phase == .seeds do
    job := {job with state := ← tick scratch scratch computation.snapshot.get job.scope job.rules job.state}
  pure {computation with job}

def Computation.inspected (computation : Computation) : Nat := computation.job.state.inspected
def Computation.passes (computation : Computation) : Nat := computation.job.state.passes

def Computation.finish (computation : Computation) : IO Computation := do
  let mut computation := computation
  while !computation.complete do computation ← computation.advance
  pure computation

end Eggshell.DB.Saturation
