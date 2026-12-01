module

public import Eggshell.DB.Store
public import Eggshell.DB.StoredMeaning
public import Eggshell.DB.ReadView

@[expose] public section
namespace Eggshell.DB.Archive
open Lean Storage StoredMeaning

/-- Semantic refinement for an object-preserving transfer. This is conditional
on the transferred image; filesystem correctness is an IO boundary. -/
def Transfers (before after : Image) : Prop :=
  ∀ ref object, At before ref object → At after ref object

theorem bytes_preserved (copy : Transfers before after) (bytes : Bytes before ref value) :
    Bytes after ref value := by
  induction bytes with
  | data stored => exact .data (copy _ _ stored)
  | branch stored _ _ left right => exact .branch (copy _ _ stored) left right

theorem value_preserved (copy : Transfers before after) (value : ValueAt before ref meaning) :
    ValueAt after ref meaning :=
  ValueAt.rec
    (motive_1 := fun ref meaning _ => ValueAt after ref meaning)
    (motive_2 := fun ref meaning _ => RefsAt after ref meaning)
    (fun stored body => .atom (copy _ _ stored) (bytes_preserved copy body))
    (fun stored _ args => .apply (copy _ _ stored) args)
    (fun stored => .nil (copy _ _ stored))
    (fun {_ref authority _value _tail _body _refs} stored _ _ head rest => by
      cases authority <;> exact .cons (copy _ _ stored) head rest) value

def children : Object → List ObjectRef
  | .data _ => []
  | .branch left right => [left, right]
  | .record _ dependencies => dependencies

/-- Copy each reachable immutable object once. Recursion follows checked,
strictly decreasing heights; neither bodies nor the graph are reconstructed.
Persistent physical-index membership replaces an in-memory visited set. -/
def transferAnnotations (annotations : ObjectRef → IO Annotations.Fields)
    (target : Packed.Session) (ref : ObjectRef) : IO Unit := do
  let fields ← annotations ref
  Annotations.transferM (fun _ name value => target.annotate ref name value) () fields.reverse

/-- Traverse a changed Merkle frontier inside one bounded physical stage.
An already present immutable object closes that subtree: all descendants are
already present by the publication invariant. Its immutable annotations are
still merged, so a newly learned search accelerator is not silently lost. -/
def copyObjectStaged (source : ObjectStore) (annotations : ObjectRef → IO Annotations.Fields)
    (target : Packed.Session) (ref : ObjectRef) : IO Unit := do
  if ← target.contains ref then
    let _ ← target.store.get ref
    transferAnnotations annotations target ref
    return
  let object ← source.get ref
  unless object.reference == ref do throw (IO.userError "archive source reference differs")
  for child in children object do
    if _smaller : child.height < ref.height then copyObjectStaged source annotations target child
    else throw (IO.userError "archive source has a non-decreasing dependency")
  unless (← target.store.put object) == ref do throw (IO.userError "archive changed immutable identity")
  transferAnnotations annotations target ref
termination_by ref.height

/-- Copy one reachable immutable frontier in one stage. The stage flushes
bounded object runs while streaming; it does not retain object bodies. -/
def copyObject (source : ObjectStore) (annotations : ObjectRef → IO Annotations.Fields)
    (target : Packed.Session) (ref : ObjectRef) : IO Unit :=
  target.stage fun staged => copyObjectStaged source annotations staged ref

/-- The destination stays unpublished until every reachable page is durable.
Existing destinations are rejected. A failed transfer keeps the source intact
and removes only the staging directory created by this invocation. -/
def publishCopy (source : ObjectStore) (annotations : ObjectRef → IO Annotations.Fields)
    (head : Head) (destination : System.FilePath) : IO Unit := do
  unless destination.isAbsolute do throw (IO.userError "archive destination must be absolute")
  FileSystem.rejectSymlinkAncestors destination
  unless (← FileSystem.symlinkMetadata? destination).isNone do
    throw (IO.userError "archive destination already exists")
  let parent := destination.parent.getD "."
  FileSystem.durableDirectory parent
  let staging := parent / (".eggshell-archive-" ++ Blake3.hex (← IO.getRandomBytes 32))
  IO.FS.createDir staging
  try
    Packed.withSession staging fun target => do
      target.stage fun staged =>
        for ref in head.root do copyObjectStaged source annotations staged ref
      target.commitRoot applicationRoot none head.root (some ⟨none, head.encode⟩)
    unless (← FileSystem.symlinkMetadata? destination).isNone do
      throw (IO.userError "archive destination appeared during transfer")
    IO.FS.rename staging destination
    FileSystem.syncPath parent.toString true
  finally
    if ← staging.pathExists then IO.FS.removeDirAll staging

/-- Back up one immutable committed generation. Pending
unpublished jobs are deliberately not advertised as committed backup content. -/
def backup (snapshot : Snapshot) (destination : System.FilePath) : IO Unit := do
  snapshot.db.session.check
  publishCopy snapshot.db.objects.store snapshot.db.session.annotations snapshot.head destination

/-- Pure authority selection for an imported native database. Arrival order
cannot roll an imported database back, and one identity cannot have two roots
at one generation. -/
def sameStream (current incoming : Head) : Bool :=
  current.format == "eggshell.db.v6" && incoming.format == "eggshell.db.v6" &&
    current.identity == incoming.identity

def selectHead (current incoming : Head) : Except String Head :=
  if sameStream current incoming then
    if incoming.generation < current.generation then pure current
  else if incoming.generation = current.generation then
    if incoming = current then pure current
    else throw "archive database fork at one generation"
  else pure incoming
  else throw "archive database identity differs"

theorem selectHead_idempotent (head : Head) (format : head.format = "eggshell.db.v6") :
    selectHead head head = .ok head := by
  simp [selectHead, sameStream, format]
  rfl

theorem selectedHead_generation_never_decreases (current incoming selected : Head)
    (accepted : selectHead current incoming = .ok selected) :
    current.generation ≤ selected.generation := by
  unfold selectHead at accepted
  split at accepted
  · split at accepted
    · cases accepted; omega
    · split at accepted
      · split at accepted
        · cases accepted; omega
        · contradiction
      · cases accepted; omega
  · contradiction

theorem selectedHead_preserves_identity (current incoming selected : Head)
    (accepted : selectHead current incoming = .ok selected) :
    selected.identity = current.identity := by
  unfold selectHead at accepted
  split at accepted
  · rename_i owner
    simp only [sameStream, Bool.and_eq_true, beq_iff_eq] at owner
    split at accepted
    · cases accepted; rfl
    · split at accepted
      · split at accepted
        · cases accepted; rfl
        · contradiction
      · cases accepted
        exact owner.2.symm
  · contradiction

/-- Advance an existing imported database by its immutable Merkle frontier.
Objects and annotations become durable before the single root publication.
An interrupted copy leaves the previously published head readable; replay
finds already copied objects and resumes at the remaining frontier. -/
def advanceCopy (source : ReadView.View) (target : Database) : IO Head := do
  target.session.checkDurable
  let current ← target.head
  let selected ← IO.ofExcept (selectHead current source.head)
  if selected == current then return current
  target.session.stage fun staged =>
    for ref in selected.root do
      copyObjectStaged source.store source.annotations staged ref
  target.session.commitRoot applicationRoot current.root selected.root
    (some ⟨some current.encode, selected.encode⟩)
  let observed ← target.head
  unless observed == selected do throw (IO.userError "archive imported head read-back differs")
  pure observed

def publishView (source : ReadView.View) (destination : System.FilePath) : IO Unit :=
  publishCopy source.store source.annotations source.head destination

end Eggshell.DB.Archive
