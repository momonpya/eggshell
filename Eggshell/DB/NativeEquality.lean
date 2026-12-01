module

public import Eggshell.DB.Equality
public import Eggshell.DB.Store

@[expose] public section
namespace Eggshell.DB.NativeEquality
open Lean Storage GraphCodec Equality

abbrev Inspection := Query.Plan ObjectRef Object (Except String Step)

def checked (ref : ObjectRef) (object : Option Object) : Except String Object := do
  let some object := object | throw "missing structural equality object"
  unless decide (object.reference = ref) do throw "structural equality object metadata changed"
  pure object

def readOne (ref : ObjectRef) (consume : Object → Except String Step) : Inspection :=
  .read ref fun object => .done (checked ref object >>= consume)

def readTwo (a b : ObjectRef) (consume : Object → Object → Except String Step) : Inspection :=
  .read a fun object => match checked a object with
    | .error error => .done (.error error)
    | .ok left => readOne b (consume left)

def byteRight (a b : ObjectRef) (i j count : Nat) (left : ByteArray) : Inspection :=
  readOne b fun right => match right with
    | .data right => pure <| if left.extract i (i + count) = right.extract j (j + count) then
        .next [] else .different
    | .branch first rest => pure (.next (splitRight a first rest i j count))
    | .record .. => .error "metadata record used as equality byte stream"

def bytePlan (a b : ObjectRef) (i j count : Nat) : Inspection :=
  if i + count > a.bytes ∨ j + count > b.bytes then
    .done (.error "structural equality byte range exceeds its source")
  else if count = 0 ∨ (a = b ∧ i = j) then .done (.ok (.next []))
  else .read a fun object => match checked a object with
    | .error error => .done (.error error)
    | .ok (.data bytes) => byteRight a b i j count bytes
    | .ok (.branch first rest) => .done (.ok (.next (splitLeft first rest b i j count)))
    | .ok (.record ..) => .done (.error "metadata record used as equality byte stream")

/-- At most two verified object reads, holding at most two physical data
blocks. Complete Values/byte streams and a resident graph are never created. -/
def inspect : Task → Inspection
  | .value a b =>
    if a = b then .done (.ok (.next [])) else
      readTwo a b fun left right => do pure (valueStep (← ValueFrame.decode left) (← ValueFrame.decode right))
  | .refs a b =>
    if a = b then .done (.ok (.next [])) else
      readTwo a b fun left right => do pure (refsStep (← RefFrame.decode left) (← RefFrame.decode right))
  | .bytes a b i j count => bytePlan a b i j count

theorem readOne_reads (database : ObjectRef → Option Object) (ref : ObjectRef)
    (consume : Object → Except String Step) :
    (Query.run database (readOne ref consume)).reads.length = 1 := rfl

theorem readTwo_reads (database : ObjectRef → Option Object) (a b : ObjectRef)
    (consume : Object → Object → Except String Step) :
    (Query.run database (readTwo a b consume)).reads.length ≤ 2 := by
  cases found : checked a (database a) <;> simp [readTwo, Query.run, readOne, found]

theorem bytePlan_reads (database : ObjectRef → Option Object) (a b : ObjectRef) (i j count : Nat) :
    (Query.run database (bytePlan a b i j count)).reads.length ≤ 2 := by
  unfold bytePlan
  split
  · simp [Query.run]
  · split
    · simp [Query.run]
    · cases found : checked a (database a) with
      | error error => simp [Query.run, found]
      | ok object => cases object <;> simp [Query.run, byteRight, readOne, found]

theorem inspect_reads (database : ObjectRef → Option Object) (task : Task) :
    (Query.run database (inspect task)).reads.length ≤ 2 := by
  cases task with
  | value a b | refs a b =>
    by_cases same : a = b
    · simp [inspect, same, Query.run]
    · simp only [inspect, if_neg same]
      exact readTwo_reads database a b _
  | bytes a b i j n => exact bytePlan_reads database a b i j n

def inspectWith (store : ObjectStore) (task : Task) : IO Step := do
  let result ← Query.runM (m := IO) (fun ref => some <$> store.get ref) (inspect task)
  let reduction ← IO.ofExcept (checkReduction task (← IO.ofExcept result.value))
  pure reduction.step

theorem readTwo_found (database : ObjectRef → Option Object) (a b : ObjectRef)
    (left right : Object) (consume : Object → Object → Except String Step)
    (leftAt : checked a (database a) = .ok left) (rightAt : checked b (database b) = .ok right) :
    (Query.run database (readTwo a b consume)).value = consume left right := by
  simp [readTwo, readOne, Query.run, leftAt, rightAt]
  rfl

theorem inspect_value_exact (meaning : Meaning) (database : ObjectRef → Option Object)
    (a b : ObjectRef) (left right : ValueFrame)
    (leftAt : checked a (database a) = .ok left.encode)
    (rightAt : checked b (database b) = .ok right.encode)
    (leftMeaning : meaning.value a = valueMeaning meaning left)
    (rightMeaning : meaning.value b = valueMeaning meaning right)
    (sized : ∀ ref, (meaning.bytes ref).size = ref.bytes)
    (result : Step) (found : (Query.run database (inspect (.value a b))).value = .ok result) :
    result.holds meaning ↔ (Task.value a b).holds meaning := by
  by_cases same : a = b
  · simp only [inspect, same, ↓reduceIte, Query.run, Except.ok.injEq] at found
    cases found
    simp [Step.holds, Task.holds, same]
  · simp only [inspect, if_neg same] at found
    rw [readTwo_found database a b left.encode right.encode _ leftAt rightAt] at found
    simp only [value_frame_roundtrip] at found
    cases found
    simpa only [Task.holds, leftMeaning, rightMeaning] using valueStep_exact meaning left right sized

theorem inspect_refs_exact (meaning : Meaning) (database : ObjectRef → Option Object)
    (a b : ObjectRef) (left right : RefFrame)
    (leftAt : checked a (database a) = .ok left.encode)
    (rightAt : checked b (database b) = .ok right.encode)
    (leftMeaning : meaning.refs a = refsMeaning meaning left)
    (rightMeaning : meaning.refs b = refsMeaning meaning right)
    (result : Step) (found : (Query.run database (inspect (.refs a b))).value = .ok result) :
    result.holds meaning ↔ (Task.refs a b).holds meaning := by
  by_cases same : a = b
  · simp only [inspect, same, ↓reduceIte, Query.run, Except.ok.injEq] at found
    cases found
    simp [Step.holds, Task.holds, same]
  · simp only [inspect, if_neg same] at found
    rw [readTwo_found database a b left.encode right.encode _ leftAt rightAt] at found
    simp only [reference_frame_preserves_authority_and_order] at found
    cases found
    simpa only [Task.holds, leftMeaning, rightMeaning] using refsStep_exact meaning left right

def ByteMeaning (meaning : Meaning) (ref : ObjectRef) : Object → Prop
  | .data bytes => meaning.bytes ref = bytes
  | .branch left right => meaning.bytes ref = meaning.bytes left ++ meaning.bytes right
  | .record .. => False

theorem bytePlan_exact (meaning : Meaning) (database : ObjectRef → Option Object)
    (a b : ObjectRef) (i j count : Nat) (left right : Object)
    (leftAt : checked a (database a) = .ok left) (rightAt : checked b (database b) = .ok right)
    (leftMeaning : ByteMeaning meaning a left) (rightMeaning : ByteMeaning meaning b right)
    (sized : ∀ ref, (meaning.bytes ref).size = ref.bytes)
    (result : Step) (found : (Query.run database (bytePlan a b i j count)).value = .ok result) :
    result.holds meaning ↔ (Task.bytes a b i j count).holds meaning := by
  by_cases outside : i + count > a.bytes ∨ j + count > b.bytes
  · simp [bytePlan, outside, Query.run] at found
  · have aBound : i + count ≤ a.bytes := by omega
    have bBound : j + count ≤ b.bytes := by omega
    by_cases shortcut : count = 0 ∨ (a = b ∧ i = j)
    · simp only [bytePlan, if_neg outside, if_pos shortcut, Query.run, Except.ok.injEq] at found
      cases found
      rcases shortcut with rfl | ⟨rfl, rfl⟩ <;> simp [Step.holds, Task.holds]
    · cases left with
      | record => cases leftMeaning
      | branch first rest =>
        simp only [ByteMeaning] at leftMeaning
        have size : a.bytes = first.bytes + rest.bytes := by
          have := congrArg ByteArray.size leftMeaning
          simpa only [ByteArray.size_append, sized] using this
        simp only [bytePlan, if_neg outside, if_neg shortcut, Query.run, leftAt, Except.ok.injEq] at found
        cases found
        simpa only [Step.holds, Task.holds, leftMeaning] using
          splitLeft_exact meaning first rest b i j count (sized first) (sized rest)
            (by omega) (by simpa [sized] using bBound)
      | data bytes =>
        cases right with
        | record => cases rightMeaning
        | data other =>
          simp only [bytePlan, if_neg outside, if_neg shortcut, Query.run, leftAt, byteRight,
            readOne, rightAt] at found
          cases found
          exact leaf_exact meaning a b bytes other i j count leftMeaning rightMeaning
        | branch first rest =>
          simp only [ByteMeaning] at rightMeaning
          have size : b.bytes = first.bytes + rest.bytes := by
            have := congrArg ByteArray.size rightMeaning
            simpa only [ByteArray.size_append, sized] using this
          simp only [bytePlan, if_neg outside, if_neg shortcut, Query.run, leftAt, byteRight,
            readOne, rightAt] at found
          cases found
          simpa only [Step.holds, Task.holds, rightMeaning] using
            splitRight_exact meaning a first rest i j count (sized first) (sized rest)
              (by omega) (by simpa [sized] using aBound)

/-- Only one small pending cell is resident. The remainder of the stack
is an immutable DB reference, so deep graphs do not grow an in-memory list. -/
structure Cell where
  command : Memo.Command
  tail : Option ObjectRef
  deriving DecidableEq

def Cell.dependencies (cell : Cell) : List ObjectRef := cell.tail.toList

theorem Cell.fanout (cell : Cell) : cell.dependencies.length ≤ 1 := by
  rcases cell with ⟨command, tail⟩
  cases tail <;> simp [dependencies]

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.equality.todo.v2", cell.command)).compress cell.dependencies

def Cell.decode (object : Object) : Except String Cell := do
  let .record metadata dependencies := object | throw "invalid equality continuation cell"
  let (format, command) : String × Memo.Command ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.equality.todo.v2" && command.needs.length ≤ 2 do
    throw "unsupported equality continuation format or fanout"
  let tail ← match dependencies with
    | [] => pure none
    | [tail] => pure (some tail)
    | _ => throw "invalid equality continuation dependencies"
  let cell : Cell := ⟨command, tail⟩
  unless cell.dependencies == dependencies do throw "equality continuation dependencies changed"
  pure cell

def pop (store : ObjectStore) : Option ObjectRef → IO (Option (Memo.Command × Option ObjectRef))
  | none => pure none
  | some ref => do
    let cell ← IO.ofExcept (Cell.decode (← store.get ref))
    pure (some (cell.command, cell.tail))

def prepend (store : ObjectStore) : List Memo.Command → Option ObjectRef → IO (Option ObjectRef)
  | [], tail => pure tail
  | command :: rest, tail => do
    let tail ← prepend store rest tail
    some <$> store.put (Cell.encode ⟨command, tail⟩)

/-- Memo values repeat the complete key. Lookup checks it after reading, so
neither digest nor JSON-key injectivity is assumed for positive evidence. -/
def verifiedEntry (task : Task) : Object :=
  .record (toJson ("eggshell.equality.verified.v1", task)).compress []

def decodeVerified (expected : Task) (object : Object) : Except String Unit := do
  let .record metadata [] := object | throw "invalid equality memo entry"
  let (format, task) : String × Task ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.equality.verified.v1" && decide (task = expected) do
    throw "equality memo belongs to another comparison"
  pure ()

def memoKey (task : Task) : Radix.Key := bits (toJson task).compress.toUTF8

def memoGet (scratch : ObjectStore) (root : Option ObjectRef) (task : Task) : IO Bool := do
  let some ref ← DB.get scratch root (memoKey task) | return false
  IO.ofExcept (decodeVerified task (← scratch.get ref))
  pure true

def memoSet (scratch : ObjectStore) (root : Option ObjectRef) (task : Task) :
    IO (Option ObjectRef) := do
  DB.edit scratch root (memoKey task) (some (← scratch.put (verifiedEntry task)))

structure State (σ : Type := Option ObjectRef) where
  todo : σ
  memo : σ
  deriving ToJson, FromJson

inductive Result (σ : Type) where
  | complete (equal : Bool)
  | pending (state : σ)
  deriving Repr, DecidableEq

/-- Budget exhaustion always returns a continuation. It can never become
inequality or an empty successful comparison. -/
def advanceM [Monad m] (step : σ → m (Result σ)) : Nat → σ → m (Result σ)
  | 0, state => pure (.pending state)
  | budget + 1, state => do
    match ← step state with
    | .complete equal => pure (.complete equal)
    | .pending next => advanceM step budget next

theorem advance_zero [Monad m] (step : σ → m (Result σ)) (state : σ) :
    advanceM step 0 state = pure (.pending state) := rfl

def Resolved (holds : σ → Prop) (original : σ) : Result σ → Prop
  | .complete equal => equal = true ↔ holds original
  | .pending next => holds next ↔ holds original

def State.holds (meaning : Meaning) (contents : σ → List Memo.Command) (state : State σ) : Prop :=
  ∀ command ∈ contents state.todo, command.subject.holds meaning

def State.valid (meaning : Meaning) (contents : σ → List Memo.Command)
    (known : σ → Task → Bool) (state : State σ) : Prop :=
  (∀ command ∈ contents state.todo, command.valid meaning) ∧
  (∀ task, known state.memo task = true → task.holds meaning)

/-- This is the actual post-inspection state update. The verified index is
published together with the remaining stack through one cursor checkpoint. -/
def commitActionM [Monad m] (write : List Memo.Command → σ → m σ)
    (mark : σ → Task → m σ) (memo tail : σ) : Memo.Action → m (Result (State σ))
  | .different => pure (.complete false)
  | .next commands verified => do
    let memo ← match verified with
      | none => pure memo
      | some task => mark memo task
    pure (.pending ⟨← write commands tail, memo⟩)

theorem commitAction_exact (meaning : Meaning) (contents : σ → List Memo.Command)
    (known : σ → Task → Bool) (write : List Memo.Command → σ → σ) (mark : σ → Task → σ)
    (writeExact : ∀ commands tail, contents (write commands tail) = commands ++ contents tail)
    (markExact : ∀ memo task, known (mark memo task) = Memo.remember (known memo) task)
    (original : State σ) (command : Memo.Command) (tail : σ)
    (loaded : contents original.todo = command :: contents tail)
    (valid : original.valid meaning contents known) (action : Memo.Action)
    (exact : action.holds meaning ↔ command.subject.holds meaning)
    (certified : action.valid meaning) :
    let result := (commitActionM (m := Id) (fun commands tail => pure (write commands tail))
      (fun memo task => pure (mark memo task)) original.memo tail action).run
    Resolved (State.holds meaning contents) original result ∧
      ∀ next, result = .pending next → next.valid meaning contents known := by
  have tailValid : ∀ item ∈ contents tail, item.valid meaning := by
    intro item member
    exact valid.1 item (by rw [loaded]; exact List.mem_cons_of_mem _ member)
  cases action with
  | different =>
    have impossible : ¬original.holds meaning contents := by
      intro all
      exact exact.mpr (all command (by rw [loaded]; simp))
    simp [commitActionM, Resolved, impossible]
  | next commands verified =>
    obtain ⟨commandsValid, verifiedSound, bounded⟩ := certified
    have holds :
        (∀ item ∈ commands ++ contents tail, item.subject.holds meaning) ↔
          original.holds meaning contents := by
      simp only [State.holds, loaded, List.forall_mem_append, List.forall_mem_cons]
      exact and_congr exact Iff.rfl
    have itemsValid : ∀ item ∈ commands ++ contents tail, item.valid meaning := by
      simpa only [List.forall_mem_append] using And.intro commandsValid tailValid
    cases verified with
    | none =>
      simp only [commitActionM, Id.run_bind, Id.run_pure, Resolved, Result.pending.injEq]
      constructor
      · simpa only [State.holds, writeExact] using holds
      · intro next same
        cases same
        exact ⟨by simpa only [writeExact] using itemsValid, valid.2⟩
    | some task =>
      have taskHolds := verifiedSound task (by simp)
      have memoSound := Memo.remember_sound meaning (known original.memo) task valid.2 taskHolds
      simp only [commitActionM, Id.run_bind, Id.run_pure, Resolved, Result.pending.injEq]
      constructor
      · simpa only [State.holds, writeExact] using holds
      · intro next same
        cases same
        exact ⟨by simpa only [writeExact] using itemsValid, by simpa only [markExact] using memoSound⟩

/-- The executed reducer preserves the conjunction of all remaining
comparisons. The stack interpretation and step refinement are supplied at
their explicit storage boundaries; no fixed graph/byte-size bound is assumed. -/
theorem advance_exact (holds valid : σ → Prop) (step : σ → Result σ)
    (stepExact : ∀ state, valid state → Resolved holds state (step state) ∧
      ∀ next, step state = .pending next → valid next)
    (budget : Nat) (state : σ) (admitted : valid state) :
    Resolved holds state (advanceM (m := Id) (fun state => pure (step state)) budget state).run := by
  induction budget generalizing state with
  | zero => exact Iff.rfl
  | succ budget ih =>
    obtain ⟨preserved, nextValid⟩ := stepExact state admitted
    cases reduced : step state with
    | complete equal => simpa [advanceM, reduced] using preserved
    | pending next =>
      have tail := ih next (nextValid next reduced)
      simp only [reduced, Resolved] at preserved
      simp only [advanceM, Id.run_bind, Id.run_pure, reduced]
      cases result : (advanceM (m := Id) (fun state => pure (step state)) budget next).run <;>
        simp only [result, Resolved] at tail ⊢ <;> exact tail.trans preserved

/-- A page holds one stack cell, at most two memo answers, and at most two
source blocks. Completed shared subgraphs are skipped using the persistent
radix index; no resident set grows with graph size. -/
def tickWith (inspectSource : Task → IO Step) (scratch : ObjectStore)
    (state : State) : IO (Result State) := do
  let some (command, tail) ← pop scratch state.todo | return .complete true
  let flags ← command.needs.mapM fun task => do pure (task, ← memoGet scratch state.memo task)
  let known := fun task => (flags.find? (fun entry => decide (entry.1 = task))).map Prod.snd |>.getD false
  let step ← match command with
    | .check task => if known task then pure (.next []) else inspectSource task
    | .confirm .. => pure (.next [])
  let action ← IO.ofExcept (Memo.act known step command)
  commitActionM (prepend scratch) (memoSet scratch) state.memo tail action

def tick (source scratch : ObjectStore) (state : State) : IO (Result State) :=
  tickWith (inspectWith source) scratch state

structure Cursor where
  source : String
  request : Task
  state : State
  deriving ToJson, FromJson

def Cursor.encode (cursor : Cursor) : Object :=
  .record (toJson ("eggshell.equality.cursor.v2", cursor)).compress
    (cursor.state.todo.toList ++ cursor.state.memo.toList)

def Cursor.decode (object : Object) : Except String Cursor := do
  let .record metadata dependencies := object | throw "invalid equality cursor"
  let (format, cursor) : String × Cursor ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.equality.cursor.v2" &&
      dependencies == cursor.state.todo.toList ++ cursor.state.memo.toList do
    throw "invalid equality cursor binding"
  pure cursor

/- Source references are foreign metadata in the request's scratch store,
not dependencies in that store. The caller retains the admitted source roots
through its pinned snapshot; on restart it must reacquire those roots before
resuming. Search never appends its worklist to the source authority database. -/
def start (scratch : ObjectStore) (source : String) (request : Task) : IO Cursor := do
  pure ⟨source, request, ⟨← prepend scratch [.check request] none, none⟩⟩

def advanceWith (inspectSource : Task → IO Step) (scratch : ObjectStore) (source : String) (request : Task)
    (cursor : Cursor) (budget : Nat) : IO (Result Cursor) := do
  unless decide (cursor.source = source ∧ cursor.request = request) do
    throw (IO.userError "equality cursor belongs to another source or request")
  match ← advanceM (tickWith inspectSource scratch) budget cursor.state with
  | .complete equal => pure (.complete equal)
  | .pending state => pure (.pending ⟨source, request, state⟩)

def advance (store scratch : ObjectStore) (source : String) (request : Task)
    (cursor : Cursor) (budget : Nat) : IO (Result Cursor) :=
  advanceWith (inspectWith store) scratch source request cursor budget

def advanceInWith (inspectSource : Task → IO Step) (scratch : Packed.Session) (source : String)
    (request : Task) (cursor : Cursor) (budget : Nat) : IO (Result Cursor) :=
  if budget = 0 then advanceWith inspectSource scratch.store source request cursor 0
  else scratch.stage fun staged => advanceWith inspectSource staged.store source request cursor budget

/-- Scratch writes for one page share a short local transaction. The source
store remains read-only, and a returned continuation is checkpointed only
after this transaction commits. No waiting lock is introduced. -/
def advanceIn (store : ObjectStore) (scratch : Packed.Session) (source : String)
    (request : Task) (cursor : Cursor) (budget : Nat) : IO (Result Cursor) :=
  advanceInWith (inspectWith store) scratch source request cursor budget

end Eggshell.DB.NativeEquality
