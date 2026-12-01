module

public import Eggshell.DB.StoredMeaning
public import Eggshell.DB.Query

@[expose] public section
namespace Eggshell.DB.Equality
open Lean Storage GraphCodec

/-- Structural equality is separate from semantic Union. Exact arguments
are compared literally, with the same authority and position. -/
inductive Task where
  | value (left right : ObjectRef)
  | refs (left right : ObjectRef)
  | bytes (left right : ObjectRef) (startLeft startRight count : Nat)
  deriving Repr, DecidableEq, ToJson, FromJson

inductive Step where
  | different
  | next (tasks : List Task)
  deriving Repr, DecidableEq

def valueStep (left right : ValueFrame) : Step :=
  match left, right with
  | .atom a, .atom b =>
    if a.bytes == b.bytes then .next [.bytes a b 0 0 a.bytes] else .different
  | .apply a xs, .apply b ys =>
    if a = b then .next [.refs xs ys] else .different
  | _, _ => .different

def refsStep (left right : RefFrame) : Step :=
  match left, right with
  | .nil, .nil => .next []
  | .cons a x xs, .cons b y ys =>
    if a = b then .next [.value x y, .refs xs ys] else .different
  | _, _ => .different

/-- Split one side at a physical chunk boundary, and split the other side
at the same logical position. Chunk layout never becomes equality authority. -/
def splitLeft (left right other : ObjectRef) (start otherStart count : Nat) : List Task :=
  if start ≥ left.bytes then [.bytes right other (start - left.bytes) otherStart count]
  else if start + count ≤ left.bytes then [.bytes left other start otherStart count]
  else
    let first := left.bytes - start
    [.bytes left other start otherStart first,
      .bytes right other 0 (otherStart + first) (count - first)]

def Task.swap : Task → Task
  | .value a b => .value b a
  | .refs a b => .refs b a
  | .bytes a b i j n => .bytes b a j i n

def splitRight (other left right : ObjectRef) (otherStart start count : Nat) : List Task :=
  (splitLeft left right other start otherStart count).map Task.swap

def Task.dependencies : Task → List ObjectRef
  | .value a b | .refs a b | .bytes a b .. => [a, b]

def Task.height : Task → Nat
  | .value a b | .refs a b | .bytes a b .. => a.height + b.height

/-- Every comparison expands into at most two strictly smaller structural
obligations. A page cannot enqueue the same work forever through bad ranks. -/
structure Reduction (parent : Task) where
  step : Step
  fanout : ∀ tasks, step = .next tasks → tasks.length ≤ 2
  decreases : ∀ tasks, step = .next tasks → ∀ child ∈ tasks, child.height < parent.height

def checkReduction (parent : Task) (step : Step) : Except String (Reduction parent) :=
  match step with
  | .different => .ok ⟨.different, by simp, by simp⟩
  | .next tasks =>
    if valid : tasks.length ≤ 2 ∧ tasks.all (fun child => decide (child.height < parent.height)) = true then
      .ok ⟨.next tasks, by intro other same; cases same; exact valid.1,
        by intro other same; cases same; intro child member
           exact of_decide_eq_true ((List.all_eq_true.mp valid.2) child member)⟩
    else .error "structural equality expansion does not decrease"

theorem checked_reduction_unchanged (parent : Task) (step : Step) (result : Reduction parent)
    (accepted : checkReduction parent step = .ok result) : result.step = step := by
  cases step with
  | different => cases accepted; rfl
  | next tasks =>
    simp only [checkReduction] at accepted
    split at accepted
    · cases accepted; rfl
    · contradiction

/-- A decreasing natural rank and finite fanout give a finite expansion
tree. This is a termination argument, not a wall-clock latency estimate. -/
def Task.potential (task : Task) : Nat := 3 ^ task.height

theorem reduction_potential_decreases (parent : Task) (result : Reduction parent)
    (tasks : List Task) (next : result.step = .next tasks) :
    (tasks.map Task.potential).sum < parent.potential := by
  have length := result.fanout tasks next
  have decreases := result.decreases tasks next
  have positive : 0 < parent.potential := Nat.pow_pos (by decide)
  cases tasks with
  | nil => simpa using positive
  | cons first rest =>
    have firstLower := decreases first (by simp)
    have parentPositive : 0 < parent.height := by omega
    have firstBound : first.potential ≤ 3 ^ (parent.height - 1) := by
      exact Nat.pow_le_pow_right (by decide) (by omega)
    cases rest with
    | nil =>
      have strict : 3 ^ (parent.height - 1) < parent.potential := by
        exact Nat.pow_lt_pow_right (by decide) (by omega)
      simp only [List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, Nat.add_zero]
      omega
    | cons second rest =>
      have restEmpty : rest = [] := by
        have : rest.length = 0 := by simp only [List.length_cons] at length; omega
        exact List.length_eq_zero_iff.mp this
      subst rest
      have secondLower := decreases second (by simp)
      have secondBound : second.potential ≤ 3 ^ (parent.height - 1) := by
        exact Nat.pow_le_pow_right (by decide) (by omega)
      have factor : parent.potential = 3 ^ (parent.height - 1) * 3 := by
        unfold Task.potential
        have height : parent.height = (parent.height - 1) + 1 := by omega
        calc
          3 ^ parent.height = 3 ^ ((parent.height - 1) + 1) := congrArg (3 ^ ·) height
          _ = 3 ^ (parent.height - 1) * 3 := Nat.pow_succ 3 (parent.height - 1)
      have priorPositive : 0 < 3 ^ (parent.height - 1) := Nat.pow_pos (by decide)
      simp only [List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, Nat.add_zero]
      omega

theorem valueStep_bounded (left right : ValueFrame) :
    ∀ tasks, valueStep left right = .next tasks → tasks.length ≤ 2 := by
  cases left <;> cases right <;> simp [valueStep] <;> split <;> simp_all

theorem refsStep_bounded (left right : RefFrame) :
    ∀ tasks, refsStep left right = .next tasks → tasks.length ≤ 2 := by
  cases left <;> cases right <;> simp [refsStep] <;> split <;> simp_all

theorem splitLeft_bounded (left right other : ObjectRef) (start otherStart count : Nat) :
    (splitLeft left right other start otherStart count).length ≤ 2 := by
  unfold splitLeft
  split
  · simp
  · split <;> simp

theorem splitRight_bounded (other left right : ObjectRef) (otherStart start count : Nat) :
    (splitRight other left right otherStart start count).length ≤ 2 := by
  simpa [splitRight] using splitLeft_bounded left right other start otherStart count

/-- An interpretation is used only in proofs; the executable comparer never
constructs these complete Values, reference lists or byte arrays. Correctness
premises below concern the frames actually read, not a total decoder over all
objects in the database. -/
structure Meaning where
  value : ObjectRef → Value
  refs : ObjectRef → Refs
  bytes : ObjectRef → ByteArray

def Task.holds (meaning : Meaning) : Task → Prop
  | .value a b => meaning.value a = meaning.value b
  | .refs a b => meaning.refs a = meaning.refs b
  | .bytes a b i j n =>
    (meaning.bytes a).extract i (i + n) = (meaning.bytes b).extract j (j + n)

def Step.holds (meaning : Meaning) : Step → Prop
  | .different => False
  | .next tasks => ∀ task ∈ tasks, task.holds meaning

def valueMeaning (meaning : Meaning) : ValueFrame → Value
  | .atom ref => .atom (meaning.bytes ref)
  | .apply op refs => .apply op (meaning.refs refs)

def refsMeaning (meaning : Meaning) : RefFrame → Refs
  | .nil => .nil
  | .cons .semantic value rest => .semantic (meaning.value value) (meaning.refs rest)
  | .cons .exact value rest => .exact (meaning.value value) (meaning.refs rest)

theorem valueStep_exact (meaning : Meaning) (left right : ValueFrame)
    (sized : ∀ ref, (meaning.bytes ref).size = ref.bytes) :
    (valueStep left right).holds meaning ↔ valueMeaning meaning left = valueMeaning meaning right := by
  cases left with
  | atom a =>
    cases right with
    | atom b =>
      by_cases size : a.bytes = b.bytes
      · have aFull : (meaning.bytes a).extract 0 b.bytes = meaning.bytes a := by
          rw [← size, ← sized a]
          simp
        have bFull : (meaning.bytes b).extract 0 b.bytes = meaning.bytes b := by
          rw [← sized b]
          simp
        simp [valueStep, size, Step.holds, Task.holds, valueMeaning, aFull, bFull]
      · have different : meaning.bytes a ≠ meaning.bytes b := by
          intro same
          exact size (by simpa [sized] using congrArg ByteArray.size same)
        simp [valueStep, size, Step.holds, valueMeaning, different]
    | apply op refs => simp [valueStep, Step.holds, valueMeaning]
  | apply a xs =>
    cases right with
    | atom b => simp [valueStep, Step.holds, valueMeaning]
    | apply b ys =>
      cases a <;> cases b <;> simp [valueStep, Step.holds, Task.holds, valueMeaning]

theorem refsStep_exact (meaning : Meaning) (left right : RefFrame) :
    (refsStep left right).holds meaning ↔ refsMeaning meaning left = refsMeaning meaning right := by
  cases left with
  | nil =>
    cases right with
    | nil => simp [refsStep, Step.holds, refsMeaning]
    | cons a x xs => cases a <;> simp [refsStep, Step.holds, refsMeaning]
  | cons a x xs =>
    cases right with
    | nil => cases a <;> simp [refsStep, Step.holds, refsMeaning]
    | cons b y ys =>
      cases a <;> cases b <;> simp [refsStep, Step.holds, Task.holds, refsMeaning]

theorem swap_exact (meaning : Meaning) (task : Task) :
    task.swap.holds meaning ↔ task.holds meaning := by
  cases task <;> exact eq_comm

/-- The cross-boundary case compares equal-length prefixes separately.
Equality of concatenations then preserves both parts, without a digest
injectivity assumption or whole-object materialization at runtime. -/
theorem splitLeft_exact (meaning : Meaning) (left right other : ObjectRef)
    (start otherStart count : Nat)
    (leftSize : (meaning.bytes left).size = left.bytes)
    (_rightSize : (meaning.bytes right).size = right.bytes)
    (_sourceBound : start + count ≤ left.bytes + right.bytes)
    (otherBound : otherStart + count ≤ (meaning.bytes other).size) :
    (∀ task ∈ splitLeft left right other start otherStart count, task.holds meaning) ↔
      ((meaning.bytes left) ++ (meaning.bytes right)).extract start (start + count) =
        (meaning.bytes other).extract otherStart (otherStart + count) := by
  unfold splitLeft
  split
  · rename_i after
    have lower : start = (meaning.bytes left).size + (start - left.bytes) := by omega
    have upper : start + count = (meaning.bytes left).size + (start - left.bytes + count) := by omega
    have rangeEq := @ByteArray.extract_append_size_add (meaning.bytes left) (meaning.bytes right)
      (start - left.bytes) (start - left.bytes + count)
    rw [← upper, ← lower] at rangeEq
    rw [rangeEq]
    simp [Task.holds]
  · rename_i before
    split
    · rename_i within
      rw [ByteArray.extract_append]
      have empty : start - (meaning.bytes left).size = 0 := by omega
      have emptyEnd : start + count - (meaning.bytes left).size = 0 := by omega
      simp [Task.holds, empty, emptyEnd]
    · rename_i crossing
      have firstBound : otherStart + (left.bytes - start) ≤ otherStart + count := by omega
      rw [ByteArray.extract_append]
      rw [ByteArray.extract_eq_extract_append_extract
        (a := meaning.bytes other) (otherStart + (left.bytes - start)) (by omega) firstBound]
      have leftEnd : start + (left.bytes - start) = left.bytes := by omega
      have rightStart : start - (meaning.bytes left).size = 0 := by omega
      have rightEnd : start + count - (meaning.bytes left).size = count - (left.bytes - start) := by omega
      have otherEnd : otherStart + (left.bytes - start) + (count - (left.bytes - start)) =
          otherStart + count := by omega
      have leftExtract : (meaning.bytes left).extract start (start + count) =
          (meaning.bytes left).extract start left.bytes := by
        apply ByteArray.ext
        simp only [ByteArray.data_extract]
        rw [Array.extract_of_size_lt (by simpa [leftSize] using (by omega : left.bytes < start + count))]
        rw [← leftSize]
        rfl
      have sameSize : ((meaning.bytes left).extract start left.bytes).size =
          ((meaning.bytes other).extract otherStart (otherStart + (left.bytes - start))).size := by
        simp only [ByteArray.size_extract]
        omega
      rw [leftExtract, rightStart, rightEnd, ByteArray.append_eq_append_iff_of_size_eq_left sameSize]
      simp [Task.holds, leftEnd, otherEnd]

theorem splitRight_exact (meaning : Meaning) (other left right : ObjectRef)
    (otherStart start count : Nat)
    (leftSize : (meaning.bytes left).size = left.bytes)
    (rightSize : (meaning.bytes right).size = right.bytes)
    (sourceBound : start + count ≤ left.bytes + right.bytes)
    (otherBound : otherStart + count ≤ (meaning.bytes other).size) :
    (∀ task ∈ splitRight other left right otherStart start count, task.holds meaning) ↔
      (meaning.bytes other).extract otherStart (otherStart + count) =
        ((meaning.bytes left) ++ (meaning.bytes right)).extract start (start + count) := by
  simp only [splitRight, List.forall_mem_map, swap_exact]
  exact (splitLeft_exact meaning left right other start otherStart count
    leftSize rightSize sourceBound otherBound).trans eq_comm

theorem leaf_exact (meaning : Meaning) (left right : ObjectRef) (a b : ByteArray)
    (i j count : Nat) (leftAt : meaning.bytes left = a) (rightAt : meaning.bytes right = b) :
    (if a.extract i (i + count) = b.extract j (j + count) then Step.next [] else .different).holds meaning ↔
      (Task.bytes left right i j count).holds meaning := by
  by_cases same : a.extract i (i + count) = b.extract j (j + count)
  · simp [same, Step.holds, Task.holds, leftAt, rightAt]
  · simp [same, Step.holds, Task.holds, leftAt, rightAt]

theorem shared_reference_exact (meaning : Meaning) (ref : ObjectRef) :
    (Task.value ref ref).holds meaning ∧ (Task.refs ref ref).holds meaning ∧
      ∀ start count, (Task.bytes ref ref start start count).holds meaning := by
  simp [Task.holds]

namespace Memo

/-- A parent enters the verified index only after all of its immediate
children have completed. An encountered/in-progress node is never evidence. -/
inductive Command where
  | check (task : Task)
  | confirm (task : Task) (children : List Task)
  deriving Repr, DecidableEq, ToJson, FromJson

def Command.subject : Command → Task
  | .check task | .confirm task _ => task

def Command.needs : Command → List Task
  | .check task => [task]
  | .confirm _ children => children

def Command.valid (meaning : Meaning) : Command → Prop
  | .check _ => True
  | .confirm task children => children.length ≤ 2 ∧
      ((∀ child ∈ children, child.holds meaning) ↔ task.holds meaning)

inductive Action where
  | different
  | next (todo : List Command) (verified : Option Task)
  deriving Repr, DecidableEq

def Action.holds (meaning : Meaning) : Action → Prop
  | .different => False
  | .next todo _ => ∀ command ∈ todo, command.subject.holds meaning

def Action.valid (meaning : Meaning) : Action → Prop
  | .different => True
  | .next todo verified =>
      (∀ command ∈ todo, command.valid meaning) ∧
      (∀ task ∈ verified, task.holds meaning) ∧ todo.length ≤ 3

/-- The complete task, including byte offsets and length, is the memo key.
Only the check case needs source IO; confirmations inspect at most two memo
entries and cannot turn missing evidence into a positive answer. -/
def act (known : Task → Bool) (step : Step) : Command → Except String Action
  | .check task =>
    if known task then .ok (.next [] none) else
      match step with
      | .different => .ok .different
      | .next children =>
        if children.length ≤ 2 then
          .ok (.next (children.map Command.check ++ [.confirm task children]) none)
        else .error "equality memo expansion exceeds structural fanout"
  | .confirm task children =>
    if children.length ≤ 2 ∧ children.all known = true then
      .ok (.next [] (some task))
    else .error "equality confirmation has unverified children"

theorem act_exact (meaning : Meaning) (known : Task → Bool) (step : Step)
    (command : Command) (sound : ∀ task, known task = true → task.holds meaning)
    (valid : command.valid meaning)
    (inspected : ∀ task, command = .check task → known task = false →
      (step.holds meaning ↔ task.holds meaning))
    (action : Action) (accepted : act known step command = .ok action) :
    (action.holds meaning ↔ command.subject.holds meaning) ∧ action.valid meaning := by
  cases command with
  | check task =>
    by_cases cached : known task = true
    · simp only [act, cached, ↓reduceIte, Except.ok.injEq] at accepted
      cases accepted
      simp [Action.holds, Action.valid, Command.subject, sound task cached]
    · have absent : known task = false := Bool.eq_false_iff.mpr cached
      have exact := inspected task rfl absent
      cases step with
      | different =>
        simp only [act, absent, Bool.false_eq_true, ↓reduceIte, Except.ok.injEq] at accepted
        cases accepted
        exact ⟨exact, trivial⟩
      | next children =>
        simp only [act, absent, Bool.false_eq_true, ↓reduceIte] at accepted
        split at accepted
        · rename_i bounded
          cases accepted
          simp only [Step.holds] at exact
          constructor
          · simp only [Action.holds, List.forall_mem_append, List.forall_mem_map,
              List.forall_mem_cons, Command.subject]
            simp [exact]
          · simp only [Action.valid, List.forall_mem_append, List.forall_mem_map,
              List.forall_mem_cons, Command.valid]
            simp [bounded, exact]
        · contradiction
  | confirm task children =>
    simp only [act] at accepted
    split at accepted
    · rename_i ready
      cases accepted
      have childrenHold : ∀ child ∈ children, child.holds meaning := by
        intro child member
        exact sound child ((List.all_eq_true.mp ready.2) child member)
      have parent := valid.2.mp childrenHold
      simp [Action.holds, Action.valid, Command.subject, parent]
    · contradiction

def remember (known : Task → Bool) (task : Task) : Task → Bool :=
  fun query => if query = task then true else known query

theorem remember_sound (meaning : Meaning) (known : Task → Bool) (task : Task)
    (sound : ∀ query, known query = true → query.holds meaning)
    (verified : task.holds meaning) :
    ∀ query, remember known task query = true → query.holds meaning := by
  intro query yes
  by_cases same : query = task
  · simpa [same] using verified
  · exact sound query (by simpa [remember, same] using yes)

theorem remember_preserves (known : Task → Bool) (task query : Task)
    (verified : known query = true) : remember known task query = true := by
  simp [remember, verified]

theorem cached_no_expansion (known : Task → Bool) (task : Task) (step : Step)
    (verified : known task = true) : act known step (.check task) = .ok (.next [] none) := by
  simp [act, verified]

theorem unverified_not_confirmed (known : Task → Bool) (task : Task) (children : List Task)
    (child : Task) (member : child ∈ children) (missing : known child = false) :
    act known step (.confirm task children) =
      .error "equality confirmation has unverified children" := by
  have no : ¬children.all known = true := by
    intro yes
    have := (List.all_eq_true.mp yes) child member
    simp [missing] at this
  simp [act, no]

/-- Confirmation markers are accounted for as well as child comparisons.
These weights are proof-only; runtime never constructs exponential numbers. -/
def Command.potential : Command → Nat
  | .check task => 2 * task.potential
  | .confirm .. => 1

theorem check_potential_list (tasks : List Task) :
    ((tasks.map Command.check).map Command.potential).sum =
      2 * (tasks.map Task.potential).sum := by
  induction tasks with
  | nil => simp
  | cons task rest ih =>
    simp only [List.map_cons, List.sum_cons, Command.potential, ih, Nat.mul_add]

/-- Every successful nonterminal action strictly decreases pending work,
including the parent-confirmation marker inserted after an expansion. Thus
memoization does not weaken the structural reducer's termination argument. -/
theorem act_potential_decreases (known : Task → Bool) (step : Step) (command : Command)
    (decreasing : ∀ task, command = .check task → ∀ children, step = .next children →
      (children.map Task.potential).sum < task.potential)
    (todo : List Command) (verified : Option Task)
    (accepted : act known step command = .ok (.next todo verified)) :
    (todo.map Command.potential).sum < command.potential := by
  cases command with
  | check task =>
    have positive : 0 < task.potential := Nat.pow_pos (by decide)
    by_cases cached : known task = true
    · simp only [act, cached, ↓reduceIte, Except.ok.injEq, Action.next.injEq] at accepted
      obtain ⟨rfl, rfl⟩ := accepted
      simp only [List.map_nil, List.sum_nil, Command.potential]
      omega
    · have absent : known task = false := Bool.eq_false_iff.mpr cached
      cases step with
      | different => simp [act, absent] at accepted
      | next children =>
        have lower := decreasing task rfl children rfl
        simp only [act, absent, Bool.false_eq_true, ↓reduceIte] at accepted
        split at accepted
        · cases accepted
          simp only [List.map_append, List.sum_append, check_potential_list,
            List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, Command.potential]
          omega
        · contradiction
  | confirm task children =>
    simp only [act] at accepted
    split at accepted
    · cases accepted
      simp [Command.potential]
    · contradiction

end Memo
end Eggshell.DB.Equality
