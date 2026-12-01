module

public import Eggshell.PluginModel
public import Eggshell.Blake3

@[expose] public section

namespace Eggshell.Plugin.WorkValidity

open Lean

def maxFiles : Nat := 256
def maxBytes : Nat := 8 * 1024 * 1024
def maxSliceComparisons : Nat := 8 * 1024 * 1024

def artifactKey (bytes : ByteArray) : String :=
  Blake3.hex (Blake3.hash bytes)

def artifactDirectory : IO System.FilePath := do
  pure ((← dataRoot) / "artifacts")

def artifactPath (directory : System.FilePath) (key : String) : System.FilePath :=
  directory / key

/--
The digest is only an address. Reuse compares the current bytes with the bytes
stored at that address before exposing the key to the pure validity calculus.
-/
def admitArtifact (directory : System.FilePath) (bytes : ByteArray)
    (create : Bool) : IO String := do
  Persistence.privateDirectory directory
  let key := artifactKey bytes
  let path := artifactPath directory key
  Persistence.withLock path do
    if ← path.pathExists then
      let stored ← IO.FS.readBinFile path
      if stored != bytes then
        throw (IO.userError "content-address collision in Eggshell artifact store")
      Persistence.privateFile path
    else if create then
      let temporary := System.FilePath.mk (path.toString ++ ".tmp")
      if ← temporary.pathExists then IO.FS.removeFile temporary
      IO.FS.writeBinFile temporary bytes
      Persistence.privateFile temporary
      IO.FS.rename temporary path
      Persistence.privateFile path
    pure key

structure Blob where
  locator : System.FilePath
  bytes : ByteArray

def ignoredDirectory (path : System.FilePath) : Bool :=
  match path.components.reverse.head? with
  | some name => [".git", ".egg", ".lake", "target", "node_modules"].contains name
  | none => false

def ignoredFile (path : System.FilePath) : Bool :=
  path.toString.endsWith ".egg" || path.toString.endsWith ".egg.lock"

partial def regularFiles (path : System.FilePath) : IO (Option (List System.FilePath)) := do
  let some metadata ← Persistence.symlinkMetadata? path | return none
  match metadata.type with
  | .symlink | .other => pure none
  | .file => pure (some (if ignoredFile path then [] else [path]))
  | .dir =>
      if ignoredDirectory path then return some []
      let entries := (← path.readDir).toList.mergeSort fun left right =>
        left.fileName < right.fileName
      let mut files : List System.FilePath := []
      for entry in entries do
        let some nested ← regularFiles entry.path | return none
        files := files ++ nested
        if maxFiles < files.length then return none
      pure (some files)

def readBlobs (paths : List System.FilePath) : IO (Option (List Blob)) := do
  let mut files : List System.FilePath := []
  for path in paths.eraseDups do
    let some nested ← regularFiles path | return none
    files := (files ++ nested).eraseDups
    if maxFiles < files.length then return none
  let mut total := 0
  let mut blobs : List Blob := []
  for path in files do
    let bytes ← IO.FS.readBinFile path
    total := total + bytes.size
    if maxBytes < total then return none
    blobs := blobs ++ [{ locator := path, bytes }]
  pure (some blobs)

def cleanPathToken (raw : String) : String :=
  let punctuation := ['\'', '"', '`', '(', ')', '{', '}', '[', ']', ',', ';', ':']
  String.ofList <| (raw.toList.dropWhile punctuation.contains).reverse
    |>.dropWhile punctuation.contains |>.reverse

def beforeWildcard (raw : String) : String :=
  String.ofList (raw.toList.takeWhile fun character =>
    character != '*' && character != '?' && character != '[')

def candidatePath (cwd : System.FilePath) (raw : String) : IO (Option System.FilePath) := do
  let cleaned := beforeWildcard (cleanPathToken raw)
  if cleaned.isEmpty || cleaned.startsWith "-" || cleaned.contains "://" then
    return none
  let path := System.FilePath.mk cleaned
  let resolved := if path.isAbsolute then path.normalize else (cwd / path).normalize
  if ← resolved.pathExists then pure (some resolved)
  else
    let fallback := if cleaned.endsWith "/" then resolved else resolved.parent.getD resolved
    if fallback != cwd && (← fallback.pathExists) then pure (some fallback) else pure none

def pathKey (key : String) : Bool :=
  let key := key.toLower
  key = "path" || key = "file" || key = "file_path" || key = "filepath" ||
    key = "directory" || key = "dir" || key = "root" || key.endsWith "_path"

partial def jsonPaths (json : Json) (underPath : Bool := false) : List String :=
  match json with
  | .str value => if underPath then [value] else []
  | .arr values => values.toList.flatMap (jsonPaths · underPath)
  | .obj fields => fields.toList.flatMap fun (key, value) =>
      jsonPaths value (underPath || pathKey key)
  | _ => []

def safeArguments (executable : String) (arguments : List String) : Bool :=
  if executable = "sed" then
    !arguments.any fun argument => argument = "--in-place" || argument.startsWith "-i"
  else if executable = "find" then
    !arguments.any fun argument =>
      ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf"].contains
        argument
  else if executable = "sort" then
    !arguments.any fun argument => argument = "-o" || argument = "--output" ||
      argument.startsWith "--output="
  else true

def safeNullRedirections (command : String) : String :=
  command.replace " 2>/dev/null" "" |>.replace " >/dev/null" ""

def readOnlyProgram (command : String) : Bool :=
  let command := safeNullRedirections command
  if command.contains ">" || command.contains "$(" || command.contains "`" ||
      command.contains "||" || Matcher.shellControlProgram command then false
  else
    let allowed := ["rg", "grep", "sed", "cat", "head", "tail", "find", "ls",
      "wc", "stat", "file", "readlink", "pwd", "printf", "sort", "uniq", "cut",
      "tr", "nl", "basename", "dirname"]
    (Matcher.shellStages command).all fun stage =>
      match stage.splitToList Char.isWhitespace |>.filter (!·.isEmpty) with
      | [] => false
      | executable :: arguments =>
          let executable := ((System.FilePath.mk executable).fileName.getD executable).toLower
          if executable = "git" then
            match arguments.dropWhile (fun argument => argument.startsWith "-") with
            | subcommand :: _ =>
                ["show", "log", "grep", "diff", "status", "ls-files", "rev-parse"].contains
                  subcommand
            | [] => false
          else allowed.contains executable && safeArguments executable arguments

def observationalTool (tool : ToolEvent) : Bool :=
  if Matcher.shellTool tool.name then
    (Matcher.shellCommand? tool.input).any readOnlyProgram
  else
    let name := tool.name.toLower
    ["read", "search", "find", "list", "grep", "inspect", "get"].any
      (fun marker => name.contains marker)

/--
Commands such as `git diff` and `stat` are observational but depend on state
outside file contents. They remain useful advisory history, yet cannot receive
a content-only completion receipt.
-/
def contentDeterminedProgram (command : String) : Bool :=
  let allowed := ["rg", "grep", "sed", "cat", "head", "tail", "wc", "file",
    "sort", "uniq", "cut", "tr", "nl"]
  (Matcher.shellStages (safeNullRedirections command)).all fun stage =>
    match stage.splitToList Char.isWhitespace |>.filter (!·.isEmpty) with
    | executable :: _ =>
        allowed.contains
          (((System.FilePath.mk executable).fileName.getD executable).toLower)
    | [] => false

def contentWitnessable (tool : ToolEvent) : Bool :=
  if Matcher.shellTool tool.name then
    (Matcher.shellCommand? tool.input).any fun command =>
      readOnlyProgram command && contentDeterminedProgram command
  else observationalTool tool

def requestedPaths (cwd : System.FilePath) (tool : ToolEvent) : IO (List System.FilePath) := do
  let parsed := (Json.parse tool.input).toOption
  let explicit := parsed.toList.flatMap jsonPaths
  let shell := if Matcher.shellTool tool.name then
    (Matcher.shellCommand? tool.input).toList.flatMap
      (fun command => command.splitToList Char.isWhitespace)
    else []
  let paths ← (explicit ++ shell).filterMapM (candidatePath cwd)
  if paths.isEmpty && observationalTool tool then pure [cwd.normalize]
  else pure paths.eraseDups

/--
Only an explicit regular-file footprint can currently become completed native
Work. A directory-wide search is still useful history, but without an exact
finite input witness it remains advisory instead of forcing a repository walk
or pretending that matched output lines prove the absence of other results.
-/
def boundedInputFiles (cwd : System.FilePath) (tool : ToolEvent) : IO (Option (List System.FilePath)) := do
  let parsed := (Json.parse tool.input).toOption
  let explicit := parsed.toList.flatMap jsonPaths
  let shell := if Matcher.shellTool tool.name then
    (Matcher.shellCommand? tool.input).toList.flatMap
      (fun command => command.splitToList Char.isWhitespace)
    else []
  let paths ← (explicit ++ shell).filterMapM (candidatePath cwd)
  let paths := paths.eraseDups
  if paths.isEmpty || maxFiles < paths.length then return none
  for path in paths do
    let some metadata ← Persistence.symlinkMetadata? path | return none
    if metadata.type != .file then return none
  pure (some paths)

def relativeHint (cwd path : System.FilePath) : Option String :=
  let root := cwd.normalize.components
  let target := path.normalize.components
  if root.isPrefixOf target then
    some ("/".intercalate (target.drop root.length))
  else none

def byteMatchesAt (source fragment : ByteArray) (offset : Nat) : Bool :=
  if offset + fragment.size > source.size then false else
    (List.range fragment.size).all fun index =>
      source.get! (offset + index) == fragment.get! index

partial def byteOccurrencesFrom (source fragment : ByteArray) (offset : Nat)
    (found : List Nat := []) : List Nat :=
  if fragment.isEmpty || source.size < offset + fragment.size then found.reverse else
    byteOccurrencesFrom source fragment (offset + 1)
      (if byteMatchesAt source fragment offset then offset :: found else found)

def byteOccurrences (source fragment : ByteArray) : List Nat :=
  if source.size = fragment.size then
    if source = fragment then [0] else []
  else byteOccurrencesFrom source fragment 0

def occurrenceHint (path : String) (offset size : Nat) : String :=
  path ++ s!"#byte={offset}:{offset + size}"

def occurrenceHints (cwd path : System.FilePath) (offset size : Nat) : List String :=
  ((relativeHint cwd path).map (occurrenceHint · offset size)).toList ++
    [occurrenceHint path.normalize.toString offset size]

structure Located where
  path : System.FilePath
  offset : Nat

def locations (blobs : List Blob) (fragment : ByteArray) : List Located :=
  blobs.flatMap fun blob =>
    (byteOccurrences blob.bytes fragment).map fun offset => { path := blob.locator, offset }

def boundedOutputProgram (tool : ToolEvent) : Bool :=
  if !Matcher.shellTool tool.name then true else
    (Matcher.shellCommand? tool.input).any fun command =>
      (Matcher.shellStages (safeNullRedirections command)).all fun stage =>
        match stage.splitToList Char.isWhitespace |>.filter (!·.isEmpty) with
        | [] => false
        | executable :: _ =>
            let executable := ((System.FilePath.mk executable).fileName.getD executable).toLower
            ["cat", "sed", "head", "tail", "nl"].contains executable

def responseOutput? (encoded : String) : Option String :=
  match Json.parse encoded with
  | .ok json => (json.getObjVal? "output").toOption.bind (Json.getStr? · |>.toOption)
  | .error _ => if encoded.isEmpty then none else some encoded

/--
Bounded reads may retain one exact contiguous returned slice instead of the
containing file. Multi-source or transformed output falls back to the full
finite input footprint rather than manufacturing a lossy line collection.
-/
def exactOutputFragments (tool : ToolEvent) (blobs : List Blob) : List ByteArray :=
  if !boundedOutputProgram tool then [] else
    match responseOutput? tool.response with
    | none => []
    | some output =>
        let whole := output.toUTF8
        let comparisons := blobs.foldl
          (fun total blob => total + blob.bytes.size * whole.size) 0
        if !whole.isEmpty && comparisons ≤ maxSliceComparisons &&
            !(locations blobs whole).isEmpty then [whole]
        else []

def storedArtifact? (directory : System.FilePath) (key : String) : IO (Option ByteArray) := do
  let path := artifactPath directory key
  let some metadata ← Persistence.symlinkMetadata? path | return none
  if metadata.type != .file then return none
  let bytes ← IO.FS.readBinFile path
  if artifactKey bytes != key then
    throw (IO.userError "invalid content-addressed Eggshell artifact")
  pure (some bytes)

def capture (cwd : System.FilePath) (tool : ToolEvent) : IO (Option Evidence.Receipt) := do
  if !contentWitnessable tool then return none
  let some paths ← boundedInputFiles cwd tool | return none
  let some blobs ← readBlobs paths | return none
  if blobs.isEmpty then return none
  let directory ← artifactDirectory
  let inputs ← blobs.mapM fun blob => do
    pure {
      content := ← admitArtifact directory blob.bytes true
      locatorHints := occurrenceHints cwd blob.locator 0 blob.bytes.size
    }
  let fragments := exactOutputFragments tool blobs
  let evidence ← if fragments.isEmpty then pure inputs
  else fragments.mapM fun bytes => do
      let found := locations blobs bytes
      pure {
        content := ← admitArtifact directory bytes true
        locatorHints := found.flatMap fun located =>
          occurrenceHints cwd located.path located.offset bytes.size
      }
  pure (some { evidence := evidence.eraseDups, inputs := inputs.eraseDups })

def locatorPath (hint : String) : String :=
  (hint.splitOn "#byte=").head?.getD hint

def hintPath (cwd : System.FilePath) (hint : String) : Option System.FilePath :=
  let path := System.FilePath.mk (locatorPath hint)
  if path.isAbsolute then
    let normalized := path.normalize
    if cwd.normalize.components.isPrefixOf normalized.components then some normalized else none
  else some ((cwd / path).normalize)

def hintRange? (hint : String) : Option (Nat × Nat) := do
  let encoded ← (hint.splitOn "#byte=")[1]?
  match encoded.splitOn ":" with
  | [start, stop] =>
      let start ← start.toNat?
      let stop ← stop.toNat?
      guard (start ≤ stop)
      pure (start, stop)
  | _ => none

def hintedLocations (cwd : System.FilePath) (blobs : List Blob)
    (fragment : ByteArray) (hints : List String) : List Located :=
  hints.filterMap fun hint => do
    let path ← hintPath cwd hint
    let (start, stop) ← hintRange? hint
    guard (stop - start = fragment.size)
    let blob ← blobs.find? (·.locator.normalize = path.normalize)
    guard (byteMatchesAt blob.bytes fragment start)
    pure { path := blob.locator, offset := start }

def currentSnapshot (cwd : System.FilePath) (receipt : Evidence.Receipt)
    (tool : Option ToolEvent := none) : IO Evidence.Snapshot := do
  let fromTool ← match tool with
    | some tool => requestedPaths cwd tool
    | none => pure []
  let hinted := receipt.evidence.flatMap (fun witness => witness.locatorHints) |>.filterMap
    (hintPath cwd)
  /- Locator hints are fallible search aids. A stale path must not poison a
     current path supplied by the native operation being considered. -/
  let fromHints ← hinted.filterM (·.pathExists)
  let some blobs ← readBlobs ((fromTool ++ fromHints).eraseDups) | return {}
  let directory ← artifactDirectory
  let inputPaths ← match tool with
    | some tool => pure ((← boundedInputFiles cwd tool).getD [])
    | none => pure fromHints
  /- A current input must be a whole file in the proposed operation's footprint.
     Finding old input bytes as a substring would falsely validate shifted reads. -/
  let inputs ← receipt.inputs.flatMapM fun witness => do
    let some bytes ← storedArtifact? directory witness.content | return []
    pure <| blobs.filterMap fun blob =>
      if inputPaths.contains blob.locator && blob.bytes == bytes then some {
        locator := occurrenceHint
          ((relativeHint cwd blob.locator).getD blob.locator.normalize.toString)
          0 bytes.size
        content := witness.content
      } else none
  let artifacts ← receipt.evidence.flatMapM fun witness => do
    let some bytes ← storedArtifact? directory witness.content | return []
    let direct := hintedLocations cwd blobs bytes witness.locatorHints
    let found := if direct.isEmpty then locations blobs bytes else direct
    pure <| found.map fun located => {
      locator := occurrenceHint
        ((relativeHint cwd located.path).getD located.path.normalize.toString)
        located.offset bytes.size
      content := witness.content
    }
  pure { artifacts := artifacts.eraseDups, inputs := inputs.eraseDups }

structure Recorded where
  evidence : Evidence.Receipt
  upstream : List Value

def recorded? (edge : OutcomeEdge) : Option Recorded := do
  let receipt ← edge.observations.findSome? fun observation =>
    match observation with
    | .apply .receipt arguments => some arguments.toList
    | _ => none
  let exact ← Relation.exactValues receipt
  match exact with
  | tag :: encoded :: _session :: _turn :: _useId :: work :: outcome :: upstream => do
      guard (tag = operationEvidenceTag && work = edge.work && outcome = edge.outcome)
      let text ← Matcher.atomText? encoded
      let json ← (Json.parse text).toOption
      let evidence ← (fromJson? json : Except String Evidence.Receipt).toOption
      pure { evidence, upstream }
  | _ => none

def recordedRootEncoding (encoded : String) : Bool :=
  (valueFromEncoding? encoded).bind OutcomeEdge.fromValue? |>.bind recorded? |>.isSome

partial def currentEdge (cwd : System.FilePath) (tool : Option ToolEvent)
    (edge : OutcomeEdge) (visited : List Value := []) (fuel : Nat := 64) : IO Bool := do
  if fuel = 0 || visited.contains edge.relation then return false
  match recorded? edge with
  | some recorded =>
      let snapshot ← currentSnapshot cwd recorded.evidence tool
      if !recorded.evidence.nativeCurrent snapshot then return false
      for upstream in recorded.upstream do
        let some upstreamEdge := OutcomeEdge.fromValue? upstream | return false
        if !(← currentEdge cwd none upstreamEdge (edge.relation :: visited) (fuel - 1)) then
          return false
      pure true
  | none =>
      /-
      Minimum extraction may project a native fragment into a run-local
      Outcome whose Exact observation is its durable owner. Follow only that
      existing positive edge; retrieval text and Union alone still cannot
      manufacture a current witness.
      -/
      for observation in edge.observations do
        if let some owner := OutcomeEdge.fromValue? observation then
          if ← currentEdge cwd tool owner (edge.relation :: visited) (fuel - 1) then
            return true
      pure false

/-- Retrieval or Union cannot block unless an exact current-world receipt validates. -/
def completedCurrent (cwd : System.FilePath) (tool : ToolEvent)
    (edge : OutcomeEdge) : IO Bool :=
  currentEdge cwd (some tool) edge

end Eggshell.Plugin.WorkValidity
