module
public import Eggshell.Retrieval.Synapses.SynapseSource
@[expose] public section
namespace Eggshell.Synapses.Extraction.ContinuedRows

def marker := "CODE (a leading tab continues at the next line)"

def label (previous : Option Nat) (line : Nat) : Option Nat :=
  if previous.map (·+1) == some line then none else some line

def resolve (previous explicit : Option Nat) := explicit <|> previous.map (·+1)

theorem resolves_original (previous : Option Nat) (line : Nat) :
    resolve previous (label previous line) = some line := by
  unfold label
  split <;> simp_all [resolve]

def encode (text : String) : String := Id.run do
  let mut previous := none
  let mut output := #[]
  for line in text.splitOn "\n" do
    let some (n,code) := numbered line | previous := none; output := output.push line; continue
    let implied := (label previous n).isNone && line == toString n ++ "\t" ++ code
    output := output.push (if implied then "\t" ++ code else line)
    previous := some n
  return String.intercalate "\n" output.toList

def decode (previous : Option Nat) (line : String) : Option (Nat × String) :=
  if line.startsWith "\t" then do
    let n ← resolve previous none
    numbered (toString n ++ line)
  else numbered line

end Eggshell.Synapses.Extraction.ContinuedRows
