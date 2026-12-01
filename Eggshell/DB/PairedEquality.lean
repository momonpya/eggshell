module

public import Eggshell.DB.NativeEquality

@[expose] public section
namespace Eggshell.DB.PairedEquality
open Lean Storage GraphCodec Equality

/-- The left reference in every task belongs to the left source, and the
right reference to the right source. Equal raw refs do not cross that boundary. -/
def holds (left right : Meaning) : Task → Prop
  | .value a b => left.value a = right.value b
  | .refs a b => left.refs a = right.refs b
  | .bytes a b i j n => (left.bytes a).extract i (i + n) = (right.bytes b).extract j (j + n)

def stepHolds (left right : Meaning) : Step → Prop
  | .different => False
  | .next tasks => ∀ task ∈ tasks, holds left right task

theorem same_source (meaning : Meaning) (task : Task) :
    holds meaning meaning task ↔ task.holds meaning := by cases task <;> rfl

theorem valueStep_exact (left right : Meaning) (a b : ValueFrame)
    (leftSized : ∀ ref, (left.bytes ref).size = ref.bytes)
    (rightSized : ∀ ref, (right.bytes ref).size = ref.bytes) :
    stepHolds left right (valueStep a b) ↔ valueMeaning left a = valueMeaning right b := by
  cases a with
  | atom a =>
    cases b with
    | atom b =>
      by_cases size : a.bytes = b.bytes
      · have aFull : (left.bytes a).extract 0 b.bytes = left.bytes a := by
          rw [← size, ← leftSized a]; simp
        have bFull : (right.bytes b).extract 0 b.bytes = right.bytes b := by
          rw [← rightSized b]; simp
        simp [valueStep, size, stepHolds, holds, valueMeaning, aFull, bFull]
      · have different : left.bytes a ≠ right.bytes b := by
          intro same
          exact size (by simpa [leftSized, rightSized] using congrArg ByteArray.size same)
        simp [valueStep, size, stepHolds, valueMeaning, different]
    | apply op refs => simp [valueStep, stepHolds, valueMeaning]
  | apply a xs =>
    cases b with
    | atom b => simp [valueStep, stepHolds, valueMeaning]
    | apply b ys => cases a <;> cases b <;> simp [valueStep, stepHolds, holds, valueMeaning]

theorem refsStep_exact (left right : Meaning) (a b : RefFrame) :
    stepHolds left right (refsStep a b) ↔ refsMeaning left a = refsMeaning right b := by
  cases a with
  | nil =>
    cases b with
    | nil => simp [refsStep, stepHolds, refsMeaning]
    | cons tag x xs => cases tag <;> simp [refsStep, stepHolds, refsMeaning]
  | cons tag x xs =>
    cases b with
    | nil => cases tag <;> simp [refsStep, stepHolds, refsMeaning]
    | cons other y ys => cases tag <;> cases other <;> simp [refsStep, stepHolds, holds, refsMeaning]

theorem swap_exact (left right : Meaning) (task : Task) :
    holds left right task.swap ↔ holds right left task := by cases task <;> exact eq_comm

theorem splitLeft_exact (a b : Meaning) (left right other : ObjectRef)
    (start otherStart count : Nat) (leftSize : (a.bytes left).size = left.bytes)
    (otherBound : otherStart + count ≤ (b.bytes other).size) :
    (∀ task ∈ splitLeft left right other start otherStart count, holds a b task) ↔
      ((a.bytes left) ++ (a.bytes right)).extract start (start + count) =
        (b.bytes other).extract otherStart (otherStart + count) := by
  unfold splitLeft
  split
  · rename_i after
    have lower : start = (a.bytes left).size + (start - left.bytes) := by omega
    have upper : start + count = (a.bytes left).size + (start - left.bytes + count) := by omega
    have rangeEq := @ByteArray.extract_append_size_add (a.bytes left) (a.bytes right)
      (start - left.bytes) (start - left.bytes + count)
    rw [← upper, ← lower] at rangeEq
    rw [rangeEq]
    simp [holds]
  · rename_i before
    split
    · rename_i within
      rw [ByteArray.extract_append]
      have empty : start - (a.bytes left).size = 0 := by omega
      have emptyEnd : start + count - (a.bytes left).size = 0 := by omega
      simp [holds, empty, emptyEnd]
    · rename_i crossing
      have firstBound : otherStart + (left.bytes - start) ≤ otherStart + count := by omega
      rw [ByteArray.extract_append]
      rw [ByteArray.extract_eq_extract_append_extract
        (a := b.bytes other) (otherStart + (left.bytes - start)) (by omega) firstBound]
      have leftEnd : start + (left.bytes - start) = left.bytes := by omega
      have rightStart : start - (a.bytes left).size = 0 := by omega
      have rightEnd : start + count - (a.bytes left).size = count - (left.bytes - start) := by omega
      have otherEnd : otherStart + (left.bytes - start) + (count - (left.bytes - start)) =
          otherStart + count := by omega
      have leftExtract : (a.bytes left).extract start (start + count) =
          (a.bytes left).extract start left.bytes := by
        apply ByteArray.ext
        simp only [ByteArray.data_extract]
        rw [Array.extract_of_size_lt (by simpa [leftSize] using (by omega : left.bytes < start + count))]
        rw [← leftSize]
        rfl
      have sameSize : ((a.bytes left).extract start left.bytes).size =
          ((b.bytes other).extract otherStart (otherStart + (left.bytes - start))).size := by
        simp only [ByteArray.size_extract]
        omega
      rw [leftExtract, rightStart, rightEnd, ByteArray.append_eq_append_iff_of_size_eq_left sameSize]
      simp [holds, leftEnd, otherEnd]

theorem splitRight_exact (a b : Meaning) (other left right : ObjectRef)
    (otherStart start count : Nat) (leftSize : (b.bytes left).size = left.bytes)
    (otherBound : otherStart + count ≤ (a.bytes other).size) :
    (∀ task ∈ splitRight other left right otherStart start count, holds a b task) ↔
      (a.bytes other).extract otherStart (otherStart + count) =
        ((b.bytes left) ++ (b.bytes right)).extract start (start + count) := by
  simp only [splitRight, List.forall_mem_map, swap_exact]
  exact (splitLeft_exact b a left right other start otherStart count leftSize otherBound).trans eq_comm

inductive Side where
  | left | right
  deriving DecidableEq, BEq

abbrev Inspection := Query.Plan (Side × ObjectRef) Object (Except String Step)

def readOne (side : Side) (ref : ObjectRef) (consume : Object → Except String Step) : Inspection :=
  .read (side, ref) fun object => .done (NativeEquality.checked ref object >>= consume)

def readTwo (a b : ObjectRef) (consume : Object → Object → Except String Step) : Inspection :=
  .read (.left, a) fun object => match NativeEquality.checked a object with
    | .error error => .done (.error error)
    | .ok first => readOne .right b (consume first)

def byteRight (a b : ObjectRef) (i j count : Nat) (left : ByteArray) : Inspection :=
  readOne .right b fun right => match right with
    | .data right => pure <| if left.extract i (i + count) = right.extract j (j + count) then
        .next [] else .different
    | .branch first rest => pure (.next (splitRight a first rest i j count))
    | .record .. => .error "metadata record used as equality byte stream"

def bytePlan (a b : ObjectRef) (i j count : Nat) : Inspection :=
  if i + count > a.bytes ∨ j + count > b.bytes then
    .done (.error "structural equality byte range exceeds its source")
  else if count = 0 then .done (.ok (.next []))
  else .read (.left, a) fun object => match NativeEquality.checked a object with
    | .error error => .done (.error error)
    | .ok (.data bytes) => byteRight a b i j count bytes
    | .ok (.branch first rest) => .done (.ok (.next (splitLeft first rest b i j count)))
    | .ok (.record ..) => .done (.error "metadata record used as equality byte stream")

/-- Same raw refs are deliberately not a shortcut across independent stores.
The existing structural reducer still owns authority, order and byte partitions. -/
def inspect : Task → Inspection
  | .value a b => readTwo a b fun left right => do
      pure (valueStep (← ValueFrame.decode left) (← ValueFrame.decode right))
  | .refs a b => readTwo a b fun left right => do
      pure (refsStep (← RefFrame.decode left) (← RefFrame.decode right))
  | .bytes a b i j count => bytePlan a b i j count

def inspectWith (left right : ObjectStore) (task : Task) : IO Step := do
  let result ← Query.runM (m := IO) (fun (side, ref) => do
    some <$> (match side with | .left => left.get ref | .right => right.get ref)) (inspect task)
  let reduction ← IO.ofExcept (checkReduction task (← IO.ofExcept result.value))
  pure reduction.step

theorem readTwo_reads (database : Side × ObjectRef → Option Object) (a b : ObjectRef)
    (consume : Object → Object → Except String Step) :
    (Query.run database (readTwo a b consume)).reads.length ≤ 2 := by
  cases found : NativeEquality.checked a (database (.left, a)) <;>
    simp [readTwo, Query.run, readOne, found]

theorem inspect_reads (database : Side × ObjectRef → Option Object) (task : Task) :
    (Query.run database (inspect task)).reads.length ≤ 2 := by
  cases task with
  | value a b | refs a b => exact readTwo_reads database a b _
  | bytes a b i j count =>
    change (Query.run database (bytePlan a b i j count)).reads.length ≤ 2
    unfold bytePlan
    split
    · simp [Query.run]
    · split
      · simp [Query.run]
      · cases found : NativeEquality.checked a (database (.left, a)) with
        | error error => simp [Query.run, found]
        | ok object => cases object <;> simp [found, byteRight, readOne, Query.run]

theorem readTwo_found (database : Side × ObjectRef → Option Object) (a b : ObjectRef)
    (left right : Object) (consume : Object → Object → Except String Step)
    (leftAt : NativeEquality.checked a (database (.left, a)) = .ok left)
    (rightAt : NativeEquality.checked b (database (.right, b)) = .ok right) :
    (Query.run database (readTwo a b consume)).value = consume left right := by
  simp [readTwo, readOne, Query.run, leftAt, rightAt]
  rfl

theorem inspect_value_exact (left right : Meaning) (database : Side × ObjectRef → Option Object)
    (a b : ObjectRef) (first second : ValueFrame)
    (leftAt : NativeEquality.checked a (database (.left, a)) = .ok first.encode)
    (rightAt : NativeEquality.checked b (database (.right, b)) = .ok second.encode)
    (leftMeaning : left.value a = valueMeaning left first)
    (rightMeaning : right.value b = valueMeaning right second)
    (leftSized : ∀ ref, (left.bytes ref).size = ref.bytes)
    (rightSized : ∀ ref, (right.bytes ref).size = ref.bytes)
    (result : Step) (found : (Query.run database (inspect (.value a b))).value = .ok result) :
    stepHolds left right result ↔ holds left right (.value a b) := by
  rw [inspect, readTwo_found database a b first.encode second.encode _ leftAt rightAt] at found
  simp only [value_frame_roundtrip] at found
  cases found
  simpa only [holds, leftMeaning, rightMeaning] using valueStep_exact left right first second leftSized rightSized

theorem inspect_refs_exact (left right : Meaning) (database : Side × ObjectRef → Option Object)
    (a b : ObjectRef) (first second : RefFrame)
    (leftAt : NativeEquality.checked a (database (.left, a)) = .ok first.encode)
    (rightAt : NativeEquality.checked b (database (.right, b)) = .ok second.encode)
    (leftMeaning : left.refs a = refsMeaning left first)
    (rightMeaning : right.refs b = refsMeaning right second)
    (result : Step) (found : (Query.run database (inspect (.refs a b))).value = .ok result) :
    stepHolds left right result ↔ holds left right (.refs a b) := by
  rw [inspect, readTwo_found database a b first.encode second.encode _ leftAt rightAt] at found
  simp only [reference_frame_preserves_authority_and_order] at found
  cases found
  simpa only [holds, leftMeaning, rightMeaning] using refsStep_exact left right first second

theorem bytePlan_exact (left right : Meaning) (database : Side × ObjectRef → Option Object)
    (a b : ObjectRef) (i j count : Nat) (first second : Object)
    (leftAt : NativeEquality.checked a (database (.left, a)) = .ok first)
    (rightAt : NativeEquality.checked b (database (.right, b)) = .ok second)
    (leftMeaning : NativeEquality.ByteMeaning left a first)
    (rightMeaning : NativeEquality.ByteMeaning right b second)
    (leftSized : ∀ ref, (left.bytes ref).size = ref.bytes)
    (rightSized : ∀ ref, (right.bytes ref).size = ref.bytes)
    (result : Step) (found : (Query.run database (bytePlan a b i j count)).value = .ok result) :
    stepHolds left right result ↔ holds left right (.bytes a b i j count) := by
  by_cases outside : i + count > a.bytes ∨ j + count > b.bytes
  · simp [bytePlan, outside, Query.run] at found
  · have aBound : i + count ≤ a.bytes := by omega
    have bBound : j + count ≤ b.bytes := by omega
    by_cases empty : count = 0
    · simp only [bytePlan, if_neg outside, if_pos empty, Query.run, Except.ok.injEq] at found
      cases found
      simp [stepHolds, holds, empty]
    · cases first with
      | record => cases leftMeaning
      | branch first rest =>
        simp only [NativeEquality.ByteMeaning] at leftMeaning
        simp only [bytePlan, if_neg outside, if_neg empty, Query.run, leftAt, Except.ok.injEq] at found
        cases found
        simpa only [stepHolds, holds, leftMeaning] using
          splitLeft_exact left right first rest b i j count (leftSized first)
            (by simpa [rightSized] using bBound)
      | data bytes =>
        cases second with
        | record => cases rightMeaning
        | data other =>
          simp only [bytePlan, if_neg outside, if_neg empty, Query.run, leftAt, byteRight,
            readOne, rightAt] at found
          cases found
          by_cases same : bytes.extract i (i + count) = other.extract j (j + count) <;>
            simp [stepHolds, holds, same, NativeEquality.ByteMeaning] at leftMeaning rightMeaning ⊢ <;>
            simp [leftMeaning, rightMeaning, same]
        | branch first rest =>
          simp only [NativeEquality.ByteMeaning] at rightMeaning
          simp only [bytePlan, if_neg outside, if_neg empty, Query.run, leftAt, byteRight,
            readOne, rightAt] at found
          cases found
          simpa only [stepHolds, holds, rightMeaning] using
            splitRight_exact left right a first rest i j count (rightSized first)
              (by simpa [leftSized] using aBound)

/-- The memo reducer is shared with single-source equality. These contracts
interpret its tasks against two distinct stores; no raw-ref identity premise
or digest injectivity is needed. -/
def commandValid (left right : Meaning) : Memo.Command → Prop
  | .check _ => True
  | .confirm task children => children.length ≤ 2 ∧
      ((∀ child ∈ children, holds left right child) ↔ holds left right task)

def actionHolds (left right : Meaning) : Memo.Action → Prop
  | .different => False
  | .next todo _ => ∀ command ∈ todo, holds left right command.subject

def actionValid (left right : Meaning) : Memo.Action → Prop
  | .different => True
  | .next todo verified => (∀ command ∈ todo, commandValid left right command) ∧
      (∀ task ∈ verified, holds left right task) ∧ todo.length ≤ 3

theorem memo_exact (left right : Meaning) (known : Task → Bool) (step : Step)
    (command : Memo.Command) (sound : ∀ task, known task = true → holds left right task)
    (valid : commandValid left right command)
    (inspected : ∀ task, command = .check task → known task = false →
      (stepHolds left right step ↔ holds left right task))
    (action : Memo.Action) (accepted : Memo.act known step command = .ok action) :
    (actionHolds left right action ↔ holds left right command.subject) ∧ actionValid left right action := by
  cases command with
  | check task =>
    by_cases cached : known task = true
    · simp only [Memo.act, cached, ↓reduceIte, Except.ok.injEq] at accepted
      cases accepted
      simp [actionHolds, actionValid, Memo.Command.subject, sound task cached]
    · have absent : known task = false := Bool.eq_false_iff.mpr cached
      have exact := inspected task rfl absent
      cases step with
      | different =>
        simp only [Memo.act, absent, Bool.false_eq_true, ↓reduceIte, Except.ok.injEq] at accepted
        cases accepted
        exact ⟨exact, trivial⟩
      | next children =>
        simp only [Memo.act, absent, Bool.false_eq_true, ↓reduceIte] at accepted
        split at accepted
        · rename_i bounded
          cases accepted
          simp only [stepHolds] at exact
          constructor
          · simp only [actionHolds, List.forall_mem_append, List.forall_mem_map,
              List.forall_mem_cons, Memo.Command.subject]
            simp [exact]
          · simp only [actionValid, List.forall_mem_append, List.forall_mem_map,
              List.forall_mem_cons, commandValid]
            simp [bounded, exact]
        · contradiction
  | confirm task children =>
    simp only [Memo.act] at accepted
    split at accepted
    · rename_i ready
      cases accepted
      have childrenHold : ∀ child ∈ children, holds left right child := by
        intro child member
        exact sound child ((List.all_eq_true.mp ready.2) child member)
      have parent := valid.2.mp childrenHold
      simp [actionHolds, actionValid, Memo.Command.subject, parent]
    · contradiction

def stateHolds (left right : Meaning) (contents : σ → List Memo.Command)
    (state : NativeEquality.State σ) : Prop :=
  ∀ command ∈ contents state.todo, holds left right command.subject

def stateValid (left right : Meaning) (contents : σ → List Memo.Command)
    (known : σ → Task → Bool) (state : NativeEquality.State σ) : Prop :=
  (∀ command ∈ contents state.todo, commandValid left right command) ∧
  (∀ task, known state.memo task = true → holds left right task)

theorem commit_exact (left right : Meaning) (contents : σ → List Memo.Command)
    (known : σ → Task → Bool) (write : List Memo.Command → σ → σ) (mark : σ → Task → σ)
    (writeExact : ∀ commands tail, contents (write commands tail) = commands ++ contents tail)
    (markExact : ∀ memo task, known (mark memo task) = Memo.remember (known memo) task)
    (original : NativeEquality.State σ) (command : Memo.Command) (tail : σ)
    (loaded : contents original.todo = command :: contents tail)
    (valid : stateValid left right contents known original) (action : Memo.Action)
    (exact : actionHolds left right action ↔ holds left right command.subject)
    (certified : actionValid left right action) :
    let result := (NativeEquality.commitActionM (m := Id) (fun commands tail => pure (write commands tail))
      (fun memo task => pure (mark memo task)) original.memo tail action).run
    NativeEquality.Resolved (stateHolds left right contents) original result ∧
      ∀ next, result = .pending next → stateValid left right contents known next := by
  have tailValid : ∀ item ∈ contents tail, commandValid left right item := by
    intro item member
    exact valid.1 item (by rw [loaded]; exact List.mem_cons_of_mem _ member)
  cases action with
  | different =>
    have impossible : ¬stateHolds left right contents original := by
      intro all
      exact exact.mpr (all command (by rw [loaded]; simp))
    simp [NativeEquality.commitActionM, NativeEquality.Resolved, impossible]
  | next commands verified =>
    obtain ⟨commandsValid, verifiedSound, bounded⟩ := certified
    have holds :
        (∀ item ∈ commands ++ contents tail, holds left right item.subject) ↔
          stateHolds left right contents original := by
      simp only [stateHolds, loaded, List.forall_mem_append, List.forall_mem_cons]
      exact and_congr exact Iff.rfl
    have itemsValid : ∀ item ∈ commands ++ contents tail, commandValid left right item := by
      simpa only [List.forall_mem_append] using And.intro commandsValid tailValid
    cases verified with
    | none =>
      simp only [NativeEquality.commitActionM, Id.run_bind, Id.run_pure,
        NativeEquality.Resolved, NativeEquality.Result.pending.injEq]
      constructor
      · simpa only [stateHolds, writeExact] using holds
      · intro next same
        cases same
        exact ⟨by simpa only [writeExact] using itemsValid, valid.2⟩
    | some task =>
      have taskHolds := verifiedSound task (by simp)
      have memoSound : ∀ query, Memo.remember (known original.memo) task query = true →
          PairedEquality.holds left right query := by
        intro query yes
        by_cases same : query = task
        · simpa [same] using taskHolds
        · exact valid.2 query (by simpa [Memo.remember, same] using yes)
      simp only [NativeEquality.commitActionM, Id.run_bind, Id.run_pure,
        NativeEquality.Resolved, NativeEquality.Result.pending.injEq]
      constructor
      · simpa only [stateHolds, writeExact] using holds
      · intro next same
        cases same
        exact ⟨by simpa only [writeExact] using itemsValid, by simpa only [markExact] using memoSound⟩

end Eggshell.DB.PairedEquality
