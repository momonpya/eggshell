module
public import Eggshell.Retrieval.Source.CanonicalSourceRecords
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.AlternativeEntries
open Lean

structure Group where
  first : Nat
  lastLabel : Nat
  last : Nat
  deriving BEq, Hashable, ToJson, FromJson

def label (code : String) := code.trimAscii.endsWith ":"

/-- Consecutive, equally indented labels share the immediately following
indented body. Both external boundaries must be observed. -/
def groups (rows : Array StoredRow) : Array Group := Id.run do
  let ordered := orderFileRows rows
  let mut result := #[]
  for i in [:ordered.size] do
    let some start := ordered[i]? | continue
    if !label start.code then continue
    let level := Records.indentation start.code
    if start.key.line != 1 then
      if i == 0 then continue
      let some prev := ordered[i-1]? | continue
      unless prev.key.file == start.key.file && prev.key.line+1 == start.key.line do continue
      if label prev.code && Records.indentation prev.code == level then continue
    let mut next := i+1
    let mut lastLabel := start.key.line
    let mut cost := start.code.length+1
    let mut inBody := false
    while next < ordered.size && cost ≤ 2048 do
      let some row := ordered[next]? | break
      unless row.key.file == start.key.file && row.key.line == start.key.line+(next-i) do break
      let depth := Records.indentation row.code
      if !inBody && depth == level && label row.code then
        lastLabel := row.key.line
      else if !row.code.trimAscii.isEmpty && level < depth then
        inBody := true
      else
        if inBody && start.key.line < lastLabel then
          result := result.push ⟨start.key.line,lastLabel,row.key.line-1⟩
        break
      cost := cost + row.code.length+1
      next := next+1
  return result

def touches (group : Group) (line : Nat) := group.first ≤ line && line ≤ group.lastLabel

theorem touched_label_within_group (g : Group) (line : Nat) (hit : touches g line = true)
    (valid : g.lastLabel ≤ g.last) : g.first ≤ line ∧ line ≤ g.last := by
  simp [touches] at hit
  exact ⟨hit.1,Nat.le_trans hit.2 valid⟩

abbrev Witness := String × String × String × Occurrence

def witness (o : Origin) : Witness := (o.binding.database,o.binding.owner,o.binding.work,o.occurrence)

abbrev Visible := Std.HashMap Key (Std.HashSet Witness)

def shown (rows : Array StoredRow) : Visible :=
  rows.foldl (fun m r => m.insert r.key (r.origins.foldl
    (fun found o => found.insert (witness o)) (m.getD r.key {}))) {}

structure Offer where
  file : File
  group : Group
  additions : Array StoredRow
  chars : Nat

def before (a b : Offer) : Bool :=
  if a.chars != b.chars then a.chars < b.chars else
  if a.file != b.file then fileSpelling a.file < fileSpelling b.file else a.group.first < b.group.first

/-- The same original tool occurrence must contain all labels and their body
in order. Every extra row retains that occurrence's exact byte binding. -/
def offer? (registry : Registry) (seen : Visible) (file : File) (group : Group) : Option Offer := do
  guard (group.first < group.lastLabel && group.lastLabel < group.last)
  let block ← registry.resolve? ⟨.file file,group.first,group.last⟩
  let first ← block.rows[0]?
  let mut best := none
  for origin in first.origins do
    let id := witness origin
    if !block.rows.any (fun r => touches group r.key.line && (seen.getD r.key {}).contains id) then continue
    let mut extra := #[]
    let mut cost := 0
    let mut previous := 0
    let mut complete := true
    for row in block.rows do
      let #[o] := row.origins.filter (fun o => witness o == id) | complete := false; break
      if o.binding.first < previous then
        complete := false
        break
      previous := o.binding.limit
      unless (seen.getD row.key {}).contains id do
        extra := extra.push {row with origins := #[o]}
        cost := cost + row.code.length+1
    if complete && !extra.isEmpty && best.all (fun (b : Offer) => cost < b.chars) then
      best := some ⟨file,group,extra,cost⟩
  best

end Eggshell.Synapses.CanonicalSource.AlternativeEntries
