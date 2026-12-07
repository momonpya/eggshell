module

import tests.proofs.KernelFixtures
import tests.proofs.MatcherFixtures
public import tests.proofs.Blake3Fixtures

@[expose] public section

def main : IO UInt32 := do
  Eggshell.Blake3Fixtures.run
  IO.println "PASS kernel and matcher computational fixtures compiled in test modules"
  pure 0
