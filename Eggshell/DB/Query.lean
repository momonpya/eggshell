module

public import Lean.Data.Json
public import Std

@[expose] public section
namespace Eggshell.DB.Query

/-- Reads include absent keys. A posting-list root is a dependency in its own
right: adding a new matching owner changes that root even when every old
owner is unchanged. Statistics and source-version bindings use the same rule. -/
structure Read (κ β : Type) where
  key : κ
  value : Option β
  deriving BEq, DecidableEq, Lean.ToJson, Lean.FromJson

inductive Plan (κ β α : Type) where
  | done (value : α)
  | read (key : κ) (next : Option β → Plan κ β α)

def Plan.map (transform : α → γ) : Plan κ β α → Plan κ β γ
  | .done value => .done (transform value)
  | .read key next => .read key (fun value => Plan.map transform (next value))

structure Result (κ β α : Type) where
  value : α
  reads : List (Read κ β)
  deriving Lean.ToJson, Lean.FromJson

def runM [Monad m] (database : κ → m (Option β)) : Plan κ β α → m (Result κ β α)
  | .done value => pure ⟨value, []⟩
  | .read key next => do
    let value ← database key
    let rest ← runM database (next value)
    pure ⟨rest.value, ⟨key, value⟩ :: rest.reads⟩

def run (database : κ → Option β) : Plan κ β α → Result κ β α
  | .done value => ⟨value, []⟩
  | .read key next =>
    let value := database key
    let rest := run database (next value)
    ⟨rest.value, ⟨key, value⟩ :: rest.reads⟩

theorem run_map (database : κ → Option β) (plan : Plan κ β α) (transform : α → γ) :
    run database (plan.map transform) =
      ⟨transform (run database plan).value, (run database plan).reads⟩ := by
  induction plan with
  | done => rfl
  | read key next ih => simp only [Plan.map, run, ih]

theorem runM_identity (database : κ → Option β) (plan : Plan κ β α) :
    (runM (m := Id) database plan) = run database plan := by
  induction plan with
  | done => rfl
  | read key next ih =>
    exact congrArg
      (fun rest : Result κ β α => Result.mk rest.value (⟨key, database key⟩ :: rest.reads))
      (ih (database key))

def Valid (database : κ → Option β) (reads : List (Read κ β)) : Prop :=
  ∀ read ∈ reads, database read.key = read.value

theorem run_valid (database : κ → Option β) (plan : Plan κ β α) :
    Valid database (run database plan).reads := by
  induction plan with
  | done => simp [run, Valid]
  | read key next ih =>
    intro entry present
    simp only [run, List.mem_cons] at present
    rcases present with rfl | present
    · rfl
    · exact ih _ entry present

/-- A cached result remains exact if every actual read, including absence,
still agrees. The computation may branch on reads and discover more reads;
there is no assumption that its dependency list was known ahead of time. -/
theorem reuse_exact (before after : κ → Option β) (plan : Plan κ β α)
    (valid : Valid after (run before plan).reads) :
    run after plan = run before plan := by
  induction plan with
  | done => rfl
  | read key next ih =>
    have same : after key = before key := valid ⟨key, before key⟩ (by simp [run])
    have tail : Valid after (run before (next (before key))).reads := by
      intro entry present
      exact valid entry (by simp [run, present])
    simp only [run, same, ih _ tail]

def validate [BEq β] (database : κ → Option β) (reads : List (Read κ β)) : Bool :=
  reads.all (fun read => database read.key == read.value)

theorem validate_sound [BEq β] [LawfulBEq β] (database : κ → Option β)
    (reads : List (Read κ β)) (accepted : validate database reads = true) :
    Valid database reads := by
  intro entry present
  exact beq_iff_eq.mp ((List.all_eq_true.mp accepted) entry present)

theorem new_match_invalidates [BEq β] [LawfulBEq β] (database : κ → Option β)
    (reads : List (Read κ β)) (key : κ) (present : ⟨key, none⟩ ∈ reads)
    (newValue : β) (added : database key = some newValue) :
    validate database reads = false := by
  cases checked : validate database reads with
  | false => rfl
  | true =>
    have same := validate_sound database reads checked ⟨key, none⟩ present
    rw [added] at same
    contradiction

end Eggshell.DB.Query
