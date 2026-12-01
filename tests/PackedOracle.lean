module
public import Eggshell.DB.ReadView
public import tests.ResourceGuard
@[expose] public section
namespace PackedOracle
open Lean Eggshell Eggshell.Storage

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

/-- Resolve the newest row for every key in the immutable-run catalog.  This
is deliberately a small-fixture oracle: production point reads never scan all
runs and never retain this inventory. -/
def objectRows (db : DB.Database) : IO (List Object × List DB.ObjectRun.Count) := do
  let catalog ← db.session.catalog.get
  let mut seen : List DB.Radix.Key := []
  let mut objects : List Object := []
  let mut counts : List DB.ObjectRun.Count := []
  for run in catalog.runs do
    let reader ← run.input.openCatalog (DB.Packed.objectRunDirectory db.directory)
    let mut stream : DB.RunCursor.Stream (List UInt8) DB.RunFile.Address :=
      DB.RunCursor.Stream.begin run.input.root
    while !stream.done do
      stream ← stream.advance DB.ObjectRun.valueCodec DB.RunFile.addressCodec reader.read
      if let some row := stream.resident.head? then
        unless seen.contains row.1 do
          seen := row.1 :: seen
          for bytes in row.2 do
            match row.1 with
            | false :: _ =>
                let object ← IO.ofExcept (Object.decode bytes.toByteArray)
                check (DB.ObjectRun.key object.reference == row.1)
                  "object-run body differs from its row key"
                objects := object :: objects
            | true :: _ =>
                let count ← IO.ofExcept (DB.ObjectRun.Count.decode bytes)
                check (DB.ObjectRun.countKey count.ref == row.1)
                  "object-run count differs from its row key"
                counts := count :: counts
            | [] => throw (IO.userError "empty immutable-object row key")
        stream := stream.consume
  pure (objects, counts)

/-- A small test-only full oracle. Production collection never builds this
map: recompute all current object-run dependency occurrences and durable named
roots independently. -/
def exactCounts (db : DB.Database) : IO Unit := do
  let (objects, stored) ← objectRows db
  check (objects.length ≤ 256 && stored.length ≤ 256)
    "reference oracle fixture exceeded its object guard"
  let manifest ← db.session.writer.manifest.get
  let reader := db.session.writer.reader
  let mut pending := manifest.root.toList
  let mut counts : Std.HashMap String Nat := {}
  for _ in [:4096] do
    let address :: rest := pending | break
    let node ← reader.node address
    pending := node.zero.toList ++ node.one.toList ++ rest
    match node.value with
    | some (.externalRoot _ ref) => counts := counts.insert ref.id (counts.getD ref.id 0 + 1)
    | _ => pure ()
  check pending.isEmpty "reference oracle exceeded its small-fixture page guard"
  for object in objects do
    for ref in DB.Segment.dependencies object do
      check (objects.any (fun candidate => candidate.reference == ref))
        s!"live immutable object refers to a missing dependency: {ref.id}"
      counts := counts.insert ref.id (counts.getD ref.id 0 + 1)
  for object in objects do
    let matchingCounts := stored.filter (fun count => count.ref == object.reference)
    check (matchingCounts.length == 1)
      s!"immutable object has no unique current count row: {object.reference.id}"
    let some count := matchingCounts.head? | throw (IO.userError "missing current count row")
    check (count.incoming == counts.getD object.reference.id 0)
      s!"reference count differs for {object.reference.id}: stored={count.incoming}, full={counts.getD object.reference.id 0}"
  for count in stored do
    check (objects.any (fun object => object.reference == count.ref))
      s!"current count has no immutable object body: {count.ref.id}"
  let mut audit := DB.Segment.Audit.start manifest
  while !audit.todo.isEmpty do audit ← reader.audit manifest audit 64
  check (audit.roots == manifest.roots) "named-root count differs"

end PackedOracle
