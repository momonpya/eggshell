module
public import Eggshell.Retrieval.ObservedDefinitions

@[expose] public section

namespace Eggshell.Synapses.ObservedSiblingEffects
open Eggshell.Synapses CanonicalSource ObservedFileRuns

structure Branch where
  file : File
  first : Nat
  last : Nat
  owner : String
  extent : Range
  guardText : String
  guardOperator : String
  destination : String
  exitText : String
  valueCalls : List String
  deriving BEq, Hashable, Lean.ToJson, Lean.FromJson

def guardOperator? (text : String) : Option String := do
  guard (text.startsWith "if" && text.endsWith "{")
  let condition := ((text.drop 2).dropEnd 1).toString.trimAscii.toString
  guard (condition.startsWith "(" && condition.endsWith ")")
  let body := ((condition.drop 1).dropEnd 1).toString
  let calls := body.splitOn "("
  guard (calls.length > 1 && body.endsWith ")")
  return "(".intercalate calls.dropLast

def branch? (run : Array Row) (i : Nat) : Option Branch := do
  let start ← run[i]?
  let #[a] := start.sources | none
  let head := start.code.trimAscii.toString
  let op ← guardOperator? head
  let indentation := (start.code.takeWhile Char.isWhitespace).toString
  let mut sink := ""
  let mut exitText := ""
  let mut values := []
  for j in [i+1:run.size] do
    let row ← run[j]?
    let line := row.code.trimAscii.toString
    if row.code.trimAsciiEnd.toString == indentation ++ "}" then
      guard (!sink.isEmpty && !exitText.isEmpty)
      let #[b] := row.sources | none
      guard (a.subject == b.subject && a.first ≤ b.last)
      return ⟨start.key.file,start.key.line,row.key.line,start.owner,{a with last := b.last},
        head,op,sink,exitText,values⟩
    if line.isEmpty || line.startsWith "//" then continue
    guard (row.code.startsWith indentation && row.code.length-indentation.length > line.length)
    if sink.isEmpty then
      let parts := line.splitOn "<<"
      guard (parts.length ≥ 2 && line.endsWith ";")
      sink := parts.head!.trimAscii.toString
      guard (!sink.isEmpty)
      values := ObservedCalls.callNames ("<<".intercalate parts.tail)
    else if exitText.isEmpty && (line.startsWith "return " || line == "return;") && line.endsWith ";" then
      exitText := line
    else return ← none
  none

def branches (runs : Array (Array Row)) : Array Branch := Id.run do
  let mut found : Std.HashSet Branch := {}
  for run in runs do
    for i in [:run.size] do
      if let some b := branch? run i then found := found.insert b
  return found.toArray

def propose (all : Array Branch) (seen : Std.HashSet Key)
    (calls : Std.HashMap (File × String) (Std.HashSet Nat)) (owners : Std.HashSet String) : Array Branch := Id.run do
  let full := fun (b : Branch) => (Array.range (b.last-b.first+1)).all (fun d => seen.contains ⟨b.file,b.first+d⟩)
  let printed := all.filter full
  let hits := all.filter fun b => owners.contains b.owner && !full b && printed.any fun other =>
    other.file == b.file && other.guardOperator == b.guardOperator && other.guardText != b.guardText &&
    other.destination == b.destination && other.exitText == b.exitText &&
    b.valueCalls.any fun name => (calls.getD (b.file,name) {}).toArray.any fun n =>
      (n < b.first || b.last < n) && (n < other.first || other.last < n)
  return hits.qsort fun a b => if a.file.relative != b.file.relative then a.file.relative < b.file.relative
    else if a.first != b.first then a.first < b.first else if a.owner != b.owner then a.owner < b.owner
    else a.extent.first < b.extent.first

end Eggshell.Synapses.ObservedSiblingEffects
