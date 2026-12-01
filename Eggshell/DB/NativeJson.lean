module

public import Eggshell.DB.StoredMeaning
public import Eggshell.DB.Store
public import Eggshell.ValueJson
public import Init.Data.Nat.ToString

@[expose] public section
namespace Eggshell.DB.NativeJson
open Storage GraphCodec

/-- Rendering is a traversal of stored references, not a reconstructed Value.
The stack is charged to emitted characters; its size cannot grow with an
unrendered graph. Atom ranges are read a page at a time. -/
inductive Task where
  | value (ref : ObjectRef)
  | refs (ref : ObjectRef) (first : Bool)
  | bytes (ref : ObjectRef) (offset : Nat) (first : Bool)
  | literal (text : String)

structure State (limit : Nat) where
  text : String
  pending : List Task
  textBound : text.length ≤ limit
  stackBound : pending.length ≤ 2 * text.length + 1

def start (limit : Nat) (root : ObjectRef) : State limit :=
  ⟨"", [.value root], by simp, by simp⟩

/-- A successful step appends a whole piece. With a pending task, `none`
means the complete encoding cannot fit, never a successful truncation. The expansion
inequality prevents empty-output steps from growing a resident stack. -/
def advance (state : State limit) (piece : String) (next : List Task)
    (room : next.length ≤ 2 * piece.length) : Option (State limit) :=
  match pending : state.pending with
  | [] => none
  | _ :: rest =>
    if fits : state.text.length + piece.length ≤ limit then
      some ⟨state.text ++ piece, next ++ rest, by simpa using fits, by
        have bound := state.stackBound
        simp only [pending, List.length_cons] at bound
        simp only [List.length_append, String.length_append]
        omega⟩
    else none

theorem advance_text (state : State limit) (piece : String) (next : List Task)
    (room : next.length ≤ 2 * piece.length) (after : State limit)
    (advanced : advance state piece next room = some after) :
    after.text = state.text ++ piece := by
  unfold advance at advanced
  split at advanced <;> try contradiction
  split at advanced <;> cases advanced <;> rfl

theorem advance_pending (state : State limit) (piece : String) (next : List Task)
    (room : next.length ≤ 2 * piece.length) (after : State limit)
    (advanced : advance state piece next room = some after) :
    ∃ task rest, state.pending = task :: rest ∧ after.pending = next ++ rest := by
  unfold advance at advanced
  split at advanced <;> try contradiction
  next task rest pending =>
    split at advanced <;> try contradiction
    cases advanced
    exact ⟨task, rest, pending, rfl⟩

theorem retained_bounded (state : State limit) :
    state.text.length ≤ limit ∧ state.pending.length ≤ 2 * limit + 1 := by
  have := state.stackBound
  have := state.textBound
  omega

/-- Every accepted traversal step strictly consumes this finite measure,
including empty lists and empty Atoms. The output budget therefore bounds
work even for a malformed cyclic reference graph; it does not bound total
stored data. Storage IO itself still requires its separate deadline contract. -/
def remainingWork (state : State limit) : Nat :=
  3 * (limit - state.text.length) + state.pending.length

theorem advance_progress (state after : State limit) (piece : String) (next : List Task)
    (room : next.length ≤ 2 * piece.length)
    (advanced : advance state piece next room = some after) :
    remainingWork after < remainingWork state := by
  have text := advance_text state piece next room after advanced
  obtain ⟨task, rest, pending, tail⟩ := advance_pending state piece next room after advanced
  have beforeBound := state.textBound
  have afterBound := after.textBound
  unfold remainingWork
  simp only [text, tail, pending, String.length_append, List.length_append, List.length_cons] at *
  omega

/-- The same semantic invariant is used for every frame/range expansion.
The frame decoder and range reader must supply the exact expansion equation;
the theorem does not assume arbitrary storage IO is a correct interpreter. -/
def Meaning (denote : Task → String) (state : State limit) : String :=
  state.text ++ String.join (state.pending.map denote)

theorem advance_meaning (denote : Task → String) (state after : State limit)
    (piece : String) (next : List Task) (room : next.length ≤ 2 * piece.length)
    (advanced : advance state piece next room = some after)
    (exact : ∀ task rest, state.pending = task :: rest →
      denote task = piece ++ String.join (next.map denote)) :
    Meaning denote after = Meaning denote state := by
  obtain ⟨task, rest, pending, tail⟩ := advance_pending state piece next room after advanced
  simp only [Meaning, advance_text state piece next room after advanced, tail, pending,
    List.map_append, List.map_cons, String.join_append, String.join_cons,
    exact task rest pending, String.append_assoc]

theorem completed_exact (denote : Task → String) (state : State limit)
    (original : String) (meaning : Meaning denote state = original)
    (complete : state.pending = []) : state.text = original := by
  simpa [Meaning, complete] using meaning

def referencePrefix (authority : Authority) (first : Bool) : String :=
  (if first then "" else ",") ++
    (match authority with | .semantic => "[\"semantic\"," | .exact => "[\"exact\",")

def applyPrefix (operator : Operator) : String :=
  "[\"apply\",\"" ++ Operator.name operator ++ "\",["

theorem value_fold_prefix (value : Value) (initialText : String) :
    ValueJson.fold (· ++ ·) value initialText = initialText ++ ValueJson.encode value := by
  have same := ValueJson.fold_map (initialText ++ ·) (· ++ ·) (· ++ ·)
    (by intros; simp [String.append_assoc]) value ""
  simpa [ValueJson.encode] using same.symm

theorem refs_fold_prefix (refs : Refs) (first : Bool) (initialText : String) :
    ValueJson.foldRefs (· ++ ·) refs first initialText =
      initialText ++ ValueJson.foldRefs (· ++ ·) refs first "" := by
  have same := ValueJson.foldRefs_map (initialText ++ ·) (· ++ ·) (· ++ ·)
    (by intros; simp [String.append_assoc]) refs first ""
  simpa using same.symm

theorem apply_expansion (operator : Operator) (refs : Refs) :
    ValueJson.encode (.apply operator refs) = applyPrefix operator ++
      ValueJson.foldRefs (· ++ ·) refs true "" ++ "]]" := by
  unfold ValueJson.encode ValueJson.fold applyPrefix
  rw [refs_fold_prefix]
  simp

theorem refs_expansion (authority : Authority) (value : Value) (refs : Refs) (first : Bool) :
    ValueJson.foldRefs (· ++ ·)
      (match authority with | .semantic => .semantic value refs | .exact => .exact value refs)
      first "" = referencePrefix authority first ++ ValueJson.encode value ++ "]" ++
        ValueJson.foldRefs (· ++ ·) refs false "" := by
  cases authority <;>
    simp only [ValueJson.foldRefs, referencePrefix, String.empty_append] <;>
    rw [value_fold_prefix, refs_fold_prefix]

theorem stored_apply_expansion (image : StoredMeaning.Image) (root arguments : ObjectRef)
    (operator : Operator) (refs : Refs)
    (stored : StoredMeaning.ValueAt image root (.apply operator refs))
    (frame : StoredMeaning.At image root (ValueFrame.apply operator arguments).encode) :
    StoredMeaning.RefsAt image arguments refs ∧
      ValueJson.encode (.apply operator refs) = applyPrefix operator ++
        ValueJson.foldRefs (· ++ ·) refs true "" ++ "]]" := by
  cases stored with
  | apply other args =>
    have equal := ValueFrame.apply.inj (StoredMeaning.value_frame_unique other frame)
    rcases equal with ⟨_, rfl⟩
    exact ⟨args, apply_expansion operator refs⟩

/-- A conservative lower bound suffices to skip an oversized Atom without
opening its payload. Each encoded byte contributes at least one character.
The runtime additionally checks every complete emitted piece. -/
def atomTooLarge (remaining bytes : Nat) : Bool := remaining < bytes

theorem byte_step_grows (state : Bool × String) (byte : UInt8) :
    state.2.length + 1 ≤ (ValueJson.bytesStep (· ++ ·) state byte).2.length := by
  have positive : 0 < (toString byte.toNat).length := Nat.length_repr_pos
  rcases state with ⟨first, text⟩
  cases first <;> simp only [ValueJson.bytesStep, Bool.false_eq_true,
    ↓reduceIte, String.length_append] <;> omega

theorem bytes_lower (bytes : List UInt8) (state : Bool × String) :
    state.2.length + bytes.length ≤
      (bytes.foldl (ValueJson.bytesStep (· ++ ·)) state).2.length := by
  induction bytes generalizing state with
  | nil => simp
  | cons byte rest ih =>
    have step := byte_step_grows state byte
    have tail := ih (ValueJson.bytesStep (· ++ ·) state byte)
    simp only [List.foldl_cons, List.length_cons]
    omega

theorem atom_lower (bytes : ByteArray) : bytes.size ≤ (ValueJson.encode (.atom bytes)).length := by
  have lower := bytes_lower bytes.data.toList (true, "[\"atom\",[")
  simp only [Array.foldl_toList, Array.length_toList] at lower
  simp only [ValueJson.encode, ValueJson.fold, ValueJson.bytesFold,
    String.empty_append, String.length_append, ByteArray.size]
  omega

theorem bytes_partition (first second : List UInt8) (state : Bool × String) :
    (first ++ second).foldl (ValueJson.bytesStep (· ++ ·)) state =
      second.foldl (ValueJson.bytesStep (· ++ ·))
        (first.foldl (ValueJson.bytesStep (· ++ ·)) state) := List.foldl_append

theorem atom_expansion (bytes : ByteArray) :
    ValueJson.encode (.atom bytes) = "[\"atom\",[" ++
      ValueJson.bytesFold (· ++ ·) bytes "" ++ "]]" := by
  have exact := ValueJson.bytesFold_map ("[\"atom\",[" ++ ·) (· ++ ·) (· ++ ·)
    (by intros; simp [String.append_assoc]) bytes ""
  simp only [String.append_empty] at exact
  simp only [ValueJson.encode, ValueJson.fold, String.empty_append]
  rw [← exact]

theorem atom_rejection (remaining bytes encoded : Nat)
    (lower : bytes ≤ encoded) (rejected : atomTooLarge remaining bytes = true) :
    remaining < encoded := by simp [atomTooLarge] at rejected; omega

def checkedAdvance (state : State limit) (piece : String) (next : List Task) :
    IO (Option (State limit)) := do
  if room : next.length ≤ 2 * piece.length then return advance state piece next room
  throw (IO.userError "native renderer expansion has no space charge")

/-- `none` is a proven output-budget exclusion. IO/deadline/corruption errors
propagate, so an incomplete read cannot be reported as an oversized root.
The observer/store supplied by the request enforces its overall IO deadline. -/
def render (store : ObjectStore) (root : ObjectRef) (limit : Nat) : IO (Option String) := do
  let mut state := start limit root
  repeat
    let some task := state.pending.head? | return some state.text
    let next ← match task with
      | .literal text => checkedAdvance state text []
      | .value ref => do
        match ← IO.ofExcept (ValueFrame.decode (← store.get ref)) with
        | .atom payload =>
          if atomTooLarge (limit - state.text.length) payload.bytes then return none
          checkedAdvance state "[\"atom\",[" [.bytes payload 0 true, .literal "]]" ]
        | .apply operator refs =>
          checkedAdvance state (applyPrefix operator) [.refs refs true, .literal "]]" ]
      | .refs ref first => do
        match ← IO.ofExcept (RefFrame.decode (← store.get ref)) with
        | .nil => checkedAdvance state "" []
        | .cons authority value rest =>
          checkedAdvance state (referencePrefix authority first)
            [.value value, .literal "]", .refs rest false]
      | .bytes ref offset first => do
        unless offset ≤ ref.bytes do throw (IO.userError "native renderer byte offset changed")
        if atomTooLarge (limit - state.text.length) (ref.bytes - offset) then return none
        if offset == ref.bytes then checkedAdvance state "" [] else do
          let size := min 4096 (ref.bytes - offset)
          let bytes ← DB.readRange store ref offset size
          unless bytes.size == size do throw (IO.userError "native renderer range was incomplete")
          let piece := (bytes.data.foldl (ValueJson.bytesStep (· ++ ·)) (first, "")).2
          checkedAdvance state piece [.bytes ref (offset + size) false]
    let some updated := next | return none
    state := updated

end Eggshell.DB.NativeJson
