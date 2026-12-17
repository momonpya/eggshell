module

public import Lean
public import Eggshell.Util.FileSystem

@[expose] public section

namespace Eggshell.Hosts.Transcript
open Lean

/-- Bounded tail window (2 MiB) read via explicit-offset `pread` pages so large
    transcripts never allocate or scan an unbounded file during a hook. -/
def maxTranscriptBytes : Nat := 2 * 1024 * 1024

inductive ToolOutput where
  | found (value : Json)
  | truncated
  | missing
  deriving BEq

def jsonText (v : Json) : Option String :=
  match v with
  | .str s => if s.isEmpty then none else some s
  | _ => none

def collectTextFromContent (v : Json) : Option String :=
  match v with
  | .str s => if s.isEmpty then none else some s
  | .arr parts =>
      let texts := parts.toList.filterMap fun part =>
        (part.getObjValAs? String "text").toOption.orElse fun _ =>
          (part.getObjValAs? String "content").toOption
      if texts.isEmpty then none else some ("\n".intercalate texts)
  | _ => none

def hasTruncatedFields (entry : Json) : Bool :=
  match entry.getObjVal? "truncated_fields" with
  | .ok (.arr arr) => !arr.isEmpty
  | .ok (.obj obj) => !obj.isEmpty
  | _ => false

/-- Only GENERIC tool-result entries may supply a tool output. This prevents
    PLANNER_RESPONSE or USER_INPUT steps from ever being captured as tool results. -/
def lineMatchesTool (entry : Json) (stepIdx : Option Nat) : Bool :=
  let isGeneric := (entry.getObjValAs? String "type").toOption == some "GENERIC"
  if !isGeneric then false
  else match stepIdx with
    | none => false
    | some idx =>
        (entry.getObjValAs? Nat "step_index").toOption == some idx ||
        (entry.getObjValAs? Nat "stepIdx").toOption == some idx

def extractEntryResponse (entry : Json) : Option Json :=
  (entry.getObjVal? "content").toOption.orElse fun _ =>
  (entry.getObjVal? "output").toOption.orElse fun _ =>
  (entry.getObjVal? "result").toOption

def entryStepIndex? (entry : Json) : Option Nat :=
  (entry.getObjValAs? Nat "step_index").toOption.orElse fun _ =>
    (entry.getObjValAs? Nat "stepIdx").toOption

def extractAssistantText (entry : Json) (minStep : Nat) : Option String :=
  let stepOk := match entryStepIndex? entry with
    | some idx => idx ≥ minStep
    | none => minStep == 0
  if !stepOk then none
  else
    let kind := (entry.getObjValAs? String "type").toOption
    if kind == some "PLANNER_RESPONSE" then
      (entry.getObjVal? "content").toOption.bind collectTextFromContent
    else none

def candidateFiles (transcriptPath : String) : List System.FilePath :=
  let primary := System.FilePath.mk transcriptPath
  if transcriptPath.endsWith "transcript.jsonl" then
    let full := System.FilePath.mk ((transcriptPath.dropEnd "transcript.jsonl".length).toString ++ "transcript_full.jsonl")
    [full, primary]
  else [primary]

/-- Skip past the first newline byte (`0x0A`) at the raw byte level so slicing
    into the middle of a multi-byte UTF-8 sequence never breaks decoding. -/
def dropPartialFirstLineBytes (buf : ByteArray) : ByteArray := Id.run do
  for i in [0:buf.size] do
    if buf.get! i == (0x0A : UInt8) then
      return buf.extract (i + 1) buf.size
  return ByteArray.empty

def readBoundedTail (path : System.FilePath) : IO (Option String) := do
  try
    let handle ← FileSystem.openRead path.toString
    let version ← FileSystem.readVersion handle
    let total := version.bytes
    let start := if total > maxTranscriptBytes then total - maxTranscriptBytes else 0
    let target := total - start
    let mut buf := ByteArray.emptyWithCapacity target
    let mut offset := start
    while offset < total do
      let count := min 4096 (total - offset)
      let part ← FileSystem.readPage handle offset.toUInt64 ⟨count, Nat.min_le_left _ _⟩
      if part.isEmpty then break
      buf := buf ++ part
      offset := offset + part.size
    let aligned := if start == 0 then buf else dropPartialFirstLineBytes buf
    pure (String.fromUTF8? aligned)
  catch _ => pure none

/-- Recover a GENERIC tool result from Antigravity's transcript JSONL.
    Prefers `transcript_full.jsonl`; if an entry carries `truncated_fields`,
    reports `.truncated` so incomplete text is never sealed as an original. -/
def readToolResponse (transcriptPath : String) (stepIdx : Option Nat) : IO ToolOutput := do
  if stepIdx.isNone then return .missing
  let mut sawTruncated := false
  for path in candidateFiles transcriptPath do
    if !(← path.pathExists) then continue
    let some raw ← readBoundedTail path | continue
    let lines := raw.splitOn "\n" |>.reverse
    for line in lines do
      let trimmed := line.trimAscii.toString
      if trimmed.isEmpty then continue
      match Json.parse trimmed with
      | .error _ => continue
      | .ok entry =>
          if lineMatchesTool entry stepIdx then
            if hasTruncatedFields entry then
              sawTruncated := true
            else if let some resp := extractEntryResponse entry then
              return .found resp
  pure (if sawTruncated then .truncated else .missing)

/-- Recover the latest PLANNER_RESPONSE text at or after `minStep` (the turn's
    `initialNumSteps`), preventing earlier turns' answers from leaking forward. -/
def readLastAssistantMessage (transcriptPath : String) (minStep : Nat := 0) : IO (Option String) := do
  for path in candidateFiles transcriptPath do
    if !(← path.pathExists) then continue
    let some raw ← readBoundedTail path | continue
    let lines := raw.splitOn "\n" |>.reverse
    for line in lines do
      let trimmed := line.trimAscii.toString
      if trimmed.isEmpty then continue
      match Json.parse trimmed with
      | .error _ => continue
      | .ok entry =>
          if let some text := extractAssistantText entry minStep then
            if hasTruncatedFields entry then
              -- Do not fall back to an earlier intermediate planner message when
              -- the latest assistant response in this turn is truncated.
              return none
            return some text
  pure none

end Eggshell.Hosts.Transcript
