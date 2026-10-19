module

public import tests.MatcherCases
public import tests.KernelCases
public import tests.Blake3Cases

@[expose] public section
namespace Eggshell.Tests.NativeCases

/-- Finite computations formerly presented as native_decide theorems.
These run as ordinary regression assertions, outside the proof basis. -/
def run : IO Unit := do
  MatcherCases.run
  KernelCases.run
  Blake3Cases.run

end Eggshell.Tests.NativeCases
