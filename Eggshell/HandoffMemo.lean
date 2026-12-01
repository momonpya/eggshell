module

public import Eggshell.Handoff
public import Eggshell.DB.ReadView
public import Eggshell.DB.Tables
public import Eggshell.Blake3

@[expose] public section
namespace Eggshell.Plugin.HandoffMemo
open Lean Eggshell.Storage Eggshell.DB

def table : String := "query-handoff-memo.v1"

/-- A selected authority is bound by its durable identity.  The path is the
local lookup location and is retained so a moved authority cannot silently
open a different database while validating a local derived result. -/
structure Authority where
  path : String
  identity : String
  deriving BEq, DecidableEq, ToJson, FromJson

def Authority.valid (authority : Authority) : Bool :=
  !authority.path.isEmpty && authority.identity.length == 64

/-- Every input that can change the rendered automatic handoff.  The format
and kernel strings are explicit semantic versions; a code change that alters
matching or rendering must advance one of them rather than accepting an old
derived answer by hash alone. -/
structure Binding where
  format : String := "eggshell.query-handoff-binding.v1"
  kernel : String := "eggshell.reference-handoff-kernel.v1"
  authorities : List Authority
  cwd : String
  current : String
  handoffChars : Nat
  localUnion : Bool
  enforce : Bool
  evidence : Option String
  evidenceBinding : Option String
  delivered : List String
  validity : List DeliveryValidity.Notice
  staged : List ObjectRef
  stagedVisible : Bool
  verification : Option Freshness.Certificate
  deriving BEq, DecidableEq, ToJson, FromJson

def Binding.valid (binding : Binding) : Bool :=
  binding.format == "eggshell.query-handoff-binding.v1" &&
    binding.kernel == "eggshell.reference-handoff-kernel.v1" &&
    binding.authorities.all Authority.valid

/-- The digest is only a radix address.  `read` decodes and compares this
complete binding before any saved result can be reused. -/
def Binding.key (binding : Binding) : String :=
  Blake3.hex (Blake3.digest "eggshell.query-handoff-memo.v1".toUTF8
    [(toJson binding).compress.toUTF8])

/-- Logical sources used by the result.  Validation resolves the current route
for this chat and requires that route and source agree before reuse.  This
allows an unrelated committed generation while rejecting a source update that
has not reached its searchable route.  Referenced owner objects are immutable
and query-posting dependencies separately cover addition and retraction. -/
structure Source where
  directory : String
  authority : String
  chat : String
  database : String
  deriving BEq, DecidableEq, ToJson, FromJson

def Source.valid (source : Source) : Bool :=
  !source.directory.isEmpty && source.authority.length == 64 &&
    !source.chat.isEmpty && source.database.length == 64

/-- One present Work-surface posting row.  Absent rows are omitted: validation
recollects every present row across the current active shards, so a new match
appears as an additional entry while a newly activated empty shard is free. -/
structure Posting where
  authority : String
  database : String
  shard : Nat
  surface : String
  reference : ObjectRef
  deriving BEq, DecidableEq, ToJson, FromJson

def Posting.valid (posting : Posting) : Bool :=
  posting.authority.length == 64 && posting.database.length == 64 &&
    posting.shard < 64 && !posting.surface.isEmpty && posting.reference.valid

/-- The final ordering can depend on corpus frequencies even when the matched
owners are unchanged.  Positive and checked-zero counts are both retained. -/
structure Frequency where
  term : String
  count : Nat
  deriving BEq, DecidableEq, ToJson, FromJson

def Frequency.valid (frequency : Frequency) : Bool := !frequency.term.isEmpty

def Posting.key (posting : Posting) : String × String × Nat × String :=
  (posting.authority, posting.database, posting.shard, posting.surface)

def Source.key (source : Source) : String × String :=
  (source.authority, source.chat)

structure Dependencies where
  surfaces : List String
  postings : List Posting
  frequencies : List Frequency
  sources : List Source
  deriving BEq, DecidableEq, ToJson, FromJson

def Dependencies.valid (dependencies : Dependencies) : Bool :=
  dependencies.surfaces.all (fun surface => !surface.isEmpty) &&
    dependencies.postings.all Posting.valid &&
    dependencies.frequencies.all Frequency.valid &&
    dependencies.sources.all Source.valid &&
    decide (dependencies.surfaces.eraseDups = dependencies.surfaces) &&
    decide ((dependencies.postings.map Posting.key).eraseDups =
      dependencies.postings.map Posting.key) &&
    decide ((dependencies.frequencies.map (·.term)).eraseDups =
      dependencies.frequencies.map (·.term)) &&
    decide ((dependencies.sources.map Source.key).eraseDups =
      dependencies.sources.map Source.key)

theorem Dependencies.valid_frequency_keys (dependencies : Dependencies)
    (valid : dependencies.valid = true) :
    (dependencies.frequencies.map (·.term)).eraseDups =
      dependencies.frequencies.map (·.term) := by
  simp only [Dependencies.valid, Bool.and_eq_true, decide_eq_true_eq] at valid
  exact valid.1.2

structure Saved where
  format : String := "eggshell.query-handoff-saved.v1"
  binding : Binding
  dependencies : Dependencies
  result : Option Handoff
  deriving ToJson, FromJson

def Saved.WellFormed (saved : Saved) : Prop :=
  saved.format = "eggshell.query-handoff-saved.v1" ∧
    saved.binding.valid = true ∧ saved.dependencies.valid = true

def Saved.valid (saved : Saved) : Bool :=
  saved.format == "eggshell.query-handoff-saved.v1" &&
    saved.binding.valid && saved.dependencies.valid

theorem Saved.valid_exact (saved : Saved) : saved.valid = true ↔ saved.WellFormed := by
  simp [Saved.valid, Saved.WellFormed, and_assoc]

def Saved.validate (binding : Binding) (saved : Saved) : Except String Saved :=
  if saved.valid && decide (saved.binding = binding) then .ok saved
  else .error "handoff memo belongs to another request or is malformed"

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

/-- `some none` is an exact cached negative answer; outer `none` is a miss.
The executable gate accepts only the complete binding and recollected logical
dependencies, never just their digest or a physical database generation. -/
def Saved.reuse (saved : Saved) (binding : Binding) (dependencies : Dependencies) :
    Option (Option Handoff) :=
  if saved.valid && decide (saved.binding = binding) &&
      decide (saved.dependencies = dependencies) then some saved.result else none

theorem Saved.reuse_exact (saved : Saved) (binding : Binding)
    (dependencies : Dependencies) (result : Option Handoff)
    (accepted : saved.reuse binding dependencies = some result) :
    result = saved.result ∧ saved.binding = binding ∧
      saved.dependencies = dependencies ∧ saved.valid = true := by
  unfold Saved.reuse at accepted
  split at accepted
  · rename_i valid
    cases accepted
    simp only [Bool.and_eq_true] at valid
    exact ⟨rfl, of_decide_eq_true valid.1.2,
      of_decide_eq_true valid.2, valid.1.1⟩
  · contradiction

def Saved.decode (binding : Binding) (bytes : ByteArray) : Except String Saved := do
  let some text := String.fromUTF8? bytes | throw "handoff memo is not UTF-8"
  let saved : Saved ← Json.parse text >>= fromJson?
  saved.validate binding

def readWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (binding : Binding) : IO (Option Saved) := do
  let some reference ← tableLookupWith store getKey table (bits binding.key.toUTF8) | return none
  -- UTF-8 can use at most four bytes per configured output character.  The
  -- additional allowance covers the complete binding and dependency trace.
  unless reference.bytes ≤ binding.handoffChars * 4 + 1048576 do
    throw (IO.userError "handoff memo exceeds its request-derived entry budget")
  let bytes ← DB.readRange store reference 0 reference.bytes
  some <$> IO.ofExcept (Saved.decode binding bytes)

/-- Derived corruption is a miss.  A read-only hit never waits for the cache
writer and the source databases remain untouched. -/
def read (directory : System.FilePath) (binding : Binding) : IO (Option Saved) := do
  if !(← (Segment.manifestPath directory).pathExists) then return none
  try ReadView.withOpen directory fun view => readWith view.store view.get binding
  catch _ => pure none

def checkpoint (directory : System.FilePath) (saved : Saved) : IO Unit := do
  unless saved.valid do throw (IO.userError "invalid handoff memo checkpoint")
  let binding := saved.binding
  Database.withOpenOr directory (pure ()) fun db => do
    let bytes ← DB.putBytes db.objects.store (toJson saved).compress.toUTF8
    let tx ← (DB.Transaction.begin (← db.snapshot)).tableSet table binding.key (some bytes)
    let _ ← tx.commit
    pure ()

end Eggshell.Plugin.HandoffMemo
