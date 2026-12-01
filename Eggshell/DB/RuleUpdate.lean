module
public import Eggshell.DB.Saturation
public import Eggshell.DB.RadixDiff
@[expose] public section
namespace Eggshell.DB.RuleUpdate
open Lean Storage

/-- A pending proof search that the new program extends a completed program.
Old derived facts are not exposed as a current answer during this phase. The
two source roots are foreign references; retaining this cursor never pins a
source history forever. A missing historical page is an explicit read error. -/
structure Pending where
  previous : Saturation.Job
  target : Option ObjectRef
  cursor : RadixDiff.Cursor
  added : Option ObjectRef := none
  deriving ToJson

inductive Result where
  | pending (update : Pending)
  | ready (job : Saturation.Job)
  /-- A removal/replacement invalidates closure reuse. The caller must start
  a demanded computation from its original seeds under the current scope. -/
  | invalidated

def startWith (head : Head) (getKey : String → IO (Option ObjectRef))
    (scratch : ObjectStore) (previous : Saturation.Job) : IO Pending := do
  unless previous.complete do throw (IO.userError "rule update needs a completed closure")
  unless head.identity == previous.source do throw (IO.userError "rule update source differs")
  let target ← getKey (tableKey (Saturation.rulesTable previous.scope))
  pure ⟨previous, target, ← RadixDiff.start scratch head.identity previous.rules target, none⟩

def requireTarget (head : Head) (getKey : String → IO (Option ObjectRef))
    (update : Pending) : IO Unit := do
  unless head.identity == update.previous.source && update.cursor.source == head.identity do
    throw (IO.userError "rule update source differs")
  unless (← getKey (tableKey (Saturation.rulesTable update.previous.scope))) == update.target &&
      update.cursor.before == update.previous.rules && update.cursor.after == update.target do
    throw (IO.userError "rule update target changed")
  unless update.previous.complete do throw (IO.userError "rule update lost its completed base")

def advanceWith (head : Head) (source : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scratch : ObjectStore) (update : Pending) (budget : Nat) : IO Result := do
  requireTarget head getKey update
  let page ← RadixDiff.advance source scratch head.identity update.previous.rules
    update.target update.cursor budget
  let mut added := update.added
  for entry in page.changes do
    if entry.before.isSome then return .invalidated
    let some rule := entry.after | throw (IO.userError "empty rule difference")
    -- Rule tables are keyed by content identity. Never admit a foreign or
    -- substituted row as a rule just because its value appeared in the diff.
    unless (← DB.get source update.target (bits rule.id.toUTF8)) == some rule do
      throw (IO.userError "rule difference contains an unadmitted rule")
    added ← ForeignStack.push scratch rule added
  let update := {update with cursor := page.cursor, added}
  if !update.cursor.complete then return .pending update
  let job := {update.previous with rules := update.target}
  if added.isNone then return .ready job
  pure (.ready {job with state := {job.state with
    phase := .rules, initializing := false, directRules := true,
    frozen := job.state.known, fresh := none, frontier := none, checked := none,
    factsTodo := none, rulesTodo := added, premisesTodo := none, conclusion := none}})

def advanceIn (head : Head) (source : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scratch : Packed.Session) (update : Pending) (budget : Nat) : IO Result :=
  if budget == 0 then advanceWith head source getKey scratch.store update budget
  else scratch.stage fun session => advanceWith head source getKey session.store update budget

def advancePage (directory : System.FilePath) (scratch : Packed.Session)
    (update : Pending) (budget : Nat) : IO Result :=
  ReadView.withOpen directory fun view => advanceIn view.head view.store view.get scratch update budget

/-- Both the old closure and the pending addition list survive restart. Only
scratch dependencies are retained, with a fixed manifest fanout of three. -/
def save (scratch : ObjectStore) (update : Pending) : IO ObjectRef := do
  let previous ← Saturation.saveJob scratch update.previous
  let cursor ← scratch.put update.cursor.encode
  scratch.put (.record (toJson ("eggshell.rule-update.v1", update.target)).compress
    ([previous, cursor] ++ update.added.toList))

def load (scratch : ObjectStore) (ref : ObjectRef) : IO Pending := do
  let .record metadata retained ← scratch.get ref | throw (IO.userError "invalid rule update checkpoint")
  let (format, target) : String × Option ObjectRef ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.rule-update.v1" do throw (IO.userError "unsupported rule update checkpoint")
  let previous :: cursor :: tail := retained | throw (IO.userError "rule update dependencies missing")
  let added ← match tail with
    | [] => pure none
    | [ref] => pure (some ref)
    | _ => throw (IO.userError "too many rule update dependencies")
  pure ⟨← Saturation.loadJob scratch previous, target,
    ← IO.ofExcept (RadixDiff.Cursor.decode (← scratch.get cursor)), added⟩

end Eggshell.DB.RuleUpdate
