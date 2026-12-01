module

import Sharing.Native
public meta import Lean

open Lean

/- Sharing-specific execution bounds and exactness results are audited apart
   from the product binary.  Only Lean's standard logical axioms are allowed. -/
run_meta do
  let contracts := #[
    ``Eggshell.Sharing.Native.change_page_positive,
    ``Eggshell.Sharing.Native.change_page_bounded,
    ``Eggshell.Sharing.Native.page_width_bounded,
    ``Eggshell.Sharing.Native.current_change_exact,
    ``Eggshell.Sharing.Native.superseded_not_current]
  for contract in contracts do
    let axioms ← Lean.collectAxioms contract
    for dependency in axioms do
      unless #[``propext, ``Quot.sound, ``Classical.choice].contains dependency do
        throwError "{contract} depends on unapproved axiom {dependency}"
    logInfo m!"Audited {contract}: {axioms}"
