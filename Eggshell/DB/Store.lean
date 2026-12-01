module

public import Eggshell.DB.Pages
public import Eggshell.DB.Packed
public import Eggshell.DB.LogicalRoot

@[expose] public section
namespace Eggshell.DB
open Lean Storage

structure Head where
  format : String := "eggshell.db.v6"
  identity : String
  generation : Nat
  root : Option ObjectRef
  deriving ToJson, FromJson, BEq, DecidableEq, Hashable

structure Database where
  directory : System.FilePath
  session : Packed.Session

structure Access where
  store : ObjectStore

def Database.objects (db : Database) : Access := ⟨db.session.store⟩

def Head.encode (head : Head) : String := (toJson head).compress

def Head.decode (metadata : String) : Except String Head := do
  let head : Head ← Json.parse metadata >>= fromJson?
  unless head.format == "eggshell.db.v6" && !head.identity.isEmpty &&
      head.root.all ObjectRef.valid do throw "invalid indexed database head"
  pure head

def applicationRoot : String := "indexed-root"

def Head.fromManifest (manifest : Segment.Manifest) : Except String Head := do
  let some metadata := manifest.application | throw "indexed database head is missing"
  Head.decode metadata

def Database.head (db : Database) : IO Head := do
  db.session.checkDurable
  let head ← IO.ofExcept (Head.fromManifest (← db.session.writer.manifest.get))
  unless (← db.session.root applicationRoot) == head.root do
    throw (IO.userError "application header differs from its retained index root")
  pure head

/-- Opening an existing database cannot replace a damaged or unknown head. -/
def Database.create (db : Database) : IO Head := do
  db.session.checkDurable
  let manifest ← db.session.writer.manifest.get
  if manifest.application.isSome then return ← db.head
  unless manifest.roots == 0 do
    throw (IO.userError "physical database has foreign named roots but no application head")
  let identity := Blake3.hex (← IO.getRandomBytes 32)
  let head : Head := { identity, generation := 0, root := none }
  db.session.commitRoot applicationRoot none none (some ⟨none, head.encode⟩)
  pure head

/-- Scope one chat's writer to one request, not a resident worker's lifetime.
Escaped stores fail closed. Unrecognized nonempty directories cannot become
an empty database through this operation. -/
def Database.withOpenOr (directory : System.FilePath) (busy : IO α)
    (action : Database → IO α) : IO α := do
  Packed.withSessionOr directory busy fun session => do
    let db : Database := ⟨directory, session⟩
    -- Validation alone does not acquire a user-visible snapshot. Actual head,
    -- root and object access retains its lifetime through the Session API.
    let manifest ← session.writer.manifest.get
    if manifest.application.isSome then
      let head ← IO.ofExcept (Head.fromManifest manifest)
      unless (← session.writer.root applicationRoot) == head.root do
        throw (IO.userError "application header differs from its retained index root")
    else
      let _ ← db.create
      pure ()
    action db

def Database.withOpen (directory : System.FilePath) (action : Database → IO α) : IO α :=
  withOpenOr directory
    (throw (IO.userError "this chat already has a writer; durable work remains queued")) action

/-- A snapshot contains only a root. Referenced physical bytes stay immutable
when a newer head is published. -/
structure Snapshot where
  db : Database
  head : Head

def Database.snapshot (db : Database) : IO Snapshot := do
  pure ⟨db, ← db.head⟩

def Snapshot.get (snapshot : Snapshot) (key : String)
    (observe : Observe := fun _ => pure ()) : IO (Option ObjectRef) :=
  DB.get snapshot.db.objects.store snapshot.head.root (bits key.toUTF8) observe

structure Transaction where
  base : Snapshot
  root : LogicalRoot.Root

def Transaction.begin (snapshot : Snapshot) : Transaction := ⟨snapshot, .saved snapshot.head.root⟩

def Transaction.savedRoot (tx : Transaction) : IO (Option ObjectRef) := IO.ofExcept tx.root.saved?

def Transaction.buffer (tx : Transaction) : Transaction := {tx with root := tx.root.begin}

/-- Enabling the bounded write overlay is a representation change only.  It
preserves every logical lookup before any edits are applied. -/
theorem Transaction.buffer_tree (tx : Transaction) :
    tx.buffer.root.tree = tx.root.tree :=
  LogicalRoot.begin_tree tx.root

/-- Must run inside the writer stage, before any checkpoint or head can refer
to the returned root. Persistence errors leave the prior checkpoint intact. -/
def Transaction.freeze (tx : Transaction) : IO Transaction := do
  pure {tx with root := ← LogicalRoot.freeze tx.base.db.objects.store tx.root}

def Transaction.get (tx : Transaction) (key : String) : IO (Option ObjectRef) :=
  LogicalRoot.get tx.base.db.objects.store tx.root key

def Transaction.set (tx : Transaction) (key : String) (value : Option ObjectRef) : IO Transaction := do
  let store := tx.base.db.objects.store
  if (← LogicalRoot.get store tx.root key) == value then return tx
  let root ← LogicalRoot.set store tx.root.begin key value
  pure { tx with root }

def Transaction.nestedGet (tx : Transaction) (table : String) (key : Radix.Key) : IO (Option ObjectRef) :=
  LogicalRoot.getNested tx.base.db.objects.store tx.root table key

def Transaction.nestedSet (tx : Transaction) (table : String) (key : Radix.Key)
    (value : Option ObjectRef) : IO Transaction := do
  let store := tx.base.db.objects.store
  if (← LogicalRoot.getNested store tx.root table key) == value then return tx
  pure {tx with root := ← LogicalRoot.setNested store tx.root.begin table key value}

/-- One bounded nested-table mutation.  The length certificate is retained at
the call boundary, so no corpus-sized batch can enter the resident overlay. -/
def Transaction.nestedSetBatch (tx : Transaction) (table : String)
    (rows : List (Radix.Key × Option ObjectRef)) (bounded : rows.length ≤ 32) : IO Transaction := do
  let root ← LogicalRoot.setNestedBatch tx.base.db.objects.store tx.root.begin table rows bounded
  pure {tx with root}

def publishable (base current : Head) : Bool := decide (base = current)

theorem publishable_exact (base current : Head) (accepted : publishable base current = true) :
    base = current := by
  simpa [publishable] using accepted

inductive CommitBoundary where
  | ready | published
  deriving DecidableEq, BEq

/-- The entire transaction becomes visible at one durable root publication.
A stale transaction is rejected, never replayed over a different snapshot.
The observer is used for interruption tests at the actual publication boundary. -/
def Transaction.commit (tx : Transaction)
    (observe : CommitBoundary → IO Unit := fun _ => pure ()) : IO Snapshot := do
  let db := tx.base.db
  db.session.checkDurable
  match tx.root with
  | .saved _ =>
      let root ← tx.savedRoot
      let current ← db.head
      unless publishable tx.base.head current do throw (IO.userError "stale database transaction")
      if root == current.root then return ⟨db, current⟩
      let next : Head := { current with generation := current.generation + 1, root }
      observe .ready
      -- The chat-local writer guard spans the compare and durable manifest swap.
      db.session.commitRoot applicationRoot current.root next.root
        (some ⟨some current.encode, next.encode⟩)
      observe .published
      pure ⟨db, next⟩
  | .buffered _ _ =>
      let (snapshot, changed) ← db.session.stage fun staged => do
        let liveDb : Database := {db with session := staged}
        let live : Transaction := {tx with base := {tx.base with db := liveDb}}
        let frozen ← live.freeze
        let root ← frozen.savedRoot
        let manifest ← staged.writer.manifest.get
        let current ← IO.ofExcept (Head.fromManifest manifest)
        unless (← staged.writer.root applicationRoot) == current.root do
          throw (IO.userError "application header differs from its retained index root")
        unless publishable tx.base.head current do
          throw (IO.userError "stale database transaction")
        if root == current.root then return (⟨db, current⟩, false)
        let next : Head := { current with generation := current.generation + 1, root }
        observe .ready
        staged.writer.editExternalRoot applicationRoot current.root next.root
          (some ⟨some current.encode, next.encode⟩)
        for ref in next.root do staged.changeCountStaged ref true "root-add"
        for ref in current.root do staged.changeCountStaged ref false "root-remove"
        pure (⟨db, next⟩, true)
      if changed then observe .published
      pure snapshot

def Database.maintain (db : Database) (physicalBudget : Nat := 4)
    (objectBudget : Nat := 128) : IO (Packed.Maintenance physicalBudget objectBudget) := do
  db.session.checkDurable
  db.session.maintain physicalBudget objectBudget

/-- Restart records are durable named roots; cleanup of a dead operation's
temporary pages cannot collect a published restart point. -/
def Database.checkpoint (db : Database) (name : String) (ref : ObjectRef) : IO Unit := do
  db.session.checkDurable
  let name := "progress:" ++ name
  let expected ← db.session.root name
  db.session.commitRoot name expected (some ref)

def Database.progress (db : Database) (name : String) : IO (Option ObjectRef) := do
  db.session.checkDurable
  db.session.root ("progress:" ++ name)

def Database.retireProgress (db : Database) (name : String) : IO Unit := do
  db.session.checkDurable
  let name := "progress:" ++ name
  if let some ref ← db.session.root name then
    db.session.commitRoot name (some ref) none

end Eggshell.DB
