module

import Std

@[expose] public section

namespace Eggshell.LogicalText

/-- Half-open UTF-8 byte range. -/
structure ByteSpan where
  start : Nat
  stop : Nat
  deriving Repr, DecidableEq, BEq, Hashable, Ord

namespace ByteSpan

def valid (span : ByteSpan) : Bool := span.start < span.stop

def touches (left right : ByteSpan) : Bool :=
  left.start ≤ right.stop && right.start ≤ left.stop

def merge (left right : ByteSpan) : ByteSpan :=
  { start := Nat.min left.start right.start, stop := Nat.max left.stop right.stop }

end ByteSpan

/--
One normalized grapheme together with the exact source bytes that produced it.
Normalization is an input to the matcher, so the semantic algorithm and its
proofs do not depend on an operating-system Unicode implementation.
-/
structure Piece where
  text : String
  source : ByteSpan
  deriving Repr, DecidableEq

/-- A normalizer exposes a streaming fold together with its exact list meaning.
The matcher can consume pieces immediately instead of retaining an intermediate
piece for every character in a dump. -/
structure Normalizer where
  normalize : String → List Piece
  fold : {α : Type} → String → (α → Piece → α) → α → α
  fold_exact : ∀ {α : Type} (text : String) (step : α → Piece → α) (initial : α),
    fold text step initial = (normalize text).foldl step initial

instance : CoeFun Normalizer (fun _ => String → List Piece) := ⟨Normalizer.normalize⟩

def Normalizer.ofFunction (normalize : String → List Piece) : Normalizer :=
  ⟨normalize, fun text step initial => (normalize text).foldl step initial, by intros; rfl⟩

def asciiWordCharacter (character : Char) : Bool :=
  character.val < 128 && (character.isAlphanum || character = '_')

def asciiCompoundCharacter (character : Char) : Bool :=
  asciiWordCharacter character || character = '/' || character = '.'

def dropTrailingDots (characters : List Char) : List Char :=
  (characters.reverse.dropWhile (· = '.')).reverse

/-- The library's slice scan removes exactly the same suffix as the list
specification, without allocating a list (and its reversal) for the payload. -/
theorem dropEndWhile_exact (text : String.Slice) (predicate : Char → Bool) :
    (text.dropEndWhile predicate).copy.toList =
      (text.copy.toList.reverse.dropWhile predicate).reverse := by
  let kept := (text.dropEndWhile predicate).copy.toList
  let removed := (text.takeEndWhile predicate).copy.toList
  have split : kept ++ removed = text.copy.toList := by
    simpa only [String.toList_append] using congrArg String.toList
      (String.Slice.dropEndWhile_append_takeEndWhile (s := text) (pat := predicate))
  have removedAll : removed.all predicate = true := by
    simpa only [String.Slice.revAll_bool_eq] using
      (String.Slice.revAll_takeEndWhile (s := text) (pat := predicate))
  have last : kept.getLast?.any predicate = false := by
    simpa only [String.Slice.endsWith_bool_eq_getLast?] using
      (String.Slice.endsWith_dropEndWhile (s := text) (pat := predicate))
  have unchanged : kept.reverse.dropWhile predicate = kept.reverse := by
    have head : kept.reverse.head?.any predicate = false := by simpa using last
    cases h : kept.reverse with
    | nil => rfl
    | cons first tail => simp_all
  rw [← split, List.reverse_append,
    List.dropWhile_append_of_pos (fun a present =>
      List.all_eq_true.mp removedAll a (List.mem_reverse.mp present)),
    unchanged, List.reverse_reverse]

/--
Code paths and dotted identifiers are one logical unit. A leading `./` is only
relative-shell spelling, and sentence-final dots carry no identity.
-/
def canonicalAsciiCompound (text : String) : String :=
  let body := if text.startsWith "./" then text.drop 2 else text.toSlice
  (body.dropEndWhile (fun c => decide (c = '.'))).copy

theorem canonicalAsciiCompound_exact (text : String) :
    canonicalAsciiCompound text = String.ofList (dropTrailingDots
      (if text.startsWith "./" then text.toList.drop 2 else text.toList)) := by
  apply String.toList_inj.mp
  unfold canonicalAsciiCompound
  rw [dropEndWhile_exact]
  split <;> simp [dropTrailingDots]

/--
Natural-language matching uses logical tokens, not coincident characters.
ASCII words are units, while paths and dotted identifiers remain indivisible
compound units; other ASCII syntax is a boundary. Non-ASCII scalars remain
units so unsegmented scripts need no language-specific tokenizer. Every unit
retains its exact source bytes.
-/
structure NormalizerState (α : Type) where
  result : α
  word : String := ""
  wordStart : Nat := 0
  wordBytes : Nat := 0
  offset : Nat := 0

def NormalizerState.flush (emit : α → Piece → α) (state : NormalizerState α) : NormalizerState α :=
  if state.word.isEmpty then state else
    { state with
      result := emit state.result {
        text := canonicalAsciiCompound state.word
        source := { start := state.wordStart, stop := state.wordStart + state.wordBytes } }
      word := "", wordBytes := 0 }

def NormalizerState.step (emit : α → Piece → α)
    (state : NormalizerState α) (character : Char) : NormalizerState α :=
  let original := String.singleton character
  let bytes := original.toUTF8.size
  if asciiCompoundCharacter character then
    { state with
      wordStart := if state.word.isEmpty then state.offset else state.wordStart
      word := state.word ++ original.toLower
      wordBytes := state.wordBytes + bytes
      offset := state.offset + bytes }
  else
    let state := state.flush emit
    { state with
      result := emit state.result {
        text := if character.val < 128 || character.isWhitespace then " " else original.toLower
        source := { start := state.offset, stop := state.offset + bytes } }
      offset := state.offset + bytes }

def NormalizerState.mapResult (f : α → β) (state : NormalizerState α) : NormalizerState β :=
  ⟨f state.result, state.word, state.wordStart, state.wordBytes, state.offset⟩

theorem NormalizerState.flush_map (f : α → β) (left : α → Piece → α)
    (right : β → Piece → β) (compatible : ∀ a p, f (left a p) = right (f a) p)
    (state : NormalizerState α) :
    (state.flush left).mapResult f = (state.mapResult f).flush right := by
  unfold flush mapResult
  split <;> simp_all

theorem NormalizerState.step_map (f : α → β) (left : α → Piece → α)
    (right : β → Piece → β) (compatible : ∀ a p, f (left a p) = right (f a) p)
    (state : NormalizerState α) (character : Char) :
    (state.step left character).mapResult f = (state.mapResult f).step right character := by
  unfold step
  split
  · rfl
  · simp only [flush, mapResult]
    split <;> simp_all

def scan (text : String) (emit : α → Piece → α) (initial : α) : α :=
  ((text.foldl (NormalizerState.step emit) { result := initial }).flush emit).result

theorem scan_map (text : String) (f : α → β) (left : α → Piece → α)
    (right : β → Piece → β) (compatible : ∀ a p, f (left a p) = right (f a) p)
    (initial : α) : f (scan text left initial) = scan text right (f initial) := by
  have folded := List.foldl_hom (NormalizerState.mapResult f)
    (g₁ := NormalizerState.step left) (g₂ := NormalizerState.step right)
    (l := text.toList) (init := { result := initial })
    (fun state character => (NormalizerState.step_map f left right compatible state character).symm)
  have flushed := NormalizerState.flush_map f left right compatible
    (text.foldl (NormalizerState.step left) { result := initial })
  simp only [String.foldl_eq_foldl_toList] at flushed
  rw [← folded] at flushed
  simpa only [scan, String.foldl_eq_foldl_toList, NormalizerState.mapResult] using
    congrArg NormalizerState.result flushed

/-- One implementation emits either reference pieces or final logical units.
The fold law proves fusion preserves every normalized byte and source span. -/
def logicalNormalizer : Normalizer where
  normalize text := (scan text Array.push (#[] : Array Piece)).toList
  fold := scan
  fold_exact text step initial := by
    have mapped := scan_map text (fun pieces : Array Piece => pieces.foldl step initial)
      Array.push step (by intro a p; simp) #[]
    simpa [Array.foldl_toList] using mapped.symm

theorem logicalNormalizer_exact (text : String) (step : α → Piece → α) (initial : α) :
    scan text step initial = (logicalNormalizer text).foldl step initial :=
  logicalNormalizer.fold_exact text step initial

structure Unit where
  logical : ByteSpan
  source : ByteSpan
  text : String
  deriving Repr, DecidableEq, BEq, Hashable

structure T where
  original : String
  text : String
  units : List Unit
  deriving Repr, DecidableEq

def whitespacePiece (piece : Piece) : Bool :=
  !piece.text.isEmpty && piece.text.all Char.isWhitespace

theorem whitespacePiece_exact (piece : Piece) :
    whitespacePiece piece = (!piece.text.isEmpty && piece.text.toList.all Char.isWhitespace) := by
  simp [whitespacePiece]

structure Builder where
  output : ByteArray := ByteArray.empty
  units : Array Unit := #[]
  pendingSpace : Bool := false

def Builder.step (state : Builder) (piece : Piece) : Builder :=
  if whitespacePiece piece then { state with pendingSpace := true }
  else if piece.text.isEmpty then state
  else
    let output := if state.pendingSpace && !state.output.isEmpty &&
        state.output.get! (state.output.size - 1) != 32 then state.output.push 32 else state.output
    let start := output.size
    let bytes := piece.text.toUTF8
    { output := output ++ bytes
      units := state.units.push {
        logical := { start, stop := start + bytes.size }
        source := piece.source, text := piece.text }
      pendingSpace := false }

def Builder.finish (original : String) (state : Builder) : T :=
  { original, text := (String.fromUTF8? state.output).getD "", units := state.units.toList }

def build (normalize : Normalizer) (original : String) : T :=
  (normalize.fold original Builder.step {}).finish original

theorem build_exact (normalize : Normalizer) (original : String) :
    build normalize original = ((normalize original).foldl Builder.step {}).finish original := by
  simp only [build, normalize.fold_exact]

def unitText (piece : Piece) : Option String :=
  if whitespacePiece piece || piece.text.isEmpty then none else some piece.text

theorem Builder.step_unitTexts (state : Builder) (piece : Piece) :
    ((state.step piece).units.toList.map (·.text)) =
      state.units.toList.map (·.text) ++ (unitText piece).toList := by
  unfold step unitText
  split <;> simp_all
  split <;> simp_all

theorem Builder.fold_unitTexts (pieces : List Piece) (initial : Builder) :
    (pieces.foldl Builder.step initial).units.toList.map (·.text) =
      initial.units.toList.map (·.text) ++ pieces.filterMap unitText := by
  induction pieces generalizing initial with
  | nil => simp
  | cons piece rest ih =>
      rw [List.foldl_cons, ih, Builder.step_unitTexts]
      cases h : unitText piece <;> simp [h, List.append_assoc]

theorem build_unitTexts (normalize : Normalizer) (text : String) :
    (build normalize text).units.map (·.text) = (normalize text).filterMap unitText := by
  simp only [build_exact, Builder.finish]
  simpa using Builder.fold_unitTexts (normalize text) {}

def logical (original : String) : T := build logicalNormalizer original

def isEmpty (text : T) : Bool := text.units.isEmpty

def byteArraySlice? (bytes : ByteArray) (span : ByteSpan) : Option String := do
  if span.start ≥ span.stop || span.stop > bytes.size then none else
  String.fromUTF8? (bytes.extract span.start span.stop)

def byteSlice? (text : String) (span : ByteSpan) : Option String :=
  byteArraySlice? text.toUTF8 span

def logicalSlice? (text : T) (span : ByteSpan) : Option String :=
  byteSlice? text.text span

def sourceSlice? (text : T) (span : ByteSpan) : Option String :=
  byteSlice? text.original span

def unitsIn (text : T) (span : ByteSpan) : List Nat :=
  let rec visit : List Unit → Nat → List Nat
    | [], _ => []
    | unit :: tail, ordinal =>
        let rest := visit tail (ordinal + 1)
        if span.start ≤ unit.logical.start && unit.logical.stop ≤ span.stop then
          ordinal :: rest
        else rest
  visit text.units 0

def envelope? : List ByteSpan → Option ByteSpan
  | [] => none
  | head :: tail => some (tail.foldl ByteSpan.merge head)

def sourceSpan? (text : T) (logical : ByteSpan) : Option ByteSpan :=
  unitsIn text logical |>.filterMap (text.units[·]? |>.map (·.source)) |> envelope?

def coalesce (spans : List ByteSpan) : List ByteSpan :=
  let ordered := (spans.toArray.mergeSort fun left right =>
    left.start < right.start || (left.start = right.start && left.stop ≤ right.stop)).toList
  match ordered with
  | [] => []
  | head :: tail =>
      (tail.foldl (fun reversed next =>
        match reversed with
        | [] => [next]
        | current :: rest =>
            if current.touches next then current.merge next :: rest
            else next :: reversed) [head]).reverse

/-- Exact source pieces selected by logical evidence, without unmatched gaps. -/
def sourceSpans? (text : T) (logicalSpans : List ByteSpan) : Option (List ByteSpan) := do
  let spans := logicalSpans.filterMap (sourceSpan? text) |> coalesce
  if spans.isEmpty then none else pure spans

def sourceEnvelope? (text : T) (logicalSpans : List ByteSpan) : Option ByteSpan := do
  envelope? (← sourceSpans? text logicalSpans)

def unitSpan? (text : T) (first width : Nat) : Option ByteSpan := do
  if width = 0 then none else
  let head ← text.units[first]?
  let last ← text.units[first + width - 1]?
  pure { start := head.logical.start, stop := last.logical.stop }

structure Gram where
  span : ByteSpan
  first : Nat
  last : Nat
  text : String
  deriving Repr, DecidableEq

/-- List-based specification of all one-to-three-unit anchors, longest first. -/
def gramsReference (text : T) : List Gram :=
  [3, 2, 1].flatMap fun width =>
    if width > text.units.length then [] else
    (List.range (text.units.length - width + 1)).filterMap fun first => do
      let span ← unitSpan? text first width
      let surface ← logicalSlice? text span
      pure { span, first, last := first + width, text := surface }

def unitSpanArray? (units : Array Unit) (first width : Nat) : Option ByteSpan := do
  if width = 0 then none else
  let head ← units[first]?
  let last ← units[first + width - 1]?
  pure { start := head.logical.start, stop := last.logical.stop }

theorem unitSpanArray_exact (text : T) (first width : Nat) :
    unitSpanArray? text.units.toArray first width = unitSpan? text first width := by
  simp [unitSpanArray?, unitSpan?]

/-- Convert the unit table once. Each anchor uses two constant-time lookups;
large outcomes no longer repeatedly walk the prefix of a linked list. -/
def grams (text : T) : List Gram :=
  let units := text.units.toArray
  let bytes := text.text.toUTF8
  [3, 2, 1].flatMap fun width =>
    if width > units.size then [] else
    (List.range (units.size - width + 1)).filterMap fun first => do
      let span ← unitSpanArray? units first width
      let surface ← byteArraySlice? bytes span
      pure { span, first, last := first + width, text := surface }

/-- Every anchor, byte span, ordinal and ordering is unchanged by indexing. -/
theorem grams_exact (text : T) : grams text = gramsReference text := by
  simp [grams, gramsReference, unitSpanArray_exact, logicalSlice?, byteSlice?]

end Eggshell.LogicalText
