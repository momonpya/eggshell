module

public import Eggshell.Blake3
public import Eggshell.FileSystem
public import Eggshell.Storage.Chunks
public import Lean.Data.Json

@[expose] public section
namespace Eggshell.Freshness
open Lean

/-- Evidence about a complete file, not an assertion about an arbitrary shell
command's dependencies. The observed response supplies these bytes; capture
never reads today's file and attaches it retroactively to an older result. -/
structure Fingerprint where
  bytes : Nat
  digest : String
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def pageBytes : Nat := 4096

def initial : Fingerprint :=
  ⟨0, Blake3.hex (Blake3.digest "eggshell.file-content.v1".toUTF8 [])⟩

def advance (state : Fingerprint) (page : ByteArray) : Fingerprint :=
  ⟨state.bytes + page.size,
    Blake3.hex (Blake3.digest "eggshell.file-page.v1".toUTF8
      [state.digest.toUTF8, (toString state.bytes).toUTF8, page])⟩

theorem advance_bytes (state : Fingerprint) (page : ByteArray) :
    (advance state page).bytes = state.bytes + page.size := rfl

theorem fold_bytes (pages : List ByteArray) (state : Fingerprint) :
    (pages.foldl advance state).bytes = state.bytes + (pages.map (·.size)).sum := by
  induction pages generalizing state with
  | nil => simp
  | cons page rest ih => simp [List.foldl_cons, ih, advance_bytes, Nat.add_assoc]

/-- Canonical fixed-size pages make the identity independent of IO reads.
The pure reference and streaming adapters execute the same transition. -/
def fingerprint (bytes : ByteArray) : Fingerprint :=
  (List.range ((bytes.size + pageBytes - 1) / pageBytes)).foldl
    (fun state page => advance state
      (bytes.extract (page * pageBytes) ((page + 1) * pageBytes))) initial

structure Certificate where
  format : String := "eggshell.full-file.v1"
  reader : String
  relative : String
  content : Fingerprint
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

/-- Portable identities reject ambiguous traversal rather than resolving it
against a different machine. Absolute paths remain provenance, not share keys. -/
def relativeName (cwd path : String) : Option String := do
  let relative ← if (System.FilePath.mk path).isAbsolute then
      let basePrefix := if cwd.endsWith "/" then cwd else cwd ++ "/"
      if (System.FilePath.mk cwd).isAbsolute && path.startsWith basePrefix then
        some (path.drop basePrefix.length |>.copy)
      else none
    else some path
  if relative.isEmpty || relative.startsWith "~" ||
      (relative.splitOn "/").contains ".." then none else
    let parts := (relative.splitOn "/").filter (fun part => !part.isEmpty && part != ".")
    if parts.isEmpty then none else some ("/".intercalate parts)

/-- Only adapters with a complete, unformatted file response are certified.
Ranges, truncation flags, wrapper objects, network fetches and opaque commands
require their own dependency contract and remain historical context. -/
def fullReader (name : String) (input : Json) : Option String := do
  -- This bounds the adapter's path/schema metadata, never the observed file.
  -- Keep the same rule in the native and streamed writers.
  if input.compress.utf8ByteSize > 8192 then none else pure ()
  let key ← if name == "read_file" then some "path"
    else if name == "Read" then some "file_path" else none
  let fields ← input.getObj? |>.toOption
  if fields.toList.length != 1 then none else
    input.getObjValAs? String key |>.toOption

def observed (cwd name input response : String) : Option Certificate := do
  let path ← fullReader name (← Json.parse input |>.toOption)
  let relative ← relativeName cwd path
  let text ← (← Json.parse response |>.toOption).getStr? |>.toOption
  pure ⟨"eggshell.full-file.v1", name, relative, fingerprint text.toUTF8⟩

def valid (certificate : Certificate) : Bool :=
  certificate.format == "eggshell.full-file.v1" &&
  ["read_file", "Read"].contains certificate.reader &&
  relativeName "" certificate.relative == some certificate.relative &&
  certificate.content.digest.length == 64 &&
  certificate.content.digest.toList.all (fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

def agrees (past current : Option Certificate) : Bool :=
  match past, current with
  | some past, some current => valid past && valid current && decide (past = current)
  | _, _ => false

theorem agrees_has_evidence {past current : Option Certificate}
    (accepted : agrees past current = true) :
    ∃ certificate, past = some certificate ∧ current = some certificate ∧ valid certificate = true := by
  cases past <;> cases current <;> simp_all [agrees]

theorem unknown_never_current (past : Option Certificate) : agrees past none = false := by
  cases past <;> rfl

theorem changed_never_current (past current : Certificate) (changed : past ≠ current) :
    agrees (some past) (some current) = false := by simp [agrees, changed]

/-- Reads a page fully even when the filesystem returns short reads. No
partial digest is returned as a certificate. A time budget limits additional
work, not the supported file size. Blocking OS reads remain an IO assumption. -/
def fileFingerprint (path : System.FilePath) (deadline : Nat) : IO (Option Fingerprint) := do
  try
    if (← IO.monoMsNow) ≥ deadline then return none
    let handle ← FileSystem.openRead path.toString
    let before ← FileSystem.readVersion handle
    let mut state := initial
    repeat
      let mut page : Storage.BoundedBytes pageBytes := ⟨ByteArray.empty, by simp⟩
      let mut ended := false
      while page.data.size < pageBytes do
        if (← IO.monoMsNow) ≥ deadline then return none
        let offset := state.bytes + page.data.size
        unless offset < 2 ^ 63 do return none
        let part ← FileSystem.readPage handle offset.toUInt64
          (pageBytes - page.data.size).toUSize
        if part.isEmpty then
          ended := true
          break
        unless part.size ≤ pageBytes - page.data.size do
          throw (IO.userError "file reader exceeded its request")
        page := Storage.appendRange page part 0 part.size
      unless page.data.isEmpty do state := advance state page.data
      if ended then
        let after ← FileSystem.readVersion handle
        let current ← FileSystem.readVersion (← FileSystem.openRead path.toString)
        unless FileSystem.stableRead before after current state.bytes do return none
        if (← IO.monoMsNow) ≥ deadline then return none
        return some state
  catch _ => return none

def inspect (cwd name input : String) (deadline : Nat) : IO (Option Certificate) := do
  let some json := (Json.parse input).toOption | return none
  let some path := fullReader name json | return none
  let some relative := relativeName cwd path | return none
  unless (System.FilePath.mk cwd).isAbsolute do return none
  let some content ← fileFingerprint (.mk cwd / relative) deadline | return none
  pure (some ⟨"eggshell.full-file.v1", name, relative, content⟩)

end Eggshell.Freshness
