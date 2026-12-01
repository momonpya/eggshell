import Eggshell.ConsumerAliasRows
import tools.research.ObservedOptionInventory

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.Extraction Eggshell.Synapses.ObservedOptionState

namespace OperationSites

/-- Look only in scalar argument values, independently of the tool name or
schema. A field name cannot supply an observed operation spelling. -/
partial def arguments : Json → List String
  | .str value => [value]
  | .arr xs => xs.toList.flatMap arguments
  | .obj xs => xs.toList.flatMap (fun (_,val) => arguments val)
  | _ => []

def words (s : String) : List String := (s.splitToList (!QueryLiterals.nameChar ·)).filter (!·.isEmpty)

/-- A result use or declaration is a retrieval cue. No spelling match
establishes resolution to a declaration, or equality between operations. -/
def callNames (line : String) : List String := Id.run do
  let line := line.trimAscii.toString
  if line.startsWith "//" || line.startsWith "/*" || line.startsWith "*" || line.startsWith "#" then return []
  let chars := line.toList.toArray
  let mut hits := []
  let mut quoted : Option Char := none
  let mut i := 0
  while i < chars.size do
    let c := chars[i]!
    if let some quote := quoted then
      if c == '\\' then i := i+2; continue
      if c == quote then quoted := none
    else if c == '"' || c == '\'' then quoted := some c
    else if c == '/' && chars[i+1]? == some '/' then break
    else if QueryLiterals.nameChar c then
      let start := i
      while i < chars.size && QueryLiterals.nameChar chars[i]! do i := i+1
      let name := String.ofList (chars.extract start i).toList
      while i < chars.size && chars[i]!.isWhitespace do i := i+1
      if chars[i]? == some '(' && (IdentifierParts.parts (fun _ => false) name).length ≥ 2 then
        hits := name :: hits
      continue
    i := i+1
  return hits.eraseDups

abbrev Sites := Std.HashMap String (Std.HashSet Passage)

def catalogue (registry : Registry) : Sites := Id.run do
  let mut files : Std.HashMap File (Array (Nat × String)) := {}
  for (key,atom) in registry.atoms do
    files := files.insert key.file ((files.getD key.file #[]).push (key.line,atom.code))
  let mut hits := {}
  for (file,rows) in files do
    for g in PrepareObservedOptionState.groups file (rows.qsort fun a b => a.1 < b.1) do
      if !g.text.any (fun s =>
          let code := s.trimAscii.toString
          !code.startsWith "//" && (code.contains '=' || code.contains "<<" ||
            code.startsWith "return " || code.endsWith "{")) then continue
      for name in (g.text.toList.flatMap callNames).eraseDups do
        hits := hits.insert name ((hits.getD name ({} : Std.HashSet Passage)).insert g.span)
  return hits

def observed (asked echoed : Std.HashSet String) (catalogue : Sites) : List String :=
  asked.toList.filter fun name => echoed.contains name && catalogue.contains name

theorem observed_in_request_and_response (asked echoed : Std.HashSet String) (sites : Sites) (name : String)
    (h : name ∈ observed asked echoed sites) :
    name ∈ asked.toList ∧ echoed.contains name = true ∧ sites.contains name = true := by
  simpa [observed] using h

inductive UseKey where
  | flag (spelling : String)
  | chain (first access second : String)
  deriving Hashable, BEq, DecidableEq

def flags (comment : String) : List UseKey := Id.run do
  let tokens := comment.splitToList fun c => !(QueryLiterals.nameChar c || c == '-')
  return tokens.filterMap fun token => do
    guard (token.startsWith "-")
    let head ← (token.toList.dropWhile (· == '-')).head?
    guard (Extraction.nameStart head)
    return .flag token

/-- Preserve token boundaries and skip quoted text. A member access between
two complete empty argument lists witnesses a repeated *spelling* of a
composition. Neither receiver type nor equality of its values is inferred. -/
def sourceTokens (line : String) : Array String := Id.run do
  let chars := line.toList.toArray
  let mut result := #[]
  let mut i := 0
  while i < chars.size do
    let c := chars[i]!
    if c == '/' && chars[i+1]? == some '/' then break
    if c.isWhitespace then i := i+1; continue
    if c == '"' || c == '\'' then
      i := i+1
      while i < chars.size do
        let next := chars[i]!
        i := i+1
        if next == '\\' then i := i+1; continue
        if next == c then break
      result := result.push "#literal"
    else if QueryLiterals.nameChar c then
      let start := i
      while i < chars.size && QueryLiterals.nameChar chars[i]! do i := i+1
      result := result.push (String.ofList (chars.extract start i).toList)
    else if c == '-' && chars[i+1]? == some '>' then
      result := result.push "->"
      i := i+2
    else if c == '<' && chars[i+1]? == some '<' then
      result := result.push "<<"
      i := i+2
    else
      result := result.push (String.singleton c)
      i := i+1
  return result

def chains (tokens : Array String) : List UseKey := Id.run do
  let mut found := []
  for i in [:tokens.size-6] do
    let a := tokens[i]!
    let access := tokens[i+3]!
    let b := tokens[i+4]!
    if (a.toList.head?.any Extraction.nameStart) && (b.toList.head?.any Extraction.nameStart) &&
        tokens[i+1]! == "(" && tokens[i+2]! == ")" && (access == "." || access == "->") &&
        tokens[i+5]! == "(" && tokens[i+6]! == ")" then
      found := .chain a access b :: found
  return found

/-- One hop within a fingerprint. Only a seed site can initiate the hop.
Outputs reached this way never add further keys to the lookup. -/
def resultUses (registry : Registry) (sites : Sites) : Sites := Id.run do
  let mut files : Std.HashMap File (Array (Nat × String)) := {}
  for (key,atom) in registry.atoms do
    files := files.insert key.file ((files.getD key.file #[]).push (key.line,atom.code))
  let mut anchors : Std.HashMap Passage (Std.HashSet UseKey) := {}
  let mut sinks : Std.HashMap (File × UseKey) (Std.HashSet Passage) := {}
  for (file,rows) in files do
    for g in PrepareObservedOptionState.groups file (rows.qsort fun a b => a.1 < b.1) do
      let mut literals : Std.HashSet UseKey := {}
      let mut fromSite : Std.HashSet UseKey := {}
      let mut atResult : Std.HashSet UseKey := {}
      let mut emits := false
      for line in g.text do
        let prose := PrepareObservedOptionState.comment line
        if !prose.isEmpty then
          for key in flags prose do literals := literals.insert key
        else
          let tokens := sourceTokens line
          let boundary := tokens.contains "<<" || tokens.contains "return"
          emits := emits || boundary
          for key in chains tokens do
            fromSite := fromSite.insert key
            if boundary then atResult := atResult.insert key
      anchors := anchors.insert g.span (fromSite.union literals)
      if emits then atResult := atResult.union literals
      for key in atResult do
        let id := (file,key)
        sinks := sinks.insert id ((sinks.getD id {}).insert g.span)
  let mut expanded := sites
  for (name,starts) in sites do
    let mut result := starts
    for p in starts do
      for a in anchors.getD p {} do result := result.union (sinks.getD (p.file,a) {})
    expanded := expanded.insert name result
  return expanded

def prepare (database : FilePath) (follow : Bool) : IO Json := do
  let db ← PageMap.pin database
  let some cache ← Cache.openShared? db | throw (IO.userError "missing original rows")
  let reader ← Persistence.Store.NodeReader.new db
  let sites := catalogue cache.registry
  let sites := if follow then resultUses cache.registry sites else sites
  let channel := if follow then ConsumerAliasRows.Channel.operationUse else .operation
  let mut memberships : Array (Occurrence × Std.HashSet Key) := #[]
  let mut seen : Std.HashSet Occurrence := {}
  let mut names : Std.HashSet String := {}
  let mut nonempty := 0
  let mut all : Std.HashSet Key := {}
  for entry in ← Build.entries db do
    let doc ← Build.document reader entry.id
    if !doc.native then continue
    let some work := doc.workText | continue
    let .ok input := workInput work | continue
    let some original := doc.source | continue
    let .ok output := layout original | continue
    let asked := Std.HashSet.ofList ((arguments input).flatMap words)
    let echoed := Std.HashSet.ofList (words output.text)
    let common := observed asked echoed sites
    let mut keys : Std.HashSet Key := {}
    for name in common do
      names := names.insert name
      for p in sites.getD name {} do
        for n in p.lines do keys := keys.insert ⟨p.file,n⟩
    if !keys.isEmpty then nonempty := nonempty+1
    all := keys.fold (fun ks k => ks.insert k) all
    for occurrence in doc.occurrences do
      if seen.contains occurrence then throw (IO.userError "ambiguous operation occurrence")
      seen := seen.insert occurrence
      if !keys.isEmpty then memberships := memberships.push (occurrence,keys)
  let path ← ConsumerAliasRows.directory db .database channel
  if ← path.pathExists then throw (IO.userError "index already exists")
  let table ← PageMap.create path (ConsumerAliasRows.authority db channel)
  let _ ← PageMap.withWriter table fun w => do
    for (operation,keys) in memberships do
      let stem := Index.contentKey operation ++ ":"
      for page in ConsumerAliasRows.pages keys do
        w.put (stem ++ Index.contentKey page.file ++ ":" ++ toString page.page) (some (toJson page).compress.toUTF8)
    unless (← PageMap.pin database).head == db.head do throw (IO.userError "publication moved")
    w.put "source" (some (toJson db.head).compress.toUTF8)
  return Json.mkObj [("root",toJson (db.head.root.map (·.checksum))),("namedOperations",toJson names.size),
    ("cataloguedNames",toJson sites.size),("observationsWithSites",toJson nonempty),("distinctRows",toJson all.size),
    ("occurrences",toJson seen.size),("postings",toJson memberships.size)]

end OperationSites

def main (args : List String) : IO Unit := do
  let (db,follow) ← match args with
    | [db] => pure (db,false)
    | ["result-uses",db] => pure (db,true)
    | _ => throw (IO.userError "prepare_operation_sites [result-uses] STUDY-DB")
  IO.println (← OperationSites.prepare (.mk db) follow).compress
