module

public import Eggshell.ReferenceHandoff
public import Eggshell.DB.NativeDisplay

@[expose] public section
namespace Eggshell.Plugin.ReferencePresentation
open Matcher

def hashKey (hash : UInt64) : String := "v" ++ toString hash

/-- A projected display scalar is computed from the saved original/Outcome
scalars and bounded Work/fragment Values. It is never an equality witness. -/
def projectedHash (owner outcome : UInt64) : Match.ProjectedOwner α → UInt64
  | .original _ => owner
  | .derived work projection _ =>
      DB.NativeDisplay.argumentsEnd .outcome
        (DB.NativeDisplay.argumentStep
          (DB.NativeDisplay.argumentStep
            (DB.NativeDisplay.argumentStep 7 .semantic (ValueHash.value work))
            .semantic (projection.resolve outcome ValueHash.value)) .exact owner)

theorem projectedHash_reference (interpret : α → OutcomeEdge) (source : α)
    (projection : Match.ProjectedOwner α)
    (bound : match projection with | .original owner | .derived _ _ owner => owner = source) :
    projectedHash (ValueHash.value (interpret source).relation)
      (ValueHash.value (interpret source).outcome) projection =
      ValueHash.value (projection.resolve interpret).relation := by
  cases projection with
  | original owner => subst owner; rfl
  | derived work outcome owner =>
      subst owner
      cases outcome <;> rfl

/-- Only small presentation facts survive semantic selection. The original
Outcome can remain stored while validity/control and transport are planned. -/
structure Facts (owner : Type) where
  chosen : ReferenceHandoff.Chosen owner
  ownerDisplay : String
  outcomeDisplay : String
  projection : Match.ProjectedOwner owner
  slot : Nat

def Facts.graphKey (facts : Facts α) : String :=
  "g:" ++ facts.ownerDisplay ++ ":" ++ facts.outcomeDisplay

def Facts.deliveryKey (facts : Facts α) : String :=
  "d:" ++ facts.ownerDisplay ++ ":" ++ facts.outcomeDisplay

def Facts.visible (delivered : List String) (facts : Facts α) : Bool :=
  delivered.contains ("h:" ++ facts.ownerDisplay) || delivered.contains facts.graphKey

def Facts.checkpoints (delivered : List String) (facts : Facts α) : Bool :=
  (decide (facts.chosen.applicability = .completed) &&
    (!facts.chosen.matched.retrieved && facts.chosen.matched.work.subwork &&
      facts.chosen.matched.work.fragmentIdentity)) && !delivered.contains facts.deliveryKey

def Facts.notice (facts : Facts α) : DeliveryValidity.Notice :=
  ⟨facts.graphKey, facts.chosen.applicability == .completed⟩

def Facts.validityText (facts : Facts α) : String :=
  renderValidityFor facts.ownerDisplay facts.chosen.applicability

def Facts.connection (facts : Facts α) : String :=
  renderConnectionFor facts.chosen.applicability facts.chosen.matched.projectionWork
    facts.chosen.matched.work.pastFragment

def Facts.presentation : HandoffPresentation (Facts α) := {
  graphKey := Facts.graphKey
  deliveryKey := Facts.deliveryKey
  visibleInHistory := Facts.visible
  needsTransport := fun _ => true
  checkpoints := Facts.checkpoints
  applicability := (·.chosen.applicability)
  currentFragment := (·.chosen.matched.work.currentFragment)
  validityNotice := Facts.notice
  renderValidityNotice := Facts.validityText
  renderConnectionDelta := renderConnectionDeltaWith (·.ownerDisplay) Facts.connection
  groupOwners := groupOwnersWith (·.ownerDisplay) }

def Facts.Valid (interpret : α → OutcomeEdge) (facts : Facts α) : Prop :=
  facts.ownerDisplay = relationKey (interpret facts.chosen.matched.edge).relation ∧
  facts.outcomeDisplay = relationKey (facts.chosen.matched.mapOwner interpret).projectionOutcome ∧
  facts.projection.resolve interpret = (facts.chosen.matched.mapOwner interpret).projectedEdge

/-- All control and delivery facts match the resident presentation, while
the opaque stored owner never appears in any executed field computation. -/
theorem facts_reference (interpret : α → OutcomeEdge) (facts : Facts α)
    (valid : facts.Valid interpret) :
    let selected := facts.chosen.resident interpret
    facts.graphKey = graphKey selected ∧ facts.deliveryKey = deliveryKey selected ∧
    (∀ delivered, facts.visible delivered = graphVisibleInHistory delivered selected) ∧
    (∀ delivered, facts.checkpoints delivered = selected.checkpoints delivered) ∧
    facts.notice = selected.validityNotice ∧ facts.validityText = renderValidityNotice selected ∧
    facts.connection = renderConnection selected := by
  let selected := facts.chosen.resident interpret
  have owner : selected.ownerDisplay.get.val = facts.ownerDisplay :=
    selected.ownerDisplay_exact.trans valid.1.symm
  have outcome : selected.outcomeDisplay.get.val = facts.outcomeDisplay :=
    selected.outcomeDisplay_exact.trans valid.2.1.symm
  have applicability : selected.applicability = facts.chosen.applicability := rfl
  change facts.graphKey = graphKey selected ∧ facts.deliveryKey = deliveryKey selected ∧
    (∀ delivered, facts.visible delivered = graphVisibleInHistory delivered selected) ∧
    (∀ delivered, facts.checkpoints delivered = selected.checkpoints delivered) ∧
    facts.notice = selected.validityNotice ∧ facts.validityText = renderValidityNotice selected ∧
    facts.connection = renderConnection selected
  refine ⟨by simp only [Facts.graphKey, graphKey, owner, outcome],
    by simp only [Facts.deliveryKey, deliveryKey, owner, outcome],
    fun delivered => by simp only [Facts.visible, graphVisibleInHistory, graphKey,
      Facts.graphKey, owner, outcome], ?_, ?_, ?_, ?_⟩
  · intro delivered
    simp only [Facts.checkpoints, Selected.checkpoints, Selected.blocks, Selected.localConnection,
      novelConnection, deliveryKey, Facts.deliveryKey, owner, outcome]
    rfl
  · simp only [Facts.notice, Selected.validityNotice, graphKey, Facts.graphKey, owner, outcome]
    rfl
  · simp only [Facts.validityText, renderValidityNotice, owner, applicability]
  · simp only [Facts.connection, renderConnection, applicability]
    congr 2 <;> rfl

def supportFirst (items : List (Facts α)) : List (Facts α) :=
  items.filter (fun item => item.chosen.applicability == .completed) ++
    items.filter (fun item => item.chosen.applicability != .completed && item.chosen.matched.work.subwork) ++
    items.filter (fun item => item.chosen.applicability != .completed && !item.chosen.matched.work.subwork)

structure TreeOwner where
  display : String
  slots : List Nat

/-- Labels identify chosen occurrences, not stored meanings or hash values. -/
def numberFacts (items : List (Facts α)) : List (Facts α) :=
  items.zipIdx.map fun (item, slot) => {item with slot}

theorem numbered_slots_unique (items : List (Facts α)) (a b : Facts α)
    (ha : a ∈ numberFacts items) (hb : b ∈ numberFacts items)
    (same : a.slot = b.slot) : a = b := by
  obtain ⟨⟨left, i⟩, hl, rfl⟩ := List.mem_map.mp ha
  obtain ⟨⟨right, j⟩, hr, rfl⟩ := List.mem_map.mp hb
  change i = j at same
  subst j
  have values := (List.mk_mem_zipIdx_iff_getElem?.mp hl).symm.trans
    (List.mk_mem_zipIdx_iff_getElem?.mp hr)
  have equal : left = right := Option.some.inj values
  subst right
  rfl

def slotsM [Monad m] (same : Match.ProjectedOwner α → Match.ProjectedOwner α → m Bool)
    (owner : Match.ProjectedOwner α) : List (Facts α) → m (List Nat)
  | [] => pure []
  | item :: rest => do
      let equal ← same owner item.projection
      let tail ← slotsM same owner rest
      pure (if equal then item.slot :: tail else tail)

theorem slotsM_reference [BEq β] (resolve : Match.ProjectedOwner α → β)
    (owner : Match.ProjectedOwner α) (items : List (Facts α)) :
    (slotsM (m := Id) (fun a b => pure (resolve a == resolve b)) owner items).run =
      (items.filter (fun item => resolve owner == resolve item.projection)).map (·.slot) := by
  induction items with
  | nil => rfl
  | cons item rest ih =>
      simp only [slotsM, Id.run_bind, Id.run_pure, List.filter_cons]
      cases resolve owner == resolve item.projection <;> simp [ih]

def TreeOwner.visible (visible : List (Facts α)) (owner : TreeOwner) : Bool :=
  visible.any fun item => owner.slots.contains item.slot

/-- Exact source comparisons establish membership; unique occurrence labels
then preserve that membership through the pure transport planner. -/
theorem visible_slots_reference [BEq β] (resolve : Match.ProjectedOwner α → β)
    (owner : Match.ProjectedOwner α) (items visible : List (Facts α)) (display : String)
    (unique : ∀ a ∈ items, ∀ b ∈ items, a.slot = b.slot → a = b)
    (subset : ∀ item ∈ visible, item ∈ items) :
    TreeOwner.visible visible ⟨display,
      (items.filter (fun item => resolve owner == resolve item.projection)).map (·.slot)⟩ =
      visible.any (fun item => resolve owner == resolve item.projection) := by
  apply Bool.eq_iff_iff.mpr
  simp only [TreeOwner.visible, List.any_eq_true, List.contains_iff_mem, List.mem_map, List.mem_filter]
  constructor
  · rintro ⟨item, present, other, ⟨member, equal⟩, label⟩
    have same := unique other member item (subset item present) label
    subst other
    exact ⟨item, present, equal⟩
  · rintro ⟨item, present, equal⟩
    exact ⟨item, present, item, ⟨subset item present, equal⟩, rfl⟩

inductive Body (owner : Type) where
  | saved (source : owner)
  | fragment (value : Value)

def Facts.body (facts : Facts α) : Body α :=
  match facts.chosen.matched.outcomeProjection with
  | .owner => .saved facts.chosen.matched.edge
  | .fragment value => .fragment value

def Body.resolve (interpret : α → OutcomeEdge) : Body α → Value
  | .saved owner => (interpret owner).outcome
  | .fragment value => value

theorem body_reference (interpret : α → OutcomeEdge) (facts : Facts α) :
    facts.body.resolve interpret = (facts.chosen.matched.mapOwner interpret).projectionOutcome := by
  simp only [Facts.body, Matcher.Match.projectionOutcome, Matcher.Match.outcomeProjection_mapOwner]
  cases facts.chosen.matched.outcomeProjection <;> rfl

/-- Source comparisons, never display digests, remove repeated evidence.
Comparison failures propagate before the remaining group is rendered. -/
def uniqueM [Monad m] (same : α → α → m Bool) : List α → List α → m (List α)
  | kept, [] => pure kept.reverse
  | kept, item :: rest => do
      let present ← kept.anyM (fun old => same item old)
      uniqueM same (if present then kept else item :: kept) rest

theorem uniqueM_reference [BEq β] (interpret : α → β) (kept items : List α) :
    ((uniqueM (m := Id) (fun a b => pure (interpret a == interpret b)) kept items).run).map interpret =
      List.eraseDupsBy.loop (· == ·) (items.map interpret) (kept.map interpret) := by
  induction items generalizing kept with
  | nil => simp [uniqueM, List.eraseDupsBy.loop]
  | cons item rest ih =>
      simp only [uniqueM, List.anyM_pure, Id.run_bind, Id.run_pure,
        List.map_cons, List.eraseDupsBy.loop, List.any_map, Function.comp_def]
      cases kept.any (fun old => interpret item == interpret old) with
      | false =>
          simp only [Bool.false_eq_true, ↓reduceIte]
          simpa only [List.map_cons] using ih (item :: kept)
      | true =>
          simp only [↓reduceIte]
          exact ih kept

theorem uniqueM_empty_reference [BEq β] (interpret : α → β) (items : List α) :
    ((uniqueM (m := Id) (fun a b => pure (interpret a == interpret b)) [] items).run).map interpret =
      (items.map interpret).eraseDups := uniqueM_reference interpret [] items

def evidenceParts : List (String × α) → List (Sum String α)
  | [] => []
  | (key, value) :: rest =>
      [.inl ("  EVIDENCE " ++ (key.take 12).copy ++ "\n"), .inr value] ++
        (if rest.isEmpty then [] else .inl "\n" :: evidenceParts rest)

/-- Shared textual shell; evidence remains opaque until its allowance is
known. Source/trace fields contain no saved Outcome or original graph Value. -/
def parts (ownerKey work source trace : String) (advisory : Bool)
    (connections : List String) (evidence : List (String × α)) : List (Sum String α) :=
  let freshness := if advisory then
    "\n  CURRENT VALIDITY\n    Historical context; not verified as current evidence. " ++
    "Recheck the relevant source before relying on it as a present fact." else ""
  [.inl ("WORK GRAPH " ++ ownerKey ++ "\n  WORK\n" ++ work ++ source ++ freshness ++ "\n" ++
    "\n".intercalate connections.eraseDups ++ "\n" ++ "  GROUNDED OUTCOME\n")] ++
    evidenceParts evidence ++ [.inl (trace ++ "\nEND WORK GRAPH\n")]

theorem evidenceParts_reference (values : List Value) :
    evidenceParts (values.map fun value => (relationKey value, value)) =
      Eggshell.Plugin.evidenceParts values := by
  induction values with
  | nil => rfl
  | cons value rest ih =>
      simp only [List.map_cons, evidenceParts, Eggshell.Plugin.evidenceParts, List.isEmpty_map, ih]
      rfl

/-- Exact old graph serialization, including order, distinct evidence,
source text, provenance and validity text. Native callers provide the same
fields using source-bound receipts and paged source metadata. -/
theorem parts_resident (first : Selected) (rest : List Selected) :
    parts first.ownerDisplay.get.val (readable first.matched.edge.work)
      (SourceBoundary.render first.matched.edge)
      (if first.matched.edge.observations.isEmpty then "" else
        "\n  TRACE\n" ++ "\n".intercalate (first.matched.edge.observations.map renderObservation))
      ((first :: rest).all (·.applicability == .advisory))
      ((first :: rest).map renderConnection)
      (((first :: rest).map (·.handoffOutcome) |>.eraseDups).map fun value => (relationKey value, value)) =
      graphParts [] (first.ownerDisplay.get.val, first :: rest) := by
  simp only [parts, graphParts, List.contains_nil, Bool.false_or, Bool.false_eq_true, ↓reduceIte,
    evidenceParts_reference, String.append_empty]

def renderPartM [Monad m]
    (render : α → (allowance : Nat) → m (Option (TransportBudget.Item String.length allowance)))
    (allowance : Nat) : Sum String α → m (Option (TransportBudget.Item String.length allowance))
  | .inl text => pure (TransportBudget.checked String.length allowance text)
  | .inr body => render body allowance

def renderPartsM [Monad m]
    (render : α → (allowance : Nat) → m (Option (TransportBudget.Item String.length allowance)))
    (keys : List String) (parts : List (Sum String α)) (allowance : Nat) :
    m (Option (TransportBudget.Item (fun slice : TransportSlice => slice.text.length) allowance)) := do
  let some text ← TransportBudget.joinM (renderPartM render) allowance parts | return none
  pure (some ⟨⟨keys, text.value⟩, text.bound⟩)

theorem renderPartsM_reference [Monad m] [LawfulMonad m]
    (render : α → (allowance : Nat) → m (Option (TransportBudget.Item String.length allowance)))
    (meaning : α → String)
    (exact : ∀ body allowance, render body allowance =
      pure (TransportBudget.checked String.length allowance (meaning body)))
    (keys : List String) (parts : List (Sum String α)) (allowance : Nat) :
    renderPartsM render keys parts allowance = pure
      (TransportBudget.checked (fun slice : TransportSlice => slice.text.length) allowance
        ⟨keys, String.join (parts.map (fun part => part.elim id meaning))⟩) := by
  have joined := TransportBudget.joinM_exact (renderPartM render) (fun part => part.elim id meaning)
    (by intro allowance part; cases part <;> simp [renderPartM, exact]) allowance parts
  simp only [renderPartsM, joined, pure_bind]
  by_cases fits : (String.join (parts.map (fun part => part.elim id meaning))).length ≤ allowance
  · simp only [TransportBudget.checked, dif_pos fits]
  · simp only [TransportBudget.checked, dif_neg fits]

def finalize (root : Value) (selection : Selection α β) : Selection α β :=
  match selection.openWork with | [_] => selection | _ => .handoff root selection

theorem finalize_map (root : Value) (selection : Selection α β)
    (owner : α → OutcomeEdge) (all : β → AllEdge) :
    (finalize root selection).mapEdges owner all =
      Extraction.finalize root (selection.mapEdges owner all) := by
  simp only [finalize, Extraction.finalize, Selection.mapEdges_openWork]
  cases pending : selection.openWork with
  | nil => simp only [Selection.mapEdges]
  | cons head tail => cases tail <;> simp only [Selection.mapEdges]

end Eggshell.Plugin.ReferencePresentation
