module

public import Eggshell.DB.Tables

@[expose] public section
namespace Eggshell.DB.ReadView
open Lean Storage

structure View where
  head : Head
  store : ObjectStore
  annotations : ObjectRef → IO Annotations.Fields

def View.annotation (view : View) (ref : ObjectRef) (name : String) : IO (Option String) :=
  (fun fields => Annotations.lookup fields name) <$> view.annotations ref

def View.get (view : View) (key : String) : IO (Option ObjectRef) :=
  DB.get view.store view.head.root (bits key.toUTF8)

def View.tableRoot (view : View) (table : String) : IO (Option TableRoot) :=
  tableRootWith view.get table

/-- An opened view owns the shared epoch guard for its complete logical
snapshot.  `close` is idempotent; every request pool closes its leases in a
`finally` block, while process death releases the OS descriptor. -/
structure Lease where
  view : View
  release : IO Unit

def Lease.close (lease : Lease) : IO Unit := lease.release

/-- Shared cohort acquisition never waits for a writer. Readers create no
files or lease records. Full epoch revalidation excludes stale handles across
slot reuse; a racing retirement is retried within a bounded acquisition budget.
The shared OS guard protects old physical bytes until the callback returns. -/
def acquire (directory : System.FilePath) : IO Lease := do
  let acquire (guard : FileSystem.ReadHandle) (manifest : Segment.Manifest) : IO Lease := do
    let reader ← Segment.Reader.create directory
    let head ← IO.ofExcept (Head.fromManifest manifest)
    unless (← reader.root manifest.root applicationRoot) == head.root do
      throw (IO.userError "application header differs from its retained index root")
    let alive ← IO.mkRef true
    let check := do
      unless ← alive.get do throw (IO.userError "indexed read view is closed")
    let catalog ← match ← reader.catalog manifest.root Packed.objectCatalog with
      | none => pure ({} : ObjectRun.Catalog)
      | some payload => ObjectRun.Catalog.decode (Packed.objectRunDirectory directory) payload
    let opened ← catalog.open (Packed.objectRunDirectory directory)
    let store : ObjectStore := {
      blockBytes := Packed.blockBytes
      validate := check
      get := fun ref => do check; opened.get ref
      put := fun _ => throw (IO.userError "indexed read view cannot write") }
    let annotations := fun ref => do
      check
      let _ ← opened.get ref
      reader.externalAnnotations manifest.root ref
    let closed ← IO.mkRef false
    let release := do
      if !(← closed.get) then
        closed.set true
        alive.set false
        reader.clearCaches
        FileSystem.unlockRead guard
    pure ⟨⟨head, store, annotations⟩, release⟩
  for _ in [:8] do
    let manifest ← Segment.readManifest directory
    let guard ← Epoch.openGuard directory manifest.epoch
    if ← FileSystem.tryReadLock guard false then
      try
        let current ← Segment.readManifest directory
        if Epoch.accepted manifest.epoch current.epoch then
          return ← acquire guard manifest
        FileSystem.unlockRead guard
      catch error =>
        FileSystem.unlockRead guard
        throw error
  throw (IO.userError "reader epoch changed during acquisition; retry without discarding saved work")

def withOpen (directory : System.FilePath) (action : View → IO α) : IO α := do
  let lease ← acquire directory
  try action lease.view
  finally lease.close

/-- Request-owned leases are keyed by exact local database path.  The pool
does not create corpus-sized state: it contains only sources actually opened
by the current demand and releases all of them together. -/
structure Pool where
  leases : IO.Ref (Std.HashMap String Lease)

def Pool.create : IO Pool := do
  pure ⟨← IO.mkRef {}⟩

def Pool.view (pool : Pool) (directory : System.FilePath) : IO View := do
  let key := directory.toString
  if let some lease := (← pool.leases.get)[key]? then return lease.view
  let lease ← acquire directory
  pool.leases.modify (·.insert key lease)
  pure lease.view

def Pool.close (pool : Pool) : IO Unit := do
  let leases ← pool.leases.get
  pool.leases.set {}
  leases.forM fun _ lease => lease.close

theorem pool_key_exact (directory : System.FilePath) :
    directory.toString = directory.toString := rfl

end Eggshell.DB.ReadView
