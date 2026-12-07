module
public import Eggshell.Retrieval.Source.ObservedSourceImage
@[expose] public section

namespace Eggshell.Synapses.OutputSourceClaims
open Lean System Extraction

structure Claim where
  file : SourceEvidence.Relative
  line : Nat
  first : Nat
  limit : Nat
  code : String

def ornament (char : Char) : Bool := "-=#*".contains char

def headerFile? (text : String) : Option SourceEvidence.Relative := do
  let chars := text.trimAscii.toString.toList
  let afterLeft := chars.dropWhile ornament
  guard (afterLeft.length < chars.length && afterLeft.head?.any Char.isWhitespace)
  let body := afterLeft.dropWhile Char.isWhitespace
  let beforeRight := body.reverse.dropWhile ornament
  guard (beforeRight.length < body.length && beforeRight.head?.any Char.isWhitespace)
  let rendered := String.ofList (beforeRight.dropWhile Char.isWhitespace).reverse
  guard (rendered.contains '/' || rendered.contains '.')
  SourceEvidence.Relative.check? rendered

def numberedClaim? (file : SourceEvidence.Relative) (display : TextLine)
    (offsets : Array Nat) (rawSize : Nat) : Option Claim := do
  let (line,code) ← numbered display.text
  guard (line > 0)
  let first ← offsets[display.first]?
  let limit ← offsets[display.limit]?
  guard (first < limit && limit ≤ rawSize)
  pure ⟨file,line,first,limit,code⟩

def claims (raw : String) : Array Claim := Id.run do
  let .ok output := decodeOutput raw | return #[]
  let mut found := #[]
  let mut current : Option SourceEvidence.Relative := none
  for line in output.lines do
    if let some file := headerFile? line.text then
      current := some file
    else if let some file := current then
      if let some row := numberedClaim? file line output.view.offsets raw.length then
        found := found.push row
      else if (numbered line.text).isNone && !line.text.trimAscii.isEmpty then
        current := none
  return found

structure Image where
  original : ObservedSourceImage.Image
  lines : Array String
  exact : lines = (original.text.splitOn "\n").toArray

def read? (workspace : FilePath) (file : SourceEvidence.Relative) : IO (Option Image) := do
  let path := workspace / file.text
  try
    FileSystem.rejectSymlinkAncestors path
    let bytes ← FileSystem.boundedBytes path (16*1024*1024)
    let identity : File := ⟨file.text, ObservedSourceImage.fingerprint bytes, bytes.size⟩
    let some image := ObservedSourceImage.image? identity bytes | return none
    return some ⟨image,(image.text.splitOn "\n").toArray,rfl⟩
  catch _ => pure none

structure Match (claim : Claim) (image : Image) : Type where
  sameFile : claim.file.text = image.original.file.relative
  originalLine : image.lines[claim.line-1]? = some claim.code

def match? (claim : Claim) (image : Image) : Option (Match claim image) :=
  if file : claim.file.text = image.original.file.relative then
    if line : image.lines[claim.line-1]? = some claim.code then some ⟨file,line⟩
    else none
  else none

/-- A proposed coordinate comes from a checked file image and preserves the
exact displayed text at that line. It gives no authority to complete Work. -/
theorem matched_source_line {claim : Claim} {image : Image} (matched : Match claim image) :
    (image.original.text.splitOn "\n").toArray[claim.line-1]? = some claim.code := by
  rw [← image.exact]
  exact matched.originalLine

end Eggshell.Synapses.OutputSourceClaims
