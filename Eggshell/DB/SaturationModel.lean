module
public import Eggshell.DB.Delta
@[expose] public section
namespace Eggshell.DB.SaturationModel

/-- The runtime checks premises against one frozen beginning-of-round set.
A suspended scan denotes the conjunction of the remaining premises. -/
def premises [BEq α] (frozen pending : List α) : Bool := pending.all frozen.contains

theorem premise_cons [BEq α] (frozen : List α) (head : α) (tail : List α) :
    premises frozen (head :: tail) = (frozen.contains head && premises frozen tail) := rfl

inductive Check (σ : Type) where
  | ready | failed
  | pending (cursor : Option σ)

/-- The actual premise-scan controller, shared by the IO interpreter and its
pure proof. An exhausted page remains pending until its cursor is exhausted. -/
def checkM [Monad m] (read : σ → m (Option α × Option σ)) (known : α → m Bool) :
    Option σ → m (Check σ)
  | none => pure .ready
  | some cursor => do
    let (item, next) ← read cursor
    if let some item := item then
      if !(← known item) then return .failed
    pure (.pending next)

def Check.exact (contents : Option σ → List α) (known : α → Bool) (cursor : Option σ) : Check σ → Prop
  | .ready => (contents cursor).all known = true
  | .failed => (contents cursor).all known = false
  | .pending next => (contents next).all known = (contents cursor).all known

theorem check_exact (contents : Option σ → List α) (known : α → Bool)
    (read : σ → Option α × Option σ) (empty : contents none = [])
    (decoded : ∀ cursor, contents (some cursor) =
      (read cursor).1.toList ++ contents (read cursor).2) (cursor : Option σ) :
    Check.exact contents known cursor
      (checkM (m := Id) (fun value => pure (read value)) (fun value => pure (known value)) cursor).run := by
  cases cursor with
  | none => simp [checkM, Check.exact, empty]
  | some cursor =>
    cases result : read cursor with
    | mk item next =>
      have shape := decoded cursor
      cases item with
      | none => simp_all [checkM, Check.exact]
      | some item =>
        cases found : known item <;> simp_all [checkM, Check.exact]

def add [BEq α] (known : List α) (conclusion : α) : List α :=
  if known.contains conclusion then known else conclusion :: known

theorem add_membership [BEq α] [LawfulBEq α] (known : List α) (conclusion fact : α) :
    fact ∈ add known conclusion ↔ fact = conclusion ∨ fact ∈ known := by
  unfold add
  split
  · rename_i present
    have present : conclusion ∈ known := List.contains_iff_mem.mp present
    constructor
    · exact Or.inr
    · rintro (rfl | found)
      · exact present
      · exact found
  · simp

def consider [BEq α] (frozen known : List α) (rule : Delta.Rule α) : List α :=
  if rule.enabled frozen then add known rule.conclusion else known

def scan [BEq α] (frozen : List α) : List (Delta.Rule α) → List α → List α
  | [], known => known
  | rule :: rest, known => scan frozen rest (consider frozen known rule)

theorem known_conclusion_skips [BEq α] [LawfulBEq α] (frozen known : List α)
    (rule : Delta.Rule α) (present : rule.conclusion ∈ known) :
    consider frozen known rule = known := by
  simp [consider, add, present]

theorem scan_membership [BEq α] [LawfulBEq α] (frozen known : List α)
    (rules : List (Delta.Rule α)) (fact : α) :
    fact ∈ scan frozen rules known ↔ fact ∈ known ∨ fact ∈ Delta.derive rules frozen := by
  induction rules generalizing known with
  | nil => simp [scan, Delta.derive]
  | cons rule rest ih =>
    rw [scan, ih]
    by_cases enabled : rule.enabled frozen = true
    · simp [consider, enabled, add_membership, Delta.derive, or_assoc, or_left_comm]
    · simp [consider, enabled, Delta.derive]

/-- The interpreter's initial pass over newly added rules has exactly the
meaning required by the proof-carrying rule-resumption construction. Its
order does not matter and it must use the frozen old closure throughout. -/
theorem added_rules_exact [BEq α] [LawfulBEq α]
    {rules : List (Delta.Rule α)} {seeds : List α} (previous : Delta.Round rules seeds)
    (done : previous.frontier = []) (added : List (Delta.Rule α)) :
    Delta.Same (scan previous.known added previous.known)
      (Delta.resumeRules previous done added).known := by
  intro fact
  rw [scan_membership]
  simp [Delta.resumeRules, Delta.fullStep]

/-- Every candidate prefix can be checkpointed without changing the final
round. Resuming does not reinterpret earlier rules against a growing set. -/
theorem scan_append [BEq α] (frozen known : List α) (before after : List (Delta.Rule α)) :
    scan frozen (before ++ after) known = scan frozen after (scan frozen before known) := by
  induction before generalizing known with
  | nil => rfl
  | cons rule rest ih => exact ih (consider frozen known rule)

theorem scan_same_candidates [BEq α] [LawfulBEq α] (frozen known : List α)
    (left right : List (Delta.Rule α))
    (same : ∀ rule, rule ∈ left ↔ rule ∈ right) :
    Delta.Same (scan frozen left known) (scan frozen right known) := by
  intro fact
  rw [scan_membership, scan_membership, Delta.derive_mem, Delta.derive_mem]
  simp only [same]

/-- Index order and duplicate reverse-index hits do not affect the round's
facts. Full/delta equality is inherited from the existing delta invariant. -/
theorem round_exact [BEq α] [LawfulBEq α] (rules : List (Delta.Rule α))
    (known frontier : List α) (candidates : List (Delta.Rule α))
    (coverage : ∀ rule, rule ∈ candidates ↔ rule ∈ Delta.impacted rules frontier)
    (deltaExact : Delta.Same (Delta.deltaStep rules known frontier) (Delta.fullStep rules known)) :
    Delta.Same (scan known candidates known) (Delta.fullStep rules known) := by
  intro fact
  rw [scan_membership]
  have derived : fact ∈ Delta.derive candidates known ↔
      fact ∈ Delta.derive (Delta.impacted rules frontier) known := by
    simp only [Delta.derive_mem, coverage]
  rw [derived]
  have current := deltaExact fact
  simpa [Delta.deltaStep, List.mem_eraseDups, List.mem_append] using current

/-- The delta premise above is supplied by the proof-carrying reference round,
not assumed from an arbitrary cached set. Candidate coverage is the remaining
storage/index interpretation boundary. -/
theorem reference_round_exact [BEq α] [LawfulBEq α]
    (rules : List (Delta.Rule α)) (seeds : List α) (state : Delta.Round rules seeds)
    (candidates : List (Delta.Rule α))
    (coverage : ∀ rule, rule ∈ candidates ↔ rule ∈ Delta.impacted rules state.frontier) :
    Delta.Same (scan state.known candidates state.known) (Delta.fullStep rules state.known) :=
  round_exact rules state.known state.frontier candidates coverage
    (Delta.round_exact rules state.old state.known state.frontier state.covered state.previous)

end Eggshell.DB.SaturationModel
