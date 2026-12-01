module

public import Eggshell.Storage.Objects
import Eggshell.Storage.Audit

@[expose] public section

open Lean Eggshell.Storage

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let accepted ← try let _ ← action; pure true catch _ => pure false
  check (!accepted) message

def drain (store : Objects) (ref : ObjectRef) (start length pageBytes visits : Nat) : IO ByteArray := do
  let mut cursor := rangeCursor ref start length
  let mut output := ByteArray.empty
  repeat
    let page ← store.readPage cursor pageBytes visits
    check (page.data.size ≤ pageBytes) "page exceeded output budget"
    output := output ++ page.data
    if page.complete then break
    cursor := page.next
  pure output

def main (args : List String) : IO Unit := do
  let root := System.FilePath.mk ((args.head?).getD
    s!"/Users/ovm/Code/eggshell/.private/storage-test-{← IO.monoNanosNow}")
  check (!(← root.pathExists)) "choose a new storage fixture"
  Eggshell.FileSystem.durableDirectory root
  let store : Objects := ⟨root / "store", 17⟩
  let data := ("source αβγ\n".toUTF8 ++ ByteArray.mk #[0, 255, 128, 10]).data.toList
  let data := ByteArray.mk (List.flatten (List.replicate 23 data)).toArray
  let source := root / "input"
  IO.FS.writeBinFile source data
  let mut checkpoints := 0
  let count ← IO.mkRef checkpoints
  let ref ← store.ingest (← IO.FS.Handle.mk source .read) (fun _ _ => count.modify (· + 1))
  checkpoints ← count.get
  check (checkpoints > 1 && ref.bytes == data.size) "streaming capture did not split data"
  for (start, length) in [(0, data.size), (11, 31), (16, 3), (data.size - 1, 20), (data.size + 3, 9), (7, 0)] do
    let bytes ← drain store ref start length 13 1
    check (bytes == data.extract start (start + length)) "resumed range changed exact source bytes"
  let before := (← (store.directory / "objects").walkDir).size
  let same ← store.ingest (← IO.FS.Handle.mk source .read)
  check (same == ref) "unchanged content got a different root"
  let offset ← IO.mkRef 0
  let fragmented ← store.ingestFrom (fun requested => do
    let start ← offset.get
    let stop := min data.size (start + min 3 requested.toNat)
    offset.set stop
    pure (data.extract start stop))
  check (fragmented == ref) "pipe fragmentation changed block identity"
  let planned ← IO.ofExcept (bytesReference store.blockBytes data)
  check (planned == ref && (← store.store.putBytes data) == ref)
    "reference-only lookup or resident-byte writer changed stream identity"
  check ((← (store.directory / "objects").walkDir).size == before) "replay duplicated stored objects"
  for size in [1, 2, 3, 7, 16, 17, 32, 127] do
    let small := {store with blockBytes := size}
    for length in [0, 1, size - 1, size, size + 1, size * 2, size * 3 + 1] do
      let bytes := data.extract 0 (min length data.size)
      let reference ← IO.ofExcept (bytesReference size bytes)
      let written ← small.store.putBytes bytes
      let offset ← IO.mkRef 0
      let streamed ← small.ingestFrom fun requested => do
        let start ← offset.get
        let stop := min bytes.size (start + min 3 requested.toNat)
        offset.set stop
        pure (bytes.extract start stop)
      check (reference == written && written == streamed)
        "reference lookup differs across block boundaries or short pipe reads"
  check (!(bytesReference 0 data).isOk && !(bytesReference 8388609 data).isOk)
    "invalid reference-only block budget accepted"
  let denied : ObjectStore := {store.store with
    put := fun _ => throw (IO.userError "injected block write failure") }
  rejects (denied.putBytes data) "write failure became a completed planned reference"
  let wrong : ObjectStore := {store.store with
    put := fun object => pure {object.reference with bytes := object.reference.bytes + 1} }
  rejects (wrong.putBytes data) "writer changed the planned reference"
  rejects (store.get {ref with bytes := ref.bytes + 1}) "forged reference metadata accepted"
  rejects (store.get {ref with id := "../../outside"}) "path injection accepted"
  let empty ← store.put (.data ByteArray.empty)
  check ((← drain store empty 0 0 13 1).isEmpty) "valid empty evidence failed"
  rejects (drain store {empty with id := String.ofList (List.replicate 64 '0')} 0 0 13 1)
    "missing empty object was promoted to verified evidence"
  let objectPath ← store.path ref
  let original ← IO.FS.readBinFile objectPath
  IO.FS.writeBinFile objectPath "corrupt".toUTF8
  rejects (store.get ref) "corrupt root accepted"
  IO.FS.writeBinFile objectPath original
  let page ← store.readPage (rangeCursor ref 0 30) 11 1
  check (!page.complete) "unvisited evidence was reported complete"
  let restarted : RangeCursor ← IO.ofExcept (fromJson? (← IO.ofExcept (Json.parse (toJson page.next).compress)))
  let resumed ← store.readPage restarted 11 1
  check (resumed.data.size ≤ 11) "restored cursor lost its resource budget"
  if args.contains "large" then
    let largeStore : Objects := ⟨root / "large-store", 1048576⟩
    let largeSource := root / "large-input"
    let output ← IO.FS.Handle.mk largeSource .write
    for n in [0:80] do
      let chunk := ByteArray.mk ((Array.replicate 1048576 n.toUInt8).set! 0 255)
      output.write chunk
    output.flush
    let large ← largeStore.ingest (← IO.FS.Handle.mk largeSource .read)
    check (large.bytes == 80 * 1048576) "old 64 MiB total ceiling remains"
    let cross ← drain largeStore large (63 * 1048576 - 2) 5 3 2
    check (cross == ByteArray.mk #[62, 62, 255, 63, 63]) "large boundary range incorrect"
    IO.println s!"large_bytes={large.bytes} height={large.height}; bounded cross-block read passed"
  IO.println s!"Storage replay, binary/Unicode ranges, tiny-page resume, corruption and bounds passed: {root}"
