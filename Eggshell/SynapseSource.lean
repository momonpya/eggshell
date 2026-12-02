module

public import Eggshell.SynapseExtraction
public import Eggshell.SourceEvidence
public import Lean.Data.Json.Parser

@[expose] public section

namespace Eggshell.Synapses.Extraction
open Lean

structure Layout where
  text : String
  original : String
  offsets : Array Nat

/-- Canonical JSON is checked once; coordinates name original scalar characters. -/
def layout (raw : String) : Except String Layout := do
  let projected ← if raw.startsWith "\"" then pure (some (raw, 0)) else
    match Json.parse raw with
    | .ok (.obj value) => do
      let json := Json.obj value
      unless json.compress == raw do throw "noncanonical native response"
      let outputs := (["output", "aggregatedOutput", "stdout"].filterMap fun key =>
        (json.getObjValAs? String key).toOption).eraseDups
      match outputs with
      | [text] =>
        let fragment := (toJson text).compress
        match raw.splitOn fragment with
        | [before, _] => pure (some (fragment, before.length))
        | _ => pure none
      | _ => pure none
    | _ => pure none
  let encoded := projected.isSome
  let fragment := projected.map (·.1) |>.getD raw
  let base := projected.map (·.2) |>.getD 0
  let text ← if encoded then Json.parse fragment >>= Json.getStr? else pure raw
  if encoded && (toJson text).compress != fragment then throw "noncanonical saved scalar"
  let mut offsets := #[]
  let mut position := base + if encoded then 1 else 0
  for char in text.toList do
    offsets := offsets.push position
    position := position + if encoded then JsonScalars.singletonLength char - 2 else 1
  offsets := offsets.push position
  unless position + (if encoded then 1 else 0) == base + fragment.length do throw "scalar layout mismatch"
  return ⟨text, raw, offsets⟩

structure TextLine where
  text : String
  first : Nat
  limit : Nat
  deriving Repr, BEq

def textLines (text : String) : Array TextLine := Id.run do
  let mut lines := #[]
  let mut position := 0
  let size := text.length
  for line in text.splitOn "\n" do
    let limit := min size (position + line.length + 1)
    if position < limit then lines := lines.push ⟨line, position, limit⟩
    position := limit
  return lines

/-- Terminal elision joins unrelated source fragments. Such a display row
has original observation bytes, but no complete file-line payload. -/
def outputElision (text : String) : Bool :=
  ["…", "..."].any fun delimiter =>
    ((text.splitOn delimiter).drop 1 |>.dropLast).any fun payload =>
      match (payload.trimAscii.toString.splitOn " ").filter (!·.isEmpty) with
      | [count,unit,"truncated"] => count.toNat?.any (0 < ·) &&
          ["tokens","chars","bytes","lines"].contains unit
      | _ => false

def numbered (text : String) : Option (Nat × String) := do
  if outputElision text then none else do
    let parts := text.splitOn "\t"
    let first ← parts.head?
    let number ← first.trimAscii.copy.toNat?
    if number == 0 || parts.length < 2 then none
    else some (number, "\t".intercalate parts.tail)

theorem elided_row_not_numbered (text : String) (elided : outputElision text = true) :
    numbered text = none := by
  simp [numbered,elided]

/-- Literal shell lexer; unsupported syntax stays unsupported and is never run. -/
def shellWords (text : String) : Except String (Array String) := do
  let mut words := #[]
  let mut token : Array Char := #[]
  let mut quote : Option Char := none
  let mut escaped := false
  for char in text.toList ++ [' '] do
    if escaped then
      token := token.push char
      escaped := false
    else if quote == some '\'' then
      if char == '\'' then quote := none else token := token.push char
    else if char == '\\' then escaped := true
    else if let some delimiter := quote then
      if char == delimiter then quote := none else token := token.push char
    else if char == '\'' || char == '"' then quote := some char
    else if char.isWhitespace || char == ';' || char == '|' then
      if !token.isEmpty then words := words.push (String.ofList token.toList)
      token := #[]
      if char == ';' || char == '|' || char == '\n' then words := words.push (String.singleton char)
    else token := token.push char
  if quote.isSome || escaped then throw "unfinished shell quote"
  return words

def unwrap (command : String) : String :=
  match shellWords command with
  | .ok words =>
    match words.toList with
    | [shell, flag, inner] =>
      if (["sh", "bash", "zsh"].contains (shell.splitOn "/" |>.getLast!)) &&
          (flag == "-c" || flag == "-lc") then inner else command
    | _ => command
  | .error _ => command

def workInput (work : String) : Except String Json := do
  let parts := work.splitOn "\n"
  unless 2 ≤ parts.length do throw "no native work command"
  Json.parse ("\n".intercalate parts.tail)

/-- All fields of the original native invocation participate. Field names
cannot identify the tool's semantics or discard the other argument values. -/
def invocationData (work : String) : Except String (String × DataFormat) := do
  let payload ← workInput work
  return (payload.compress,.json)

def invocationInput (work : String) : Except String String := (invocationData work).map (·.1)

/-- A source-reader decoder, never a gate for recording or general data flow. -/
def workCommand (work : String) : Except String String := do
  let payload ← workInput work
  match payload.getObjValAs? String "command" with
  | .ok value => return unwrap value
  | .error _ => return unwrap (← payload.getObjValAs? String "cmd")

def fileMap (records : Array Json) : Except String (Array File) := do
  let mut candidates : Std.HashMap String (Std.HashSet File) := {}
  for record in records do
    if !(← record.getObjValAs? Bool "complete") then continue
    if !(← record.getObjValAs? (Array Json) "uris").isEmpty then continue
    for value in ← record.getObjValAs? (Array Json) "files" do
      let content ← value.getObjVal? "content"
      if content == .null then continue
      let file : File := ⟨← value.getObjValAs? String "relative",
        ← content.getObjValAs? String "root", ← content.getObjValAs? Nat "bytes"⟩
      if !file.valid then continue
      candidates := add candidates file.relative file
  return candidates.fold (fun result _ files =>
    if files.size == 1 then result ++ files.toArray else result) #[]

def parseBounds (text : String) : Option (Nat × Nat) := do
  let normalized := (text.replace "–" "-").replace "—" "-"
  let parts := normalized.splitOn "-"
  let first ← (← parts.head?).toNat?
  let last ← if parts.length == 1 then some first else if parts.length == 2 then
      ((parts[1]!).dropWhile (· == 'L')).toString.toNat? else none
  if 0 < first && first ≤ last then some (first, last) else none

def readPlans (command : String) (files : Array File) : Except String (Array Range) := do
  let some segments := SourceEvidence.sequenceSegments? command | throw "unsupported read sequence"
  let mut plans := #[]
  for segment in segments do
    let ["nl", "-ba", path, "|", "sed", "-n", program] := (← shellWords segment).toList |
      throw "unsupported literal read sequence"
    if path.toList.any (fun c => "$\x60*?{}".contains c) then throw "nonliteral read path"
    let candidates := files.filter (fun f => path == f.relative || path.endsWith ("/" ++ f.relative))
    unless candidates.size == 1 do throw "ambiguous read path"
    for statement in program.splitOn ";" do
      let statement := statement.trimAscii.toString
      unless statement.endsWith "p" do throw "unsupported read program"
      let bounds := ((statement.dropEnd 1).copy.replace "," "-")
      let some (first, last) := parseBounds bounds | throw "invalid read interval"
      plans := plans.push ⟨candidates[0]!, first, last⟩
  if plans.isEmpty then throw "no numbered read"
  return plans

structure Document where
  owner : String
  work : String
  workText : Option String
  source : Option String
  native : Bool
  occurrences : Array Occurrence
  files : Array File

def document (value : Json) : Except String Document := do
  return {
    owner := ← value.getObjValAs? String "owner"
    work := ← value.getObjValAs? String "workKey"
    workText := ← value.getObjValAs? (Option String) "work"
    source := ← value.getObjValAs? (Option String) "source"
    native := ← value.getObjValAs? Bool "native"
    occurrences := ← value.getObjValAs? (Array Occurrence) "occurrences"
    files := ← fileMap (← value.getObjValAs? (Array Json) "records") }

structure LocatedRead where
  read : Read
  rows : Array OutputRow
  originalRows : Array Read
  text : String

/-- Presence in a pinned source archive, without inventing an execution order. -/
def recordedRows (database : String) (doc : Document) : Except String (Array Read) := do
  let some raw := doc.source | throw "no original observation"
  let some work := doc.workText | throw "no original work"
  let some occurrence := doc.occurrences[0]? | throw "missing native occurrence identity"
  let plans ← readPlans (← workCommand work) doc.files
  let decoded ← layout raw
  let mut rows := #[]
  for line in textLines decoded.text do
    let some (number, _) := numbered line.text | continue
    let files := plans.foldl (fun files range =>
      if range.first ≤ number && number ≤ range.last then
        (range.file?.map files.insert).getD files else files)
      ({} : Std.HashSet File)
    if files.size != 1 then continue
    let source : Range := ⟨files.toArray[0]!, number, number⟩
    let binding : Binding := ⟨database, doc.owner, doc.work,
      decoded.offsets[line.first]!, decoded.offsets[line.limit]!⟩
    rows := rows.push {occurrence,source,binding}
  return rows

def recordedReads (database : String) (doc : Document) : Except String (Array LocatedRead) := do
  let rows ← recordedRows database doc
  let mut chunks : Array LocatedRead := #[]
  for row in rows do
    if let some previous := chunks.back? then
      if previous.read.source.subject == row.source.subject &&
          previous.read.source.last + 1 == row.source.first &&
          previous.read.binding.limit == row.binding.first then
        let merged := {previous with
          read := {previous.read with
            source := {previous.read.source with last := row.source.last}
            binding := {previous.read.binding with limit := row.binding.limit}}
          originalRows := previous.originalRows.push row}
        chunks := chunks.pop.push merged
        continue
    chunks := chunks.push ⟨row, #[], #[row], ""⟩
  return chunks

def locateReads (database : String) (doc : Document) (trace : Trace) : Except String (Array LocatedRead) := do
  let some raw := doc.source | throw "no original observation"
  let some work := doc.workText | throw "no original work"
  let command ← workCommand work
  let (input,format) ← invocationData work
  let plans ← readPlans command doc.files
  let decoded ← layout raw
  let original := (textLines decoded.text).filterMap fun line => do
    let (number, body) ← numbered line.text
    let files := plans.filter (fun range => range.first ≤ number && number ≤ range.last)
    let unique := files.foldl (fun files range => (range.file?.map files.insert).getD files) ({} : Std.HashSet File)
    if unique.size != 1 then none else
      some (line, number, body, unique.toArray[0]!)
  if original.isEmpty then throw "no unambiguous original numbered rows"
  let mut result := #[]
  for occurrence in doc.occurrences do
    let some start := trace.starts[occurrence]? | continue
    let some output := trace.finished[occurrence]? | continue
    let sameInput := match start.format with
      | .json => start.command == input && start.format == format
      | .text => unwrap start.command == command
    if !sameInput then continue
    let actualLayout ← layout output
    let actual := (textLines actualLayout.text).filterMap fun line => do
      let (number, body) ← numbered line.text
      some (line, number, body)
    if !original.all (fun (_, number, body, _) => actual.any (fun (_, n, b) => n == number && b == body)) then continue
    let mut chunks : Array LocatedRead := #[]
    for (line, number, body, file) in original do
      let source : Range := ⟨file, number, number⟩
      let first := decoded.offsets[line.first]!
      let limit := decoded.offsets[line.limit]!
      let binding : Binding := ⟨database, doc.owner, doc.work, first, limit⟩
      let rows := actual.filterMap fun (actualLine, n, b) =>
        if n == number && b == body then
          some (OutputRow.mk source actualLayout.offsets[actualLine.first]! actualLayout.offsets[actualLine.limit]!)
        else none
      let recorded : Read := {occurrence,source,binding}
      let located : LocatedRead := ⟨recorded, rows, #[recorded], line.text⟩
      if let some previous := chunks.back? then
        if previous.read.source.subject == .file file && previous.read.source.last + 1 == number &&
            previous.read.binding.limit == first then
          let merged : LocatedRead := {
            read := {previous.read with
              source := {previous.read.source with last := number}
              binding := {previous.read.binding with limit}}
            rows := previous.rows ++ rows
            originalRows := previous.originalRows.push recorded
            text := previous.text ++ "\n" ++ line.text }
          chunks := chunks.pop.push merged
          continue
      chunks := chunks.push located
    result := result ++ chunks
  if result.isEmpty then throw "saved observation has no exact matching completed call"
  return result

def hexDigit (char : Char) : Option Nat :=
  if '0' ≤ char && char ≤ '9' then some (char.toNat - '0'.toNat)
  else if 'a' ≤ char && char ≤ 'f' then some (char.toNat - 'a'.toNat + 10)
  else if 'A' ≤ char && char ≤ 'F' then some (char.toNat - 'A'.toNat + 10)
  else none

def percentDecode (text : String) : Option String := do
  let chars := text.toList.toArray
  let mut bytes := ByteArray.empty
  let mut position := 0
  while position < chars.size do
    let char := chars[position]!
    if char == '%' then
      let a ← chars[position+1]? >>= hexDigit
      let b ← chars[position+2]? >>= hexDigit
      bytes := bytes.push (UInt8.ofNat (16*a+b))
      position := position+3
    else
      bytes := bytes ++ (String.singleton char).toUTF8
      position := position+1
  String.fromUTF8? bytes

structure SourceLink where
  label : String
  destination : String
  adjacent : Option (Nat × Nat)
  deriving BEq

/-- Printed coordinates may occupy the remainder of the link's physical line.
Only its first interval can repeat the anchor in the destination. -/
def adjacentInterval? (following : String.Slice) : Option (Nat × Nat) := do
  let horizontal := fun (c : Char) => c == ' ' || c == '\t'
  let some firstChar := following.front? | none
  guard (horizontal firstChar)
  let line := ((following.dropWhile horizontal).takeWhile (fun c => c != '\n' && c != '\r')).toString
  let coordinates ← (line.trimAscii.toString.splitOn ",").mapM (fun field => parseBounds field.trimAscii.toString)
  let first :: _ := coordinates | none
  guard (first.1 < first.2)
  return first

/-- Collect source links in document order without resolving any path. -/
def markdownLinks (text : String) : List SourceLink :=
  let parts := text.splitOn "]("
  (parts.zip (parts.drop 1)).filterMap fun (before,after) => do
    let label ← (before.splitOn "[").getLast?
    let endPos ← after.find? ')'
    return ⟨label,(after.sliceTo endPos).toString,adjacentInterval? ((after.sliceFrom endPos).drop 1)⟩

/-- A citation label may consist of one inline code span. Strip its matching
delimiters only when the span occupies the whole label. -/
def citationLabelText (label : String) : String := Id.run do
  let text := label.trimAscii.copy
  unless text.startsWith "`" do return text
  let chars := text.toList
  let ticks := fun (c : Char) => c == '`'
  let width := (chars.takeWhile ticks).length
  unless (chars.reverse.takeWhile ticks).length == width && 2*width < chars.length do return text
  let inner := (text.drop width).dropEnd width
  if (inner.toString.toList.splitOnP (fun c => !ticks c)).any (·.length == width) then return text
  return inner.trimAscii.copy

def labelBounds? (label relative : String) : Option String := Id.run do
  let filename := (relative.splitOn "/").getLast!
  let text := citationLabelText label
  return [relative,filename].findSome? fun name => do
    guard (text.startsWith name)
    let suffix := (text.drop name.length).toString
    if suffix.startsWith ":" then return (suffix.drop 1).toString
    guard (suffix.toList.head?.any Char.isWhitespace)
    let bounds := suffix.trimAscii.copy
    guard (bounds.toList.head?.any Char.isDigit)
    return bounds

/-- Both the stored support edge and the original-output selector interpret
the same link. The destination fixes the start and any expressly written end. -/
def linkedInterval? (label destination relative : String) (adjacent : Option (Nat × Nat) := none) : Option (Nat × Nat) := do
  let destination ← percentDecode destination
  let destination := destination.trimAscii.copy
  let target := if destination.startsWith "<" && destination.endsWith ">" then
    ((destination.drop 1).dropEnd 1).toString else destination
  [":","#L"].findSome? fun separator => do
    let [leading,bounds] := target.splitOn (relative ++ separator) | none
    guard (leading.isEmpty || leading.endsWith "/")
    let (first,last) ← parseBounds bounds
    let point := bounds.toList.all Char.isDigit
    if let some shown := labelBounds? label relative then
      let (a,b) ← parseBounds shown
      guard (a == first && (point || b == last))
      if !shown.toList.all Char.isDigit then return (a,b)
    if point then
      if let some (a,b) := adjacent then
        if a == first && a < b then return (first,b)
    return (first,last)

/-- A path shared by distinct fingerprints cannot create a support edge. -/
def citation (label destination : String) (files : Array File)
    (adjacent : Option (Nat × Nat) := none) : Option Range := do
  let #[range] := files.filterMap (fun file => (linkedInterval? label destination file.relative adjacent).map
    (fun (first,last) => Range.mk file first last)) | none
  return range

structure CitationMarkup where
  fence : Option (Char × Nat) := none
  labelDepth : Nat := 0
  targetDepth : Nat := 0
  ticks : Nat := 0

inductive SourceMention where
  | coordinate (path : String) (first last : Nat)
  | link (label destination : String)

/-- Carry delimiter state across physical lines. A filename declaration must
be a complete, non-image link outside code, preceding the shorthand that uses it. -/
def sourceMentions (line : String) (initial : CitationMarkup) :
    CitationMarkup × Array SourceMention := Id.run do
  let trimmed := line.dropWhile (· == ' ')
  let indent := (line.takeWhile (· == ' ')).utf8ByteSize
  let marker := trimmed.front?.getD ' '
  let run := if marker == '`' || marker == '~' then (trimmed.takeWhile (· == marker)).utf8ByteSize else 0
  if let some (opening,width) := initial.fence then
    if indent ≤ 3 && marker == opening && width ≤ run && (trimmed.drop run).trimAscii.isEmpty then
      return ({}, #[])
    return (initial, #[])
  if indent ≤ 3 && (marker == '`' || marker == '~') && 3 ≤ run && initial.ticks == 0 &&
      (marker != '`' || !(trimmed.drop run).contains '`') then
    return ({fence := some (marker,run)}, #[])
  if indent ≥ 4 || line.startsWith "\t" then return (initial, #[])
  let chars := line.toList.toArray
  let mut state := initial
  let mut result := #[]
  let mut start : Option Nat := none
  let mut labelAt : Option Nat := none
  let mut target : Option (String × Nat) := none
  let mut i := 0
  while i < chars.size do
    let c := chars[i]!
    if c == '`' then
      let left := i
      while i < chars.size && chars[i]! == '`' do i := i+1
      let width := i-left
      if state.ticks == 0 then
        state := {state with ticks := width}
        if state.labelDepth == 0 && state.targetDepth == 0 then start := some i
      else if state.ticks == width then
        if let some first := start then
          let body := String.ofList (chars.extract first left).toList
          if let [path,bounds] := body.splitOn ":" then
            if SourceEvidence.safeRelative path then
              if let some (a,b) := parseBounds bounds then result := result.push (.coordinate path a b)
        start := none
        state := {state with ticks := 0}
      continue
    i := i+1
    if state.ticks != 0 then continue
    if c == '\\' then i := i+1; continue
    if state.targetDepth != 0 then
      if c == '(' then state := {state with targetDepth := state.targetDepth+1}
      if c == ')' then
        state := {state with targetDepth := state.targetDepth-1}
        if state.targetDepth == 0 then
          if let some (label,first) := target then
            result := result.push (.link label (String.ofList (chars.extract first (i-1)).toList))
          target := none
    else if c == '[' then
      labelAt := if state.labelDepth == 0 && !(i ≥ 2 && chars[i-2]? == some '!') then some i else none
      state := {state with labelDepth := state.labelDepth+1}
    else if c == ']' && state.labelDepth != 0 then
      state := {state with labelDepth := state.labelDepth-1}
      if state.labelDepth == 0 && chars[i]? == some '(' then
        target := labelAt.map (fun first => (String.ofList (chars.extract first (i-1)).toList,i+1))
        state := {state with targetDepth := 1}
        i := i+1
      labelAt := none
  return (state,result)

structure CitedParagraph where
  first : Nat
  limit : Nat
  ranges : Array Range

abbrev FileNames := Std.HashMap String (Option File)

def enterName (names : FileNames) (name : String) (file : File) : FileNames :=
  let unique := match names[name]? with
    | none => some file
    | some prior => if prior == some file then prior else none
  names.insert name unique

/-- A plain filename in a link label can bind exactly one observed file. Both
the full destination and any line numbers in the label must agree with it. -/
def declaredFile? (names : FileNames) (label destination : String) : Option (String × File) := do
  let text := citationLabelText label
  let (name,bounds) ← match text.splitOn ":" with
    | [path] => some (citationLabelText path,none)
    | [path,coords] => some (citationLabelText path,some (← parseBounds coords))
    | _ => none
  let file ← (← names[name]?)
  let decoded ← percentDecode destination
  guard (!decoded.contains "://" && !decoded.startsWith "//" &&
    !(decoded.splitOn "/").any (fun part => part == ".." || part == "."))
  -- The normal destination parser checks the complete recorded relative path.
  let span ← linkedInterval? "" destination file.relative
  guard (bounds.all (· == span))
  return (name,file)

/-- Resolve coordinates once against every fingerprint visible to the answer.
Later materialization of a subset of reads cannot disambiguate a citation. -/
def citedParagraphs (text : String) (files : Array File) : Array CitedParagraph := Id.run do
  let mut paths : FileNames := {}
  let mut leaves : FileNames := {}
  for file in files do
    paths := enterName paths file.relative file
    leaves := enterName leaves ((file.relative.splitOn "/").getLast!) file
  let mut declared : Std.HashMap String File := {}
  let mut state : CitationMarkup := {}
  let mut position := 0
  let mut result := #[]
  for paragraph in text.splitOn "\n\n" do
    let limit := position + paragraph.length
    let mut ranges := (markdownLinks paragraph).foldl (fun found link =>
      (citation link.label link.destination files link.adjacent).map found.insert |>.getD found) ({} : Std.HashSet Range)
    for line in paragraph.splitOn "\n" do
      let (next,mentions) := sourceMentions line state
      state := next
      for mention in mentions do
        match mention with
        | .coordinate path a b =>
          if let some file := paths.getD path (declared[path]?) then
            ranges := ranges.insert (Range.mk file a b)
        | .link label dest =>
          if let some (name,file) := declaredFile? leaves label dest then
            declared := declared.insert name file
    if !ranges.isEmpty then result := result.push ⟨position,limit,ranges.toArray⟩
    if state.fence.isNone then state := {}
    position := limit+2
  return result

def paragraphCitations (text : String) (files : Array File) : Array Range :=
  (citedParagraphs text files).flatMap (·.ranges)

def addCitedParagraphs (database : String) (doc : Document) (decoded : Layout)
    (paragraphs : Array CitedParagraph) (reads : Array LocatedRead) (initial : Graph) : Except String Graph := do
  let originals := reads.flatMap (·.originalRows)
  let recorded := reads.map (·.read)
  let mut graph := initial
  for paragraph in paragraphs do
    let claim := Claim.mk database doc.owner decoded.offsets[paragraph.first]! decoded.offsets[paragraph.limit]!
    graph ← supportCitations graph claim paragraph.ranges recorded originals
  return graph

def addAnswer (database : String) (doc : Document) (reads : Array LocatedRead) (graph : Graph) :
    Except String Graph := do
  let some raw := doc.source | throw "answer has no original scalar"
  let decoded ← layout raw
  let files := reads.foldl (fun files located =>
    (located.read.source.file?.map files.insert).getD files) ({} : Std.HashSet File)
  addCitedParagraphs database doc decoded (citedParagraphs decoded.text files.toArray) reads graph

end Eggshell.Synapses.Extraction
