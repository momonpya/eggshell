module

import Eggshell.Hosts.Protocol
public meta import Lean

open Lean

run_meta do
  let contracts := #[
    ``Eggshell.Hosts.stop_is_quiet,
    ``Eggshell.Hosts.interrupt_is_quiet,
    ``Eggshell.Hosts.finish_is_quiet,
    ``Eggshell.Hosts.unsupported_cursor_prompt_is_quiet,
    ``Eggshell.Hosts.unsupported_agy_after_is_quiet,
    ``Eggshell.Hosts.quiet_never_acknowledged,
    ``Eggshell.Hosts.accepted_owner_is_exact,
    ``Eggshell.Hosts.different_host_rejected,
    ``Eggshell.Hosts.different_chat_rejected,
    ``Eggshell.Hosts.terminal_is_journaled_first,
    ``Eggshell.Hosts.no_consumption_without_journal_prefix,
    ``Eggshell.Hosts.chosen_call_is_original,
    ``Eggshell.Hosts.ambiguous_calls_rejected,
    ``Eggshell.Hosts.saved_answer_is_authorized,
    ``Eggshell.Hosts.aborted_answer_not_saved,
    ``Eggshell.Hosts.unrelated_entry_preserved,
    ``Eggshell.Hosts.removed_entry_was_owned,
    ``Eggshell.Hosts.stop_wire_is_empty]
  for contract in contracts do
    let axioms ← Lean.collectAxioms contract
    for dependency in axioms do
      unless #[``propext, ``Quot.sound, ``Classical.choice].contains dependency do
        throwError "{contract} depends on unapproved axiom {dependency}"
    logInfo m!"Audited {contract}: {axioms}"
