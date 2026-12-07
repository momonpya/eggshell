import Lean
open Lean

/-!
A renderer for the diagnostic comparison in docs/evaluation.md. A record
specification pins literal output anchors and descriptions derived from the
diagnostic and its schema. The renderer selects a subsequence of rows
from one unambiguous original graph.
-/

namespace DiagnosticEvidenceGrouping

structure EvidenceCut where
  before : List String
  retained : List String
  omitted : List String
  after : List String

def EvidenceCut.source (cut : EvidenceCut) : List String :=
  cut.before ++ cut.retained ++ cut.omitted ++ cut.after

def EvidenceCut.selected (cut : EvidenceCut) : List String :=
  cut.before ++ cut.retained ++ cut.after

theorem EvidenceCut.original_order (cut : EvidenceCut) :
    cut.selected.Sublist cut.source := by
  simp only [selected, source, List.append_assoc]
  simpa only [List.append_assoc] using (List.sublist_append_right cut.omitted cut.after).append_left (cut.before ++ cut.retained)

def EvidenceCut.split (rows : List String) (prefixSize retainedSize omittedSize : Nat) : EvidenceCut :=
  let evidence := rows.drop prefixSize
  let tail := evidence.drop retainedSize
  ⟨rows.take prefixSize, evidence.take retainedSize, tail.take omittedSize, tail.drop omittedSize⟩

theorem EvidenceCut.split_source (rows : List String) (prefixSize retainedSize omittedSize : Nat) :
    (EvidenceCut.split rows prefixSize retainedSize omittedSize).source = rows := by
  simp only [EvidenceCut.split, EvidenceCut.source, List.append_assoc, List.take_append_drop]

theorem EvidenceCut.split_preserves_originals
    (rows : List String) (prefixSize retainedSize omittedSize : Nat) :
    (EvidenceCut.split rows prefixSize retainedSize omittedSize).selected.Sublist rows := by
  have ordered := (EvidenceCut.split rows prefixSize retainedSize omittedSize).original_order
  simpa only [EvidenceCut.split_source] using ordered

structure CrossCheck where
  classification : String
  decoded : String
  deriving FromJson

def CrossCheck.context (check : CrossCheck) : String :=
  "EGGSHELL DIAGNOSTIC EVIDENCE\n" ++ check.classification ++ "\n" ++ check.decoded ++
    "\nEND EGGSHELL DIAGNOSTIC EVIDENCE\n\n"

structure RecordSpec where
  registration : CrossCheck
  anchors : List String
  deriving FromJson

def cutAfterLastAnchor (record : RecordSpec) (graph : String) : Option EvidenceCut := do
  let rows := (graph.splitOn "\n").toArray
  let start ← rows.findIdx? (·.startsWith "  CHARS [")
  let last ← (rows.toList.zipIdx.filterMap fun (row, index) =>
    if row.startsWith "  CHARS [" then some index else none).getLast?
  let anchors ← record.anchors.mapM fun anchor => rows.findIdx? (·.contains anchor)
  guard (!anchors.isEmpty && anchors.all (fun i => start < i && i < last))
  let limit := anchors.foldl max start
  guard ((rows[limit-1]?).any (·.startsWith "  CHARS ["))
  return EvidenceCut.split rows.toList start (limit + 1 - start) (last + 2 - (limit + 1))

def enrich (record : RecordSpec) (body : String) : Option String := do
  let separator := "\nEND WORK GRAPH\n"
  let blocks := body.splitOn separator
  let [graph] := blocks.zipIdx.filter (fun (b,_) =>
      !record.anchors.isEmpty && record.anchors.all (fun anchor => b.contains anchor))
    | none
  let cut ← cutAfterLastAnchor record graph.1
  let updated := separator.intercalate (blocks.set graph.2 ("\n".intercalate cut.selected))
  let marker := "EGGSHELL PRIOR WORK\n"
  let [before, after] := updated.splitOn marker | none
  return before ++ record.registration.context ++ marker ++ after

end DiagnosticEvidenceGrouping

open DiagnosticEvidenceGrouping in
def main (args : List String) : IO Unit := do
  let [spec] := args | throw (IO.userError "expected field evidence specification")
  let config : RecordSpec ← IO.ofExcept (Json.parse (← IO.FS.readFile spec) >>= fromJson?)
  let input ← (← IO.getStdin).readToEnd
  let reply ← IO.ofExcept (Json.parse input)
  let result ← match reply.getObjVal? "hookSpecificOutput" with
    | .ok original =>
      if let some checked := (original.getObjValAs? String "additionalContext").toOption.bind (enrich config) then
        pure (reply.setObjVal! "hookSpecificOutput" (original.setObjVal! "additionalContext" (toJson checked)))
      else pure reply
    | .error _ => pure reply
  IO.println result.compress
