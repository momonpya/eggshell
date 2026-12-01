module
public import Eggshell.IndexedObservation
public import Eggshell.ObservationJournal
public import Eggshell.DB.RootCatalog
public import Eggshell.DB.NativeAll
public import Eggshell.DB.JsonText
@[expose] public section

namespace Eggshell.Plugin.IndexedTurn
open Lean Storage GraphCodec DB DB.StoredMeaning

/-- Turn closure carries native references, not response bodies or invocation
JSON. `children` includes the open remainder after deduplicated native Work. -/
structure Input where
  session : ObjectRef
  turn : ObjectRef
  cwd : ObjectRef
  task : ObjectRef
  target : ObjectRef
  children : List ObjectRef

def Input.parentArguments (input : Input) : List (Authority × ObjectRef) :=
  (.semantic, input.task) :: input.children.map (.semantic, ·)

def Input.parent (input : Input) : Object :=
  NativeWrite.relation .all input.parentArguments

def Input.occurrenceArguments (input : Input) (result : ObjectRef) : List (Authority × ObjectRef) :=
  [(.semantic, input.task), (.semantic, result),
    (.exact, input.session), (.exact, input.turn), (.exact, input.cwd)]

def Input.occurrence (input : Input) (result : ObjectRef) : Object :=
  NativeWrite.relation .occurrence (input.occurrenceArguments result)

def Input.outcomeArguments (input : Input) (result : ObjectRef) : List (Authority × ObjectRef) :=
  [(.semantic, input.task), (.semantic, result), (.exact, (input.occurrence result).reference)]

def Input.outcome (input : Input) (result : ObjectRef) : Object :=
  NativeWrite.relation .outcome (input.outcomeArguments result)

def Input.receiptArguments (input : Input) (result : Option ObjectRef)
    (interrupted : ObjectRef) : List (Authority × ObjectRef) :=
  match result with
  | some result => [(.exact, input.session), (.exact, input.turn), (.exact, input.task),
      (.exact, result), (.exact, (input.outcome result).reference),
      (.exact, input.parent.reference), (.exact, input.target)]
  | none => [(.exact, input.session), (.exact, input.turn), (.exact, input.task),
      (.exact, input.cwd), (.exact, input.parent.reference), (.exact, input.target),
      (.exact, interrupted)]

structure Closure where
  parent : ObjectRef
  outcome : Option ObjectRef
  receipt : ObjectRef
  deriving Repr, BEq

def Closure.roots (closure : Closure) : List ObjectRef :=
  closure.parent :: closure.outcome.toList ++ [closure.receipt]

/-- This writes only native metadata cells. All Atom bodies already belong to
the captured immutable objects, including the final response. -/
def Input.writeParent (input : Input) (store : ObjectStore) : IO ObjectRef := do
  unless !input.children.isEmpty && !input.children.contains input.task do
    throw (IO.userError "invalid native parent Work")
  NativeWrite.writeRelation store .all input.parentArguments

def Input.close (input : Input) (store : ObjectStore) (result : Option ObjectRef)
    (interrupted : ObjectRef) : IO Closure := do
  let parent ← input.writeParent store
  match result with
  | some result =>
      let occurrence ← NativeWrite.writeRelation store .occurrence (input.occurrenceArguments result)
      let outcome ← NativeWrite.writeRelation store .outcome
        [(.semantic, input.task), (.semantic, result), (.exact, occurrence)]
      let receipt ← NativeWrite.writeRelation store .receipt
        ([input.session, input.turn, input.task, result, outcome, parent, input.target].map (.exact, ·))
      pure ⟨parent, some outcome, receipt⟩
  | none =>
      let receipt ← NativeWrite.writeRelation store .receipt
        ([input.session, input.turn, input.task, input.cwd, parent, input.target, interrupted].map (.exact, ·))
      pure ⟨parent, none, receipt⟩

structure Meaning (image : Image) (input : Input) (pending : PendingTurn) (target : String) : Prop where
  sessionAt : ValueAt image input.session (.text pending.sessionId)
  turnAt : ValueAt image input.turn (.text pending.turnId)
  cwdAt : ValueAt image input.cwd (.text pending.cwd)
  taskAt : ValueAt image input.task (.text pending.prompt)
  targetAt : ValueAt image input.target (.text target)
  childrenAt : NativeWrite.ReferencesAt image (input.children.map (.semantic, ·))
    ((operationChildren pending).map Ref.semantic)

theorem parent_meaning (image : Image) (input : Input) (pending : PendingTurn)
    (target : String) (meaning : Meaning image input pending target)
    (stored : NativeWrite.Published image
      (NativeWrite.cells input.parentArguments ++ [input.parent]))
    (parent : Value) (accepted : checkpointParent pending = .ok parent) :
    ValueAt image input.parent.reference parent := by
  have args := NativeWrite.ReferencesAt.cons .semantic _ _ _ _ meaning.taskAt meaning.childrenAt
  have root := NativeWrite.relation_meaning image .all input.parentArguments
    (.semantic (.text pending.prompt) :: (operationChildren pending).map Ref.semantic) args stored
  unfold checkpointParent relation? at accepted
  cases parsed : Relation.apply? .all
      (.semantic (.text pending.prompt) :: (operationChildren pending).map Ref.semantic) with
  | none => simp [parsed] at accepted
  | some value =>
    simp only [parsed] at accepted
    have equal : value = parent := Except.ok.inj accepted
    subst value
    rw [(Relation.apply?_sound parsed).1]
    exact root

def parentOccurrence (pending : PendingTurn) (result : String) : Value :=
  .applyList .occurrence [.semantic (.text pending.prompt), .semantic (.text result),
    .exact (.text pending.sessionId), .exact (.text pending.turnId), .exact (.text pending.cwd)]

def parentOutcome (pending : PendingTurn) (result : String) : Value :=
  .applyList .outcome [.semantic (.text pending.prompt), .semantic (.text result),
    .exact (parentOccurrence pending result)]

theorem outcome_meaning (image : Image) (input : Input) (pending : PendingTurn)
    (target result : String) (resultRef : ObjectRef) (meaning : Meaning image input pending target)
    (resultAt : ValueAt image resultRef (.text result))
    (occurrenceStored : NativeWrite.Published image
      (NativeWrite.cells (input.occurrenceArguments resultRef) ++ [input.occurrence resultRef]))
    (outcomeStored : NativeWrite.Published image
      (NativeWrite.cells (input.outcomeArguments resultRef) ++ [input.outcome resultRef])) :
    ValueAt image (input.outcome resultRef).reference (parentOutcome pending result) := by
  have occurrence : ValueAt image (input.occurrence resultRef).reference
      (parentOccurrence pending result) := by
    apply NativeWrite.relation_meaning image .occurrence (input.occurrenceArguments resultRef)
      _ _ occurrenceStored
    exact .cons _ _ _ _ _ meaning.taskAt (.cons _ _ _ _ _ resultAt
      (.cons _ _ _ _ _ meaning.sessionAt (.cons _ _ _ _ _ meaning.turnAt
      (.cons _ _ _ _ _ meaning.cwdAt .nil))))
  apply NativeWrite.relation_meaning image .outcome (input.outcomeArguments resultRef)
    _ _ outcomeStored
  exact .cons _ _ _ _ _ meaning.taskAt (.cons _ _ _ _ _ resultAt
    (.cons _ _ _ _ _ occurrence .nil))

def finalReceipt (pending : PendingTurn) (target result : String) (parent : Value) : Value :=
  .applyList .receipt [.exact (.text pending.sessionId), .exact (.text pending.turnId),
    .exact (.text pending.prompt), .exact (.text result), .exact (parentOutcome pending result),
    .exact parent, .exact (.text target)]

theorem final_receipt_meaning (image : Image) (input : Input) (pending : PendingTurn)
    (target result : String) (resultRef interrupted : ObjectRef) (parent : Value)
    (meaning : Meaning image input pending target)
    (resultAt : ValueAt image resultRef (.text result))
    (parentAt : ValueAt image input.parent.reference parent)
    (outcomeAt : ValueAt image (input.outcome resultRef).reference (parentOutcome pending result))
    (stored : NativeWrite.Published image
      (NativeWrite.cells (input.receiptArguments (some resultRef) interrupted) ++
        [NativeWrite.relation .receipt (input.receiptArguments (some resultRef) interrupted)])) :
    ValueAt image (NativeWrite.relation .receipt
      (input.receiptArguments (some resultRef) interrupted)).reference
      (finalReceipt pending target result parent) := by
  apply NativeWrite.relation_meaning image .receipt _ _ _ stored
  exact .cons _ _ _ _ _ meaning.sessionAt (.cons _ _ _ _ _ meaning.turnAt
    (.cons _ _ _ _ _ meaning.taskAt (.cons _ _ _ _ _ resultAt
    (.cons _ _ _ _ _ outcomeAt (.cons _ _ _ _ _ parentAt
    (.cons _ _ _ _ _ meaning.targetAt .nil))))))

theorem compile_final_exact (pending : PendingTurn) (target result : String) (parent : Value)
    (finished : pending.finalMessage = some result) :
    compileClosure pending target parent = .ok
      ([parent, parentOutcome pending result, finalReceipt pending target result parent],
        {outcomeRelations := [parentOutcome pending result]}) := by
  have semantic : (Authority.semantic == Authority.semantic) = true := by decide
  have exact : (Authority.exact == Authority.semantic) = false := by decide
  simp only [compileClosure, finished]
  simp [relation?, Relation.apply?, Relation.validArguments,
    Relation.splitOccurrence, Relation.semanticValues, Relation.exactValues,
    Ref.semantic, Ref.exact, List.takeWhile, semantic, exact,
    maxOutcomeObservations, parentOutcome, parentOccurrence, finalReceipt]
  rfl

def interruptedReceipt (pending : PendingTurn) (target : String) (parent : Value) : Value :=
  .applyList .receipt [.exact (.text pending.sessionId), .exact (.text pending.turnId),
    .exact (.text pending.prompt), .exact (.text pending.cwd), .exact parent,
    .exact (.text target), .exact (.text "interrupted before final response")]

theorem interrupted_receipt_meaning (image : Image) (input : Input) (pending : PendingTurn)
    (target : String) (interrupted : ObjectRef) (parent : Value)
    (meaning : Meaning image input pending target)
    (markerAt : ValueAt image interrupted (.text "interrupted before final response"))
    (parentAt : ValueAt image input.parent.reference parent)
    (stored : NativeWrite.Published image
      (NativeWrite.cells (input.receiptArguments none interrupted) ++
        [NativeWrite.relation .receipt (input.receiptArguments none interrupted)])) :
    ValueAt image (NativeWrite.relation .receipt (input.receiptArguments none interrupted)).reference
      (interruptedReceipt pending target parent) := by
  apply NativeWrite.relation_meaning image .receipt _ _ _ stored
  exact .cons _ _ _ _ _ meaning.sessionAt (.cons _ _ _ _ _ meaning.turnAt
    (.cons _ _ _ _ _ meaning.taskAt (.cons _ _ _ _ _ meaning.cwdAt
    (.cons _ _ _ _ _ parentAt (.cons _ _ _ _ _ meaning.targetAt
    (.cons _ _ _ _ _ markerAt .nil))))))

theorem compile_interrupted_exact (pending : PendingTurn) (target : String) (parent : Value)
    (interrupted : pending.finalMessage = none) (observed : pending.tools.isEmpty = false) :
    compileClosure pending target parent = .ok
      ([parent, interruptedReceipt pending target parent], {outcomeRelations := []}) := by
  simp [compileClosure, interrupted, observed, relation?, Relation.apply?,
    Relation.validArguments, Relation.exactValues, Ref.exact, interruptedReceipt]
  rfl

def prepare (store : ObjectStore) (pending : PendingTurn) (target : String)
    (work : List ObjectRef) : IO Input := do
  pure {
    session := ← IndexedObservation.writeText store pending.sessionId
    turn := ← IndexedObservation.writeText store pending.turnId
    cwd := ← IndexedObservation.writeText store pending.cwd
    task := ← IndexedObservation.writeText store pending.prompt
    target := ← IndexedObservation.writeText store target
    children := work.eraseDups ++ [← IndexedObservation.writeText store (HandoffRemainder.text pending.prompt)] }

def finalBinding (capture : CapturedFinal) : String :=
  (toJson ("eggshell.captured-final.v1", capture)).compress

/-- The final answer stays a native Atom from capture through indexing.
Completed decode checkpoints also permit replay after the input is unavailable. -/
def prepareFinal (db : DB.Database) (files : SessionFiles) (pending : PendingTurn) :
    IO (Option ObjectRef) := do
  match pending.finalCapture with
  | none => pending.finalMessage.mapM (IndexedObservation.writeText db.objects.store)
  | some capture =>
    unless pending.finalMessage.isNone && capture.session == pending.sessionId &&
        capture.turn == pending.turnId && files.directory.fileName == some capture.session do
      throw (IO.userError "captured final response ownership or representation differs")
    let payload ← JsonText.materialize db (finalBinding capture) do
      let (objects, _, span) ← capture.open files pending.turnId
      pure (objects.store, capture.source.root, span)
    some <$> db.objects.store.put (ValueFrame.atom payload).encode

inductive Mode where
  | checkpoint | completed
  deriving BEq, DecidableEq

inductive Boundary where
  | observation | parent | closed
  deriving BEq, DecidableEq

structure Saved where
  observations : List ObjectRef
  documents : List ObjectRef
  parent : Option ObjectRef
  outcome : Option ObjectRef
  receipt : Option ObjectRef
  deriving Repr, ToJson, FromJson

/-- Each observed tool is independently durable before closing the turn.
The checkpoint consumes its frozen receipt selection; only final promotion
reconciles the current journal. Saved bodies never return to ToolEvent/Value.
The caller supplies the independent per-chat DB, not a cross-chat writer. -/
def save (db : DB.Database) (files : SessionFiles) (pending : PendingTurn)
    (target : String) (mode : Mode)
    (observe : Boundary → IO Unit := fun _ => pure ())
    (publish : DB.CommitBoundary → IO Unit := fun _ => pure ()) : IO Saved := do
  unless files.directory.fileName == some pending.sessionId do
    throw (IO.userError "turn save belongs to another session")
  let pending ← if mode == .completed then reconcileFinal files pending else pure pending
  let sources ← if mode == .checkpoint then
      pure (pending.tools.map ObservationJournal.Source.inline ++
        pending.toolReceipts.map ObservationJournal.Source.stored)
    else pure (ObservationJournal.plan pending (← ObservationJournal.read files pending.turnId true)).sources
  if sources.isEmpty && (mode == .checkpoint || !pending.hasFinal) then
    return ⟨[], [], none, none, none⟩
  let source : MemoryIndex.Source := ⟨pending.sessionId, pending.cwd, none⟩
  let store := db.objects.store
  let mut observations := []
  let mut documents := []
  let mut work := []
  let mut bindings : List (String × ObjectRef) := []
  for sourceRef in sources do
    let receipt ← match sourceRef with
      | .stored receipt => pure receipt
      | .inline tool => storeToolReceipt files tool
    let publication ← IndexedObservation.saveReceiptPublication db files receipt
      pending.sessionId pending.turnId pending.cwd source
    let some frame ← NativeFrame.load store publication.relation |
      throw (IO.userError "saved root is not an Outcome")
    observations := publication.relation :: observations
    documents := publication.document :: documents
    bindings := (IndexedObservation.receiptBinding receipt pending.sessionId
      pending.turnId pending.cwd source, publication.relation) :: bindings
    work := frame.work :: work
    observe .observation
  let (input, parent) ← db.session.stage fun staged => do
    let input ← prepare staged.store pending target work.reverse
    pure (input, ← input.writeParent staged.store)
  if mode == .checkpoint then
    let tx ← NativeAll.prepare (DB.Transaction.begin (← db.snapshot)) parent
    let next ← db.session.stage fun staged => do
      let live := {tx with base := {tx.base with db := {db with session := staged}}}
      (← RootCatalog.insert live.buffer parent).freeze
    let tx := {next with base := {next.base with db}}
    let _ ← tx.commit publish
    NativeAll.retire db parent
    observe .parent
    return ⟨observations.reverse, documents.reverse, some parent, none, none⟩
  let result ← prepareFinal db files pending
  let interrupted ← IndexedObservation.writeText store "interrupted before final response"
  let closure ← input.close store result interrupted
  let mut finalDocument : Option ObjectRef := none
  if let some outcome := closure.outcome then
    let some frame ← NativeFrame.load store outcome | throw (IO.userError "parent root is not an Outcome")
    let some taskBytes ← NativeFrame.loadAtom store frame.work | throw (IO.userError "parent Work is not an Atom")
    let some body ← NativeFrame.loadAtom store frame.outcome | throw (IO.userError "parent result is not an Atom")
    let binding := (toJson ("eggshell.turn-result.v1", input.session, input.turn,
      input.cwd, input.target, closure.parent, outcome)).compress
    let publication ← IndexedObservation.saveDocumentPublication db binding
      (fun _ => pure {source, work := taskBytes, body, relation := outcome}) (fun _ => pure ()) publish [parent]
      (fun tx => NativeAll.prepare tx parent)
    finalDocument := some publication.document
    NativeAll.retire db parent
    bindings := (binding, outcome) :: bindings
  observe .parent
  -- This snapshot is acquired after the resumable parent publication. A stale
  -- writer cannot overwrite a concurrent edit or acknowledge a lost tool root.
  let snapshot ← db.snapshot
  for (binding, owner) in bindings do
    unless (← IndexedObservation.committedReceipt snapshot binding) == some owner do
      throw (IO.userError "turn lost a saved observation before closure")
  let mut tx ← NativeAll.prepare (DB.Transaction.begin snapshot) parent
  for root in closure.roots do tx ← RootCatalog.insert tx root
  let _ ← tx.commit publish
  NativeAll.retire db parent
  observe .closed
  pure ⟨observations.reverse, documents.reverse ++ finalDocument.toList,
    some closure.parent, closure.outcome, some closure.receipt⟩

end Eggshell.Plugin.IndexedTurn
