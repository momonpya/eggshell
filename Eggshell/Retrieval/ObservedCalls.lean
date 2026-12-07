module
public import Eggshell.Retrieval.QueryLiterals
public import Eggshell.Retrieval.IdentifierParts
@[expose] public section

namespace Eggshell.ObservedCalls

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

end Eggshell.ObservedCalls
