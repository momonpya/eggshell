module

public import Eggshell.DB.ReadView
public import Eggshell.DB.Tables
public import Eggshell.Blake3

@[expose] public section
namespace Eggshell.Plugin.FrequencyMemo
open Lean Eggshell.Storage Eggshell.DB

def table : String := "query-frequency-memo.v1"

/-- Stable logical identity of one route partition. `population` belongs in
the key because it changes every information weight, including absent terms. -/
structure Route where
  authority : String
  database : String
  shard : Nat
  population : Nat
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

def Route.valid (route : Route) : Bool :=
  route.authority.length == 64 && route.database.length == 64 && route.shard < 64

/-- The digest selects a radix row only. The complete binding is stored in the
value and compared after decoding, so a collision cannot authorize reuse. -/
structure Binding where
  format : String := "eggshell.query-frequency-binding.v1"
  term : String
  routes : List Route
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

def Binding.valid (binding : Binding) : Bool :=
  binding.format == "eggshell.query-frequency-binding.v1" &&
    !binding.term.isEmpty && binding.routes.all Route.valid

def Binding.key (binding : Binding) : String :=
  Blake3.hex (Blake3.digest "eggshell.query-frequency-memo.v1".toUTF8
    [(toJson binding).compress.toUTF8])

structure Cell where
  route : Route
  reference : Option ObjectRef
  count : Nat
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

structure Saved where
  format : String := "eggshell.query-frequency-saved.v1"
  binding : Binding
  cells : List Cell
  total : Nat
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

def Saved.WellFormed (saved : Saved) : Prop :=
  saved.format = "eggshell.query-frequency-saved.v1" ∧
  saved.binding.valid = true ∧
  saved.cells.map (·.route) = saved.binding.routes ∧
  saved.cells.all (fun cell => cell.count ≤ cell.route.population) = true ∧
  saved.total = (saved.cells.map (·.count)).sum

def Saved.valid (saved : Saved) : Bool :=
  decide (saved.format = "eggshell.query-frequency-saved.v1") &&
  saved.binding.valid &&
  decide (saved.cells.map (·.route) = saved.binding.routes) &&
  saved.cells.all (fun cell => cell.count ≤ cell.route.population) &&
  decide (saved.total = (saved.cells.map (·.count)).sum)

theorem Saved.valid_exact (saved : Saved) : saved.valid = true ↔ saved.WellFormed := by
  unfold Saved.valid Saved.WellFormed
  simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
  constructor
  · rintro ⟨⟨⟨⟨format, binding⟩, routes⟩, cells⟩, total⟩
    exact ⟨format, binding, routes, cells, total⟩
  · rintro ⟨format, binding, routes, cells, total⟩
    exact ⟨⟨⟨⟨format, binding⟩, routes⟩, cells⟩, total⟩

theorem Saved.total_exact (saved : Saved) (accepted : saved.valid = true) :
    saved.total = (saved.cells.map (·.count)).sum :=
  ((Saved.valid_exact saved).mp accepted).2.2.2.2

theorem Saved.routes_exact (saved : Saved) (accepted : saved.valid = true) :
    saved.cells.map (·.route) = saved.binding.routes :=
  ((Saved.valid_exact saved).mp accepted).2.2.1

def Saved.observed (saved : Saved) : List (Route × Option ObjectRef) :=
  saved.cells.map fun cell => (cell.route, cell.reference)

def Saved.accepts (saved : Saved) (current : List (Route × Option ObjectRef)) : Bool :=
  saved.valid && decide (current = saved.observed)

theorem Saved.accepts_exact (saved : Saved) (current : List (Route × Option ObjectRef))
    (accepted : saved.accepts current = true) :
    saved.valid = true ∧ current = saved.observed := by
  simpa [Saved.accepts] using accepted

def Saved.validate (binding : Binding) (saved : Saved) : Except String Saved :=
  if saved.valid && decide (saved.binding = binding) then .ok saved
  else .error "frequency memo belongs to another request or has invalid totals"

theorem Saved.validated_binding (binding : Binding) (input output : Saved)
    (accepted : input.validate binding = .ok output) :
    output = input ∧ output.binding = binding ∧ output.valid = true := by
  unfold Saved.validate at accepted
  split at accepted
  · rename_i valid
    cases accepted
    simp only [Bool.and_eq_true] at valid
    exact ⟨rfl, of_decide_eq_true valid.2, valid.1⟩
  · contradiction

def Saved.decode (binding : Binding) (bytes : ByteArray) : Except String Saved := do
  let some text := String.fromUTF8? bytes | throw "frequency memo is not UTF-8"
  let saved : Saved ← Json.parse text >>= fromJson?
  saved.validate binding

def readWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (binding : Binding) : IO (Option Saved) := do
  let some reference ← tableLookupWith store getKey table (bits binding.key.toUTF8) | return none
  unless reference.bytes ≤ 262144 do throw (IO.userError "frequency memo exceeds its entry budget")
  let bytes ← DB.readRange store reference 0 reference.bytes
  some <$> IO.ofExcept (Saved.decode binding bytes)

/-- A complete hit is read-only and cannot wait for a writer. Corrupt derived
state is a miss; it never becomes a zero frequency. -/
def read (directory : System.FilePath) (binding : Binding) : IO (Option Saved) := do
  if !(← (Segment.manifestPath directory).pathExists) then return none
  try ReadView.withOpen directory fun view => readWith view.store view.get binding
  catch _ => pure none

def checkpoint (directory : System.FilePath) (saved : Saved) : IO Unit := do
  unless saved.valid do throw (IO.userError "invalid frequency memo checkpoint")
  let binding := saved.binding
  Database.withOpenOr directory (pure ()) fun db => do
    let bytes ← DB.putBytes db.objects.store (toJson saved).compress.toUTF8
    let tx ← (Transaction.begin (← db.snapshot)).tableSet table binding.key (some bytes)
    let _ ← tx.commit
    pure ()

/-- Exact immutable references make cached counts stable. This theorem is the
pure boundary; the runtime separately re-reads every current row reference. -/
theorem reuse_exact (saved : Saved) (accepted : saved.valid = true)
    (current : List (Route × Option ObjectRef))
    (same : current = saved.cells.map fun cell => (cell.route, cell.reference)) :
    saved.total = (saved.cells.map (·.count)).sum ∧
      current.map (·.1) = saved.binding.routes := by
  subst current
  exact ⟨saved.total_exact accepted, by
    simpa [Function.comp_def] using saved.routes_exact accepted⟩

end Eggshell.Plugin.FrequencyMemo
