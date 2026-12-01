import Eggshell.ObservedOptionState

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.ObservedOptionState

namespace PrepareObservedOptionState

structure Group where
  span : Passage
  text : Array String

/-- Original adjacent nonblank lines. Do not connect across a missing file
row or import a line from the checkout. Long paragraphs supply no offer. -/
def groups (file : File) (rows : Array (Nat × String)) : Array Group := Id.run do
  let mut out := #[]
  let mut current : Array String := #[]
  let mut last := 0
  for (n,code) in rows.push (0,"") do
    let empty := code.trimAscii.isEmpty
    if n != last+1 || empty then
      if !current.isEmpty && current.size ≤ 32 then
        out := out.push ⟨⟨file,last+1-current.size,last⟩,current⟩
      current := #[]
    if !empty then current := current.push code
    last := n
  return out

def comment (line : String) : String :=
  (line.trimAscii.toString.dropPrefix? "//").map (·.toString) |>.getD ""

/-- Restrict source suffix matches to a complete qualified identifier. -/
def qualifiedNames (text : String) : List (List String) :=
  (text.splitOn "::").tail.filterMap fun tail => do
    let name := String.ofList (tail.toList.takeWhile QueryLiterals.nameChar)
    let parts := IdentifierParts.parts (fun _ => false) name
    guard (parts.length > 1)
    return parts

structure IndexData where
  cues : Std.HashMap String (Std.HashSet Spelling) := {}
  hits : Std.HashMap Spelling (Std.HashSet Passage) := {}

/-- Advisory spelling of a simple local initializer. Skip member writes,
comparisons, multiple declarators and function headers. -/
def initialized? (line : String) : Option String := do
  let lhs :: rhs :: _ := line.splitOn "=" | none
  guard (!rhs.startsWith "=" && !lhs.contains '(' && !lhs.contains '.' && !lhs.contains '>' &&
    !lhs.contains ',' && !lhs.contains '[' && !lhs.contains '!' && !lhs.contains '<' &&
    !(lhs.trimAscii.toString.startsWith "//"))
  let identifiers := (lhs.splitToList (!QueryLiterals.nameChar ·)).filter (!·.isEmpty)
  guard (identifiers.length ≥ 2)
  let name ← identifiers.getLast?
  guard (lhs.trimAscii.toString.endsWith name)
  return name

def indent (line : String) := (line.toList.takeWhile Char.isWhitespace).length

def guardNames (line : String) : List String := Id.run do
  let code := ((line.splitOn "//").head!).trimAscii.toString
  if !(["if (","while (","switch ("].any fun (prefixText : String) => code.startsWith prefixText) then return []
  return (code.splitToList (!QueryLiterals.nameChar ·)).filter (!·.isEmpty)

def guardUses (rows : Std.HashMap Nat String) (starting : Nat) (name : String)
    (level : Nat) (guards : Array (Nat × Passage)) : List Passage := Id.run do
  let later := guards.filter (·.1 > starting)
  let some last := (later.map Prod.fst).toList.max? | return []
  let mut stop := starting+1
  for i in [starting+1:last+1] do
    let some code := rows[i]? | break
    if (!code.trimAscii.isEmpty && indent code < level) || initialized? code == some name then break
    stop := i+1
  return (later.filter (·.1 < stop)).toList.map Prod.snd

def inventory (r : Registry) : IndexData := Id.run do
  let mut files : Std.HashMap File (Array (Nat × String)) := {}
  for (key,atom) in r.atoms do
    files := files.insert key.file ((files.getD key.file #[]).push (key.line,atom.code))
  let mut index : IndexData := {}
  for (file,raw) in files do
    let passages := groups file (raw.qsort fun a b => a.1 < b.1)
    let rows := Std.HashMap.ofArray raw
    let mut guards : Std.HashMap String (Array (Nat × Passage)) := {}
    for g in passages do
      for (line,i) in g.text.toList.zipIdx do
        for id in (guardNames line).eraseDups do
          guards := guards.insert id ((guards.getD id #[]).push (g.span.first+i,g.span))
    let mut vocabulary : Std.HashSet Spelling := {}
    for g in passages do
      let description := String.intercalate " " (g.text.toList.map comment)
      let terms := QueryLiterals.query description
      for t in terms do
        vocabulary := vocabulary.insert t
        for cue in CrossCaseContrast.cues description do
          index := {index with cues := index.cues.insert cue ((index.cues.getD cue {}).insert t)}
    for g in passages do
      let description := String.intercalate " " (g.text.toList.map comment)
      let declared := QueryLiterals.query description
      let names := g.text.toList.flatMap fun l => if (comment l).isEmpty then qualifiedNames l else []
      let suffixes := names.flatMap fun parts =>
        (List.range' 1 (parts.length-1)).map (fun n => parts.drop n)
      for term in (declared ++ suffixes.filter vocabulary.contains).eraseDups do
        let mut hits := (index.hits.getD term {}).insert g.span
        for (line,i) in g.text.toList.zipIdx do
          let some name := initialized? line | continue
          if !declared.contains term && !(qualifiedNames line).any (QueryLiterals.suffix term) then continue
          for use in guardUses rows (g.span.first+i) name (indent line) (guards.getD name #[]) do
            hits := hits.insert use
        index := {index with hits := index.hits.insert term hits}
  return index

def prepare (db : FilePath) : IO Json := do
  let source ← PageMap.pin db
  let some cache ← Cache.openShared? source | throw (IO.userError "missing source rows")
  let path ← directory source .database
  if ← path.pathExists then throw (IO.userError "published index already exists")
  let inventory := inventory cache.registry
  let table ← PageMap.create path (authority source)
  let writerResult ← PageMap.withWriter table fun w => do
    let mut unique := 0
    for (cue,terms) in inventory.cues do
      if let [term] := terms.toList then
        w.put ("cue:" ++ Index.contentKey cue) (some (toJson term).compress.toUTF8)
        unique := unique+1
    for (term,spans) in inventory.hits do
      let ordered := spans.toArray.qsort fun a b =>
        if a.file.relative != b.file.relative then a.file.relative < b.file.relative
        else if a.file.fingerprint != b.file.fingerprint then a.file.fingerprint < b.file.fingerprint
        else if a.first != b.first then a.first < b.first else a.last < b.last
      w.put ("option:" ++ Index.contentKey term) (some (toJson ordered).compress.toUTF8)
    unless (← PageMap.pin db).head == source.head do throw (IO.userError "source moved")
    w.put "source" (some (toJson source.head).compress.toUTF8)
    pure unique
  return Json.mkObj [("root",toJson (source.head.root.map (·.checksum))),("uniqueCues",toJson writerResult.1),
    ("options",toJson inventory.hits.size),("memberships",toJson (inventory.hits.values.map (·.size)).sum)]

end PrepareObservedOptionState

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "prepare_observed_option_state STUDY-DB")
  IO.println (← PrepareObservedOptionState.prepare (.mk path)).compress
