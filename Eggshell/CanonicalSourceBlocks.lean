module
public import Eggshell.AlternativeEntries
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
theorem touched_entry_page (g : AlternativeEntries.Group) (line : Nat)
    (hit : AlternativeEntries.touches g line = true) :
    page g.first ≤ page line ∧ page line ≤ page g.lastLabel := by
  simp [AlternativeEntries.touches] at hit
  exact ⟨Nat.div_le_div_right hit.1,Nat.div_le_div_right hit.2⟩
def fileKey (space : String) (file : File) := space ++ ":" ++ Index.contentKey file

def intervals (rows : Array StoredRow) : Array (Nat × Nat) := Id.run do
  let mut spans : Std.HashSet (Nat × Nat) := {}
  for record in Records.prepare rows do
    let some first := record.indices.head? | continue
    let some last := record.payload.getLast? | continue
    spans := spans.insert (rows[first].key.line,rows[last].key.line)
  return spans.toArray.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

def writeAlternativeEntries (writer : PageMap.Writer) (key : String)
    (rows : Array StoredRow) : IO Unit := do
  let groups := AlternativeEntries.groups rows
  if groups.isEmpty then
    if (← writer.get key).isSome then writer.put key none
    return
  let shape := Index.contentKey groups
  if (← writer.get key) == some shape.toUTF8 then return
  let mut buckets : Std.HashMap Nat (Array AlternativeEntries.Group) := {}
  for g in groups do
    for p in [page g.first:page g.lastLabel+1] do
      buckets := buckets.insert p ((buckets.getD p #[]).push g)
  for (p,entries) in buckets do
    Persistence.Store.putChunks writer ("entries:" ++ shape) p (toJson entries).compress.toUTF8
  writer.put key (some shape.toUTF8)

def writeFile (writer : PageMap.Writer) (space : String) (file : File)
    (rows : Array StoredRow) : IO Unit := do
  let key := fileKey space file
  writeAlternativeEntries writer (key ++ ":entries") rows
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

def write (index : PageMap.Snapshot) (space : String) (rows : Array StoredRow)
    (changed : Option (Std.HashSet File)) (stage : PageMap.Writer → IO Unit) : IO Root := do
  let mut files : Std.HashMap File (Array StoredRow) := {}
  if let some changed := changed then
    for file in changed.toList do files := files.insert file #[]
  for row in rows do
    if changed.any (fun changed => !changed.contains row.key.file) then continue
    files := files.insert row.key.file ((files[row.key.file]?.getD #[]).push row)
  let (_,head,_) ← PageMap.withWriter index fun writer => do
    for (file,entries) in files.toArray do writeFile writer space file entries
    stage writer
  return ⟨head,space⟩

/-- An interrupted publication may leave the sidecar ahead of the manifest.
A complete registry can rebuild in a fresh key space. Old readers keep their roots. -/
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
  write index space rows (base.map Prod.snd) (fun writer => stage writer space base.isSome)

/-- A file-scoped replacement is admissible only on its exact prior block
root. In particular it must never fall back to publishing a partial rebuild. -/
def publishDelta? (directory : System.FilePath) (prior : Root) (rows : Array StoredRow)
    (changed : Std.HashSet File) (stage : PageMap.Writer → IO Unit) : IO (Option Root) := do
  let some index ← PageMap.open? directory | return none
  unless index.head == prior.head do return none
  return some (← write index prior.space rows (some changed) stage)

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

/-- Only original labels visible in this packet can activate a group. Read
each of their publication buckets once even if several labels were shown. -/
def Reader.alternatives (reader : Reader) (file : File) (lines : Array Nat) :
    IO (Array AlternativeEntries.Group) := do
  let some raw ← reader.snapshot.get ((fileKey reader.space file) ++ ":entries") | return #[]
  let some shape := String.fromUTF8? raw | throw (IO.userError "invalid alternative entries directory")
  unless digest shape do throw (IO.userError "invalid alternative entries digest")
  let store := "entries:" ++ shape
  let mut buckets : Std.HashMap Nat (Array Nat) := {}
  for line in lines do buckets := buckets.insert (page line) ((buckets.getD (page line) #[]).push line)
  let mut found : Std.HashSet AlternativeEntries.Group := {}
  for (bucket,anchors) in buckets do
    if (← reader.snapshot.get (Persistence.Store.key store bucket)).isNone then continue
    let bytes ← Persistence.Store.readChunks reader.snapshot reader.snapshot.get store bucket
    let some text := String.fromUTF8? bytes | throw (IO.userError "invalid alternative entries page")
    let groups ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array AlternativeEntries.Group))
    for g in groups do
      if anchors.any (AlternativeEntries.touches g) then found := found.insert g
  return found.toArray

def Reader.visibleAlternativeGroups (reader : Reader) (shown : Array StoredRow) :
    IO (Array (File × AlternativeEntries.Group)) := do
  let mut anchors : Std.HashMap File (Array Nat) := {}
  for row in shown do
    if AlternativeEntries.label row.code then
      anchors := anchors.insert row.key.file ((anchors.getD row.key.file #[]).push row.key.line)
  let mut groups := #[]
  for (file,lines) in anchors do
    for group in ← reader.alternatives file lines do
      groups := groups.push (file,group)
  return groups

def Reader.alternativeOffers (reader : Reader) (registry : Registry) (shown : Array StoredRow) :
    IO (Array AlternativeEntries.Offer) := do
  let visible := AlternativeEntries.shown shown
  return (← reader.visibleAlternativeGroups shown).filterMap fun (file,group) =>
    AlternativeEntries.offer? registry visible file group

end Eggshell.Synapses.CanonicalSource.Blocks
