module
public import Eggshell.Retrieval.Source.CanonicalSource
public import Eggshell.Retrieval.QueryLiterals
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Names
open Lean DB Persistence.Store

/-- Handles are assigned per file in a pinned project index. Counting distinct
coordinates makes ambiguity reversible without reading an entire posting list. -/
structure Count where
  size : Nat := 0
  file : Nat := 0
  line : Nat := 0
  deriving BEq, ToJson, FromJson

def Count.add (s : Count) (file line : Nat) : Count :=
  ⟨s.size+1,s.file ^^^ file,s.line ^^^ line⟩

def Count.remove (s : Count) (file line : Nat) : Count :=
  ⟨s.size-1,s.file ^^^ file,s.line ^^^ line⟩

def Count.only? (s : Count) : Option (Nat × Nat) :=
  if s.size == 1 then some (s.file,s.line) else none

theorem remove_added (s : Count) (file line : Nat) :
    (s.add file line).remove file line = s := by
  cases s
  simp [Count.add, Count.remove, Nat.xor_assoc]

theorem same_members (s : Count) (a b c d : Nat) :
    (s.add a b).add c d = (s.add c d).add a b := by
  simp only [Count.add, Nat.xor_assoc]
  rw [Nat.xor_comm a c, Nat.xor_comm b d]

def tally (rows : List (Nat × Nat)) : Count :=
  rows.foldr (fun (file,line) s => s.add file line) {}

theorem tally_size (rows : List (Nat × Nat)) : (tally rows).size = rows.length := by
  induction rows with
  | nil => rfl
  | cons row rest ih => exact congrArg (·+1) ih

theorem only_exact (rows : List (Nat × Nat)) :
    (tally rows).only? = (match rows with | [row] => some row | _ => none) := by
  cases rows with
  | nil => rfl
  | cons x xs =>
    cases xs with
    | nil => simp [tally, Count.add, Count.only?]
    | cons y ys => simp [Count.only?, tally_size]

def writeJson [ToJson α] (w : PageMap.Writer) (key : String) (value : α) :=
  w.put key (some (toJson value).compress.toUTF8)

def chunked : ByteArray := ByteArray.mk #[0]

def readPosting (read : String → IO (Option ByteArray)) (snapshot : IO PageMap.Snapshot)
    (name : String) : IO (Option ByteArray) := do
  let some raw ← read name | return none
  if raw == chunked then return some (← readChunks (← snapshot) read name 0)
  return some raw

/-- A forward posting can name every term in an original observation. Small
values stay in one row, while large values use the existing checked body
extents. The marker and all chunk descriptors commit in the same page root. -/
def writePosting (writer : PageMap.Writer) (name : String)
    (next : Option ByteArray) : IO Unit := do
  let prior ← writer.get name
  let spilled := prior == some chunked
  let oldBytes ← if spilled then IO.ofExcept (payloadSize (← writer.get (key name 0))) else pure 0
  let oldChunks := (oldBytes+4095)/4096
  let nextBytes := next.getD ByteArray.empty
  let nextChunks := if nextBytes.size > 4096 then (nextBytes.size+4095)/4096 else 0
  if nextChunks == 0 then
    unless prior == next do writer.put name next
    if spilled then writer.put (key name 0) none
  else
    putChunks writer name 0 nextBytes
    unless spilled do writer.put name (some chunked)
  for chunk in [nextChunks:oldChunks] do
    writer.put (key (key name 0) chunk) none

def handle? (read : String → IO (Option ByteArray)) (space : String) (file : File) :
    IO (Option Nat) := do
  let tag := Index.contentKey file
  let n ← getNat read (space ++ ":file:" ++ tag)
  if n == 0 then return none
  let some stored ← read (key (space ++ ":id") n) | throw (IO.userError "missing file dictionary entry")
  let previous ← Index.decode (α := File) stored
  unless previous == file do throw (IO.userError "file dictionary collision")
  return some n

def handle (w : PageMap.Writer) (space : String) (file : File) : IO Nat := do
  if let some n ← handle? w.get space file then return n
  let next := (← getNat w.get (space ++ ":files"))+1
  putNat w (space ++ ":files") next
  putNat w (space ++ ":file:" ++ Index.contentKey file) next
  writeJson w (key (space ++ ":id") next) file
  return next

/-- Owner forward postings persist digests of observed option spellings. The
full identifier and raw tool output are already in their original Work. -/
def observed (text : String) : Array String := Id.run do
  let mut words : Std.HashSet (List String) := {}
  for line in text.splitOn "\n" do
    for spelling in QueryLiterals.query line do words := words.insert spelling
  return (words.toArray.map Index.contentKey).qsort (· < ·)

def suffixes (code : String) : Array String := Id.run do
  let mut words : Std.HashSet (List String) := {}
  for name in QueryLiterals.identifiers code do
    for start in [1:name.length] do words := words.insert (name.drop start)
  return (words.toArray.map Index.contentKey).qsort (· < ·)

def loadCount (read : String → IO (Option ByteArray)) (name : String) : IO Count := do
  let some raw ← read name | return {}
  Index.decode raw

/-- Replace the forward record and change only suffixes whose membership
changed. Duplicate reads of the same coordinate are one canonical row. -/
def setRow (writer : PageMap.Writer) (space : String) (file : Nat) (line : Nat)
    (code : Option String) : IO Unit := do
  let forward := key (key (space ++ ":row") file) line
  let prior ← match ← readPosting writer.get writer.snapshot forward with
    | none => pure #[]
    | some raw => Index.decode (α := Array String) raw
  let next := (code.map suffixes).getD #[]
  if prior == next then return
  for tag in prior do
    if next.contains tag then continue
    let record := space ++ ":term:" ++ tag
    let before ← loadCount writer.get record
    if before.size == 0 then throw (IO.userError "missing source spelling membership")
    let after := before.remove file line
    if after.size == 0 then
      unless after == {} do throw (IO.userError "invalid final source spelling membership")
      writer.put record none
    else writeJson writer record after
  for tag in next do
    unless prior.contains tag do
      let record := space ++ ":term:" ++ tag
      writeJson writer record ((← loadCount writer.get record).add file line)
  writePosting writer forward (if next.isEmpty then none else some (toJson next).compress.toUTF8)

/-- File-local postings retain ambiguous names. The exact spelling and option
components have separate namespaces. The shared index stores their digests. -/
inductive SourceTerm where
  | symbol (name : String)
  | option (parts : List String)
  deriving BEq, Hashable, ToJson

def sourceTerms (code : String) : Std.HashSet SourceTerm := Id.run do
  let mut terms := {}
  for token in code.toList.splitOnP (fun c => !QueryLiterals.nameChar c) do
    unless token.isEmpty do terms := terms.insert (.symbol (String.ofList token))
  for name in QueryLiterals.identifiers code do
    for i in [:name.length] do terms := terms.insert (.option (name.drop i))
  return terms

def postingKey (space : String) (file : Nat) (tag : String) :=
  key (space ++ ":post") file ++ ":" ++ tag

/-- Each changed coordinate toggles precisely the symmetric difference of
its old and new memberships. Combine changes to a 128-line page before I/O. -/
def updateRows (writer : PageMap.Writer) (space : String) (file : File)
    (changes : Array (Nat × Option String)) : IO Unit := do
  unless file.valid do throw (IO.userError "invalid source name file")
  let slot ← handle writer space file
  let mut digests : Std.HashMap SourceTerm String := {}
  let mut flips : Std.HashMap String Nat := {}
  for (line,code) in changes do
    unless line > 0 do throw (IO.userError "invalid source name line")
    setRow writer space slot line code
    let forward := key (key (space ++ ":members") slot) line
    let prior ← match ← readPosting writer.get writer.snapshot forward with
      | some raw => Index.decode (α := Array String) raw
      | none => pure #[]
    let mut next := #[]
    for term in (code.map sourceTerms).getD {} do
      let tag := match digests[term]? with
        | some cached => cached
        | none => Index.contentKey term
      digests := digests.insert term tag
      next := next.push tag
    next := next.qsort (· < ·)
    if prior == next then continue
    let bit := 1 <<< (line % 128)
    let edits := (prior.filter fun tag => !next.contains tag) ++ (next.filter fun tag => !prior.contains tag)
    for tag in edits do
      let k := key (postingKey space slot tag) (line/128)
      flips := flips.insert k (flips.getD k 0 ^^^ bit)
    writePosting writer forward (if next.isEmpty then none else some (toJson next).compress.toUTF8)
  for (k,flip) in flips do
    if flip == 0 then continue
    let mask := (← getNat writer.get k) ^^^ flip
    if mask == 0 then writer.put k none else putNat writer k mask

/-- Only the pages of one term in one immutable file are visited. If the
bound is exhausted the caller gets no partial posting under a complete label. -/
def matchingLines (reader : PageMap.Snapshot) (space : String) (file : File) (tag : String)
    (limit deadline : Nat) : IO (Option (Array Nat)) := do
  let some slot ← handle? reader.get space file | return some #[]
  let stem := postingKey space slot tag
  let collect := fun (lines : Array Nat) (row : PageMap.Row) => do
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "source term deadline")
    let some raw := row.2 | return some lines
    let some page := (row.1.drop (stem.length+1)).toString.toNat? | throw (IO.userError "invalid source term page")
    let (bits,tail) ← IO.ofExcept (Wire.natural.decode raw.toList)
    unless tail.isEmpty && bits > 0 && bits < 2^128 do throw (IO.userError "invalid source term bits")
    let mut result := lines
    for bit in [:128] do
      if bits.testBit bit then
        if result.size == limit then return none
        result := result.push (128*page+bit)
    return some result
  -- Early termination also bounds page reads for a frequent term.
  let overflow ← IO.mkRef false
  try
    let lines ← reader.foldRange ⟨stem ++ ":",stem ++ ";"⟩ (fun lines row => do
      let some result ← collect lines row | do
        overflow.set true
        throw (IO.userError "source term posting exceeds bound")
      return result) #[]
    return some (lines.qsort (· < ·))
  catch error =>
    if ← overflow.get then return none else throw error

def setOwner (writer : PageMap.Writer) (space owner : String) (text : Option String) : IO Unit := do
  let name := space ++ ":owner:" ++ owner
  let terms := (text.map observed).getD #[]
  let raw := if terms.isEmpty then none else some (toJson terms).compress.toUTF8
  writePosting writer name raw

def forOwner (reader : PageMap.Snapshot) (space owner : String) : IO (Array String) := do
  let some raw ← readPosting reader.get (pure reader) (space ++ ":owner:" ++ owner) | return #[]
  Index.decode raw

abbrev ClaimTerms := Array ((Nat × Nat) × Array String)

/-- Use the original scalar offsets of the support edge. Only digests of quoted
identifiers are published. A consumer must still have a checked support edge
for this exact paragraph and file before following a spelling. -/
def claimTerms (raw : String) : ClaimTerms := Id.run do
  let .ok decoded := Extraction.layout raw | return #[]
  let mut first := 0
  let mut claims := #[]
  for paragraph in decoded.text.splitOn "\n\n" do
    let stop := first + paragraph.length
    let mut tags : Std.HashSet String := {}
    for quote in Quotes.extract paragraph do
      let parts := quote.text.splitOn "::"
      unless parts.all (fun part => !part.isEmpty && part.toList.all QueryLiterals.nameChar) do continue
      if let some name := parts.getLast? then tags := tags.insert (Index.contentKey (SourceTerm.symbol name))
    if !tags.isEmpty then
      claims := claims.push ((decoded.offsets[first]!,decoded.offsets[stop]!),(tags.toArray.qsort (· < ·)))
    first := stop + 2
  return claims

def setClaims (writer : PageMap.Writer) (space owner : String) (text : Option String) : IO Unit := do
  let k := space ++ ":claims:" ++ owner
  let claims := (text.map claimTerms).getD #[]
  let next := if claims.isEmpty then none else some (toJson claims).compress.toUTF8
  writePosting writer k next

def savedClaims (reader : PageMap.Snapshot) (space owner : String) : IO ClaimTerms := do
  let some raw ← readPosting reader.get (pure reader) (space ++ ":claims:" ++ owner) | return #[]
  Index.decode raw

def resolve? (reader : PageMap.Snapshot) (space tag : String) : IO (Option Key) := do
  let some (slot,line) := (← loadCount reader.get (space ++ ":term:" ++ tag)).only? | return none
  let some raw ← reader.get (key (space ++ ":id") slot) | throw (IO.userError "unknown source name file")
  let file ← Index.decode (α := File) raw
  unless file.valid && 0 < line do throw (IO.userError "invalid source name coordinate")
  return some ⟨file,line⟩

/-- The block writer publishes this projection under the same pinned root.
A surviving row has one membership even when another original read is
removed, and a changed owner replaces only its own forward postings. -/
def stage (w : PageMap.Writer) (space : String) (source : PageMap.Snapshot)
    (registry : Registry) (before : Option PageMap.Head) : IO Unit := do
  let space := space ++ ":names"
  let reader ← NodeReader.new source
  let mut touched : Std.HashSet Key := {}
  if let some head := before then
    let some prior ← PageMap.HistoryReader.make? source head | throw (IO.userError "missing name index base")
    let some delta ← Build.changes source head | throw (IO.userError "missing name index changes")
    let ids := delta.owners.toList
    let oldReader ← NodeReader.new prior.snapshot
    for old in ← SourceDelta.documents prior.snapshot ids do
      let doc ← Build.document oldReader old.owner
      unless doc.native do
        setClaims w space doc.owner none
        continue
      setOwner w space doc.owner none
      let (previous,_) ← IO.ofExcept (addDocument {} {} source.head.identity doc)
      touched := previous.atoms.fold (fun keys k _ => keys.insert k) touched
    for fresh in ← SourceDelta.documents source ids do
      let doc ← Build.document reader fresh.owner
      unless doc.native do
        setClaims w space doc.owner doc.source
        continue
      setOwner w space doc.owner doc.source
      let (now,_) ← IO.ofExcept (addDocument {} {} source.head.identity doc)
      touched := now.atoms.fold (fun keys k _ => keys.insert k) touched
  else
    touched := registry.atoms.fold (fun keys k _ => keys.insert k) touched
    for entry in ← Build.entries source do
      let doc ← Build.document reader entry.id
      if doc.native then setOwner w space doc.owner doc.source else setClaims w space doc.owner doc.source
  let byFile := touched.fold (fun (files : Std.HashMap File (Array (Nat × Option String))) k =>
    files.insert k.file ((files.getD k.file #[]).push (k.line,(registry.atoms[k]?).map (·.code)))) {}
  for (file,edits) in byFile.toArray do updateRows w space file edits

end Eggshell.Synapses.CanonicalSource.Names
