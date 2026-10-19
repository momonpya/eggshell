module

public import Eggshell.Blake3

@[expose] public section
namespace Eggshell.Tests.Blake3Cases
open Eggshell.Blake3

def empty_vector : IO _root_.Unit := do
  unless decide (
    hex (hash {}) =
      "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
  ) do throw (IO.userError "BLAKE3 vector failed: empty_vector")

def abc_vector : IO _root_.Unit := do
  unless decide (
    hex (hash "abc".toUTF8) =
      "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85"
  ) do throw (IO.userError "BLAKE3 vector failed: abc_vector")

def run : IO Unit := do
  empty_vector
  abc_vector
  IO.println "PASS 2 executable BLAKE3 known-answer vectors"

end Eggshell.Tests.Blake3Cases
