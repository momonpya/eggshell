module

public import tests.NativeCases

@[expose] public section
def main : IO UInt32 := do
  Eggshell.Tests.NativeCases.run
  pure 0
