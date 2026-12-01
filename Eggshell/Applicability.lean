module

public import Std

@[expose] public section
namespace Eggshell

/-- Runtime delivery judgment; it is never persisted as graph authority. -/
inductive Applicability where
  | completed
  | advisory
  | irrelevant
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

end Eggshell
