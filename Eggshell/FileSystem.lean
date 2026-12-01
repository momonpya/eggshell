module

public import Std

@[expose] public section

namespace Eggshell.FileSystem

def privateFile (path : System.FilePath) : IO Unit :=
  IO.setAccessRights path {
    user := { read := true, write := true }, group := {}, other := {} }

def privateDirectory (path : System.FilePath) : IO Unit := do
  IO.FS.createDirAll path
  IO.setAccessRights path {
    user := { read := true, write := true, execution := true }, group := {}, other := {} }

/-- Permission and device failures are not evidence that a file is absent. -/
def symlinkMetadata? (path : System.FilePath) : IO (Option IO.FS.Metadata) := do
  try pure (some (← path.symlinkMetadata))
  catch error => match error with
    | .noFileOrDirectory .. => pure none
    | _ => throw error

def rejectSymlinkAncestors (path : System.FilePath) : IO Unit := do
  let rec visit : Nat → System.FilePath → IO Unit
    | 0, _ => throw (IO.userError s!"authority path is too deep: {path}")
    | fuel + 1, current => do
        if let some metadata ← symlinkMetadata? current then
          if metadata.type == .symlink then
            throw (IO.userError s!"authority path traverses a symbolic link: {current}")
        match current.parent with
        | some parent => if parent == current then pure () else visit fuel parent
        | none => pure ()
  visit (path.toString.length + 1) path.normalize

def regularMetadata? (path : System.FilePath) : IO (Option IO.FS.Metadata) := do
  rejectSymlinkAncestors path
  match ← symlinkMetadata? path with
  | none => pure none
  | some metadata =>
      if metadata.type == .file then pure (some metadata)
      else throw (IO.userError s!"Eggshell authority is not a regular file: {path}")

end Eggshell.FileSystem

namespace Eggshell.FileSystem

def lockPath (path : System.FilePath) : System.FilePath :=
  .mk (path.toString ++ ".guard")

/-- Contention is a scheduling result. This form never waits or retries. -/
def withLockOr (path : System.FilePath) (busy : IO α) (action : IO α) : IO α := do
  rejectSymlinkAncestors path
  let guard := lockPath path
  rejectSymlinkAncestors guard
  if let some parent := guard.parent then
    if !(← parent.pathExists) then privateDirectory parent
  let handle ← IO.FS.Handle.mk guard .append
  privateFile guard
  if !(← handle.tryLock) then return ← busy
  try action
  finally handle.unlock

/-- Serialize a short cross-process metadata transition. The kernel releases
the lock if its process is cancelled or dies; the outer hook supervisor owns
the operation deadline, so normal contention is not converted into an
arbitrary internal timeout. Data-plane authority writers use `Packed.Session`
instead of this lock. -/
def withLock (path : System.FilePath) (action : IO α) : IO α := do
  rejectSymlinkAncestors path
  let guard := lockPath path
  rejectSymlinkAncestors guard
  if let some parent := guard.parent then
    if !(← parent.pathExists) then privateDirectory parent
  let handle ← IO.FS.Handle.mk guard .append
  privateFile guard
  handle.lock
  try action
  finally handle.unlock

/-- OS identity is a validation witness, never a portable memory key. -/
structure ReadVersion where
  stamp : String
  bytes : Nat
  deriving Repr, DecidableEq, BEq

/-- A regular, no-symlink file descriptor. The OS adapter owns its lifetime;
reads use explicit offsets and share neither a cursor nor a global lock. -/
opaque ReadHandle : Type
@[extern "eggshell_read_open"] opaque openRead (path : @& String) : IO ReadHandle
@[extern "eggshell_read_version"] opaque readVersion (handle : @& ReadHandle) : IO ReadVersion
@[extern "eggshell_read_page"] opaque readPage (handle : @& ReadHandle)
    (offset : UInt64) (count : USize) : IO ByteArray

/-- An unbuffered, regular-file descriptor for the exclusively owned writer.
The OS adapter checks the expected EOF before writing at explicit offsets.
An IO failure cannot leave a stdio buffer to flush after ownership ends. -/
opaque AppendHandle : Type
@[extern "eggshell_append_open"] opaque openAppend (path : @& String) : IO AppendHandle
@[extern "eggshell_append_write"] opaque appendAt (handle : @& AppendHandle)
    (offset : UInt64) (bytes : @& ByteArray) : IO Unit
@[extern "eggshell_append_sync"] opaque syncAppend (handle : @& AppendHandle) : IO Unit
@[extern "eggshell_append_close"] opaque closeAppend (handle : @& AppendHandle) : IO Unit

/-- Non-waiting advisory reader-cohort guards on securely opened files.
The OS releases these locks on descriptor close, including process death. -/
@[extern "eggshell_read_try_lock"] opaque tryReadLock (handle : @& ReadHandle)
    (exclusive : Bool) : IO Bool
@[extern "eggshell_read_unlock"] opaque unlockRead (handle : @& ReadHandle) : IO Unit

/-- Streaming directory traversal. Unlike `readDir`, this retains neither the
complete inventory nor one entry per client. Names are local routing data. -/
opaque DirectoryHandle : Type
@[extern "eggshell_directory_open"] opaque openDirectory (path : @& String) : IO DirectoryHandle
@[extern "eggshell_directory_next"] opaque nextDirectory (handle : @& DirectoryHandle) : IO (Option String)
@[extern "eggshell_directory_close"] opaque closeDirectory (handle : @& DirectoryHandle) : IO Unit

/-- unlinkat + parent fsync through no-follow directory descriptors. Missing
files are an idempotent success only for already-published retirement work. -/
@[extern "eggshell_remove_regular"] opaque removeRegular (path : @& String) : IO Bool
/-- Durable hard link between regular files through no-follow directory
descriptors. An existing destination is accepted only for the same inode.
Payload bytes are never copied; the OS retains them until the last owner. -/
@[extern "eggshell_link_regular"] opaque linkRegular (source destination : @& String) : IO Bool
/-- Shrink to the caller's committed boundary iff the descriptor still has the
expected EOF, then fsync. The caller must hold exclusive writer ownership. -/
@[extern "eggshell_append_truncate"] opaque truncateAppend (handle : @& AppendHandle)
    (expectedEnd retainedEnd : UInt64) : IO Unit

/-- The complete bytes must come from the still-current file object. -/
def stableRead (before after current : ReadVersion) (bytes : Nat) : Bool :=
  decide (before = after) && decide (after = current) && decide (bytes = current.bytes)

theorem stable_read_identity {before after current : ReadVersion} {bytes : Nat}
    (accepted : stableRead before after current bytes = true) :
    before = after ∧ after = current ∧ bytes = current.bytes := by
  simpa [stableRead, and_assoc] using accepted

theorem replaced_read_rejected {before after current : ReadVersion} (bytes : Nat)
    (replaced : after ≠ current) : stableRead before after current bytes = false := by
  simp [stableRead, replaced]

theorem mutated_read_rejected {before after current : ReadVersion} (bytes : Nat)
    (mutated : before ≠ after) : stableRead before after current bytes = false := by
  simp [stableRead, mutated]

/-- Native filesystem primitive: Lean does not expose POSIX fsync. -/
@[extern "eggshell_sync_path"] opaque syncPath (path : @& String)
    (directory : Bool) : IO Unit

def directoryWithin : Nat → System.FilePath → IO Unit
  | 0, _ => throw (IO.userError "directory ancestor traversal did not terminate")
  | fuel + 1, path => do
    FileSystem.rejectSymlinkAncestors path
    let existed ← path.isDir
    if !existed then
      if let some parent := path.parent then
        if parent != path && !(← parent.isDir) then directoryWithin fuel parent
      FileSystem.privateDirectory path
      syncPath path.toString true
      if let some parent := path.parent then syncPath parent.toString true

def durableDirectory (path : System.FilePath) : IO Unit :=
  directoryWithin (path.toString.length + 1) path.normalize

def atomicBytes (path : System.FilePath) (bytes : ByteArray) : IO Unit := do
  FileSystem.rejectSymlinkAncestors path
  let parent := path.parent.getD "."
  durableDirectory parent
  let temp := parent / s!".egg-tmp-{← IO.Process.getPID}-{← IO.monoNanosNow}"
  FileSystem.rejectSymlinkAncestors temp
  if (← FileSystem.symlinkMetadata? temp).isSome then
    throw (IO.userError "temporary path collision")
  try
    let handle ← IO.FS.Handle.mk temp .write
    FileSystem.privateFile temp
    handle.write bytes
    handle.flush
    syncPath temp.toString false
    IO.FS.rename temp path
    syncPath parent.toString true
  finally
    if (← FileSystem.symlinkMetadata? temp).isSome then IO.FS.removeFile temp

def boundedBytes (path : System.FilePath) (limit : Nat) : IO ByteArray := do
  let some metadata ← FileSystem.regularMetadata? path |
    throw (IO.userError s!"missing storage object: {path}")
  if metadata.byteSize.toNat > limit then throw (IO.userError "storage object exceeds byte budget")
  let handle ← IO.FS.Handle.mk path .read
  let mut bytes := ByteArray.empty
  repeat
    let part ← handle.read (min 65536 (limit + 1 - bytes.size)).toUSize
    if part.isEmpty then break
    bytes := bytes ++ part
    if bytes.size > limit then throw (IO.userError "storage object grew beyond byte budget")
  pure bytes

/-- Atomic create-if-absent: concurrent publishers can agree on existing bytes,
but cannot overwrite them after a failed existence check. -/
def immutableBytes (path : System.FilePath) (bytes : ByteArray) : IO Unit := do
  FileSystem.rejectSymlinkAncestors path
  let parent := path.parent.getD "."
  durableDirectory parent
  let temp := parent / s!".egg-object-{← IO.Process.getPID}-{← IO.monoNanosNow}"
  if (← FileSystem.symlinkMetadata? temp).isSome then throw (IO.userError "temporary path collision")
  try
    let handle ← IO.FS.Handle.mk temp .write
    FileSystem.privateFile temp
    handle.write bytes
    handle.flush
    syncPath temp.toString false
    try IO.FS.hardLink temp path
    catch error =>
      match error with
      | .alreadyExists .. =>
        unless (← boundedBytes path bytes.size) == bytes do
          throw (IO.userError "immutable object collision or concurrent replacement")
      | _ => throw error
    syncPath parent.toString true
  finally
    if (← FileSystem.symlinkMetadata? temp).isSome then IO.FS.removeFile temp

end Eggshell.FileSystem
