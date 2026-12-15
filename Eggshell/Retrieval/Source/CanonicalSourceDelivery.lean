module
public import Eggshell.Retrieval.Source.CanonicalSourcePacket
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Delivery
open Lean

def implementation : String := Blake3.hex (Blake3.digest "eggshell.shared-source-delivery".toUTF8 [
  (include_str "CanonicalSourceDelivery.lean").toUTF8,(include_str "CanonicalSourcePacket.lean").toUTF8,
  (include_str "../Handoff/Selection.lean").toUTF8,(include_str "../Handoff/Context.lean").toUTF8,
  (include_str "../Handoff/Rendering.lean").toUTF8,(include_str "../Handoff/Discovery.lean").toUTF8,
  (include_str "../Handoff/EvidenceGaps.lean").toUTF8,
  (include_str "../Handoff.lean").toUTF8,(include_str "../DeliveryPacket.lean").toUTF8,(include_str "../DeferredCoverage.lean").toUTF8,
  (include_str "CanonicalSourceRecords.lean").toUTF8,(include_str "../ObservedBlockOffers.lean").toUTF8])

def rowKey (key : Key) : String := "c:" ++ Index.contentKey key.file ++ ":" ++ toString key.line

def merge (parts : Array StoredRow) : Except String (Array StoredRow) := do
  let mut atoms : Std.HashMap Key Atom := {}
  for row in parts do
    unless row.key.file.valid && 0 < row.key.line && !row.code.contains '\n' && !row.origins.isEmpty &&
        row.origins.all (fun origin => origin.occurrence.valid && origin.binding.valid) do
      throw "invalid shared original row"
    if let some previous := atoms[row.key]? then
      unless previous.code == row.code do throw "conflicting shared original code"
      let origins := row.origins.foldl (fun origins origin => origins.insert origin) previous.origins
      atoms := atoms.insert row.key {previous with origins}
    else
      let origins := row.origins.foldl (fun origins origin => origins.insert origin) ({} : Std.HashSet Origin)
      atoms := atoms.insert row.key ⟨row.code,origins⟩
  return orderFileRows (Registry.mk atoms).store

structure Part where
  rows : Array StoredRow
  plan : String := ""
  deriving BEq, ToJson, FromJson

def Part.owners (part : Part) : List String :=
  hashDistinct (part.rows.toList.flatMap fun row => row.origins.toList.map (·.binding.owner))

def Part.keys (part : Part) : List String :=
  (if part.plan.isEmpty then [] else [part.plan]) ++ part.rows.toList.map (fun row => rowKey row.key)

def Part.fileDigests (part : Part) : PreparedIdentity.Index (Index.contentKey (α := File)) :=
  PreparedIdentity.prepare Index.contentKey (part.rows.map (·.key.file))

def knownRowKey (files : PreparedIdentity.Index (Index.contentKey (α := File))) (key : Key) : String :=
  "c:" ++ PreparedIdentity.get files key.file ++ ":" ++ toString key.line

def Part.keysPrepared (part : Part) : List String :=
  let files := part.fileDigests
  (if part.plan.isEmpty then [] else [part.plan]) ++ part.rows.toList.map (fun row => knownRowKey files row.key)

@[csimp] theorem Part.keys_prepared_exact : @Part.keys = @Part.keysPrepared := by
  funext part
  simp only [Part.keys, Part.keysPrepared, rowKey, knownRowKey, PreparedIdentity.get_exact]

def Part.render (part : Part) : String :=
  let files := part.rows.foldl (fun files row => files.insert row.key.file) ({} : Std.HashSet File)
  let files := files.toArray.qsort fun a b => (toJson a).compress < (toJson b).compress
  Packet.wrapper ++ "".intercalate (files.toList.map fun file =>
    let rows := part.rows.filter (·.key.file == file)
    let frame := Packet.fileFrame file rows
    frame.leading ++ "".intercalate (rows.toList.map Packet.rowText) ++ frame.trailing) ++ Packet.footer

def Part.remaining (part : Part) (acknowledged : List String) : Option Part :=
  if !part.plan.isEmpty && acknowledged.contains part.plan then none else
  let rows := part.rows.filter fun row => !acknowledged.contains (rowKey row.key)
  if rows.isEmpty then none else some {part with rows}

def Part.remainingPrepared (part : Part) (acknowledged : List String) : Option Part :=
  if !part.plan.isEmpty && acknowledged.contains part.plan then none else
  match acknowledged with
  | [] => if part.rows.isEmpty then none else some part
  | _ :: _ =>
    let files := part.fileDigests
    let rows := part.rows.filter fun row => !acknowledged.contains (knownRowKey files row.key)
    if rows.isEmpty then none else some {part with rows}

@[csimp] theorem Part.remaining_prepared_exact : @Part.remaining = @Part.remainingPrepared := by
  funext part acknowledged
  have same : part.rows.filter (fun _ => true) = part.rows := Array.filter_eq_self.mpr (by simp)
  cases acknowledged with
  | nil =>
    simp only [Part.remaining, Part.remainingPrepared, List.contains_nil, Bool.and_false,
      Bool.false_eq_true, if_false, Bool.not_false, same]
  | cons => simp [Part.remaining, Part.remainingPrepared, knownRowKey, rowKey, PreparedIdentity.get_exact]

theorem acknowledged_plan_cannot_refill (part : Part) (acknowledged : List String)
    (named : part.plan.isEmpty = false) (accepted : acknowledged.contains part.plan = true) :
    part.remaining acknowledged = none := by
  unfold Part.remaining
  rw [named,accepted]
  rfl

theorem remaining_row_was_planned (part next : Part) (acknowledged : List String)
    (remaining : part.remaining acknowledged = some next) (row : StoredRow) (member : row ∈ next.rows) :
    row ∈ part.rows ∧ acknowledged.contains (rowKey row.key) = false := by
  unfold Part.remaining at remaining
  split at remaining
  · contradiction
  · dsimp only at remaining
    split at remaining
    · contradiction
    · cases remaining
      simpa [Bool.not_eq_true] using Array.mem_filter.mp member

/-- Origin lookup is built once from ready DB payloads, restricted to actual
already-admitted owners. A producer cannot admit another owner by this map. -/
def byOwner (registry : Registry) (allowed : Std.HashSet (String × String)) : Std.HashMap String (Array StoredRow) :=
  registry.atoms.fold (fun found key atom => Id.run do
    let mut origins : Std.HashMap String (Array Origin) := {}
    for origin in atom.origins do
      if allowed.contains (origin.binding.database,origin.binding.owner) then
        origins := origins.insert origin.binding.owner ((origins[origin.binding.owner]?).getD #[] |>.push origin)
    return origins.fold (fun found owner references => found.insert owner
      ((found[owner]?).getD #[] |>.push ⟨key,atom.code,references⟩)) found) {}

namespace Locations

structure Group where
  subject : Subject
  ranges : List (Nat × Nat)
  deriving ToJson, FromJson

def expand (groups : List Group) : List Range :=
  groups.flatMap fun group => group.ranges.map fun (first,last) => ⟨group.subject,first,last⟩

def prepend (range : Range) : List Group → List Group
  | [] => [⟨range.subject,[(range.first,range.last)]⟩]
  | group::rest =>
    if range.subject = group.subject then {group with ranges := (range.first,range.last)::group.ranges}::rest
    else ⟨range.subject,[(range.first,range.last)]⟩::group::rest

theorem prepend_exact (range : Range) (groups : List Group) :
    expand (prepend range groups) = range::expand groups := by
  cases groups with
  | nil => cases range; rfl
  | cons group rest =>
    simp only [prepend]
    split
    · cases range; cases group; simp_all [expand]
    · cases range; rfl

def pack (ranges : List Range) : List Group := ranges.foldr prepend []

/-- File metadata is shared without omitting, widening, reordering or
inventing a single locator interval. This is unrelated to evidence credit. -/
theorem expand_pack (ranges : List Range) : expand (pack ranges) = ranges := by
  induction ranges with
  | nil => rfl
  | cons first rest ih =>
    change expand (prepend first (pack rest)) = first::rest
    rw [prepend_exact,ih]

end Locations

/-- Positions are explicitly labelled metadata and never counted as code
delivery. Keep the original available domain fixed while receipts subtract. -/
def locatorRanges (rows : Array StoredRow) : Array Range := Id.run do
  let ordered := orderFileRows rows
  let mut ranges : Array Range := #[]
  for row in ordered do
    if let some previous := ranges.back? then
      if previous.subject == .file row.key.file && row.key.line ≤ previous.last+1 then
        ranges := ranges.pop.push {previous with last := max previous.last row.key.line}
        continue
    ranges := ranges.push ⟨row.key.file,row.key.line,row.key.line⟩
  return ranges

def renderLocators (ranges : Array Range) (grouped : Bool) : String := Id.run do
  if ranges.isEmpty then return ""
  let records := if grouped then (Locations.pack ranges.toList).map fun group => (toJson group).compress
    else ranges.toList.map fun range => (toJson range).compress
  return "\nSAVED SOURCE POSITIONS\nPositions alone are not delivered code; CODE blocks contain the delivered rows.\n" ++
    "\n".intercalate records ++ "\nEND SAVED SOURCE POSITIONS\n"

def locators (rows : Array StoredRow) : String := renderLocators (locatorRanges rows) false

end Eggshell.Synapses.CanonicalSource.Delivery
