module

import Eggshell.Storage.Objects
import Eggshell.Storage.Reclamation
import Eggshell.Storage.GraphCodec
import Eggshell.Storage.Append
public meta import Lean

open Lean Eggshell.Storage

run_meta do
  for contract in #[``Rope.bytes_size, ``Rope.range_exact, ``Rope.range_size,
      ``Rope.range_budget, ``splitRange_exact, ``appendRange_exact, ``appendRange_bound,
      ``carry_exact, ``appendChunk_exact, ``missing_is_not_verified, ``verified_has_value,
      ``completed_page_has_no_pending, ``appendWhole_exact, ``branch_height_decreases, ``record_height_decreases,
      ``Reclamation.collectible_unreachable, ``Reclamation.collecting_preserves_live_paths,
      ``Reclamation.rank_never_increases, ``Reclamation.decreasing_edges_cannot_cycle,
      ``Reclamation.parent_pin_preserves_descendants,
      ``Sequence.carry_preserves_order, ``Sequence.page_is_bounded,
      ``Sequence.advance_preserves_order, ``Sequence.advance_pending_bound,
      ``Sequence.stored_page_is_bounded,
      ``Sequence.append_preserves_order, ``Sequence.carry_visits_bound,
      ``Sequence.balanced_size, ``Sequence.carry_preserves_balance,
      ``Append.suffix_exact, ``Append.append_preserves_existing, ``Append.append_replay,
      ``Append.checkpoint_composition,
      ``GraphCodec.operator_roundtrip, ``GraphCodec.value_frame_roundtrip,
      ``GraphCodec.reference_frame_preserves_authority_and_order] do
    let axioms ← Lean.collectAxioms contract
    for dependency in axioms do
      unless #[``propext, ``Quot.sound, ``Classical.choice].contains dependency do
        throwError "{contract} depends on unapproved axiom {dependency}"
    logInfo m!"Audited {contract}: {axioms}"
