module
public import Eggshell.InquiryCallIndex
public import Eggshell.ObservedDefinitions

@[expose] public section
namespace Eggshell.Synapses.ObservedReferences
open Lean DB CanonicalSource Persistence.Store

inductive Name where
  | value (spelling : String)
  | callable (spelling : String)
  | labelledField (path : String)
  deriving BEq, Hashable, ToJson, FromJson

def bucket (name : Name) : String := "observed-reference:" ++ Index.contentKey name

structure Target where
  name : Name
  source : Range
  owner : String
  node : Nat
  deriving BEq, ToJson, FromJson

def identifierStart (c : Char) : Bool := c.isAlpha || c == '_'

def namedValue? (line : String) : Option String := do
  let line := line.trimAscii.toString
  guard (line.length ≤ 2048 && !line.endsWith "\\")
  let (name,replacement,isDirective) ←
    if let some rest := line.dropPrefix? "#define " then
      let words := rest.toString.trimAsciiStart.toString.toList
      pure (String.ofList (words.takeWhile QueryLiterals.nameChar),
        String.ofList (words.dropWhile QueryLiterals.nameChar),true)
    else if let some rest := line.dropPrefix? "const " then
      let words := rest.toString.trimAsciiStart.toString.toList
      pure (String.ofList (words.takeWhile QueryLiterals.nameChar),
        String.ofList (words.dropWhile QueryLiterals.nameChar),false)
    else none
  guard ((name.toList.head?).any identifierStart)
  if isDirective then
    guard (replacement.toList.head?.any Char.isWhitespace &&
      !replacement.trimAscii.isEmpty)
  else
    guard ((replacement.trimAsciiStart.startsWith "=" || replacement.trimAsciiStart.startsWith ":") &&
      replacement.contains '=' && replacement.trimAscii.endsWith ";")
  return name

/-- Some declarations relate a public label to a qualified field in a
single recorded call. Keep the complete field path as the lookup key.
The label and the part after the receiver must agree component by
component. A call with multiple matching arguments has no unique link. -/
def labelledField? (line : String) : Option String := do
  let line := line.trimAscii.toString
  guard (line.length ≤ 2048 && line.contains '"' && line.contains '.')
  let [callee, rest] := line.splitOn "(" | none
  let callee := callee.trimAscii.toString
  guard (callee.toList.head?.any identifierStart && callee.toList.all QueryLiterals.nameChar)
  let [args, tail] := rest.splitOn ")" | none
  guard (["",",",";"].contains tail.trimAscii.toString)
  let first :: rest := (args.splitOn ",").map (·.trimAscii.toString) | none
  let ["",label,""] := first.splitOn "\"" | none
  let components := label.toList
  guard (components.all fun c => QueryLiterals.nameChar c || c == '-' || c == '.')
  let words := fun (text : String) => (text.splitOn ".").flatMap fun part => part.splitOn "_"
  let names := words (String.ofList (components.map fun c => if c == '-' then '_' else c))
  guard (names.length ≥ 2 && names.all (!·.isEmpty))
  let candidates := rest.filter fun arg =>
    let segments := arg.splitOn "."
    segments.length ≥ 2 && segments.all (fun part =>
      part.toList.head?.any identifierStart && part.toList.all QueryLiterals.nameChar) &&
      words (".".intercalate segments.tail) == names
  let [field] := candidates | none
  return field

/-- Identifiers must occur in original source, outside quoted strings and
comments. They are advisory references, independent of equality reasoning. -/
def observedUses (line : String) (includeFields := false) : List Name := Id.run do
  let line := line.trimAscii.toString
  if line.startsWith "#" || line.startsWith "*" || line.startsWith "//" ||
      line.startsWith "/*" || (namedValue? line).isSome then return []
  let chars := line.toList.toArray
  let mut names := []
  let mut quoted : Option Char := none
  let mut pos := 0
  let mut previous : Option (Nat × Nat) := none
  while pos < chars.size do
    let c := chars[pos]!
    if let some quote := quoted then
      if c == '\\' then pos := pos + 2; continue
      if c == quote then quoted := none
    else if c == '"' || c == '\'' then quoted := some c
    else if c == '/' && (chars[pos+1]? == some '/' || chars[pos+1]? == some '*') then break
    else if QueryLiterals.nameChar c then
      let first := pos
      while pos < chars.size && QueryLiterals.nameChar chars[pos]! do pos := pos + 1
      if identifierStart c then
        names := .value (String.ofList (chars.extract first pos).toList) :: names
        if includeFields then
          let head := match previous with
            | some (head, stop) =>
              if first == stop+1 && chars[stop]? == some '.' then head else first
            | none => first
          if head < first then
            names := .labelledField (String.ofList (chars.extract head pos).toList) :: names
          previous := some (head,pos)
      continue
    pos := pos + 1
  return names.reverse.eraseDups

def valueUses (line : String) : List String :=
  (observedUses line).filterMap fun
    | .value spelling => some spelling
    | _ => none

def prepare (node : Nat) (runs : Array (Array ObservedFileRuns.Row))
    (definitions : Array ObservedDefinitions.Definition) : Array Target :=
  (runs.flatten.filterMap fun row =>
    let name := (namedValue? row.code).map Name.value <|>
      (labelledField? row.code).map Name.labelledField
    name.map fun target =>
      ⟨target,⟨.file row.key.file,row.key.line,row.key.line⟩,row.owner,node⟩) ++
  (definitions.filterMap fun definition =>
    if definition.last-definition.first < 32 then
      some ⟨.callable definition.name,⟨.file definition.file,definition.first,definition.last⟩,definition.owner,node⟩
    else none)

def unique (targets : Array Target) :
    Option {selected : Target // targets.all (·.source == selected.source) = true} := do
  let chosen ← (targets.qsort (fun a b => a.node < b.node))[0]?
  if same : targets.all (·.source == chosen.source) = true then
    return ⟨chosen,same⟩
  else none

/-- Read bounded original-owner postings without treating chunk addresses as
owner headers. The count covers every live owner of this term. -/
def postings [FromJson α] (table : PageMap.Snapshot) (term : String) (deadline : Nat)
    (checked : String → α → Bool) : IO (Array α) := do
  let count ← getNat table.get ("has:" ++ term)
  if count == 0 || count > 16 then return #[]
  let lower := term ++ ":"
  let upper := term ++ ";"
  let (seen,targets) ← table.foldRange ⟨lower,upper⟩ (fun (seen,found) row => do
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "source reference lookup deadline")
    let some header := row.2 | return (seen,found)
    if !row.1.endsWith ":0" then return (seen,found)
    let owner := ((row.1.drop lower.length).dropEnd 2).toString
    -- The first payload chunk also ends in :0. Only the header key has
    -- exactly one component between this prefix and the size suffix.
    if owner.isEmpty || owner.contains ':' then return (seen,found)
    let size ← IO.ofExcept (payloadSize (some header))
    if size > 65536 || seen ≥ count then throw (IO.userError "source reference posting bound")
    let entries ← InquiryCallIndex.posting (α := α) table (lower ++ owner)
    unless !entries.isEmpty && entries.all (checked owner) do
      throw (IO.userError "invalid source reference posting")
    return (seen+1,found ++ entries)) (0,#[])
  unless seen == count do throw (IO.userError "incomplete source reference posting")
  return targets

/-- Competing locations or immutable file images make a declaration ambiguous. -/
def lookup (table : PageMap.Snapshot) (name : Name) (deadline : Nat) : IO (Option Target) := do
  let targets ← postings (α := Target) table (bucket name) deadline fun owner item =>
    item.name == name && item.owner == owner && item.source.valid &&
    item.source.file?.isSome && item.source.last-item.source.first < 32
  return (unique targets).map (·.val)

def stillDeclares (name : Name) (code : String) : Bool :=
  match name with
  | .value spelling => namedValue? code == some spelling
  | .callable spelling => ObservedDefinitions.headerName? code == some spelling
  | .labelledField path => labelledField? code == some path

/-- Retrieve only rows that have the original declaration owner as a
witness. The caller checks its liveness and provenance in the pinned DB. -/
def originalExtent (registry : Registry) (database : String) (range : Range) (owner : String) :
    Option (Array StoredRow) := do
  let file ← range.file?
  (Array.range (range.last-range.first+1)).mapM fun offset => do
    let key : Key := ⟨file,range.first+offset⟩
    let atom ← registry.atoms[key]?
    let origin ← atom.origins.toArray.find? (fun origin =>
      origin.binding.database == database && origin.binding.owner == owner)
    return ⟨key,atom.code,#[origin]⟩

end Eggshell.Synapses.ObservedReferences
