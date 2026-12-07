module
public import Eggshell.Retrieval.Source.ObservationContext
@[expose] public section
namespace Eggshell.Synapses.ObservedSourceImage
open Lean Extraction

def fingerprint (bytes : ByteArray) : String := Id.run do
  let mut root := Blake3.digest "eggshell.source.file".toUTF8 [Blake3.u64le bytes.size]
  for page in [:((bytes.size+4095)/4096)] do
    root := SourceEvidence.pageRoot root (bytes.extract (page*4096) (min bytes.size ((page+1)*4096)))
  return Blake3.hex root

/-- Only exact bytes of a saved dependency may supply reference code. Coordinates are advisory. -/
structure Image where
  file : File
  text : String
  validFile : file.valid = true
  bytesExact : text.toUTF8.size = file.bytes
  hashExact : fingerprint text.toUTF8 = file.fingerprint

def image? (file : File) (bytes : ByteArray) : Option Image := do
  let text ← String.fromUTF8? bytes
  if valid : file.valid = true then
    if size : text.toUTF8.size = file.bytes then
      if hash : fingerprint text.toUTF8 = file.fingerprint then
        some ⟨file,text,valid,size,hash⟩
      else none
    else none
  else none

/-- A verified non-text dependency has no line coordinates. Its presence
does not keep other dependencies of the same observation pending. -/
def loadText? (workspace : System.FilePath) (file : File) : IO (Option Image) := do
  unless file.valid do throw (IO.userError "invalid reference dependency")
  let bytes ← FileSystem.boundedBytes (workspace / file.relative) (16*1024*1024)
  if let some image := image? file bytes then return some image
  unless (String.fromUTF8? bytes).isNone && bytes.size == file.bytes &&
      fingerprint bytes == file.fingerprint do
    throw (IO.userError s!"reference source fingerprint differs: {file.relative}")
  return none

def load (workspace : System.FilePath) (file : File) : IO Image := do
  let some image ← loadText? workspace file |
    throw (IO.userError s!"reference dependency has no text coordinates: {file.relative}")
  return image

def normalized (line : TextLine) : String := (numbered line.text).map (·.2) |>.getD line.text

end Eggshell.Synapses.ObservedSourceImage
