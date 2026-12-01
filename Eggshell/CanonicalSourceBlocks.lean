module
public import Eggshell.CanonicalSourceRecords
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Blocks
open Lean DB

/-- The catalogue contains only record geometry. Reading code still requires
the original file fingerprint, line and binding in the pinned registry. -/
structure Root where
  head : PageMap.Head
  space : String
  deriving BEq, ToJson, FromJson

structure Reader where
  snapshot : PageMap.Snapshot
  space : String

def page (line : Nat) := line / 128
def fileKey (space : String) (file : File) := space ++ ":" ++ Index.contentKey file

def intervals (rows : Array StoredRow) : Array (Nat × Nat) := Id.run do
  let mut spans : Std.HashSet (Nat × Nat) := {}
  for record in Records.prepare rows do
    let some first := record.indices.head? | continue
    let some last := record.indices.getLast? | continue
    spans := spans.insert (rows[first].key.line,rows[last].key.line)
  return spans.toArray.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

def writeFile (writer : PageMap.Writer) (space : String) (file : File)
    (rows : Array StoredRow) : IO Unit := do
  let key := fileKey space file
  let spans := intervals rows
  if spans.isEmpty then
    if (← writer.get key).isSome then writer.put key none
    return
  let shape := Index.contentKey spans
  if (← writer.get key) == some shape.toUTF8 then return
  let mut pages : Std.HashMap Nat (Array (Nat × Nat)) := {}
  for span in spans do
    for bucket in [page span.1 : page span.2+1] do
      pages := pages.insert bucket ((pages[bucket]?.getD #[]).push span)
  for (bucket,entries) in pages.toArray do
    Persistence.Store.putChunks writer shape bucket (toJson entries).compress.toUTF8
  writer.put key (some shape.toUTF8)

/-- An interrupted publication may leave the sidecar ahead of the manifest.
In that case rebuild in a fresh key space. Old readers retain their roots. -/
def publish (directory : System.FilePath) (identity : String) (rows : Array StoredRow)
    (delta : Option (Root × Std.HashSet File))
    (stage : PageMap.Writer → String → Bool → IO Unit := fun _ _ _ => pure ()) : IO Root := do
  let authority := "source-blocks:" ++ identity
  let index ← match ← PageMap.open? directory with
    | some index => pure index
    | none => PageMap.create directory authority
  unless index.head.authority == authority do throw (IO.userError "foreign source block store")
  let base := delta.filter fun (root, _) => root.head == index.head
  let space := (base.map fun (root, _) => root.space).getD ("base:" ++ toString (index.head.revision+1))
  let mut files : Std.HashMap File (Array StoredRow) := {}
  if let some (_,changed) := base then
    for file in changed.toList do files := files.insert file #[]
  for row in rows do
    if base.any (fun (_,changed) => !changed.contains row.key.file) then continue
    files := files.insert row.key.file ((files[row.key.file]?.getD #[]).push row)
  let (_,head,_) ← PageMap.withWriter index fun writer => do
    for (file,entries) in files.toArray do writeFile writer space file entries
    stage writer space base.isSome
  return ⟨head,space⟩

def open? (directory : System.FilePath) (identity : String) (root : Root) : IO (Option Reader) := do
  unless root.head.authority == "source-blocks:" ++ identity do return none
  let some latest ← PageMap.open? directory | return none
  let some pinned ← PageMap.HistoryReader.make? latest root.head | return none
  return some ⟨pinned.snapshot,root.space⟩

/-- A containing interval must intersect the bucket of the first line. One
directory lookup and one bucket therefore suffice even for a long citation. -/
def Reader.enclosing (reader : Reader) (file : File) (first last : Nat) : IO (Array (Nat × Nat)) := do
  unless file.valid && 0 < first && first ≤ last do return #[]
  let some raw ← reader.snapshot.get (fileKey reader.space file) | return #[]
  let some shape := String.fromUTF8? raw | throw (IO.userError "invalid source block directory")
  unless digest shape do throw (IO.userError "invalid source block fingerprint")
  let bucket := page first
  if (← reader.snapshot.get (Persistence.Store.key shape bucket)).isNone then return #[]
  let bytes ← Persistence.Store.readChunks reader.snapshot reader.snapshot.get shape bucket
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid source block page")
  let spans ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array (Nat × Nat)))
  return spans.filter fun (lo,hi) => lo ≤ first && last ≤ hi

end Eggshell.Synapses.CanonicalSource.Blocks
