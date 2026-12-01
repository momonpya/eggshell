module

public import Eggshell.DB.TokenRanges
public import Eggshell.DB.MemoryIndex
public import Eggshell.DB.SurfaceLayout
public import Eggshell.DB.LineIndex

@[expose] public section
namespace Eggshell.DB.TextIndex
open LogicalText Storage

structure Word where
  start : Nat
  trim : TokenRanges.Trim := {}
  first : Option Nat := none
  second : Option Nat := none
  deriving Lean.ToJson, Lean.FromJson

def Word.step (word : Word) (character : Char) : Word := {
  word with
  trim := word.trim.step character
  first := word.first.or (some character.toNat)
  second := if word.trim.total = 1 then some character.toNat else word.second }

structure Token where
  source : ByteSpan
  normalized : ByteSpan
  scalar : Option Char := none
  separated : Bool := false

def Word.token (word : Word) : Option Token :=
  let skip := if word.first == some '.'.toNat && word.second == some '/'.toNat then 2 else 0
  if skip < word.trim.kept then
    some ⟨⟨word.start, word.start + word.trim.total⟩,
      ⟨word.start + skip, word.start + word.trim.kept⟩, none, false⟩
  else none

structure Scanner where
  offset : Nat := 0
  word : Option Word := none
  separated : Bool := false
  deriving Lean.ToJson, Lean.FromJson

def Scanner.flush (scanner : Scanner) : Scanner × Array Token :=
  match scanner.word.bind Word.token with
  | none => ({scanner with word := none}, #[])
  | some token => ({scanner with word := none, separated := false},
      #[{token with separated := scanner.separated}])

def Scanner.step (scanner : Scanner) (character : Char) : Scanner × Array Token :=
  let bytes := (String.singleton character).utf8ByteSize
  if asciiCompoundCharacter character then
    ({scanner with
      offset := scanner.offset + bytes,
      word := some ((scanner.word.getD ⟨scanner.offset, {}, none, none⟩).step character)}, #[])
  else
    let (next, tokens) := scanner.flush
    let token : Token := ⟨⟨scanner.offset, scanner.offset + bytes⟩,
      ⟨scanner.offset, scanner.offset + bytes⟩, some character, next.separated⟩
    let boundary := character.val < 128 || character.isWhitespace
    ({next with offset := scanner.offset + bytes, separated := boundary},
      if boundary then tokens else tokens.push token)

theorem Scanner.flush_bound (scanner : Scanner) : scanner.flush.2.size ≤ 1 := by
  simp only [flush]
  cases scanner.word.bind Word.token <;> simp

/-- The scanner buffers at most two token coordinates per input scalar,
including when one enormous ASCII token precedes a non-ASCII scalar. -/
theorem Scanner.step_bound (scanner : Scanner) (character : Char) :
    (scanner.step character).2.size ≤ 2 := by
  unfold step
  split
  · simp
  · dsimp
    split
    · exact Nat.le_trans scanner.flush_bound (by decide)
    · have := scanner.flush_bound
      simp only [Array.size_push]
      omega

def asciiLower (byte : UInt8) : UInt8 :=
  if 65 ≤ byte.toNat && byte.toNat ≤ 90 then byte + 32 else byte

/-- Normalize a range into canonical object chunks. Source and output buffers
are bounded by the store's block budget; token length is never a RAM budget.
An empty traversal page is not treated as EOF while it has a continuation. -/
def normalizedObject (store : ObjectStore) (source : ObjectRef) (token : Token) : IO ObjectRef := do
  if let some character := token.scalar then
    return ← putBytes store (String.singleton character).toLower.toUTF8
  unless token.normalized.start ≤ token.normalized.stop && token.normalized.stop ≤ source.bytes do
    throw (IO.userError "normalized token range exceeds its source")
  let cursor ← IO.mkRef (rangeCursor source token.normalized.start
    (token.normalized.stop - token.normalized.start))
  store.ingestFrom fun requested => do
    repeat
      let page ← store.readPage (← cursor.get) requested.toNat
      cursor.set page.next
      if !page.data.isEmpty || page.complete then
        return ByteArray.mk (page.data.data.map asciiLower)

/-- Decode a page plus at most three carried UTF-8 bytes. Invalid text is
rejected; byte loss and replacement characters cannot silently change terms. -/
structure Decoded where
  text : String
  carry : ByteArray
  bounded : carry.size ≤ 3

def decodePrefix (bytes : ByteArray) : Except String Decoded := do
  for h : pending in List.range 4 do
    if pending ≤ bytes.size then
      let stop := bytes.size - pending
      if let some text := String.fromUTF8? (bytes.extract 0 stop) then
        have small : pending < 4 := List.mem_range.mp h
        have bounded : (bytes.extract stop bytes.size).size ≤ 3 := by
          simp only [ByteArray.size_extract, Nat.min_self]
          omega
        return ⟨text, bytes.extract stop bytes.size, bounded⟩
  throw "invalid UTF-8 in indexed source"

def Builder.emit (builder : MemoryIndex.Builder) (field : MemoryIndex.Field)
    (source : ObjectRef) (layout : SurfaceLayout.State) (tokens : Array Token)
    (space : ObjectRef) (surfaces : IO.Ref SurfaceLayout.SurfaceCache)
    (append : Transaction → String → SurfaceLayout.Anchor → IO Transaction := SurfaceLayout.appendAnchor) :
    IO (MemoryIndex.Builder × SurfaceLayout.State) := do
  let mut builder := builder
  let mut layout := layout
  for token in tokens do
    let term ← normalizedObject builder.tx.base.db.objects.store source token
    builder ← builder.observeTerm term ⟨field, token.source.start, token.source.stop⟩
    let (next, state) ← SurfaceLayout.observe builder field layout term
      token.source.start token.source.stop token.separated space surfaces append
    builder := next
    layout := state
  pure (builder, layout)

/-- The source offset counts acquired bytes; the scanner offset excludes the
at-most-three unfinished UTF-8 bytes. A checkpoint retains both positions. -/
structure Cursor where
  acquired : Nat := 0
  scanner : Scanner := {}
  pending : BoundedBytes 3 := ⟨ByteArray.empty, by simp⟩
  layout : SurfaceLayout.State := {}
  complete : Bool := false
  /-- Only a live traversal cache. Checkpoints reconstruct it once from the
  acquired offset, avoiding both a depth-sized progress record and a root
  descent for every uninterrupted page. -/
  remaining : Option RangeCursor := none
  lines : LineIndex.State := {}

theorem cursor_pending_bound (cursor : Cursor) : cursor.pending.data.size ≤ 3 := cursor.pending.bound

/-- Reference fold of the same Scanner.step used by the IO loop. Its suffix
law states that splitting scanner work preserves token coordinates and order;
it is not a proof of the surrounding IO publication protocol. -/
def scanStep (current : Scanner × List Token) (character : Char) : Scanner × List Token :=
  let (next, emitted) := current.1.step character
  (next, current.2 ++ emitted.toList)

def scan (scanner : Scanner) (characters : List Char) : Scanner × List Token :=
  characters.foldl scanStep (scanner, [])

theorem scan_accumulate (characters : List Char) (scanner : Scanner) (tokens : List Token) :
    characters.foldl scanStep (scanner, tokens) =
      let result := scan scanner characters
      (result.1, tokens ++ result.2) := by
  induction characters generalizing scanner tokens with
  | nil => simp [scan]
  | cons character rest ih =>
    change rest.foldl scanStep ((scanner.step character).1, tokens ++ (scanner.step character).2.toList) =
      ((rest.foldl scanStep ((scanner.step character).1, (scanner.step character).2.toList)).1,
        tokens ++ (rest.foldl scanStep ((scanner.step character).1, (scanner.step character).2.toList)).2)
    rw [ih, ih]
    simp [List.append_assoc]

theorem scan_append (scanner : Scanner) (before after : List Char) :
    scan scanner (before ++ after) =
      let first := scan scanner before
      let rest := scan first.1 after
      (rest.1, first.2 ++ rest.2) := by
  simp only [scan, List.foldl_append]
  exact scan_accumulate after _ _

def nextPage (store : ObjectStore) (cursor : RangeCursor) (budget : Nat) : IO (RangePage budget) := do
  let mut traversal := cursor
  repeat
    let page ← store.readPage traversal budget
    if !page.data.isEmpty || page.complete then return page
    traversal := page.next

/-- One acquired page is applied to an unpublished transaction. A caller
checkpoints the returned transaction and cursor together. Reopening a range
starts at `acquired`, never at the beginning of the body. -/
def advance (builder : MemoryIndex.Builder) (field : MemoryIndex.Field) (current : Cursor)
    (pageBytes : Nat := 4096) : IO (MemoryIndex.Builder × Cursor) := do
  if current.complete then return (builder, current)
  unless 0 < pageBytes && pageBytes ≤ 4096 do throw (IO.userError "invalid text index page budget")
  let source := match field with | .work => builder.document.work | .body => builder.document.body
  let store := builder.tx.base.db.objects.store
  unless current.acquired ≤ source.bytes &&
      current.scanner.offset + current.pending.data.size == current.acquired &&
      current.lines.offset == current.scanner.offset do
    throw (IO.userError "text index cursor disagrees with its immutable source")
  let page ← nextPage store (current.remaining.getD
    (rangeCursor source current.acquired (source.bytes - current.acquired))) pageBytes
  let decoded ← IO.ofExcept (decodePrefix (current.pending.data ++ page.data))
  let mut builder := builder
  let mut scanner := current.scanner
  let mut layout := current.layout
  let mut lines := current.lines
  -- This queue belongs to this one call. No Job or checkpoint can escape
  -- until it is flushed into the same unpublished transaction as the units.
  let pending ← IO.mkRef ({} : SurfaceLayout.PendingAnchors)
  let surfaces ← IO.mkRef ({} : SurfaceLayout.SurfaceCache)
  let space ← putBytes store " ".toUTF8
  let flush := fun (tx : Transaction) => do
    let batch ← pending.get
    let tx ← SurfaceLayout.appendAnchors tx batch.events.reverse
    pending.set {}
    pure tx
  let append := fun (tx : Transaction) table anchor => do
    let batch ← pending.get
    if room : batch.events.length < 256 then
      pending.set (batch.push table anchor room)
      pure tx
    else
      let tx ← flush tx
      pending.set ⟨[(table, anchor)], by simp⟩
      pure tx
  for character in decoded.text do
    let (tx, nextLines) ← LineIndex.observe builder.tx builder.owner field lines character
    builder := {builder with tx}
    lines := nextLines
    let (next, tokens) := scanner.step character
    let (indexed, state) ← Builder.emit builder field source layout tokens space surfaces append
    builder := indexed
    layout := state
    scanner := next
  let acquired := current.acquired + page.data.size
  unless scanner.offset + decoded.carry.size == acquired do
    throw (IO.userError "text index byte accounting changed")
  let next : Cursor := ⟨acquired, scanner, ⟨decoded.carry, decoded.bounded⟩, layout, false, some page.next, lines⟩
  if acquired < source.bytes then return ({builder with tx := ← flush builder.tx}, next)
  unless decoded.carry.isEmpty && scanner.offset == source.bytes do
    throw (IO.userError "incomplete UTF-8 at end of indexed source")
  let (finished, finalLayout) ← Builder.emit builder field source layout scanner.flush.2 space surfaces append
  let tx ← LineIndex.finish (← flush finished.tx) finished.owner field source lines
  pure (← SurfaceLayout.finish {finished with tx} field finalLayout,
    {next with scanner := scanner.flush.1, layout := finalLayout, complete := true})

inductive Stage where
  | work | body | ready
  deriving Lean.ToJson, Lean.FromJson, BEq, DecidableEq

structure Job where
  builder : MemoryIndex.Builder
  stage : Stage := .work
  cursor : Cursor := {}

def start (tx : Transaction) (document : MemoryIndex.Document) : IO Job := do
  let builder ← MemoryIndex.begin tx document
  if builder.replay then
    unless (← builder.tx.get (MemoryIndex.layoutKey builder.owner .work)).isSome &&
        (← builder.tx.get (MemoryIndex.layoutKey builder.owner .body)).isSome &&
        (← builder.tx.get (MemoryIndex.lineLayoutKey builder.owner .work)).isSome &&
        (← builder.tx.get (MemoryIndex.lineLayoutKey builder.owner .body)).isSome do
      throw (IO.userError "indexed owner is missing complete logical layouts")
    return ⟨builder, .ready, {}⟩
  pure ⟨builder, .work, {}⟩

def Job.advance (job : Job) (pageBytes : Nat := 4096) : IO Job := do
  if job.stage == .ready then return job
  let field := if job.stage == .work then MemoryIndex.Field.work else .body
  let (builder, cursor) ← TextIndex.advance job.builder field job.cursor pageBytes
  if !cursor.complete then return {job with builder, cursor}
  if job.stage == .work then return ⟨builder, .body, {}⟩
  pure ⟨{builder with tx := ← builder.finish}, .ready, cursor⟩

theorem ready_is_terminal (job : Job) (pageBytes : Nat) (ready : job.stage = .ready) :
    job.advance pageBytes = pure job := by
  simp [Job.advance, ready, show (Stage.ready == Stage.ready) = true from rfl]

/-- Change only the live storage capability, never the snapshot generation,
index root, source, term counters, or continuation. -/
def Job.withSession (job : Job) (session : Packed.Session) : Job :=
  {job with builder := {job.builder with tx := {job.builder.tx with
    base := {job.builder.tx.base with db := {job.builder.tx.base.db with session}}}}}

theorem withSession_transparent (job : Job) (session : Packed.Session) :
    (job.withSession session).builder.document = job.builder.document ∧
    (job.withSession session).builder.source = job.builder.source ∧
    (job.withSession session).builder.tx.root = job.builder.tx.root ∧
    (job.withSession session).cursor = job.cursor := by
  exact ⟨rfl, rfl, rfl, rfl⟩

/-- One bounded source page is staged before its checkpoint callback can run.
The returned continuation uses the original live session, never the closed
batch capability. Restoring the private manifest on failure preserves the
preceding durable cursor. -/
def Job.advanceDurable (job : Job) (pageBytes : Nat := 4096) : IO Job := do
  if job.stage == .ready then return job
  let session := job.builder.tx.base.db.session
  let next ← session.stage fun staged => do
    let live := job.withSession staged
    let next ← {live with builder := {live.builder with tx := live.builder.tx.buffer}}.advance pageBytes
    pure {next with builder := {next.builder with tx := ← next.builder.tx.freeze}}
  pure (next.withSession session)

def Job.small (job : Job) : Bool :=
  job.builder.document.work.bytes ≤ 4096 && job.builder.document.body.bytes ≤ 4096

theorem Job.small_bounded (job : Job) (accepted : job.small = true) :
    job.builder.document.work.bytes ≤ 4096 ∧ job.builder.document.body.bytes ≤ 4096 := by
  simpa [Job.small, Bool.and_eq_true] using accepted

def Job.run (job : Job) (checkpoint : Job → IO _root_.Unit := fun _ => pure ()) : IO Job := do
  if job.small then
    let session := job.builder.tx.base.db.session
    let next ← session.stage fun staged => do
      let live := job.withSession staged
      let mut current := {live with builder := {live.builder with tx := live.builder.tx.buffer}}
      for _ in [:2] do
        if current.stage != .ready then current ← current.advance
      unless current.stage == .ready do
        throw (IO.userError "small text index exceeded its two bounded source pages")
      pure {current with builder := {current.builder with tx := ← current.builder.tx.freeze}}
    let next := next.withSession session
    checkpoint next
    return next
  let mut current := job
  while current.stage != .ready do
    current ← current.advanceDurable
    checkpoint current
  pure current

def ingest (tx : Transaction) (document : MemoryIndex.Document) : IO Transaction := do
  pure (← (← start tx document).run).builder.tx

end Eggshell.DB.TextIndex
