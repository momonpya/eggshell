module
public import Eggshell.ObservedInputContrast

@[expose] public section
namespace Eggshell.Synapses.CrossCaseContrast
open Lean DB _root_.Eggshell.Synapses.Extraction
open ObservedInputContrast (Axis Member Pair)

structure Past where
  owner : String
  resource : String
  cues : List String
  deriving FromJson, ToJson, BEq, Inhabited

structure Episode where
  owner : String
  prompt : String
  work : Nat

structure Operation where
  nativeWork : Nat
  member : Member
  occurrences : Array Occurrence

structure Target where
  family : String
  resource : String
  pair : Pair
  deriving BEq, ToJson, FromJson

/-- Adjacent words from one original prompt. Do not first remove words and
then infer adjacency. Preserve repeated words until after pair extraction. -/
def cues (text : String) : List String := Id.run do
  let tokens := (text.splitToList (!ObservedInputContrast.wordChar ·)).filterMap ObservedInputContrast.literal
  return ((tokens.zip tokens.tail).filterMap fun (a,b) =>
    if a.length ≥ 3 && b.length ≥ 3 then some (a ++ " " ++ b) else none).eraseDups

/-- Replace one stored resource spelling at the same argument position in a
method. A changed option or another fixed argument changes its fingerprint. -/
def family (axis : Axis) (resource : String) (a b : Member) : String :=
  let mask := fun (args : List String) => args.map fun v => if v == resource then none else some v
  Index.contentKey (axis.tool,axis.otherFields,mask axis.before,mask axis.after,
    [a.variant,b.variant].mergeSort)

def originalEpisode (edge : OutcomeEdge) (work : Nat) : Array ((String × String) × Episode) := Id.run do
  let some prompt := Persistence.Store.text? edge.work | return #[]
  let owner := Persistence.selectionKey edge.relation
  let mut result := #[]
  for observation in edge.observations do
    let .apply .occurrence refs := observation | continue
    let [(.semantic,t),(.semantic,r),(.exact,s),(.exact,n),(.exact,_)] := refs.toList | continue
    if t != edge.work || r != edge.outcome then continue
    let some session := Persistence.Store.text? s | continue
    let some turn := Persistence.Store.text? n | continue
    result := result.push ((session,turn),⟨owner,prompt,work⟩)
  return result

def path (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "cross-case-input-contrasts" /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "cross-case-input-contrasts:" ++ source.head.identity

structure Inventory where
  targets : Std.HashMap String (List Target) := {}
  examples : Std.HashMap String (List Past) := {}
  episodes : Nat := 0

/-- Join real source All children and exact same-turn tool occurrences.
The candidate uses a previous turn as an example only when the turn had a
single observed comparison concerning a resource named in its own prompt. -/
def inventory (source : PageMap.Snapshot) : IO Inventory := do
  let reader ← Persistence.Store.NodeReader.new source
  let topology ← Build.topology source
  let mut episodes : Std.HashMap (String × String) (List Episode) := {}
  let mut axes : Std.HashMap Axis (List Operation) := {}
  for entry in ← Build.entries source do
    let doc ← Build.document reader entry.id
    if !doc.occurrences.isEmpty then
      for (axis,m) in ObservedInputContrast.axes doc do
        axes := axes.insert axis (⟨entry.work,m,doc.occurrences⟩ :: axes.getD axis [])
    else
      let edge ← reader.outcome (← reader.locateOutcome entry.id)
      for (key,historical) in originalEpisode edge entry.work do
        episodes := episodes.insert key (historical :: episodes.getD key [])
  let mut targets : Std.HashMap String (List Target) := {}
  let mut works : Std.HashMap String (List (Target × Past)) := {}
  for (axis,members) in axes do
    let [a,b] := members | continue
    if a.member.variant == b.member.variant || a.member.result == b.member.result || a.member.owner == b.member.owner then continue
    let some x := ObservedInputContrast.literal a.member.variant | continue
    let some y := ObservedInputContrast.literal b.member.variant | continue
    if x == y then continue
    let sameTurn := a.occurrences.map (fun o => (o.session,o.turn)) |>.filter fun (session,turn) =>
      b.occurrences.any (fun o => o.session == session && o.turn == turn)
    for token in (axis.before.drop 1 ++ axis.after).eraseDups do
      let some resource := ObservedInputContrast.literal token | continue
      if resource == x || resource == y then continue
      let t : Target := ⟨family axis token a.member b.member,resource,⟨x,y,a.member.owner,b.member.owner⟩⟩
      targets := targets.insert resource (t :: targets.getD resource [])
      for scope in sameTurn.toList.eraseDups do
        for episode in episodes.getD scope [] do
          let children := topology.getD episode.work #[]
          if !(children.contains a.nativeWork && children.contains b.nativeWork) then continue
          -- Keep every eligible family in this turn for the ambiguity check,
          -- including families whose resource was not named in the prompt.
          let names := ObservedInputContrast.questionWords episode.prompt
          let past : Past := ⟨episode.owner,if names.contains resource then resource else "",cues episode.prompt⟩
          works := works.insert episode.owner ((t,past) :: works.getD episode.owner [])
  let mut examples : Std.HashMap String (List Past) := {}
  for (_,cases) in works do
    let comparisons := (cases.map fun (t,_) => (t.pair.leftOwner,t.pair.rightOwner)).eraseDups
    if comparisons.length != 1 then continue
    for (t,past) in cases do
      unless past.resource.isEmpty do examples := examples.insert t.family (past :: examples.getD t.family [])
  return {targets,examples,episodes := episodes.size}

def prepare (source : PageMap.Snapshot) : IO Json := do
  let rows ← inventory source
  let dst ← path source .database
  let table ← PageMap.create dst (authority source)
  let _ ← PageMap.withWriter table fun writer => do
    for (resource,targets) in rows.targets do
      if targets.length ≤ 64 then writer.put ("word:" ++ resource) (some (toJson targets).compress.toUTF8)
    for (id,examples) in rows.examples do
      if examples.length ≤ 64 then writer.put ("case:" ++ id) (some (toJson examples).compress.toUTF8)
    writer.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("turns",toJson rows.episodes),("resources",toJson rows.targets.size),
    ("exampleFamilies",toJson rows.examples.size),("examples",toJson (rows.examples.values.map List.length).sum)]

def openAt? (source : PageMap.Snapshot) : IO (Option PageMap.Snapshot) := do
  for storage in [Sidecar.Storage.database,.user] do
    let some table ← PageMap.open? (← path source storage) | continue
    if table.head.authority == authority source &&
        (← table.get "source") == some (toJson source.head).compress.toUTF8 then return some table
  return none

structure Proposal where
  first : Value
  second : Value
  family : String
  past : Past
  rank : Option Nat

structure Decision where
  pair : Option (Value × Value) := none
  plausible : Nat := 0
  nominated : Nat := 0
  distinctive : Nat := 0
  historyOwner : Option String := none
  reason : String := "no corresponding case"

def decide (proposals : List Proposal) (question : String) : Decision := Id.run do
  let hits := proposals.filter (·.rank.isSome)
  let words := cues question
  let distinctive := proposals.filter fun p => words.any fun cue =>
    p.past.cues.contains cue && !(proposals.any fun other => other.family != p.family && other.past.cues.contains cue)
  let report : Decision := {plausible := proposals.length,nominated := hits.length,distinctive := distinctive.length}
  let some best := (hits.mergeSort (fun a b => a.rank.get! ≤ b.rank.get!)).head? | return report
  let chosen := distinctive.filter fun p => p.past.owner == best.past.owner && p.family == best.family
  let byPair := (chosen.map fun p => (p.first,p.second)).eraseDups
  let [pair] := byPair | return {report with reason := "rank and distinctive symptom did not agree"}
  if distinctive.any (fun p => (p.first,p.second) != pair) then return {report with reason := "competing comparisons"}
  return {report with pair := some pair,historyOwner := some best.past.owner,reason := "rank and distinctive symptom agree"}

def lookup (sources : Array Recommend.Prepared) (owners : Array Transport.Owner) (excluded : List Value)
    (ranked : List Value) (question : String) : IO Decision := do
  let words := ObservedInputContrast.questionWords question
  if words.length > 96 then return {}
  let ranks := Std.HashMap.ofList ((ranked.map Persistence.selectionKey).zipIdx)
  let mut proposals := []
  for db in sources do
    let some table ← openAt? db.source | continue
    let present := owners.foldl (fun found o =>
      if o.database == db.source.head.identity && !excluded.contains o.original.relation then
        found.insert (Persistence.selectionKey o.original.relation) o.original.relation else found)
      ({} : Std.HashMap String Value)
    let mut seen : Std.HashMap String (List Past) := {}
    for word in words do
      let some bytes ← table.get ("word:" ++ word) | continue
      for target in ← Index.decode (α := List Target) bytes do
        if target.resource != word then continue
        let some a := present[target.pair.leftOwner]? | continue
        let some b := present[target.pair.rightOwner]? | continue
        if !seen.contains target.family then
          let examples ← match ← table.get ("case:" ++ target.family) with
            | none => pure []
            | some raw => Index.decode (α := List Past) raw
          seen := seen.insert target.family examples
        for past in seen.getD target.family [] do
          if past.resource == word || !present.contains past.owner then continue
          proposals := ⟨a,b,target.family,past,ranks[past.owner]?⟩ :: proposals
  return decide proposals question

end Eggshell.Synapses.CrossCaseContrast
