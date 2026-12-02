import tools.research.RegionSimilarity

open Lean System Eggshell Eggshell.Research.RegionSimilarity

/-- The diagnostic sees historical inquiries and incoming questions only.
    Labels, command outputs and delivery receipts stay with the evaluator. -/
private structure Inputs where
  examples : Array String
  questions : Array String
  deriving FromJson

def main (args : List String) : IO Unit := do
  let [installation, lease, input] := args |
    throw (IO.userError "CompareStoredInquiries PREFIX LEASE INPUT")
  let dataset ← IO.ofExcept (Json.parse (← IO.FS.readFile input) >>= fromJson? (α := Inputs))
  unless dataset.examples.size ≥ 2 && !dataset.questions.isEmpty &&
      (dataset.examples ++ dataset.questions).all (fun s => !s.trimAscii.isEmpty) do
    throw (IO.userError "expected competing cases and nonempty inquiries")
  let rows := dataset.examples.mapIdx fun i text => Passage.mk i i text
  let measured ← score (.mk installation) (.mk lease) rows dataset.questions
  let keys := rows.map fun row => Json.mkObj [
    ("key",toJson row.key),("inquiry",toJson (Sha256.hex row.text.toUTF8))]
  IO.println ((measured.setObjVal! "examples" (toJson keys)).compress)
