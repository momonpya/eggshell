module

public import Eggshell.DB.PairedEquality
public import Eggshell.DB.Tables
public import Eggshell.DB.ReadView

@[expose] public section
namespace Eggshell.Plugin.SourceComparison
open Lean Storage DB

def table : String := "source-structural-comparison.v1"
def pairedTable : String := "paired-source-structural-comparison.v1"

def decodePairScope (key : String) : Except String (String × String) :=
  Json.parse key >>= fromJson?

/-- A round-trip witness, not a digest, binds the ordered source pair. -/
structure PairScope (left right : String) where
  key : String
  binding : decodePairScope key = .ok (left, right)

def PairScope.create (left right : String) : IO (PairScope left right) := do
  let key := (toJson (left, right)).compress
  match decoded : decodePairScope key with
  | .ok pair =>
    if valid : pair = (left, right) then
      pure ⟨key, by simpa [valid] using decoded⟩
    else throw (IO.userError "comparison source-pair encoding did not round-trip")
  | .error error => throw (IO.userError s!"invalid comparison source-pair encoding: {error}")

theorem PairScope.same_key (first : PairScope a b) (second : PairScope c d)
    (same : first.key = second.key) : a = c ∧ b = d := by
  have binding := first.binding
  rw [same, second.binding] at binding
  exact Prod.mk.inj (Except.ok.inj binding).symm

/-- This scratch DB is local to the requesting chat. Source identities and
complete immutable comparison requests bind progress, never absolute paths or
generation numbers. Unrelated commits need not restart immutable comparisons. -/
structure Binding where
  source : String
  request : DB.Equality.Task
  deriving DecidableEq, ToJson, FromJson

def Binding.key (binding : Binding) : String := (toJson binding).compress

inductive Saved where
  | pending (cursor : NativeEquality.Cursor)
  | complete (binding : Binding) (equal : Bool)

def Saved.binding : Saved → Binding
  | .pending cursor => ⟨cursor.source, cursor.request⟩
  | .complete binding _ => binding

def Saved.answer : Saved → Option Bool
  | .pending _ => none
  | .complete _ equal => some equal

def Saved.valid (saved : Saved) (binding : Binding) : Bool :=
  decide (saved.binding = binding)

theorem checked_binding (saved : Saved) (binding : Binding)
    (valid : saved.valid binding = true) :
    saved.binding.source = binding.source ∧ saved.binding.request = binding.request := by
  have same : saved.binding = binding := of_decide_eq_true valid
  exact ⟨congrArg Binding.source same, congrArg Binding.request same⟩

theorem pending_has_no_answer (cursor : NativeEquality.Cursor) :
    (Saved.pending cursor).answer = none := rfl

def ofResult (binding : Binding) : NativeEquality.Result NativeEquality.Cursor → Saved
  | .pending cursor => .pending cursor
  | .complete equal => .complete binding equal

/-- Only an actual completed comparison becomes a Boolean answer. The
existing NativeEquality refinement supplies its semantic equality judgment. -/
theorem completed_answer (binding : Binding) (equal : Bool) :
    (ofResult binding (.complete equal)).answer = some equal := rfl

theorem pending_preserves_binding (binding : Binding) (cursor : NativeEquality.Cursor)
    (source : cursor.source = binding.source) (request : cursor.request = binding.request) :
    (ofResult binding (.pending cursor)).valid binding = true := by
  simp [ofResult, Saved.valid, Saved.binding, source, request]

def Saved.encode : Saved → Object
  | .pending cursor => cursor.encode
  | .complete binding equal =>
      .record (toJson ("eggshell.source-comparison.complete.v1", binding, equal)).compress []

def Saved.validate (binding : Binding) (saved : Saved) : Except String Saved :=
  if saved.valid binding then .ok saved
  else .error "source comparison belongs to another source or request"

theorem validated_binding (binding : Binding) (input output : Saved)
    (validated : input.validate binding = .ok output) :
    output.binding = binding := by
  unfold Saved.validate at validated
  split at validated
  · rename_i valid
    cases validated
    exact of_decide_eq_true valid
  · contradiction

theorem foreign_binding_rejected (binding : Binding) (saved : Saved)
    (different : saved.binding ≠ binding) :
    saved.validate binding = .error "source comparison belongs to another source or request" := by
  simp [Saved.validate, Saved.valid, different]

def Saved.decode (binding : Binding) (object : Object) : Except String Saved := do
  let saved : Saved ← match NativeEquality.Cursor.decode object with
    | .ok cursor => pure (.pending cursor)
    | .error _ => do
      let .record metadata [] := object | throw "invalid source comparison checkpoint"
      let (format, stored, equal) : String × Binding × Bool ← Json.parse metadata >>= fromJson?
      unless format == "eggshell.source-comparison.complete.v1" do
        throw "invalid source comparison checkpoint format"
      pure (.complete stored equal)
  saved.validate binding

structure Config where
  directory : System.FilePath
  /-- Scheduling quantum, not a data limit. Each pending page is committed. -/
  steps : Nat := 32

def readWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (binding : Binding) (namespaceKey : String := table) : IO (Option Saved) := do
  let stored ← tableLookupWith store getKey namespaceKey (bits binding.key.toUTF8)
  stored.mapM fun ref => do IO.ofExcept (Saved.decode binding (← store.get ref))

def read (db : Database) (binding : Binding) (namespaceKey : String := table) : IO (Option Saved) := do
  let snapshot ← db.snapshot
  readWith db.objects.store snapshot.get binding namespaceKey

/-- Completed immutable comparisons need no writer capability. Maintenance
or another scratch writer cannot block this read-only cache hit. Incomplete or
damaged entries go through writer admission and a fresh lookup before progress
is changed, so an older reader cannot overwrite a newer checkpoint. -/
def cachedAnswer (directory : System.FilePath) (binding : Binding)
    (namespaceKey : String := table) : IO (Option Bool) := do
  if !(← (Segment.manifestPath directory).pathExists) then return none
  try ReadView.withOpen directory fun view => do
    pure ((← readWith view.store view.get binding namespaceKey).bind Saved.answer)
  catch _ => pure none

def checkpoint (db : Database) (binding : Binding) (saved : Saved)
    (namespaceKey : String := table) : IO Unit := do
  unless saved.valid binding do throw (IO.userError "invalid comparison checkpoint binding")
  let ref ← db.objects.store.put saved.encode
  let tx ← (Transaction.begin (← db.snapshot)).tableSet namespaceKey binding.key (some ref)
  let _ ← tx.commit
  pure ()

/-- The caller must freshly admit the owner and its source view before each
call. A completed result is then reusable for the exact immutable refs. No
source writes, source pins, global lock, resident worklist or whole Value read.
Scratch contention is non-waiting; an error cannot become unequal or certified.
After a crash, at most the currently uncheckpointed bounded page is repeated. -/
def compareUsing (config : Config) (namespaceKey source : String)
    (inspectSource : DB.Equality.Task → IO DB.Equality.Step)
    (left right : ObjectRef) : IO (Option Bool) := do
  unless config.steps > 0 do throw (IO.userError "source comparison needs a positive page budget")
  let binding : Binding := ⟨source, .value left right⟩
  if let some answer ← cachedAnswer config.directory binding namespaceKey then return some answer
  Database.withOpenOr config.directory
    (throw (IO.userError "source comparison checkpoint busy; retry without discarding progress")) fun db => do
      let saved ← try read db binding namespaceKey catch error => do
        -- Derived comparison metadata is replaceable. Keep the old head until
        -- a newly checked page is durable; damage cannot certify equality or
        -- permanently prevent recomputation of this exact admitted pair.
        IO.eprintln s!"Eggshell comparison checkpoint will be recomputed: {error}"
        pure none
      if let some answer := saved.bind Saved.answer then return some answer
      let cursor ← match saved with
        | some (.pending cursor) => pure cursor
        | _ => NativeEquality.start db.objects.store source binding.request
      let result ← NativeEquality.advanceInWith inspectSource db.session source binding.request cursor config.steps
      let next := ofResult binding result
      checkpoint db binding next namespaceKey
      pure next.answer

def compare (config : Config) (source : String) (store : ObjectStore)
    (left right : ObjectRef) : IO (Option Bool) :=
  compareUsing config table source (NativeEquality.inspectWith store) left right

/-- Independent stores use separate read capabilities and a separate memo
namespace. Identical raw refs are read on both sides before equality is known. -/
def compareBetween (config : Config) (leftSource rightSource : String)
    (leftStore rightStore : ObjectStore) (left right : ObjectRef) : IO (Option Bool) := do
  let scope ← PairScope.create leftSource rightSource
  compareUsing config pairedTable scope.key (PairedEquality.inspectWith leftStore rightStore) left right

end Eggshell.Plugin.SourceComparison
