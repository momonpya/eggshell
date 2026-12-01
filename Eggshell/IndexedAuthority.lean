module
public import Eggshell.IndexedTurn
@[expose] public section

namespace Eggshell.Plugin.IndexedAuthority
open Lean

structure Manifest where
  format : String := "eggshell.authority.v1"
  identity : String
  deriving Repr, ToJson, FromJson, BEq, DecidableEq

def Manifest.valid (manifest : Manifest) : Bool :=
  manifest.format == "eggshell.authority.v1" && manifest.identity.length == 64 &&
    manifest.identity.toList.all (fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

def manifestPath (directory : System.FilePath) : System.FilePath := directory / "authority.json"

def directoryEmpty (directory : System.FilePath) : IO Bool := do
  let handle ← FileSystem.openDirectory directory.toString
  try pure (← FileSystem.nextDirectory handle).isNone
  finally FileSystem.closeDirectory handle

def read (directory : System.FilePath) : IO Manifest := do
  unless directory.isAbsolute do throw (IO.userError "indexed authority path must be absolute")
  let bytes ← FileSystem.boundedBytes (manifestPath directory) 1024
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid authority encoding")
  let manifest : Manifest ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless manifest.valid do
    throw (IO.userError "unsupported or invalid indexed authority")
  pure manifest

/-- Only explicit initialization creates the authority. Readers never create
one; no .egg shadow copy or project-wide writer lock is introduced. -/
def create (directory : System.FilePath) : IO Manifest := do
  unless directory.isAbsolute do throw (IO.userError "indexed authority path must be absolute")
  if (← FileSystem.symlinkMetadata? (manifestPath directory)).isSome then return ← read directory
  if (← FileSystem.symlinkMetadata? directory).isSome then
    FileSystem.rejectSymlinkAncestors directory
    unless ← directoryEmpty directory do
      throw (IO.userError "refusing to adopt a nonempty unmarked authority directory")
  FileSystem.durableDirectory directory
  let manifest : Manifest := {identity := Blake3.hex (← IO.getRandomBytes 32)}
  try FileSystem.immutableBytes (manifestPath directory) (toJson manifest).compress.toUTF8
  catch error =>
    -- A simultaneous initializer may have won atomic create-if-absent. Its
    -- checked manifest is authoritative; corrupt/nonexistent results still fail.
    if (← FileSystem.symlinkMetadata? (manifestPath directory)).isNone then throw error
  read directory

/-- Install an already authenticated authority identity into a new replica.
The manifest is immutable and can be replayed, but an occupied foreign
directory is never adopted. Graph data is transferred separately. -/
def install (directory : System.FilePath) (manifest : Manifest) : IO Manifest := do
  unless directory.isAbsolute do throw (IO.userError "indexed authority path must be absolute")
  unless manifest.valid do throw (IO.userError "invalid authority manifest")
  if (← FileSystem.symlinkMetadata? (manifestPath directory)).isSome then
    let observed ← read directory
    unless observed == manifest do throw (IO.userError "authority replica identity differs")
    return observed
  if (← FileSystem.symlinkMetadata? directory).isSome then
    FileSystem.rejectSymlinkAncestors directory
    unless ← directoryEmpty directory do
      throw (IO.userError "refusing to install an authority into a nonempty directory")
  FileSystem.durableDirectory directory
  FileSystem.immutableBytes (manifestPath directory) (toJson manifest).compress.toUTF8
  let observed ← read directory
  unless observed == manifest do throw (IO.userError "installed authority manifest differs")
  pure observed

def isIndexed (path : System.FilePath) : IO Bool := do
  match ← FileSystem.symlinkMetadata? path with
  | none => pure false
  | some metadata =>
    if metadata.type != .dir then return false
    let _ ← read path
    pure true

/-- A configured writer may create a missing authority, but never adopts or
rewrites an existing foreign path.  This is the only implicit creation used
by hooks, and it always creates the native indexed format. -/
def ensure (directory : System.FilePath) : IO Manifest := do
  if (← FileSystem.symlinkMetadata? directory).isSome then read directory
  else create directory

/-- Readers are side-effect free.  A missing or foreign source is an error,
so the production search path cannot fall back to a second storage engine. -/
def require (directory : System.FilePath) : IO Manifest := read directory

structure HeadNotice where
  format : String := "eggshell.authority-head.v1"
  authority : String
  chat : String
  database : String
  generation : Nat
  root : Option Storage.ObjectRef
  deriving Repr, ToJson, FromJson, BEq, DecidableEq

def validId (value : String) : Bool :=
  value.length == 64 && value.toList.all (fun c =>
    ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

def HeadNotice.valid (notice : HeadNotice) : Bool :=
  notice.format == "eggshell.authority-head.v1" && validId notice.authority &&
    validId notice.chat && validId notice.database && notice.root.all (·.valid)

def HeadNotice.sameOwner (left right : HeadNotice) : Bool :=
  left.authority == right.authority && left.chat == right.chat &&
    left.database == right.database

/-- A late marker cannot roll a chat back. Two different roots at one database
generation are a fork and fail closed rather than choosing by arrival order. -/
def HeadNotice.select (current incoming : HeadNotice) : Except String HeadNotice := do
  if current.valid && incoming.valid && current.sameOwner incoming then
    if incoming.generation < current.generation then pure current
    else if incoming.generation = current.generation then
      if incoming = current then pure current
      else throw "conflicting authority head at one generation"
    else pure incoming
  else throw "authority head owner differs"

theorem HeadNotice.select_idempotent (notice : HeadNotice) (valid : notice.valid = true) :
    notice.select notice = .ok notice := by
  simp [HeadNotice.select, valid, HeadNotice.sameOwner]
  rfl

theorem HeadNotice.selected_generation_never_decreases (current incoming selected : HeadNotice)
    (accepted : current.select incoming = .ok selected) :
    current.generation ≤ selected.generation := by
  unfold HeadNotice.select at accepted
  split at accepted
  · split at accepted
    · cases accepted; omega
    · split at accepted
      · split at accepted
        · cases accepted; omega
        · contradiction
      · cases accepted; omega
  · contradiction

def headDirectory (directory : System.FilePath) : System.FilePath := directory / "heads"

def headPathForChat (directory : System.FilePath) (chat : String) : System.FilePath :=
  headDirectory directory / (chat ++ ".json")

def readHeadPath (path : System.FilePath) : IO HeadNotice := do
  let bytes ← FileSystem.boundedBytes path 4096
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid authority head encoding")
  let notice : HeadNotice ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless notice.valid do throw (IO.userError "invalid authority head")
  pure notice

def readHead? (directory : System.FilePath) (chat : String) : IO (Option HeadNotice) := do
  unless validId chat do throw (IO.userError "invalid authority chat key")
  let path := headPathForChat directory chat
  if (← FileSystem.symlinkMetadata? path).isNone then return none
  some <$> readHeadPath path

/-- Publish a transferred per-chat head only after its native database is
durable. This is also the common monotone publication primitive for local
writes. -/
def publishHead (directory : System.FilePath) (notice : HeadNotice) : IO HeadNotice := do
  let authority ← read directory
  unless notice.valid && notice.authority == authority.identity do
    throw (IO.userError "authority head notice belongs to another authority")
  let path := headPathForChat directory notice.chat
  if let some previous ← readHead? directory notice.chat then
    let selected ← IO.ofExcept (previous.select notice)
    if selected == previous then return previous
  FileSystem.atomicBytes path (toJson notice).compress.toUTF8
  let observed ← readHeadPath path
  unless observed == notice do throw (IO.userError "authority head publication read-back differs")
  pure observed

def chatPath (directory : System.FilePath) (session : String) : Except String System.FilePath := do
  let safe ← safeSession session
  -- A uniform lower-case component avoids case/Unicode normalization aliases
  -- and OS filename-length limits. The DB also binds the exact session bytes.
  pure (directory / "chats" /
    Blake3.hex (Blake3.digest "eggshell.chat-path.v1".toUTF8 [safe.toUTF8]))

/-- Publish only the current chat head after its database commit. The marker is
small, rebuildable routing metadata; graph objects stay in the native database.
An unchanged replay performs no write. Different chats use different files and
therefore introduce no authority-wide writer lock. -/
def recordHead (directory : System.FilePath) (session : String) (head : DB.Head) : IO HeadNotice := do
  let authority ← read directory
  unless head.format == "eggshell.db.v6" && validId head.identity && head.root.all (·.valid) do
    throw (IO.userError "invalid committed database head")
  let chatPath ← IO.ofExcept (chatPath directory session)
  let some chat := chatPath.fileName | throw (IO.userError "authority chat path has no key")
  let notice : HeadNotice := {
    authority := authority.identity
    chat
    database := head.identity
    generation := head.generation
    root := head.root }
  unless notice.valid do throw (IO.userError "invalid authority head notice")
  publishHead directory notice

def withChat (directory : System.FilePath) (session : String) (action : DB.Database → IO α) : IO α := do
  let authority ← read directory
  DB.Database.withOpen (← IO.ofExcept (chatPath directory session)) fun db => do
    let snapshot ← db.snapshot
    let name := "authority-chat-binding.v1"
    let stored ← snapshot.get name
    unless stored.isSome || (snapshot.head.generation == 0 && snapshot.head.root.isNone) do
      throw (IO.userError "refusing to adopt an unbound chat database")
    let reference ← db.session.stage fun staged => do
      let identity ← DB.putBytes staged.store authority.identity.toUTF8
      let sessionRef ← DB.putBytes staged.store session.toUTF8
      let binding := Storage.Object.record "eggshell.authority-chat-binding.v1" [identity, sessionRef]
      -- Compare full immutable bytes even on a replayed authority binding.
      staged.store.put binding
    match stored with
    | some previous =>
        unless previous == reference do throw (IO.userError "chat database belongs to another authority or session")
    | none =>
        let tx ← (DB.Transaction.begin snapshot).set name (some reference)
        let _ ← tx.commit
        pure ()
    action db

/-- Maintenance validates an existing binding without retaining or rewriting
its objects. Opening a collector must not manufacture its own garbage. -/
def withExistingChat (directory : System.FilePath) (session identity : String)
    (action : DB.Database → IO α) : IO α := do
  let authority ← read directory
  unless authority.identity == identity do throw (IO.userError "maintenance authority was replaced")
  let path ← IO.ofExcept (chatPath directory session)
  let _ ← DB.Segment.readManifest path
  DB.Database.withOpen path fun db => do
    let writer := db.session.writer
    /- The binding and its children are already protected by the published
    application root.  Read them directly from the immutable object runs so
    maintenance validation does not mark the collector as a user operation
    and indefinitely postpone candidate collection. -/
    let store : Storage.ObjectStore := {db.objects.store with
      get := fun ref => do
        let some object ← db.session.findObject? ref |
          throw (IO.userError "immutable authority object is missing")
        pure object
      put := fun _ => throw (IO.userError "binding validation cannot write") }
    let head ← IO.ofExcept (DB.Head.fromManifest (← writer.manifest.get))
    unless (← writer.root DB.applicationRoot) == head.root do
      throw (IO.userError "application header differs from its retained index root")
    let some binding ← DB.get store head.root (DB.bits "authority-chat-binding.v1".toUTF8) |
      throw (IO.userError "missing authority binding")
    let .record "eggshell.authority-chat-binding.v1" [source, chat] ← store.get binding |
      throw (IO.userError "invalid authority binding")
    unless source.bytes == identity.toUTF8.size && chat.bytes == session.toUTF8.size do
      throw (IO.userError "authority binding length differs")
    unless (← DB.readRange store source 0 source.bytes) == identity.toUTF8 &&
        (← DB.readRange store chat 0 chat.bytes) == session.toUTF8 do
      throw (IO.userError "authority binding differs")
    action db

theorem chat_path_uses_validated_session (directory : System.FilePath) (session safe : String)
    (accepted : safeSession session = .ok safe) :
    chatPath directory session = .ok (directory / "chats" /
      Blake3.hex (Blake3.digest "eggshell.chat-path.v1".toUTF8 [safe.toUTF8])) := by
  simp [chatPath, accepted]
  rfl

/-- Equal lookup identifiers cannot authorize different bound sources in the
checked immutable image. This uses object equality, not digest injectivity. -/
theorem binding_sources_unique (image : DB.StoredMeaning.Image)
    (ref storedIdentity storedSession expectedIdentity expectedSession : Storage.ObjectRef)
    (stored : DB.StoredMeaning.At image ref
      (.record "eggshell.authority-chat-binding.v1" [storedIdentity, storedSession]))
    (checked : DB.StoredMeaning.At image ref
      (.record "eggshell.authority-chat-binding.v1" [expectedIdentity, expectedSession])) :
    storedIdentity = expectedIdentity ∧ storedSession = expectedSession := by
  have dependencies := (Storage.Object.record.inj (DB.StoredMeaning.at_unique stored checked)).2
  simpa using dependencies

end Eggshell.Plugin.IndexedAuthority
