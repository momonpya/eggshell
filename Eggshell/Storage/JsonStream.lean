module

public import Eggshell.Storage.JsonFields
public import Eggshell.Storage.ByteWriter
public import Eggshell.Storage.Sequence

@[expose] public section
namespace Eggshell.Storage.JsonStream
open Lean JsonFields

/-- Lean's decimal printer uses scientific notation only after this many
fractional positions. The mantissa stays in byte storage, never a large Nat. -/
def decimalPlaces (digits exponent : Nat) : Nat := min exponent (digits + 9)

theorem decimalPlaces_bound (digits exponent : Nat) :
    decimalPlaces digits exponent ≤ digits + 9 := Nat.min_le_right _ _

theorem decimalPlaces_reconstruct (digits exponent : Nat) :
    decimalPlaces digits exponent + (exponent - decimalPlaces digits exponent) = exponent := by
  have := Nat.min_le_left exponent (digits + 9)
  unfold decimalPlaces
  omega

def zeros (writer : ByteWriter.Writer) (count : Nat) : IO Unit := do
  let mut remaining := count
  while remaining > 0 do
    let amount := min 4096 remaining
    writer.write ⟨Array.replicate amount 48⟩
    remaining := remaining - amount

/-- The lexical number has already passed Reader.number. Decimal digits are
copied to chunks; powers of ten become streamed zeroes, not giant integers.
Exponent/position counters still use Nat, with size proportional to their
encoded magnitude. This is not a constant-memory bound for arbitrary counters. -/
def number (sourceStore target : ObjectStore) (source : ObjectRef) (span : Span) : IO ObjectRef := do
  let reader ← Reader.createRange sourceStore source span
  let negative := (← reader.peek) == some 45
  if negative then let _ ← reader.take; pure ()
  let mantissa ← ByteWriter.create target
  let mut count := 0
  let mut nonzeroEnd := 0
  let mut decimals := 0
  let mut fraction := false
  while (← reader.peek).isSome do
    let some byte ← reader.peek | break
    if byte == 101 || byte == 69 then break
    let _ ← reader.take
    if byte == 46 then fraction := true
    else
      unless digit byte do throw (IO.userError "invalid normalized JSON number")
      if fraction then decimals := decimals + 1
      if byte != 48 || count > 0 then
        mantissa.write (ByteArray.empty.push byte)
        count := count + 1
        if byte != 48 then nonzeroEnd := count
  let isZero := count == 0
  if isZero then
    mantissa.text "0"
    count := 1
  let digits ← mantissa.finish
  let mut exponent := 0
  let mut exponentNegative := false
  if (← reader.peek).isSome then
    let _ ← reader.take
    exponentNegative := (← reader.peek) == some 45
    if exponentNegative || (← reader.peek) == some 43 then let _ ← reader.take; pure ()
    while (← reader.peek).isSome do
      let byte ← reader.take
      unless digit byte do throw (IO.userError "invalid normalized JSON exponent")
      exponent := exponent * 10 + (byte.toNat - 48)
  let result ← ByteWriter.create target
  if negative && !isZero then result.text "-"
  if !exponentNegative && exponent ≥ decimals then
    result.copyRange target digits 0 count
    if !isZero then zeros result (exponent - decimals)
  else
    let scale := if exponentNegative then decimals + exponent else decimals - exponent
    let places := decimalPlaces count scale
    let scientific := scale - places
    let whole := count - places
    if whole == 0 then result.text "0"
    else result.copyRange target digits 0 whole
    if scientific > 0 || nonzeroEnd > whole then
      result.text "."
      if nonzeroEnd > 0 then
        zeros result (places - count)
        result.copyRange target digits whole (nonzeroEnd - whole)
      if scientific > 0 then result.text ("e-" ++ toString scientific)
  result.finish

/-- String payloads and object keys share the native escape implementation,
applied to each decoded page rather than to the whole string. -/
def string (reader : Reader) (target : ObjectStore) (keepDecoded : Bool) :
    IO (ObjectRef × Option ObjectRef) := do
  let literal ← ByteWriter.create target
  let decoded ← if keepDecoded then some <$> ByteWriter.create target else pure none
  literal.text "\""
  reader.stringChunks fun text => do
    literal.text (Json.escape text)
    if let some decoded := decoded then decoded.text text
  literal.text "\""
  pure (← literal.finish, ← decoded.mapM ByteWriter.Writer.finish)

structure Member where
  key : ObjectRef
  literal : ObjectRef
  value : ObjectRef
  position : Nat

def Member.write (member : Member) (store : ObjectStore) : IO ObjectRef :=
  store.put (.record (toJson ("eggshell.json.member.v1", member.position)).compress
    [member.key, member.literal, member.value])

def member (store : ObjectStore) (ref : ObjectRef) : IO Member := do
  let .record metadata [key, literal, value] ← store.get ref |
    throw (IO.userError "invalid stored JSON member")
  let (format, position) : String × Nat ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.json.member.v1" do throw (IO.userError "invalid stored JSON member format")
  pure ⟨key, literal, value, position⟩

/-- Last-source-position selection is independent of merge grouping. Equal
positions are right-biased; distinct parser members have distinct positions. -/
def newest (older newer : Nat × α) : Nat × α :=
  if older.1 ≤ newer.1 then newer else older

theorem newest_position (older newer : Nat × α) :
    (newest older newer).1 = max older.1 newer.1 := by
  by_cases ordered : older.1 ≤ newer.1
  · simp [newest, ordered, Nat.max_eq_right ordered]
  · simp [newest, ordered, Nat.max_eq_left (show newer.1 ≤ older.1 by omega)]

theorem newest_associative (a b c : Nat × α) :
    newest (newest a b) c = newest a (newest b c) := by
  by_cases ab : a.1 ≤ b.1 <;> by_cases bc : b.1 ≤ c.1 <;>
    by_cases ac : a.1 ≤ c.1 <;>
      simp only [newest, ab, bc, ac, if_true, if_false] <;> omega

theorem newest_last (older newer : Nat × α) (ordered : older.1 ≤ newer.1) :
    newest older newer = newer := if_pos ordered

def comparePage (left right : ByteArray) (offset : Nat) : Nat → Ordering
  | 0 => .eq
  | fuel + 1 =>
    if left[offset]! < right[offset]! then .lt
    else if right[offset]! < left[offset]! then .gt
    else comparePage left right (offset + 1) fuel

/-- Decoded UTF-8 key order, independent of hashing, escaping, or chunk layout. -/
def compareKeys (store : ObjectStore) (left right : ObjectRef) : IO Ordering := do
  let common := min left.bytes right.bytes
  let mut offset := 0
  while offset < common do
    let count := min 4096 (common - offset)
    let a ← DB.readRange store left offset count
    let b ← DB.readRange store right offset count
    match comparePage a b 0 count with
    | .eq => offset := offset + count
    | other => return other
  pure (compare left.bytes right.bytes)

def cons (store : ObjectStore) (item : ObjectRef) (tail : Option ObjectRef) : IO ObjectRef :=
  store.put (.record "eggshell.json.run.v1" (item :: tail.toList))

def uncons (store : ObjectStore) (root : ObjectRef) : IO (ObjectRef × Option ObjectRef) := do
  let .record "eggshell.json.run.v1" (item :: tail) ← store.get root |
    throw (IO.userError "invalid JSON merge run")
  unless tail.length ≤ 1 do throw (IO.userError "invalid JSON merge tail")
  pure (item, tail.head?)

def reverseRun (store : ObjectStore) (input : Option ObjectRef) : IO (Option ObjectRef) := do
  let mut cursor := input
  let mut result := none
  while let some head := cursor do
    let (item, tail) ← uncons store head
    result := some (← cons store item result)
    cursor := tail
  pure result

/-- Stable merge: the older run wins equal keys, retaining source order among
duplicates. Only two member heads and a disk-backed output cursor are resident. -/
def merge (store : ObjectStore) (left right : ObjectRef) : IO ObjectRef := do
  let mut a := some left
  let mut b := some right
  let mut result := none
  while a.isSome || b.isSome do
    let first ← a.mapM (uncons store)
    let second ← b.mapM (uncons store)
    let selectLeft ← match first, second with
      | some (x, _), some (y, _) => do
        let x ← member store x
        let y ← member store y
        pure ((← compareKeys store x.key y.key) != .gt)
      | some _, none => pure true
      | _, _ => pure false
    if selectLeft then
      let some (item, tail) := first | throw (IO.userError "missing left JSON merge head")
      result := some (← cons store item result)
      a := tail
    else
      let some (item, tail) := second | throw (IO.userError "missing right JSON merge head")
      result := some (← cons store item result)
      b := tail
  let some ordered ← reverseRun store result | throw (IO.userError "empty JSON merge")
  pure ordered

def carryRun (store : ObjectStore) (run : ObjectRef) : List (Option ObjectRef) → IO (List (Option ObjectRef))
  | [] => pure [some run]
  | none :: rest => pure (some run :: rest)
  | some older :: rest => do
    pure (none :: (← carryRun store (← merge store older run) rest))

structure Items where
  cursor : ObjectRef

def Items.start (store : ObjectStore) (root : ObjectRef) : IO Items := do
  pure ⟨← Sequence.pushCursor store root (← Sequence.emptyCursor store)⟩

def Items.next (items : Items) (store : ObjectStore) : IO (Option ObjectRef × Items) := do
  let mut cursor := items.cursor
  repeat
    let page ← Sequence.readStoredPage store cursor 1 64
    cursor := page.cursor
    if let some item := page.items[0]? then return (some item, ⟨cursor⟩)
    if page.complete then return (none, ⟨cursor⟩)

def sortMembers (store : ObjectStore) (sequence : ObjectRef) : IO ObjectRef := do
  let mut items ← Items.start store sequence
  let mut runs := []
  repeat
    let (item, next) ← items.next store
    items := next
    let some item := item | break
    runs ← carryRun store (← cons store item none) runs
  let mut result := none
  for run in runs.reverse.filterMap id do
    result := some (← match result with
      | none => pure run
      | some older => merge store older run)
  let mut retained := []
  let mut pending : Option ObjectRef := none
  while let some head := result do
    let (item, tail) ← uncons store head
    let mut selected := item
    if let some previous := pending then
      let p ← member store previous
      let n ← member store item
      if (← compareKeys store p.key n.key) != .eq then
        retained ← Sequence.carryStored store (← store.put (.record "sequence.leaf" [previous])) retained
      else selected := (newest (p.position, previous) (n.position, item)).2
    pending := some selected
    result := tail
  if let some last := pending then
    retained ← Sequence.carryStored store (← store.put (.record "sequence.leaf" [last])) retained
  Sequence.writeFrontier store retained

structure Frame where
  phase : Phase := .rootValue
  frontier : List (Option ObjectRef) := []
  key : Option ObjectRef := none

def saveFrame (store : ObjectStore) (frame : Frame) (parents : Option ObjectRef) : IO ObjectRef := do
  let values ← Sequence.writeFrontier store frame.frontier
  store.put (.record (toJson ("eggshell.json.frame.v1", frame.phase, frame.key.isSome,
    parents.isSome)).compress (values :: (frame.key.toList ++ parents.toList)))

def loadFrame (store : ObjectStore) (ref : ObjectRef) : IO (Frame × Option ObjectRef) := do
  let .record metadata dependencies ← store.get ref | throw (IO.userError "invalid JSON frame")
  let (format, phase, hasKey, hasParent) : String × Phase × Bool × Bool ←
    IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.json.frame.v1" &&
      dependencies.length == 1 + (if hasKey then 1 else 0) + (if hasParent then 1 else 0) do
    throw (IO.userError "invalid JSON frame dependencies")
  let some values := dependencies[0]? | throw (IO.userError "missing JSON sequence")
  let frontier ← Sequence.readFrontier store (values.height + 1) values
  pure (⟨phase, frontier, if hasKey then dependencies[1]? else none⟩,
    if hasParent then dependencies[if hasKey then 2 else 1]? else none)

def Frame.accept (frame : Frame) (store : ObjectStore) (node : ObjectRef) : IO Frame := do
  let item ← if frame.phase == .objectAfter then do
      let some pair := frame.key | throw (IO.userError "missing JSON object key")
      let .record metadata [key, literal] ← store.get pair |
        throw (IO.userError "invalid JSON object key")
      let (format, position) : String × Nat ← IO.ofExcept (Json.parse metadata >>= fromJson?)
      unless format == "eggshell.json.key.v1" do throw (IO.userError "invalid JSON object key format")
      Member.write ⟨key, literal, node, position⟩ store
    else pure node
  let frontier ← Sequence.carryStored store (← store.put (.record "sequence.leaf" [item])) frame.frontier
  pure {frame with frontier, key := none}

/-- The parser retains one container and logarithmic sibling roots. Ancestors
are immutable frames; neither nested arrays nor objects build an in-memory AST. -/
def parse (sourceStore target : ObjectStore) (source : ObjectRef) (span : Span) : IO ObjectRef := do
  let reader ← Reader.createRange sourceStore source span
  let mut frame : Frame := {}
  let mut parents : Option ObjectRef := none
  repeat
    while (← reader.peek).any whitespace do let _ ← reader.take; pure ()
    let some head ← reader.peek | break
    let start ← reader.absolute.get
    let isKey := frame.phase == .objectFirst || frame.phase == .objectKey
    let (kind, node, key) ← if head == 34 then do
        let (literal, decoded) ← string reader target isKey
        let node ← target.put (.record "eggshell.json.scalar.v1" [literal])
        let key ← decoded.mapM fun decoded => target.put
          (.record (toJson ("eggshell.json.key.v1", start)).compress [decoded, literal])
        pure (Kind.string, some node, key)
      else do
        let some token ← reader.token 0 | throw (IO.userError "missing JSON token")
        let node ← if token.kind == .scalar then do
            let literal ← if digit head || head == 45 then number sourceStore target source token.span
              else do
                let writer ← ByteWriter.create target
                writer.copyRange sourceStore source token.span.start (token.span.stop - token.span.start)
                writer.finish
            some <$> target.put (.record "eggshell.json.scalar.v1" [literal])
          else pure none
        pure (token.kind, node, none)
    let action ← IO.ofExcept (step frame.phase kind)
    match action with
    | .advance next =>
      frame := {frame with phase := next}
      if isKey && kind == .string then frame := {frame with key}
      else if let some node := node then frame ← frame.accept target node
    | .push parent child =>
      parents := some (← saveFrame target {frame with phase := parent} parents)
      frame := {phase := child}
    | .pop =>
      let sequence ← Sequence.writeFrontier target frame.frontier
      let node ← if kind == .objectClose then do
          target.put (.record "eggshell.json.object.v1" [← sortMembers target sequence])
        else target.put (.record "eggshell.json.array.v1" [sequence])
      let some parent := parents | throw (IO.userError "unmatched JSON container")
      let (restored, tail) ← loadFrame target parent
      frame ← restored.accept target node
      parents := tail
  unless frame.phase == .rootDone && parents.isNone && (← reader.absolute.get) == span.stop do
    throw (IO.userError "incomplete stored JSON document")
  let root ← Sequence.writeFrontier target frame.frontier
  let (some value, remaining) ← (← Items.start target root).next target |
    throw (IO.userError "missing stored JSON value")
  unless (← remaining.next target).1.isNone do throw (IO.userError "multiple stored JSON values")
  pure value

/-- The serializer's work stack is stored too: depth does not become recursive
IO calls or a resident list. Output is rechunked once, at canonical boundaries. -/
def enqueue (store : ObjectStore) (kind : String) (ref : Option ObjectRef)
    (tail : Option ObjectRef) : IO ObjectRef :=
  store.put (.record (toJson ("eggshell.json.output.v1", kind, ref.isSome, tail.isSome)).compress
    (ref.toList ++ tail.toList))

def render (store : ObjectStore) (root : ObjectRef) : IO ObjectRef := do
  let output ← ByteWriter.create store
  let mut todo := some (← enqueue store "node" (some root) none)
  while let some head := todo do
    let .record metadata dependencies ← store.get head | throw (IO.userError "invalid JSON output frame")
    let (format, kind, hasRef, hasTail) : String × String × Bool × Bool ←
      IO.ofExcept (Json.parse metadata >>= fromJson?)
    unless format == "eggshell.json.output.v1" &&
        dependencies.length == (if hasRef then 1 else 0) + (if hasTail then 1 else 0) do
      throw (IO.userError "invalid JSON output dependencies")
    let ref := if hasRef then dependencies[0]? else none
    todo := if hasTail then dependencies[if hasRef then 1 else 0]? else none
    match kind with
    | "text" =>
      let some ref := ref | throw (IO.userError "missing JSON literal")
      output.copyRange store ref 0 ref.bytes
    | "comma" => output.text ","
    | "colon" => output.text ":"
    | "arrayEnd" => output.text "]"
    | "objectEnd" => output.text "}"
    | "node" =>
      let some ref := ref | throw (IO.userError "missing JSON node")
      match ← store.get ref with
      | .record "eggshell.json.scalar.v1" [literal] => output.copyRange store literal 0 literal.bytes
      | .record "eggshell.json.array.v1" [items] =>
        output.text "["
        todo := some (← enqueue store "arrayEnd" none todo)
        todo := some (← enqueue store "arrayFirst" (some (← Items.start store items).cursor) todo)
      | .record "eggshell.json.object.v1" [items] =>
        output.text "{"
        todo := some (← enqueue store "objectEnd" none todo)
        todo := some (← enqueue store "objectFirst" (some (← Items.start store items).cursor) todo)
      | _ => throw (IO.userError "invalid stored JSON node")
    | "arrayFirst" | "arrayNext" | "objectFirst" | "objectNext" =>
      let some ref := ref | throw (IO.userError "missing JSON items")
      let object := kind == "objectFirst" || kind == "objectNext"
      let first := kind == "arrayFirst" || kind == "objectFirst"
      let (item, remaining) ← (Items.mk ref).next store
      if let some item := item then
        if !first then output.text ","
        todo := some (← enqueue store (if object then "objectNext" else "arrayNext")
          (some remaining.cursor) todo)
        if object then
          let field ← member store item
          todo := some (← enqueue store "node" (some field.value) todo)
          todo := some (← enqueue store "colon" none todo)
          todo := some (← enqueue store "text" (some field.literal) todo)
        else todo := some (← enqueue store "node" (some item) todo)
    | _ => throw (IO.userError "invalid JSON output instruction")
  output.finish

def normalize (sourceStore target : ObjectStore) (source : ObjectRef) (span : Span) : IO ObjectRef := do
  render target (← parse sourceStore target source span)

end Eggshell.Storage.JsonStream
