module

public import Eggshell.Storage.Objects
public import Eggshell.DB.Pages

@[expose] public section
namespace Eggshell.Storage.JsonFields
open Lean

/-- A field denotes bytes in the original immutable JSON, not a truncated or
re-serialized substitute. Missing fields and JSON null remain distinct. -/
structure Span where
  start : Nat
  stop : Nat
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

def Span.valid (span : Span) (source : ObjectRef) : Bool :=
  span.start < span.stop && span.stop ≤ source.bytes

abbrev Fields := List (String × Option Span)

def assign (fields : Fields) (key : String) (span : Span) : Fields :=
  fields.map fun (name, previous) => (name, if name = key then some span else previous)

theorem assign_keys (fields : Fields) (key : String) (span : Span) :
    (assign fields key span).map Prod.fst = fields.map Prod.fst := by
  simp [assign, List.map_map]

theorem assign_size (fields : Fields) (key : String) (span : Span) :
    (assign fields key span).length = fields.length := by simp [assign]

theorem assign_last (fields : Fields) (key : String) (old fresh : Span) :
    assign (assign fields key old) key fresh = assign fields key fresh := by
  simp only [assign, List.map_map]
  congr 1
  funext entry
  rcases entry with ⟨name, previous⟩
  by_cases same : name = key <;> simp [same]

theorem assign_other (fields : Fields) (key : String) (span : Span)
    (entry : String × Option Span) (different : entry.1 ≠ key) :
    entry ∈ assign fields key span ↔ entry ∈ fields := by
  simp only [assign, List.mem_map]
  constructor
  · rintro ⟨⟨name, value⟩, member, equal⟩
    have names : name = entry.1 := congrArg Prod.fst equal
    have untouched : name ≠ key := fun same => different (names.symm.trans same)
    have same : (name, value) = entry := by simpa [untouched] using equal
    exact same ▸ member
  · intro member
    exact ⟨entry, member, by simp [different]⟩

def collect (fields : Fields) (members : List (String × Span)) : Fields :=
  members.foldl (fun result (key, span) => assign result key span) fields

/-- All completed members, including duplicates, have exactly the same
last-assignment effect as a full object scan. No prior match is required. -/
theorem collect_exact (fields : Fields) (members : List (String × Span)) :
    collect fields members = fields.map (fun (key, previous) =>
      (key, members.foldl (fun value (name, span) => if key = name then some span else value) previous)) := by
  induction members generalizing fields with
  | nil => simp [collect]
  | cons member rest ih =>
    rcases member with ⟨name, span⟩
    simp only [collect, List.foldl_cons] at *
    rw [ih]
    simp only [assign, List.map_map]
    rfl

theorem collect_size (fields : Fields) (members : List (String × Span)) :
    (collect fields members).length = fields.length := by rw [collect_exact]; simp

/-- String probes retain at most the longest requested key. A long key or
body string is still validated, but cannot grow this resident buffer. -/
structure Probe (budget : Nat) where
  value : Option String := some ""
  bounded : ∀ text, value = some text → text.utf8ByteSize ≤ budget := by
    intro text equal; cases equal; simp

def Probe.append (probe : Probe budget) (text : String) : Probe budget :=
  match probe.value with
  | none => ⟨none, by simp⟩
  | some before =>
    let next := before ++ text
    if fits : next.utf8ByteSize ≤ budget then
      ⟨some next, by intro value equal; cases equal; exact fits⟩
    else ⟨none, by simp⟩

theorem Probe.append_none (probe : Probe budget) (text : String)
    (overflowed : probe.value = none) : (probe.append text).value = none := by
  simp [append, overflowed]

theorem Probe.append_exact (probe : Probe budget) (before text : String)
    (present : probe.value = some before) (fits : (before ++ text).utf8ByteSize ≤ budget) :
    (probe.append text).value = some (before ++ text) := by
  simp only [append, present]
  rw [dif_pos fits]

inductive Phase where
  | rootValue | rootDone
  | arrayFirst | arrayValue | arrayAfter
  | objectFirst | objectKey | objectColon | objectValue | objectAfter
  deriving Repr, BEq, DecidableEq, ToJson, FromJson

inductive Kind where
  | scalar | string | arrayOpen | arrayClose | objectOpen | objectClose | comma | colon
  deriving Repr, BEq, DecidableEq

inductive Action where
  | advance (next : Phase)
  | push (parent child : Phase)
  | pop
  deriving Repr, BEq, DecidableEq

def valueStep (afterValue : Phase) : Kind → Except String Action
  | .scalar | .string => .ok (.advance afterValue)
  | .arrayOpen => .ok (.push afterValue .arrayFirst)
  | .objectOpen => .ok (.push afterValue .objectFirst)
  | _ => .error "expected JSON value"

/-- Container syntax is checked even for unselected fields. The first and
subsequent item states differ so trailing commas cannot be accepted. -/
def step : Phase → Kind → Except String Action
  | .rootValue, token => valueStep .rootDone token
  | .arrayFirst, .arrayClose => .ok .pop
  | .arrayFirst, token | .arrayValue, token => valueStep .arrayAfter token
  | .arrayAfter, .arrayClose => .ok .pop
  | .arrayAfter, .comma => .ok (.advance .arrayValue)
  | .objectFirst, .objectClose => .ok .pop
  | .objectFirst, .string | .objectKey, .string => .ok (.advance .objectColon)
  | .objectColon, .colon => .ok (.advance .objectValue)
  | .objectValue, token => valueStep .objectAfter token
  | .objectAfter, .objectClose => .ok .pop
  | .objectAfter, .comma => .ok (.advance .objectKey)
  | _, _ => .error "unexpected JSON token"

theorem no_array_trailing_comma : (step .arrayValue .arrayClose).isOk = false := rfl
theorem no_object_trailing_comma : (step .objectKey .objectClose).isOk = false := rfl
theorem no_root_suffix (token : Kind) : (step .rootDone token).isOk = false := by
  cases token <;> rfl
theorem push_finishes_parent (phase : Phase) (token : Kind) (parent child : Phase)
    (accepted : step phase token = .ok (.push parent child)) :
    parent = .rootDone ∨ parent = .arrayAfter ∨ parent = .objectAfter := by
  cases phase <;> cases token <;> simp_all [step, valueStep]

structure Reader where
  store : ObjectStore
  source : ObjectRef
  stop : Nat
  cursor : IO.Ref RangeCursor
  page : IO.Ref (BoundedBytes 4096)
  position : IO.Ref Nat
  absolute : IO.Ref Nat

def Reader.create (store : ObjectStore) (source : ObjectRef) : IO Reader := do
  pure ⟨store, source, source.bytes, ← IO.mkRef (rangeCursor source 0 source.bytes),
    ← IO.mkRef ⟨ByteArray.empty, by simp⟩, ← IO.mkRef 0, ← IO.mkRef 0⟩

def Reader.createRange (store : ObjectStore) (source : ObjectRef) (span : Span) : IO Reader := do
  unless span.valid source do throw (IO.userError "invalid JSON reader range")
  pure ⟨store, source, span.stop, ← IO.mkRef (rangeCursor source span.start (span.stop - span.start)),
    ← IO.mkRef ⟨ByteArray.empty, by simp⟩, ← IO.mkRef 0, ← IO.mkRef span.start⟩

def Reader.peek (reader : Reader) : IO (Option UInt8) := do
  repeat
    let page ← reader.page.get
    let offset ← reader.position.get
    if offset < page.data.size then return some page.data[offset]!
    let cursor ← reader.cursor.get
    if cursor.todo.isEmpty then return none
    let next ← reader.store.readPage cursor 4096
    reader.page.set ⟨next.data, next.bound⟩
    reader.position.set 0
    reader.cursor.set next.next

def Reader.take (reader : Reader) : IO UInt8 := do
  let some byte ← reader.peek | throw (IO.userError "unexpected end of JSON")
  reader.position.modify (· + 1)
  reader.absolute.modify (· + 1)
  pure byte

def Reader.takeBytes (reader : Reader) (count : Nat) : IO ByteArray := do
  let mut bytes := ByteArray.empty
  for _ in [0:count] do bytes := bytes.push (← reader.take)
  pure bytes

def whitespace (byte : UInt8) : Bool := [9, 10, 13, 32].contains byte.toNat
def digit (byte : UInt8) : Bool := 48 ≤ byte.toNat && byte.toNat ≤ 57
def hex (byte : UInt8) : Option Nat :=
  if digit byte then some (byte.toNat - 48)
  else if 65 ≤ byte.toNat && byte.toNat ≤ 70 then some (byte.toNat - 55)
  else if 97 ≤ byte.toNat && byte.toNat ≤ 102 then some (byte.toNat - 87)
  else none

def unicodeWord (bytes : ByteArray) : Option Nat := do
  unless bytes.size == 4 do none
  let mut result := 0
  for byte in bytes do result := result * 16 + (← hex byte)
  pure result

/-- Delegate only a single, at most twelve-byte escape sequence to Lean's
parser. This preserves its lone-surrogate replacement/backtracking behavior. -/
def Reader.escape (reader : Reader) : IO String := do
  let slash ← reader.take
  let code ← reader.take
  let mut bytes := ByteArray.empty.push slash |>.push code
  if code == 117 then
    let digits ← reader.takeBytes 4
    let some word := unicodeWord digits | throw (IO.userError "invalid JSON unicode escape")
    bytes := bytes ++ digits
    if 0xD800 ≤ word && word < 0xDC00 then
      let start ← reader.absolute.get
      let look ← DB.readRange reader.store reader.source start (min 6 (reader.stop - start))
      if look.size == 6 && look[0]! == 92 && look[1]! == 117 then
        if let some low := unicodeWord (look.extract 2 6) then
          if 0xDC00 ≤ low && low < 0xE000 then bytes := bytes ++ (← reader.takeBytes 6)
  let some raw := String.fromUTF8? bytes | throw (IO.userError "invalid JSON escape UTF-8")
  IO.ofExcept (Json.parse ("\"" ++ raw ++ "\"") >>= Json.getStr?)

def plainAscii (byte : UInt8) : Bool :=
  32 ≤ byte.toNat && byte.toNat < 128 && byte != 34 && byte != 92

def asciiEnd (bytes : ByteArray) (position : Nat) : Nat → Nat
  | 0 => position
  | remaining + 1 =>
    if plainAscii bytes[position]! then asciiEnd bytes (position + 1) remaining else position

theorem asciiEnd_between (bytes : ByteArray) (position remaining : Nat) :
    position ≤ asciiEnd bytes position remaining ∧
      asciiEnd bytes position remaining ≤ position + remaining := by
  induction remaining generalizing position with
  | zero => simp [asciiEnd]
  | succ remaining ih =>
    simp only [asciiEnd]
    split
    · have := ih (position + 1); omega
    · omega

theorem asciiEnd_progress (bytes : ByteArray) (position remaining : Nat)
    (plain : plainAscii bytes[position]! = true) :
    position < asciiEnd bytes position (remaining + 1) := by
  simp only [asciiEnd, plain, ↓reduceIte]
  have := (asciiEnd_between bytes (position + 1) remaining).1
  omega

/-- Ordinary text is consumed a page at a time, avoiding an IO-ref roundtrip
per byte. Escapes and Unicode boundaries still follow the scalar decoder. -/
def Reader.asciiRun (reader : Reader) : IO String := do
  let page ← reader.page.get
  let position ← reader.position.get
  let stop := asciiEnd page.data position (page.data.size - position)
  unless position < stop do throw (IO.userError "JSON ASCII scanner made no progress")
  let some text := String.fromUTF8? (page.data.extract position stop) |
    throw (IO.userError "invalid JSON ASCII run")
  reader.position.set stop
  reader.absolute.modify (· + (stop - position))
  pure text

/-- One restart-safe string piece. The cursor ends after a complete UTF-8
scalar/escape or an ASCII page, never inside a surrogate pair. `none` consumes
the closing quote. Both ordinary parsing and resumable storage use this step. -/
def Reader.stringPiece (reader : Reader) : IO (Option String) := do
  let some head ← reader.peek | throw (IO.userError "unterminated JSON string")
  if head == 34 then
    let _ ← reader.take
    return none
  if head == 92 then return some (← reader.escape)
  if plainAscii head then return some (← reader.asciiRun)
  if head.toNat < 32 then throw (IO.userError "control byte in JSON string")
  let count := if head.toNat < 128 then 1 else if head.toNat < 224 then 2
    else if head.toNat < 240 then 3 else 4
  let bytes ← reader.takeBytes count
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid JSON UTF-8")
  pure (some text)

/-- Decode a string into bounded pieces. Consumers can persist each piece;
neither the decoded string nor its escaped representation is accumulated here. -/
def Reader.stringChunks (reader : Reader) (emit : String → IO Unit) : IO Unit := do
  unless (← reader.take) == 34 do throw (IO.userError "expected JSON string")
  repeat
    let some piece ← reader.stringPiece | return
    emit piece

def Reader.string (reader : Reader) (budget : Nat) : IO (Option String) := do
  let probe ← IO.mkRef ({} : Probe budget)
  reader.stringChunks fun text => probe.modify (·.append text)
  pure (← probe.get).value

/-- Only a bounded exponent accumulator is needed for Lean's positive-
exponent validity check. Whole/fraction digits never become a large Nat. -/
def cappedDigit (limit current : Nat) (byte : UInt8) : Nat :=
  min (limit + 1) (10 * current + (byte.toNat - 48))

theorem cappedDigit_bound (limit current : Nat) (byte : UInt8) :
    cappedDigit limit current byte ≤ limit + 1 := Nat.min_le_left _ _

theorem cappedDigit_exact (limit current : Nat) (byte : UInt8) :
    cappedDigit limit (min (limit + 1) current) byte =
      min (limit + 1) (10 * current + (byte.toNat - 48)) := by
  unfold cappedDigit
  by_cases fits : current ≤ limit + 1
  · rw [Nat.min_eq_right fits]
  · rw [Nat.min_eq_left (by omega), Nat.min_eq_left (by omega)]

def Reader.digits (reader : Reader) (limit : Nat := 0) : IO (Nat × Nat) := do
  let mut count := 0
  let mut value := 0
  repeat
    let some byte ← reader.peek | break
    unless digit byte do break
    let _ ← reader.take
    count := count + 1
    value := cappedDigit limit value byte
  if count == 0 then throw (IO.userError "expected JSON digit")
  pure (count, value)

def Reader.number (reader : Reader) : IO Unit := do
  if (← reader.peek) == some 45 then let _ ← reader.take; pure ()
  if (← reader.peek) == some 48 then let _ ← reader.take; pure ()
  else let _ ← reader.digits; pure ()
  if (← reader.peek) == some 46 then
    let _ ← reader.take
    let (decimals, _) ← reader.digits
    if decimals > USize.size then throw (IO.userError "too many decimals")
  if [some 101, some 69].contains (← reader.peek) then
    let _ ← reader.take
    let negative := (← reader.peek) == some 45
    if negative || (← reader.peek) == some 43 then let _ ← reader.take; pure ()
    let (_, exponent) ← reader.digits (if negative then 0 else USize.size)
    unless negative || exponent ≤ USize.size do throw (IO.userError "exp too large")

structure Token where
  kind : Kind
  span : Span
  key : Option String := none

def Reader.token (reader : Reader) (keyBudget : Nat) : IO (Option Token) := do
  while (← reader.peek).any whitespace do let _ ← reader.take; pure ()
  let some byte ← reader.peek | return none
  let start ← reader.absolute.get
  let (kind, key) ← match byte.toNat with
    | 34 => pure (.string, ← reader.string keyBudget)
    | 91 => let _ ← reader.take; pure (.arrayOpen, none)
    | 93 => let _ ← reader.take; pure (.arrayClose, none)
    | 123 => let _ ← reader.take; pure (.objectOpen, none)
    | 125 => let _ ← reader.take; pure (.objectClose, none)
    | 44 => let _ ← reader.take; pure (.comma, none)
    | 58 => let _ ← reader.take; pure (.colon, none)
    | 110 | 116 | 102 => do
      let expected := if byte == 110 then "null" else if byte == 116 then "true" else "false"
      unless (← reader.takeBytes expected.utf8ByteSize) == expected.toUTF8 do
        throw (IO.userError "invalid JSON literal")
      pure (.scalar, none)
    | _ => do
      unless byte == 45 || digit byte do throw (IO.userError "invalid JSON value")
      reader.number
      pure (.scalar, none)
  pure (some ⟨kind, ⟨start, ← reader.absolute.get⟩, key⟩)

structure Index where
  source : ObjectRef
  fields : Fields
  deriving ToJson, FromJson

def Index.valid (index : Index) : Bool :=
  index.fields.all (fun (_, span) => span.all (·.valid index.source))

/-- Suspended parent states are immutable records rather than a resident
stack proportional to the nesting depth. Sibling values reuse the same frame. -/
def push (store : ObjectStore) (phase : Phase) (tail : Option ObjectRef) : IO ObjectRef :=
  store.put (.record (toJson ("eggshell.json.parent.v1", phase)).compress tail.toList)

def pop (store : ObjectStore) (head : ObjectRef) : IO (Phase × Option ObjectRef) := do
  let .record metadata dependencies ← store.get head | throw (IO.userError "invalid JSON parent")
  let (format, phase) : String × Phase ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.json.parent.v1" && dependencies.length ≤ 1 do
    throw (IO.userError "invalid JSON parent state")
  pure (phase, dependencies.head?)

/-- Validate the entire document, recording only requested root-field ranges.
Only the current parent is resident; the byte-tree reader retains its logarithmic
traversal cursor. No field is published until its complete value passes syntax
validation. This is a parser-state bound, not a whole-process RSS guarantee. -/
def scan (store : ObjectStore) (source : ObjectRef) (keys : List String) : IO Index := do
  let reader ← Reader.create store source
  let keyBudget := keys.foldl (fun bound key => max bound key.utf8ByteSize) 0
  let mut fields : Fields := keys.map (·, none)
  let mut phase := Phase.rootValue
  let mut parents : Option ObjectRef := none
  let mut depth := 0
  let mut selected : Option String := none
  let mut start := 0
  let mut rootObject := false
  repeat
    let some token ← reader.token keyBudget | break
    if phase == .rootValue then rootObject := token.kind == .objectOpen
    if depth == 1 && rootObject then
      if phase == .objectFirst || phase == .objectKey then
        selected := token.key.filter keys.contains
      if phase == .objectValue then start := token.span.start
    let action ← IO.ofExcept (step phase token.kind)
    match action with
    | .advance next => phase := next
    | .push parent child =>
      parents := some (← push store parent parents)
      phase := child
      depth := depth + 1
    | .pop =>
      let some head := parents | throw (IO.userError "unmatched JSON container")
      let (next, tail) ← pop store head
      phase := next
      parents := tail
      depth := depth - 1
    if depth == 1 && phase == .objectAfter && rootObject then
      if let some key := selected then fields := assign fields key ⟨start, token.span.stop⟩
      selected := none
  unless phase == .rootDone && parents.isNone && depth == 0 &&
      (← reader.absolute.get) == source.bytes do
    throw (IO.userError "incomplete JSON document")
  unless rootObject do throw (IO.userError "hook JSON root must be an object")
  let index : Index := ⟨source, fields⟩
  unless index.valid do throw (IO.userError "JSON field range exceeds source")
  pure index

def Index.select (index : Index) (keys : List String) : Index :=
  {index with fields := index.fields.filter (fun (key, _) => keys.contains key)}

/-- Compatibility boundary: selected values still use the native AST. The
unselected body is never loaded; callers must select only what they consume. -/
def Index.read (index : Index) (store : ObjectStore) (key : String)
    (maxBytes : Option Nat := none) : IO (Option Json) := do
  let some (_, result) := index.fields.find? (fun (name, _) => name == key) |
    throw (IO.userError "JSON field was not indexed")
  let some span := result | return none
  unless span.valid index.source do throw (IO.userError "invalid JSON field range")
  for limit in maxBytes do
    unless span.stop - span.start ≤ limit do
      throw (IO.userError "indexed search unresolved: captured query field needs streaming interpretation")
  let bytes ← DB.readRange store index.source span.start (span.stop - span.start)
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid JSON field UTF-8")
  return some (← IO.ofExcept (Json.parse text))

def Index.project (index : Index) (store : ObjectStore) (keys : List String) : IO Json := do
  let mut values := []
  for key in keys do
    if let some value ← index.read store key then values := (key, value) :: values
  pure (Json.mkObj values.reverse)

end Eggshell.Storage.JsonFields
