import Eggshell.Retrieval.Synapses.SynapseUsage
import Eggshell.Retrieval.Source.CanonicalSourceCache
import Eggshell.Retrieval.Source.CanonicalSourceDelivery

open Lean Eggshell Eggshell.Synapses

namespace Eggshell.Research.EvidenceGaps
open CanonicalSource Extraction

structure Gap where
  file : File
  origin : Packet.ReadOrigin
  before : Nat
  after : Nat
  deriving BEq, Hashable, ToJson

def Gap.range (gap : Gap) : Range := ⟨.file gap.file, gap.before+1, gap.after-1⟩

def original (gap : Gap) (row : StoredRow) : Bool :=
  row.key.file == gap.file && gap.before < row.key.line && row.key.line < gap.after &&
    row.origins.any (fun origin => Packet.readOrigin origin == gap.origin)

structure Checked (gap : Gap) where
  rows : Array StoredRow
  valid : rows.all (original gap) = true
  complete : rows.map (·.key.line) == (Array.range (gap.after-gap.before-1)).map (gap.before+1+·)

theorem Checked.original_row {gap : Gap} (complete : Checked gap) {row : StoredRow}
    (member : row ∈ complete.rows) : original gap row = true :=
  Array.all_eq_true'.mp complete.valid row member

/-- Adjacent displayed observations of the same read define a candidate hole.
The two anchors are retained separately from the proposed extra original. -/
def locateWithin (displayed : Array StoredRow) (allow : Nat → Nat → Bool) : Array Gap := Id.run do
  let mut byRead : Std.HashMap (File × Packet.ReadOrigin) (Std.HashSet Nat) := {}
  for row in displayed do
    for origin in row.origins do
      let key := (row.key.file, Packet.readOrigin origin)
      byRead := byRead.insert key ((byRead.getD key {}).insert row.key.line)
  let mut result : Array Gap := #[]
  for ((file,origin),lines) in byRead do
    let ordered := lines.toArray.qsort (· < ·)
    for index in [:ordered.size-1] do
      let before := ordered[index]!
      let after := ordered[index+1]!
      if before+1 < after && allow before after then
        result := result.push ⟨file,origin,before,after⟩
  let named := result.map fun gap => (gap, (toJson (gap.file,gap.before,gap.origin)).compress)
  return (named.qsort fun (a,first) (b,second) =>
    a.after-a.before < b.after-b.before || (a.after-a.before == b.after-b.before && first < second)).map Prod.fst

def locate (displayed : Array StoredRow) : Array Gap :=
  locateWithin displayed (fun before after => Blocks.page after ≤ Blocks.page before+1)

def check (gap : Gap) (registry : Registry) : Option (Checked gap) := do
  let found ← registry.resolve? gap.range
  let rows := found.rows.map fun row =>
    {row with origins := row.origins.filter (fun origin => Packet.readOrigin origin == gap.origin)}
  if valid : rows.all (original gap) = true then
    if complete : rows.map (·.key.line) == (Array.range (gap.after-gap.before-1)).map (gap.before+1+·)
    then some ⟨rows,valid,complete⟩ else none
  else none

/-- Retrace rendered source bytes to the pinned registry before using any
printed row as an anchor. A header's list of reads alone grants no authority. -/
def checkedSpellings (registry : Registry) (body : String) : Array StoredRow :=
  (sharedSpellings body).filterMap fun spelling => do
    let key : Key := ⟨spelling.file,spelling.number⟩
    let atom ← registry.atoms[key]?
    guard (atom.code == spelling.code)
    let origins := atom.origins.toArray.filter (fun origin => spelling.origins.contains (Packet.readOrigin origin))
    guard (!origins.isEmpty)
    return ⟨key,atom.code,origins⟩

structure Repair where
  considered : Nat
  checked : Nat
  chosen : Nat
  packet : Delivery.Part
  gaps : Array Gap

structure Offer where
  gap : Gap
  originalRows : Checked gap

def offers (gaps : Array Gap) (registry : Registry) : Array Offer :=
  gaps.filterMap (fun gap => (check gap registry).map (fun rows => ⟨gap,rows⟩))

/-- Charge one complete additional shared-source frame, including its origin
headers. Accept whole gaps and retain the original part order. -/
def fit (displayed : Array StoredRow) (considered : Nat) (offers : Array Offer)
    (chars bytes : Nat) : Except String Repair := do
  let shown := Std.HashSet.ofArray (displayed.map (·.key))
  let mut repair : Repair := ⟨considered,offers.size,0,⟨#[],""⟩,#[]⟩
  let mut included : Std.HashSet Key := shown
  for offer in offers do
    let fresh := offer.originalRows.rows.filter (!included.contains ·.key)
    if fresh.isEmpty then continue
    let rows ← Delivery.merge (repair.packet.rows ++ fresh)
    let candidate : Delivery.Part := ⟨rows,""⟩
    let text := candidate.render
    if text.length ≤ chars && text.utf8ByteSize ≤ bytes then
      repair := {repair with chosen := repair.chosen+1,packet := candidate,gaps := repair.gaps.push offer.gap}
      for row in fresh do included := included.insert row.key
  return repair

def expand (displayed : Array StoredRow) (registry : Registry) (chars bytes : Nat) : Except String Repair :=
  let gaps := locate displayed
  fit displayed gaps.size (offers gaps registry) chars bytes

def renderRows (rows : Array StoredRow) : String :=
  String.join (rows.toList.map fun row => row.code ++ "\n")

def readingContext (displayed : Array StoredRow) (gap : Gap) : String × String := Id.run do
  let nearby := fun first last => orderFileRows <| displayed.filter (fun row => row.key.file == gap.file &&
    first ≤ row.key.line && row.key.line ≤ last && row.origins.any (fun origin => Packet.readOrigin origin == gap.origin))
  return (gap.file.relative ++ "\n" ++ renderRows (nearby (gap.before-3) gap.before),
    renderRows (nearby gap.after (gap.after+3)))

def readingPair (displayed : Array StoredRow) (offer : Offer) : String × String :=
  let (leading,trailing) := readingContext displayed offer.gap
  (leading ++ renderRows offer.originalRows.rows ++ trailing, leading ++ "…\n" ++ trailing)

/-- Break an oversized input into judge documents, keeping its full verified
interval as the single delivery offer. Each document has both original anchors. -/
def judgmentPieces (displayed : Array StoredRow) (offer : Offer) (byteLimit : Nat) :
    Option (Array String) := do
  let (leading,trailing) := readingContext displayed offer.gap
  let original := renderRows offer.originalRows.rows
  let whole := leading ++ original ++ trailing
  if whole.utf8ByteSize ≤ byteLimit then return #[whole]
  let room := byteLimit-leading.utf8ByteSize-trailing.utf8ByteSize
  let mut pieces := #[]
  let mut current := ""
  let mut used := 0
  for row in offer.originalRows.rows do
    let line := row.code ++ "\n"
    let bytes := line.utf8ByteSize
    guard (bytes ≤ room)
    if used+bytes > room then
      pieces := pieces.push current
      current := line
      used := bytes
    else
      current := current ++ line
      used := used+bytes
  if used > 0 then pieces := pieces.push current
  guard (!pieces.isEmpty && String.join pieces.toList == original)
  return pieces.map fun piece => leading ++ piece ++ trailing

def spellingValues (body : String) : Array (File × Nat × String × Array Packet.ReadOrigin) :=
  (sharedSpellings body).map fun row => (row.file,row.number,row.code,row.origins)

def compactFrames (body : String) : String := Id.run do
  let compactFile := fun file => Id.run do
    let [header,code] := file.splitOn "\nCODE\n" | return file
    let [subject,origins] := header.splitOn "\n" | return file
    unless subject.startsWith "SOURCE " && (ReadOrigins.parse? origins).isSome do return file
    let .ok (decoded : File) := Json.parse (subject.drop 7).toString >>= fromJson? | return file
    unless decoded.valid do return file
    return header ++ "\n" ++ ContinuedRows.marker ++ "\n" ++ ContinuedRows.encode code
  let compactPacket := fun part => match part.splitOn Packet.footer with
    | lines :: rest@(_ :: _) =>
      String.intercalate "END SOURCE\n" ((lines.splitOn "END SOURCE\n").map compactFile) ++
        Packet.footer ++ String.intercalate Packet.footer rest
    | _ => part
  let first :: tail := body.splitOn Packet.wrapper | return body
  return first ++ String.join (tail.map fun part => Packet.wrapper ++ compactPacket part)

/-- Only the shared source frames are rewritten. Reject any rewrite that
loses a line number, original spelling or originating read. -/
def compact (body : String) : String :=
  let next := compactFrames body
  if spellingValues next == spellingValues body && next.utf8ByteSize < body.utf8ByteSize then next else body

theorem compact_keeps_original_spellings (body : String) :
    spellingValues (compact body) = spellingValues body := by
  dsimp only [compact]
  split
  · rename_i accepted
    exact eq_of_beq ((Bool.and_eq_true_iff.mp accepted).1)
  · rfl

end Eggshell.Research.EvidenceGaps
