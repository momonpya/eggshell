module

public import Eggshell.DB.RunFile
public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.DB.CandidateLog
open Lean Storage

/-- A collection candidate log is append-only.  Its cursor is published in
the same catalog transaction as the count/body edits caused by consuming the
candidate.  `index` permits several references to share one checksummed frame
without retaining that frame in memory across maintenance invocations. -/
structure Cursor where
  run : String
  offset : Nat := RunFile.magic.size
  index : Nat := 0
  deriving BEq, DecidableEq, ToJson, FromJson

def Cursor.valid (cursor : Cursor) : Bool :=
  RunFile.validDigest cursor.run && RunFile.magic.size ≤ cursor.offset &&
    cursor.offset < 2 ^ 63

def cursorCodec : Wire.Codec Cursor :=
  (Wire.text.product (Wire.natural.product Wire.natural)).iso
    (fun cursor => (cursor.run, cursor.offset, cursor.index))
    (fun (run, offset, index) => ⟨run, offset, index⟩)
    (by intro cursor; cases cursor; rfl)

def refCodec : Wire.Codec ObjectRef :=
  (Wire.text.product (Wire.natural.product Wire.natural)).iso
    (fun ref => (ref.id, ref.bytes, ref.height))
    (fun (id, bytes, height) => ⟨id, bytes, height⟩)
    (by intro ref; cases ref; rfl)

def payloadCodec : Wire.Codec (List ObjectRef) := Wire.list refCodec

def checksum (payload : ByteArray) : ByteArray :=
  Blake3.digest "eggshell.object.candidates.v1".toUTF8 [payload]

def lengthBytes (length : Nat) : ByteArray := ByteArray.mk #[
  UInt8.ofNat (length / 16777216 % 256), UInt8.ofNat (length / 65536 % 256),
  UInt8.ofNat (length / 256 % 256), UInt8.ofNat (length % 256)]

def decodeLength (bytes : ByteArray) : Except String Nat := do
  unless bytes.size == 4 do throw "invalid candidate frame length"
  pure (bytes[0]!.toNat * 16777216 + bytes[1]!.toNat * 65536 +
    bytes[2]!.toNat * 256 + bytes[3]!.toNat)

def headerBytes : Nat := 36
def maximumPayload : Nat := 65536 - headerBytes
def pageItems : Nat := 256

def encodeFrame (refs : List ObjectRef) : Except String ByteArray := do
  unless !refs.isEmpty && refs.length ≤ pageItems && refs.all ObjectRef.valid do
    throw "invalid candidate frame references"
  let payload := (payloadCodec.encode refs).toByteArray
  unless 0 < payload.size && payload.size ≤ maximumPayload do
    throw "candidate frame exceeds its physical page"
  let digest := checksum payload
  unless digest.size == 32 do throw "invalid candidate checksum size"
  pure (lengthBytes payload.size ++ digest ++ payload)

def decodeFrame (frame : ByteArray) : Except String (List ObjectRef) := do
  unless headerBytes < frame.size && frame.size ≤ 65536 do
    throw "invalid candidate frame size"
  let length ← decodeLength (frame.extract 0 4)
  unless 0 < length && length ≤ maximumPayload && frame.size == headerBytes + length do
    throw "candidate frame length differs"
  let payload := frame.extract headerBytes frame.size
  unless checksum payload == frame.extract 4 headerBytes do
    throw "candidate frame checksum differs"
  let (refs, rest) ← payloadCodec.decode payload.data.toList
  unless rest.isEmpty && !refs.isEmpty && refs.length ≤ pageItems && refs.all ObjectRef.valid do
    throw "invalid candidate frame payload"
  pure refs

theorem length_bytes_size (length : Nat) : (lengthBytes length).size = 4 := rfl

/-- Cursor motion is strictly forward after the final item in a frame. -/
def after (cursor : Cursor) (items frameBytes : Nat) : Cursor :=
  if cursor.index + 1 < items then {cursor with index := cursor.index + 1}
  else {cursor with offset := cursor.offset + frameBytes, index := 0}

theorem after_same_or_advances (cursor : Cursor) (items frameBytes : Nat)
    (positive : 0 < frameBytes) :
    (after cursor items frameBytes).offset = cursor.offset ∨
      cursor.offset < (after cursor items frameBytes).offset := by
  unfold after
  split
  · simp
  · simp; omega

def cursorPath (directory : System.FilePath) (run : String) : System.FilePath :=
  directory / (run ++ ".cursor")

def cursorTag : List UInt8 := [69, 71, 67, 1]

def Cursor.encode (cursor : Cursor) : ByteArray :=
  let payload := (cursorCodec.encode cursor).toByteArray
  (cursorTag.toByteArray ++ checksum payload ++ payload)

def Cursor.decode (bytes : ByteArray) : Except String Cursor := do
  unless bytes.size > cursorTag.length + 32 &&
      bytes.extract 0 cursorTag.length == cursorTag.toByteArray do
    throw "invalid candidate cursor format"
  let digest := bytes.extract cursorTag.length (cursorTag.length + 32)
  let payload := bytes.extract (cursorTag.length + 32) bytes.size
  unless checksum payload == digest do throw "candidate cursor checksum differs"
  let (cursor, rest) ← cursorCodec.decode payload.data.toList
  unless rest.isEmpty && cursor.valid do throw "invalid candidate cursor payload"
  pure cursor

def later (left right : Cursor) : Cursor :=
  if left.run != right.run then right
  else if left.offset < right.offset || (left.offset == right.offset && left.index ≤ right.index) then
    right
  else left

def readCursor? (directory : System.FilePath) (run : String) : IO (Option Cursor) := do
  let path := cursorPath directory run
  if (← FileSystem.regularMetadata? path).isNone then return none
  let cursor ← IO.ofExcept (Cursor.decode (← FileSystem.boundedBytes path 4096))
  unless cursor.run == run do throw (IO.userError "candidate cursor belongs to another log")
  pure (some cursor)

/-- Cursor publication follows the idempotent state change it acknowledges.
Losing this atomic write repeats work; it cannot skip an uncommitted change. -/
def publishCursor (directory : System.FilePath) (expected next : Cursor) : IO Unit := do
  unless expected.run == next.run &&
      (expected.offset < next.offset ||
        (expected.offset == next.offset && expected.index < next.index)) do
    throw (IO.userError "candidate cursor did not move forward")
  let current ← readCursor? directory expected.run
  let current := current.map (later expected) |>.getD expected
  unless current == expected do throw (IO.userError "candidate cursor changed concurrently")
  FileSystem.atomicBytes (cursorPath directory next.run) next.encode

def hydrate (directory : System.FilePath) (catalog : Cursor) : IO Cursor := do
  return (← readCursor? directory catalog.run).map (later catalog) |>.getD catalog

def append (directory : System.FilePath) (run : String) (refs : List ObjectRef) : IO Unit := do
  if refs.isEmpty then return
  let head ← if (← FileSystem.regularMetadata? (RunFile.headPath directory run)).isSome then
      RunFile.readHead directory run
    else RunFile.createPlanned directory run
  RunFile.withWriter directory head.ticket fun writer => do
    let mut remaining := refs
    while !remaining.isEmpty do
      let page := remaining.take pageItems
      let bytes ← IO.ofExcept (encodeFrame page)
      let _ ← writer.append bytes
      remaining := remaining.drop pageItems
    let _ ← writer.publish none
    pure ()

structure Item where
  ref : ObjectRef
  next : Cursor

def readExactly (handle : FileSystem.ReadHandle) (offset size : Nat) : IO ByteArray := do
  let mut bytes := ByteArray.empty
  while bytes.size < size do
    let requested := min 4096 (size - bytes.size)
    let part ← FileSystem.readPage handle (offset + bytes.size).toUInt64 requested.toUSize
    unless part.size == requested do throw (IO.userError "truncated candidate log frame")
    bytes := bytes ++ part
  pure bytes

/-- Read one candidate or the exact acknowledged end.  No directory scan and
no data-proportional resident state is required. -/
def next? (directory : System.FilePath) (cursor : Cursor) : IO (Option Item) := do
  unless cursor.valid do throw (IO.userError "invalid candidate log cursor")
  let head ← RunFile.readHead directory cursor.run
  unless !head.sealed do throw (IO.userError "candidate log was unexpectedly sealed")
  if cursor.offset == head.extent.bytes then
    unless cursor.index == 0 do throw (IO.userError "candidate cursor index exceeds the log")
    return none
  unless cursor.offset < head.extent.bytes do
    throw (IO.userError "candidate cursor exceeds the acknowledged log")
  let reader ← RunFile.Reader.open directory head.extent
  let header ← readExactly reader.handle cursor.offset headerBytes
  let length ← IO.ofExcept (decodeLength (header.extract 0 4))
  unless 0 < length && length ≤ maximumPayload &&
      cursor.offset + headerBytes + length ≤ head.extent.bytes do
    throw (IO.userError "candidate frame exceeds the acknowledged log")
  let payload ← readExactly reader.handle (cursor.offset + headerBytes) length
  let refs ← IO.ofExcept (decodeFrame (header ++ payload))
  let some ref := refs[cursor.index]? |
    throw (IO.userError "candidate cursor index exceeds its frame")
  pure (some ⟨ref, after cursor refs.length (headerBytes + length)⟩)

def emptyAt (directory : System.FilePath) (cursor : Cursor) : IO Bool := do
  let head ← RunFile.readHead directory cursor.run
  pure (cursor.offset == head.extent.bytes && cursor.index == 0)

end Eggshell.DB.CandidateLog
