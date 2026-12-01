module

public import Std

@[expose] public section
namespace Eggshell.DB.Delta

/-- Ground positive rules. A fact identifier includes its source and authority
scope; this engine cannot turn a retrieval score into an equality fact. -/
structure Rule (α : Type) where
  premises : List α
  conclusion : α
  deriving BEq, DecidableEq

def Rule.enabled [BEq α] (rule : Rule α) (known : List α) : Bool :=
  rule.premises.all known.contains

def Rule.touches [BEq α] (rule : Rule α) (frontier : List α) : Bool :=
  rule.premises.isEmpty || rule.premises.any frontier.contains

def impacted [BEq α] (rules : List (Rule α)) (frontier : List α) : List (Rule α) :=
  rules.filter (·.touches frontier)

def derive [BEq α] (rules : List (Rule α)) (known : List α) : List α :=
  (rules.filter (·.enabled known)).map (·.conclusion)

def fullStep [BEq α] (rules : List (Rule α)) (known : List α) : List α :=
  (known ++ derive rules known).eraseDups

def deltaStep [BEq α] (rules : List (Rule α)) (known frontier : List α) : List α :=
  (known ++ derive (impacted rules frontier) known).eraseDups

def Same (left right : List α) : Prop := ∀ fact, fact ∈ left ↔ fact ∈ right

def Closed [BEq α] (rules : List (Rule α)) (known : List α) : Prop :=
  ∀ rule ∈ rules, rule.enabled known = true → rule.conclusion ∈ known

theorem enabled_iff [BEq α] [LawfulBEq α] (rule : Rule α) (known : List α) :
    rule.enabled known = true ↔ ∀ fact ∈ rule.premises, fact ∈ known := by
  simp [Rule.enabled, List.all_eq_true]

theorem derive_mem [BEq α] [LawfulBEq α] (rules : List (Rule α)) (known : List α) (fact : α) :
    fact ∈ derive rules known ↔
      ∃ rule ∈ rules, rule.enabled known = true ∧ rule.conclusion = fact := by
  simp [derive, and_assoc]

/-- An enabled rule that does not touch the new facts was already enabled in
the old round. This is the negative half of the delta completeness argument. -/
theorem untouched_was_enabled [BEq α] [LawfulBEq α]
    (rule : Rule α) (old known frontier : List α)
    (covered : ∀ fact ∈ known, fact ∈ old ∨ fact ∈ frontier)
    (enabled : rule.enabled known = true) (untouched : rule.touches frontier = false) :
    rule.enabled old = true := by
  apply (enabled_iff _ _).mpr
  intro fact present
  have belongs := (enabled_iff _ _).mp enabled fact present
  rcases covered fact belongs with previous | added
  · exact previous
  · have hit : rule.premises.any frontier.contains = true :=
      List.any_eq_true.mpr ⟨fact, present, by simpa using added⟩
    simp [Rule.touches, hit] at untouched

/-- A complete semi-naive round has exactly the same facts as a full round.
Its hypothesis is the previous round's completion, not a claim that old rules
can be ignored without having processed them. Duplicates and rule order do
not affect this set equality. -/
theorem round_exact [BEq α] [LawfulBEq α]
    (rules : List (Rule α)) (old known frontier : List α)
    (covered : ∀ fact ∈ known, fact ∈ old ∨ fact ∈ frontier)
    (previous : ∀ rule ∈ rules, rule.enabled old = true → rule.conclusion ∈ known) :
    Same (deltaStep rules known frontier) (fullStep rules known) := by
  intro fact
  simp only [deltaStep, fullStep, List.mem_eraseDups, List.mem_append, derive_mem]
  constructor
  · intro found
    rcases found with existing | ⟨rule, member, enabled, result⟩
    · exact Or.inl existing
    · exact Or.inr ⟨rule, (List.mem_filter.mp member).1, enabled, result⟩
  · intro found
    rcases found with existing | ⟨rule, member, enabled, result⟩
    · exact Or.inl existing
    · cases touched : rule.touches frontier with
      | true => exact Or.inr ⟨rule, List.mem_filter.mpr ⟨member, touched⟩, enabled, result⟩
      | false =>
        have earlier := untouched_was_enabled rule old known frontier covered enabled touched
        exact Or.inl (result ▸ previous rule member earlier)

/-- The next frontier contains only new facts. It never requeues an old-old
derivation, while the union of old facts and frontier still covers the result. -/
def nextFrontier [BEq α] (known next : List α) : List α :=
  next.filter fun fact => !known.contains fact

theorem next_coverage [BEq α] [LawfulBEq α] (known next : List α) :
    ∀ fact ∈ next, fact ∈ known ∨ fact ∈ nextFrontier known next := by
  intro fact present
  by_cases old : fact ∈ known
  · exact Or.inl old
  · exact Or.inr (by simp [nextFrontier, present, old])

theorem frontier_is_new [BEq α] [LawfulBEq α] (known next : List α) (fact : α)
    (present : fact ∈ nextFrontier known next) : fact ∉ known := by
  simpa [nextFrontier] using (List.mem_filter.mp present).2

theorem next_previous [BEq α] [LawfulBEq α]
    (rules : List (Rule α)) (known next : List α)
    (exact : Same next (fullStep rules known)) :
    ∀ rule ∈ rules, rule.enabled known = true → rule.conclusion ∈ next := by
  intro rule member enabled
  apply (exact _).mpr
  simp only [fullStep, List.mem_eraseDups, List.mem_append, derive_mem]
  exact Or.inr ⟨rule, member, enabled, rfl⟩

/-- Empty new frontier after an exact round is a proof of closure. It is not
a time-budget exit and cannot hide work that has not been visited. -/
theorem completed_closed [BEq α] [LawfulBEq α]
    (rules : List (Rule α)) (known next : List α)
    (exact : Same next (fullStep rules known))
    (empty : nextFrontier known next = []) : Closed rules known := by
  intro rule member enabled
  have found := next_previous rules known next exact rule member enabled
  rcases next_coverage known next _ found with previous | fresh
  · exact previous
  · simp [empty] at fresh

/-- Every derived result belongs to any closed superset of the seed. Together
with `completed_closed`, this identifies the least fixed point, rather than
merely some stable (possibly overmerged) graph. -/
theorem fullStep_least [BEq α] [LawfulBEq α]
    (rules : List (Rule α)) (known model : List α)
    (included : ∀ fact ∈ known, fact ∈ model) (closed : Closed rules model) :
    ∀ fact ∈ fullStep rules known, fact ∈ model := by
  intro fact found
  simp only [fullStep, List.mem_eraseDups, List.mem_append, derive_mem] at found
  rcases found with previous | ⟨rule, member, enabled, result⟩
  · exact included fact previous
  · apply result ▸ closed rule member
    apply (enabled_iff _ _).mpr
    intro premise present
    exact included premise ((enabled_iff _ _).mp enabled premise present)

def domain [BEq α] (rules : List (Rule α)) (seeds : List α) : List α :=
  (seeds ++ rules.map (·.conclusion)).eraseDups

theorem distinct_dedup [BEq α] [LawfulBEq α] (values : List α) : values.eraseDups.Nodup := by
  cases values with
  | nil => simp
  | cons head tail =>
    rw [List.eraseDups_cons]
    apply List.nodup_cons.mpr
    constructor
    · simp
    · exact distinct_dedup _
termination_by values.length
decreasing_by have := List.length_filter_le (fun b => !b == head) tail; simp_all; omega

/-- State invariants carried by every reference round. The disk interpreter
stores these sets as radix tables; this model states the complete meaning. -/
structure Round [BEq α] (rules : List (Rule α)) (seeds : List α) where
  old : List α
  known : List α
  frontier : List α
  distinct : known.Nodup
  finite : ∀ fact ∈ known, fact ∈ domain rules seeds
  seeded : ∀ fact ∈ seeds, fact ∈ known
  covered : ∀ fact ∈ known, fact ∈ old ∨ fact ∈ frontier
  previous : ∀ rule ∈ rules, rule.enabled old = true → rule.conclusion ∈ known
  least : ∀ model, (∀ fact ∈ seeds, fact ∈ model) → Closed rules model →
    ∀ fact ∈ known, fact ∈ model

def start [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds : List α) : Round rules seeds :=
  let known := (seeds ++ derive rules []).eraseDups
  { old := [], known, frontier := known
    distinct := distinct_dedup _
    finite := by
      intro fact present
      simp only [known, List.mem_eraseDups, List.mem_append, derive_mem] at present
      simp only [domain, List.mem_eraseDups, List.mem_append, List.mem_map]
      rcases present with seed | ⟨rule, member, _, result⟩
      · exact Or.inl seed
      · exact Or.inr ⟨rule, member, result⟩
    seeded := by intros; simp_all [known]
    covered := by intros; exact Or.inr ‹_›
    previous := by
      intro rule member enabled
      simp only [known, List.mem_eraseDups, List.mem_append, derive_mem]
      exact Or.inr ⟨rule, member, enabled, rfl⟩
    least := by
      intro model seeded closed fact present
      simp only [known, List.mem_eraseDups, List.mem_append, derive_mem] at present
      rcases present with seed | ⟨rule, member, enabled, result⟩
      · exact seeded fact seed
      · apply result ▸ closed rule member
        apply (enabled_iff _ _).mpr
        intro premise present
        have := (enabled_iff _ _).mp enabled premise present
        simp at this }

def Round.advance [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) : Round rules seeds :=
  let next := deltaStep rules state.known state.frontier
  let exact := round_exact rules state.old state.known state.frontier state.covered state.previous
  have retained : ∀ fact ∈ state.known, fact ∈ next := by
    intro fact present
    simp [next, deltaStep, present]
  { old := state.known, known := next, frontier := nextFrontier state.known next
    distinct := distinct_dedup _
    finite := by
      intro fact present
      have full := (exact _).mp present
      simp only [fullStep, List.mem_eraseDups, List.mem_append, derive_mem] at full
      rcases full with previous | ⟨rule, member, _, result⟩
      · exact state.finite fact previous
      · simp only [domain, List.mem_eraseDups, List.mem_append, List.mem_map]
        exact Or.inr ⟨rule, member, result⟩
    seeded := fun fact present => retained fact (state.seeded fact present)
    covered := next_coverage state.known next
    previous := next_previous rules state.known next exact
    least := by
      intro model seeded closed fact present
      exact fullStep_least rules state.known model (state.least model seeded closed) closed
        fact ((exact _).mp present) }

theorem Round.closed [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) (finished : state.frontier = []) : Closed rules state.known := by
  intro rule member enabled
  apply state.previous rule member
  apply (enabled_iff _ _).mpr
  intro fact present
  rcases state.covered fact ((enabled_iff _ _).mp enabled fact present) with old | fresh
  · exact old
  · simp [finished] at fresh

/-- Any two completed executions, including a full recomputation and an
incremental execution, agree on every fact. This also excludes unsupported
cyclic derivations after a retraction starts a new demanded computation. -/
theorem Round.unique [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (left right : Round rules seeds) (leftDone : left.frontier = [])
    (rightDone : right.frontier = []) : Same left.known right.known := by
  intro fact
  exact ⟨left.least _ right.seeded (right.closed rightDone) fact,
    right.least _ left.seeded (left.closed leftDone) fact⟩

theorem Round.progress [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) (unfinished : state.advance.frontier ≠ []) :
    state.known.length < state.advance.known.length := by
  obtain ⟨fact, present⟩ := List.exists_mem_of_ne_nil state.advance.frontier unfinished
  have fresh : fact ∉ state.known := frontier_is_new _ _ _ present
  have presentNext : fact ∈ state.advance.known := (List.mem_filter.mp present).1
  have nodup : (fact :: state.known).Nodup := List.nodup_cons.mpr ⟨fresh, state.distinct⟩
  have included : fact :: state.known ⊆ state.advance.known := by
    intro candidate member
    rcases List.mem_cons.mp member with rfl | previous
    · exact presentNext
    · simp [advance, deltaStep, previous]
  have bound := nodup.length_le_of_subset included
  simp only [List.length_cons] at bound
  omega

def Round.remaining [BEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) : Nat :=
  (domain rules seeds).length - state.known.length

theorem Round.decreases [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) (unfinished : state.advance.frontier ≠ []) :
    state.advance.remaining < state.remaining := by
  have progress := state.progress unfinished
  have bound := state.advance.distinct.length_le_of_subset state.advance.finite
  simp only [remaining]
  omega

/-- No guessed fuel and no timeout-success branch. There are finitely many
seed/conclusion facts, and every unfinished next round adds at least one. -/
def finish [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (state : Round rules seeds) : { result : Round rules seeds // result.frontier = [] } :=
  if done : state.frontier = [] then ⟨state, done⟩ else
    let next := state.advance
    if done : next.frontier = [] then ⟨next, done⟩ else
      have _smaller : next.remaining < state.remaining := state.decreases done
      finish next
termination_by state.remaining

def saturate [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds : List α) :=
  finish (start rules seeds)

theorem saturate_closed [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds : List α) :
    Closed rules (saturate rules seeds).val.known :=
  (saturate rules seeds).val.closed (saturate rules seeds).property

/-- Resume a completed demand after insertions. Old facts are retained, but
only genuinely added seed facts enter the frontier. -/
def resume [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (previous : Round rules seeds) (done : previous.frontier = []) (added : List α) :
    Round rules (seeds ++ added) :=
  let known := (previous.known ++ added).eraseDups
  have retained : ∀ fact ∈ previous.known, fact ∈ known := by
    intro fact present; simp [known, present]
  { old := previous.known, known, frontier := nextFrontier previous.known known
    distinct := distinct_dedup _
    finite := by
      intro fact present
      simp only [known, List.mem_eraseDups, List.mem_append] at present
      rcases present with old | addedFact
      · have member := previous.finite fact old
        simp only [domain, List.mem_eraseDups, List.mem_append] at member ⊢
        exact member.elim (fun seed => Or.inl (Or.inl seed)) Or.inr
      · simp [domain, addedFact]
    seeded := by
      intro fact present
      rcases List.mem_append.mp present with seed | addedFact
      · exact retained fact (previous.seeded fact seed)
      · simp [known, addedFact]
    covered := next_coverage previous.known known
    previous := fun rule member enabled => retained _ (previous.closed done rule member enabled)
    least := by
      intro model seeded closed fact present
      simp only [known, List.mem_eraseDups, List.mem_append] at present
      rcases present with old | addedFact
      · exact previous.least model (fun candidate member => seeded candidate (List.mem_append_left _ member))
          closed fact old
      · exact seeded fact (List.mem_append_right _ addedFact) }

theorem resumed_equals_fresh [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds added : List α) :
    Same (finish (resume (saturate rules seeds).val (saturate rules seeds).property added)).val.known
      (saturate rules (seeds ++ added)).val.known := by
  exact Round.unique _ _ (finish _).property (saturate _ _).property

/-- A completed closure can resume after rule additions by evaluating just
the added rules against the old closure. Only their new conclusions seed the
next delta round. This construction deliberately cannot accept a retraction. -/
def resumeRules [BEq α] [LawfulBEq α] {rules : List (Rule α)} {seeds : List α}
    (previous : Round rules seeds) (done : previous.frontier = [])
    (added : List (Rule α)) : Round (rules ++ added) seeds :=
  let known := fullStep added previous.known
  have retained : ∀ fact ∈ previous.known, fact ∈ known := by
    intro fact present; simp [known, fullStep, present]
  { old := previous.known, known, frontier := nextFrontier previous.known known
    distinct := distinct_dedup _
    finite := by
      intro fact present
      simp only [known, fullStep, List.mem_eraseDups, List.mem_append, derive_mem] at present
      rcases present with old | ⟨rule, member, _, result⟩
      · have member := previous.finite fact old
        simp only [domain, List.mem_eraseDups, List.mem_append, List.map_append] at member ⊢
        exact member.elim Or.inl (fun found => Or.inr (Or.inl found))
      · simp only [domain, List.mem_eraseDups, List.mem_append, List.mem_map]
        exact Or.inr ⟨rule, Or.inr member, result⟩
    seeded := fun fact present => retained fact (previous.seeded fact present)
    covered := next_coverage previous.known known
    previous := by
      intro rule member enabled
      rcases List.mem_append.mp member with old | fresh
      · exact retained _ (previous.closed done rule old enabled)
      · simp only [known, fullStep, List.mem_eraseDups, List.mem_append, derive_mem]
        exact Or.inr ⟨rule, fresh, enabled, rfl⟩
    least := by
      intro model seeded closed
      apply fullStep_least added previous.known model
      · exact previous.least model seeded (fun rule member =>
          closed rule (List.mem_append_left _ member))
      · exact fun rule member => closed rule (List.mem_append_right _ member) }

theorem resumed_rules_equals_fresh [BEq α] [LawfulBEq α]
    (rules added : List (Rule α)) (seeds : List α) :
    Same (finish (resumeRules (saturate rules seeds).val
      (saturate rules seeds).property added)).val.known
      (saturate (rules ++ added) seeds).val.known :=
  Round.unique _ _ (finish _).property (saturate _ _).property

theorem resumed_rules_frontier_is_new [BEq α] [LawfulBEq α]
    {rules : List (Rule α)} {seeds : List α} (previous : Round rules seeds)
    (done : previous.frontier = []) (added : List (Rule α)) (fact : α)
    (queued : fact ∈ (resumeRules previous done added).frontier) : fact ∉ previous.known :=
  frontier_is_new _ _ _ queued

/-- Nondependent result boundaries keep consumers from reducing a complete
proof-carrying execution merely to infer the type of its fact list. -/
def saturateFacts [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds : List α) : List α :=
  (saturate rules seeds).val.known

def extendFacts [BEq α] [LawfulBEq α] (rules : List (Rule α)) (seeds added : List α) : List α :=
  (finish (resume (saturate rules seeds).val (saturate rules seeds).property added)).val.known

end Eggshell.DB.Delta
