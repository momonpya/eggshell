module
public import Eggshell.SynapseTransport
public import Eggshell.SynapseBuild

@[expose] public section
namespace Eggshell.Synapses.ObservedInputContrast
open Lean DB _root_.Eggshell.Synapses.Extraction

/-- The hole identifies one literal argument. All other arguments, the tool
and its entire non-command input (including working directory) stay exact. -/
structure Axis where
  tool : String
  otherFields : String
  before : List String
  after : List String
  deriving BEq, Hashable, Inhabited

def Axis.fill (axis : Axis) (value : String) := axis.before ++ value :: axis.after

theorem different_invocations (axis : Axis) {a b : String} (different : a ≠ b) :
    axis.fill a ≠ axis.fill b := by
  intro same
  have equal := List.append_cancel_left same
  exact different (List.cons.inj equal).1

structure Member where
  variant : String
  owner : String
  result : String

structure Pair where
  left : String
  right : String
  leftOwner : String
  rightOwner : String
  deriving BEq, FromJson, ToJson

def wordChar (c : Char) := c.isAlphanum || c == '-' || c == '_'

def literal (s : String) : Option String := do
  let word := String.ofList (s.toLower.toList.dropWhile (· == '-'))
  guard (!word.isEmpty && word.toList.all wordChar && word.toList.any Char.isAlphanum)
  return word

def questionWords (s : String) : List String :=
  ((s.splitToList (!wordChar ·)).filterMap literal).eraseDups

/-- Direct argv only. A pipeline, expansion, quoted string, or shell escape
cannot witness a single changed literal in this narrow experiment. -/
def axes (doc : Document) : List (Axis × Member) := Id.run do
  unless doc.native && !doc.occurrences.isEmpty do return []
  let some text := doc.workText | return []
  let some tool := (text.splitOn "\n").head? | return []
  let .ok input := workInput text | return []
  let .ok fields := input.getObj? | return []
  let .ok cmd := input.getObjValAs? String "cmd" | return []
  let args := cmd.splitOn " "
  unless args.length ≥ 3 && args.all (fun a => !a.isEmpty && a.toList.all (fun c =>
      wordChar c || c == '/' || c == '.' || c == '+' || c == ':')) do return []
  let other := (Json.obj (fields.erase "cmd")).compress
  let some raw := doc.source | return []
  if raw.isEmpty then return []
  let result := Index.contentKey raw
  let mut rows := []
  for i in [1:args.length] do
    let variant := args[i]!
    let axis : Axis := ⟨tool,other,args.take i,args.drop (i+1)⟩
    rows := (axis,⟨variant,doc.owner,result⟩) :: rows
  return rows

def path (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "observed-input-contrasts" /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "observed-input-contrasts:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) : IO (Option PageMap.Snapshot) := do
  for storage in [Sidecar.Storage.database,.user] do
    let some table ← PageMap.open? (← path source storage) | continue
    if table.head.authority == authority source &&
        (← table.get "source") == some (toJson source.head).compress.toUTF8 then return some table
  return none

/-- Research preparation on one immutable publication. Ambiguous axes never
generate all-pairs combinations. Store only distinct witnessed outcomes. -/
def prepare (source : PageMap.Snapshot) : IO Nat := do
  let dst ← path source .database
  if ← dst.pathExists then throw (IO.userError "contrast preparation already exists")
  let reader ← Persistence.Store.NodeReader.new source
  let mut groups : Std.HashMap Axis (List Member) := {}
  for entry in ← Build.entries source do
    for (axis,member) in axes (← Build.document reader entry.id) do
      groups := groups.insert axis (member :: groups.getD axis [])
  let mut records : Std.HashMap String (List Pair) := {}
  let mut count := 0
  for (axis,members) in groups do
    let [a,b] := members | continue
    if a.variant == b.variant || a.owner == b.owner || a.result == b.result then continue
    let some x := literal a.variant | continue
    let some y := literal b.variant | continue
    if x == y then continue
    let pair : Pair := ⟨x,y,a.owner,b.owner⟩
    for resource in ((axis.before.drop 1 ++ axis.after).filterMap literal).eraseDups do
      if resource == x || resource == y then continue
      records := records.insert resource (pair :: records.getD resource [])
    count := count+1
  let table ← PageMap.create dst (authority source)
  let _ ← PageMap.withWriter table fun w => do
    for (resource,pairs) in records do
      if pairs.length ≤ 64 then w.put ("word:" ++ resource) (some (toJson pairs).compress.toUTF8)
    w.put "source" (some (toJson source.head).compress.toUTF8)
  return count

/-- Only two already-admitted original graph owners from the same checked DB
may be offered. No Work, Union, Match, or synthetic observation is returned. -/
def lookup (sources : Array Recommend.Prepared) (owners : Array Transport.Owner) (excluded : List Value)
    (question : String) : IO (Option (Value × Value)) := do
  let words := questionWords question
  if words.length > 96 then return none
  let mut pairs : List (Value × Value) := []
  for db in sources do
    let permitted := owners.foldl (fun found o =>
      if o.database == db.source.head.identity && !excluded.contains o.original.relation then
        found.insert (Persistence.selectionKey o.original.relation) o.original.relation else found)
      ({} : Std.HashMap String Value)
    if permitted.isEmpty then continue
    let some table ← openAt? db.source | continue
    for word in words do
      let some raw ← table.get ("word:" ++ word) | continue
      for pair in ← Index.decode (α := List Pair) raw do
        if !(words.contains pair.left && words.contains pair.right) then continue
        let some left := permitted[pair.leftOwner]? | continue
        let some right := permitted[pair.rightOwner]? | continue
        if !pairs.contains (left,right) && !pairs.contains (right,left) then pairs := (left,right) :: pairs
        if pairs.length > 1 then return none
  return pairs.head?

end Eggshell.Synapses.ObservedInputContrast
