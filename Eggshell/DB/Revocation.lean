module

public import Eggshell.DB.Tables

@[expose] public section
namespace Eggshell.DB.Revocation
open Lean Storage

/-- A permanent replay rejection records identity, not ownership of the
retired graph. History is retained only by explicit snapshots/checkpoints. -/
structure Ticket where
  source : String
  table : String
  target : ObjectRef
  deriving ToJson, FromJson, DecidableEq

def Ticket.encode (ticket : Ticket) : Object :=
  .record (toJson ("eggshell.revocation.v1", ticket)).compress []

def Ticket.accepts (ticket : Ticket) (source table : String) (target : ObjectRef) : Bool :=
  decide (ticket = ⟨source, table, target⟩)

theorem ticket_binding (ticket : Ticket) (source table : String) (target : ObjectRef)
    (accepted : ticket.accepts source table target = true) :
    ticket.source = source ∧ ticket.table = table ∧ ticket.target = target := by
  have same : ticket = ⟨source, table, target⟩ := by simpa [Ticket.accepts] using accepted
  subst ticket
  exact ⟨rfl, rfl, rfl⟩

theorem ticket_has_no_dependencies (ticket : Ticket) :
    Segment.dependencies ticket.encode = [] := rfl

theorem ticket_accepts_itself (ticket : Ticket) :
    ticket.accepts ticket.source ticket.table ticket.target = true := by
  simp [Ticket.accepts]

def containsWith (source : String) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef)) (table : String) (target : ObjectRef) : IO Bool := do
  let some ref ← tableLookupWith store getKey table (bits target.id.toUTF8) | return false
  let .record metadata [] ← store.get ref | throw (IO.userError "invalid revocation ticket")
  let (format, ticket) : String × Ticket ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.revocation.v1" && ticket.accepts source table target do
    throw (IO.userError "revocation ticket binding changed")
  pure true

def contains (tx : Transaction) (table : String) (target : ObjectRef) : IO Bool :=
  containsWith tx.base.head.identity tx.base.db.objects.store tx.get table target

def insert (tx : Transaction) (table : String) (target : ObjectRef) : IO Transaction := do
  if ← contains tx table target then return tx
  let ticket : Ticket := ⟨tx.base.head.identity, table, target⟩
  let ref ← tx.base.db.objects.store.put ticket.encode
  tx.tableSet table target.id (some ref)

end Eggshell.DB.Revocation
