module

public import Eggshell.DB.StoredMeaning
public import Eggshell.DB.UnionFind
public import Std.Data.HashMap.Lemmas

@[expose] public section
namespace Eggshell.DB.NativeSize
open Lean Storage GraphCodec StoredMeaning UnionFind

/-- Structural cost includes Exact provenance as well as Semantic children.
Atom lengths come from validated storage metadata; their payload is not read. -/
structure Frame where
  constant : Nat
  children : List Node
  bounded : children.length ≤ 2

def Frame.cost (sizes : List Nat) (frame : Frame) : Nat := frame.constant + sizes.sum

def decode (kind : Kind) (object : Object) : Except String Frame := do
  match kind with
  | .value =>
    match ← ValueFrame.decode object with
    | .atom payload => pure ⟨payload.bytes + 1, [], by simp⟩
    | .apply _ arguments => pure ⟨1, [⟨.refs, arguments⟩], by simp⟩
  | .refs =>
    match ← RefFrame.decode object with
    | .nil => pure ⟨0, [], by simp⟩
    | .cons _ value tail => pure ⟨1, [⟨.value, value⟩, ⟨.refs, tail⟩], by simp⟩

/-- This is the immutable-store metadata invariant, not digest injectivity.
The codec writer/store admission must establish it for every reachable block. -/
def SizedImage (image : Image) : Prop :=
  ∀ ref object, At image ref object → ref.bytes = object.reference.bytes

theorem bytes_size (valid : SizedImage image) (stored : Bytes image ref bytes) :
    ref.bytes = bytes.size := by
  induction stored with
  | data present => exact valid _ _ present
  | branch present _ _ left right =>
    rw [valid _ _ present]
    simp only [Object.reference, ByteArray.size_append]
    rw [left, right]

inductive Meaning (image : Image) : Node → Nat → Prop where
  | value (stored : ValueAt image ref value) : Meaning image ⟨.value, ref⟩ value.structuralSize
  | refs (stored : RefsAt image ref refs) : Meaning image ⟨.refs, ref⟩ (Value.refsStructuralSize refs)

inductive Meanings (image : Image) : List Node → List Nat → Prop where
  | nil : Meanings image [] []
  | cons (head : Meaning image node size) (tail : Meanings image nodes sizes) :
      Meanings image (node :: nodes) (size :: sizes)

theorem Meaning.unique (a : Meaning image node left) (b : Meaning image node right) : left = right := by
  cases a with
  | value stored => cases b with
    | value other => rw [stored.unique other]
  | refs stored => cases b with
    | refs other => rw [stored.unique other]

theorem Meanings.unique (a : Meanings image nodes left) (b : Meanings image nodes right) : left = right := by
  induction a generalizing right with
  | nil => cases b; rfl
  | cons head tail ih =>
    cases b with
    | cons other rest => rw [head.unique other, ih rest]

/-- One decoded metadata frame has exactly the original Value cost equation.
This premise describes physical storage; the conclusion does not assume the
answer of the new size algorithm or materialize a Value at runtime. -/
theorem decode_exact (valid : SizedImage image) (stored : At image node.reference object)
    (meaning : Meaning image node size) :
    ∃ frame sizes, decode node.kind object = .ok frame ∧
      Meanings image frame.children sizes ∧ size = frame.cost sizes := by
  cases meaning with
  | value value =>
    cases value with
    | atom present body =>
      rename_i ref payload bytes
      have same := at_unique stored present
      subst object
      refine ⟨⟨payload.bytes + 1, [], by simp⟩, [], ?_, ?_⟩
      · simp only [decode, value_frame_roundtrip]; rfl
      · exact ⟨.nil, by simp [Frame.cost, Value.structuralSize, bytes_size valid body]⟩
    | apply present args =>
      have same := at_unique stored present
      subst object
      refine ⟨⟨1, [⟨.refs, _⟩], by simp⟩, [_], ?_, .cons (.refs args) .nil, ?_⟩
      · simp only [decode, value_frame_roundtrip]; rfl
      · simp [Frame.cost, Value.structuralSize, Nat.add_comm]
  | refs refs =>
    cases refs with
    | nil present =>
      have same := at_unique stored present
      subst object
      refine ⟨⟨0, [], by simp⟩, [], ?_, ?_⟩
      · simp only [decode, reference_frame_preserves_authority_and_order]; rfl
      · exact ⟨.nil, rfl⟩
    | cons present head rest =>
      have same := at_unique stored present
      subst object
      refine ⟨⟨1, [⟨.value, _⟩, ⟨.refs, _⟩], by simp⟩, [_, _], ?_,
        .cons (.value head) (.cons (.refs rest) .nil), ?_⟩
      · simp only [decode, reference_frame_preserves_authority_and_order]; rfl
      · split <;> simp [Frame.cost, Value.refsStructuralSize, Nat.add_comm]

inductive Command where
  | visit (node : Node)
  | finish (node : Node) (frame : Frame)

def key (node : Node) : String := (toJson (node.kind, node.reference.id)).compress

abbrev Cache := Std.HashMap String (Node × Nat)

def lookup (cache : Cache) (node : Node) : Except String (Option Nat) :=
  match cache[key node]? with
  | none => .ok none
  | some (bound, size) =>
    if bound = node then .ok (some size)
    else .error "native size cache reference metadata changed"

def Cache.Sound (image : Image) (cache : Cache) : Prop :=
  ∀ (k : String) node size, cache[k]? = some (node, size) → Meaning image node size

theorem lookup_sound (sound : cache.Sound image)
    (found : lookup cache node = .ok (some size)) : Meaning image node size := by
  unfold lookup at found
  cases entry : cache[key node]? with
  | none => simp [entry] at found
  | some pair =>
    rcases pair with ⟨bound, value⟩
    simp only [entry] at found
    split at found
    · rename_i same
      subst bound
      have equal : value = size := by simpa using found
      subst value
      exact sound _ _ _ entry
    · contradiction

def childSizes (cache : Cache) : List Node → Except String (List Nat)
  | [] => .ok []
  | child :: rest => match lookup cache child with
    | .error error => .error error
    | .ok none => .error "native size child is unresolved"
    | .ok (some size) => match childSizes cache rest with
      | .error error => .error error
      | .ok sizes => .ok (size :: sizes)

theorem childSizes_sound (sound : cache.Sound image)
    (found : childSizes cache children = .ok sizes) : Meanings image children sizes := by
  induction children generalizing sizes with
  | nil => cases found; exact .nil
  | cons head tail ih =>
    cases first : lookup cache head with
    | error error => simp [childSizes, first] at found
    | ok value =>
      cases value with
      | none => simp [childSizes, first] at found
      | some size =>
        cases rest : childSizes cache tail with
        | error error => simp [childSizes, first, rest] at found
        | ok values =>
          have same : size :: values = sizes := by simpa [childSizes, first, rest] using found
          subst sizes
          exact .cons (lookup_sound sound first) (ih rest)

def Frame.Valid (image : Image) (node : Node) (frame : Frame) : Prop :=
  ∃ size sizes, Meaning image node size ∧ Meanings image frame.children sizes ∧ size = frame.cost sizes

theorem decode_valid (valid : SizedImage image) (stored : At image node.reference object)
    (meaning : Meaning image node size) (decoded : decode node.kind object = .ok frame) :
    frame.Valid image node := by
  obtain ⟨other, sizes, found, children, exact⟩ := decode_exact valid stored meaning
  have same := Except.ok.inj (found.symm.trans decoded)
  subst other
  exact ⟨size, sizes, meaning, children, exact⟩

def finish (cache : Cache) (node : Node) (frame : Frame) : Except String Cache :=
  match childSizes cache frame.children with
  | .error error => .error error
  | .ok sizes => .ok (cache.insert (key node) (node, frame.cost sizes))

theorem finish_sound (sound : cache.Sound image) (valid : frame.Valid image node)
    (completed : finish cache node frame = .ok next) : next.Sound image := by
  cases result : childSizes cache frame.children with
  | error error => simp [finish, result] at completed
  | ok sizes =>
    have same : cache.insert (key node) (node, frame.cost sizes) = next := by
      simpa [finish, result] using completed
    subst next
    obtain ⟨size, expected, meaning, children, exact⟩ := valid
    have equal := children.unique (childSizes_sound sound result)
    subst expected
    rw [exact] at meaning
    intro k found value entry
    rw [Std.HashMap.getElem?_insert] at entry
    split at entry
    · have pair : (node, frame.cost sizes) = (found, value) := Option.some.inj entry
      cases pair
      exact meaning
    · exact sound _ _ _ entry

structure Cursor where
  source : Head
  root : Node
  todo : List Command
  cache : Cache
  steps : Nat := 0

def start (source : Head) (root : Node) : Cursor :=
  ⟨source, root, [.visit root], {}, 0⟩

def expand (node : Node) (frame : Frame) (rest : List Command) : List Command :=
  frame.children.map Command.visit ++ .finish node frame :: rest

theorem expansion_bound (node : Node) (frame : Frame) (rest : List Command) :
    (expand node frame rest).length ≤ rest.length + 3 := by
  have := frame.bounded
  simp only [expand, List.length_append, List.length_map, List.length_cons]
  omega

/-- A bounded page performs at most one metadata read per transition. Completed
DAG nodes are memoized, but their cost is counted at every structural occurrence.
No IO call reads an Atom payload and no missing child is treated as size zero. -/
def step (store : ObjectStore) (cursor : Cursor) : IO Cursor := do
  let command :: rest := cursor.todo | return cursor
  let node := match command with | .visit node | .finish node _ => node
  if (← IO.ofExcept (lookup cursor.cache node)).isSome then
    return {cursor with todo := rest, steps := cursor.steps + 1}
  match command with
  | .visit _ =>
    let frame ← IO.ofExcept (decode node.kind (← store.get node.reference))
    for child in frame.children do
      unless child.reference.height < node.reference.height do
        throw (IO.userError "native size traversal does not decrease in height")
    pure {cursor with todo := expand node frame rest, steps := cursor.steps + 1}
  | .finish _ frame =>
    let cache ← IO.ofExcept (finish cursor.cache node frame)
    pure {cursor with
      todo := rest
      steps := cursor.steps + 1
      cache}

def page (source : Head) (store : ObjectStore) (cursor : Cursor) (steps : Nat) : IO Cursor := do
  unless source == cursor.source do throw (IO.userError "native size source generation changed")
  let mut next := cursor
  for _ in [:steps] do
    if next.todo.isEmpty then break
    next ← step store next
  pure next

/-- Pending is explicit, including when the saved root has a genuine size zero. -/
def result (cursor : Cursor) : Except String (Option Nat) :=
  if cursor.todo.isEmpty then match lookup cursor.cache cursor.root with
    | .error error => .error error
    | .ok none => .error "native size traversal ended without a root measurement"
    | .ok (some size) => .ok (some size)
  else .ok none

theorem pending_is_not_complete (cursor : Cursor) (pending : cursor.todo ≠ []) :
    result cursor = .ok none := by
  simp [result, List.isEmpty_eq_false_iff.mpr pending]

theorem result_sound (sound : cursor.cache.Sound image)
    (complete : result cursor = .ok (some size)) : Meaning image cursor.root size := by
  unfold result at complete
  split at complete
  · cases found : lookup cursor.cache cursor.root with
    | error error => simp [found] at complete
    | ok value =>
      cases value with
      | none => simp [found] at complete
      | some value =>
        have same : value = size := by simpa [found] using complete
        subst value
        exact lookup_sound sound found
  · cases complete

end Eggshell.DB.NativeSize
