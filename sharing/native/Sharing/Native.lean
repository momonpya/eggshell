module

public import Eggshell.AuthorityRoute
public import Eggshell.DB.Archive
public import Eggshell.DB.OrderedTable
public import Eggshell.DB.ReadView

@[expose] public section

namespace Eggshell.Sharing.Native
open Lean Eggshell.Plugin

def validName (name : String) : Bool :=
  !name.isEmpty && name.length ≤ 64 && name.toList.all fun c =>
    c.toNat < 128 && (c.isAlphanum || c == '-' || c == '_')

def checkName (name : String) : Except String Unit :=
  if validName name then .ok ()
  else .error "IDs must contain 1–64 ASCII letters, digits, hyphens or underscores"

def distinct : List String → Bool
  | [] => true
  | head :: tail => !tail.contains head && distinct tail

structure Settings where
  schema : Nat := 2
  project : String
  replica : String
  source : String
  exchange : String
  exchangeId : String
  deriving Repr, ToJson, FromJson

def Settings.validate (settings : Settings) : Except String Unit := do
  unless settings.schema == 2 do throw "unsupported native sharing schema"
  checkName settings.project
  checkName settings.replica
  checkName settings.exchangeId
  for raw in [settings.source, settings.exchange] do
    let path := System.FilePath.mk raw
    unless path.isAbsolute && !path.components.contains ".." do
      throw "native sharing paths must be absolute and contain no parent traversal"

def settingsPath (state : System.FilePath) : System.FilePath := state / "settings.json"
def memberDirectory (state : System.FilePath) : System.FilePath := state / "members"
def memberPath (state : System.FilePath) (peer : String) : System.FilePath := memberDirectory state / peer
def exchangeMarker (exchange : System.FilePath) : System.FilePath := exchange / ".eggshell-native-exchange.json"

def exchangeIdFrom (json : Json) : Except String String := do
  unless (← json.getObjValAs? Nat "schema") == 2 do throw "unsupported native exchange schema"
  let id ← json.getObjValAs? String "id"
  checkName id
  pure id

def readExchange (exchange : System.FilePath) : IO String := do
  let bytes ← FileSystem.boundedBytes (exchangeMarker exchange) 1024
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid exchange marker encoding")
  IO.ofExcept (Json.parse text >>= exchangeIdFrom)

def createExchange (exchange : System.FilePath) : IO String := do
  unless exchange.isAbsolute && (← exchange.isDir) do
    throw (IO.userError "exchange must be an existing absolute directory")
  FileSystem.rejectSymlinkAncestors exchange
  if (← FileSystem.symlinkMetadata? (exchangeMarker exchange)).isSome then
    throw (IO.userError "native exchange is already initialized")
  let id := Blake3.hex (← IO.getRandomBytes 32)
  FileSystem.atomicBytes (exchangeMarker exchange)
    (Json.mkObj [("schema", toJson (2 : Nat)), ("id", toJson id)]).compress.toUTF8
  pure id

def loadSettings (state : System.FilePath) : IO Settings := do
  let bytes ← FileSystem.boundedBytes (settingsPath state) 8192
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid native sharing settings encoding")
  let settings : Settings ← IO.ofExcept (Json.parse text >>= fromJson?)
  IO.ofExcept settings.validate
  pure settings

def overlaps (left right : System.FilePath) : Bool :=
  left.normalize.components.isPrefixOf right.normalize.components ||
    right.normalize.components.isPrefixOf left.normalize.components

def addMember (state : System.FilePath) (peer : String) : IO Unit := do
  IO.ofExcept (checkName peer)
  FileSystem.durableDirectory (memberDirectory state)
  FileSystem.immutableBytes (memberPath state peer) "eggshell.member.v1".toUTF8

def removeMember (state : System.FilePath) (peer : String) : IO Unit := do
  IO.ofExcept (checkName peer)
  let _ ← FileSystem.removeRegular (memberPath state peer).toString
  pure ()

def initReplica (state : System.FilePath) (settings : Settings) (peers : List String) : IO Unit := do
  IO.ofExcept settings.validate
  for peer in peers do IO.ofExcept (checkName peer)
  unless peers.contains settings.replica do throw (IO.userError "members must include this replica")
  unless distinct peers do throw (IO.userError "duplicate member ID")
  unless state.isAbsolute do throw (IO.userError "sharing state must be absolute")
  let source := System.FilePath.mk settings.source
  let exchange := System.FilePath.mk settings.exchange
  for path in [state, source, exchange] do FileSystem.rejectSymlinkAncestors path
  if overlaps state source || overlaps state exchange || overlaps source exchange then
    throw (IO.userError "state, source authority and exchange must be separate paths")
  let _ ← IndexedAuthority.require source
  unless (← readExchange exchange) == settings.exchangeId do
    throw (IO.userError "native exchange identity differs")
  if (← FileSystem.symlinkMetadata? (settingsPath state)).isSome then
    throw (IO.userError "native sharing replica is already initialized")
  FileSystem.durableDirectory state
  FileSystem.durableDirectory (state / "view")
  FileSystem.durableDirectory (memberDirectory state)
  for peer in peers do addMember state peer
  FileSystem.atomicBytes (settingsPath state) (toJson settings).compress.toUTF8

def withState (state : System.FilePath) (action : Settings → IO α) : IO α := do
  let settings ← loadSettings state
  let guardPath := state / "sync.guard"
  FileSystem.rejectSymlinkAncestors guardPath
  let guard ← IO.FS.Handle.mk guardPath .append
  FileSystem.privateFile guardPath
  unless ← guard.tryLock do throw (IO.userError "another native sync owns this replica; retry later")
  try action settings finally guard.unlock

def replicaAuthority (settings : Settings) (replica : String) : System.FilePath :=
  System.FilePath.mk settings.exchange / settings.project / replica

def viewAuthority (state : System.FilePath) (replica : String) : System.FilePath :=
  state / "view" / (replica ++ ".egg")

def cursorDirectory (state : System.FilePath) (lane authority : String) : System.FilePath :=
  state / "cursors" / lane / authority

def cursorPath (state : System.FilePath) (lane authority : String) (shard : Nat) : System.FilePath :=
  cursorDirectory state lane authority / (toString shard ++ ".json")

structure ChangeCursor where
  format : String := "eggshell.native-sharing-cursor.v1"
  authority : String
  route : String
  shard : Nat
  next : Nat
  deriving Repr, ToJson, FromJson, BEq, DecidableEq

def ChangeCursor.valid (cursor : ChangeCursor) : Bool :=
  cursor.format == "eggshell.native-sharing-cursor.v1" &&
    IndexedAuthority.validId cursor.authority && IndexedAuthority.validId cursor.route &&
    cursor.shard < AuthorityRoute.shardCount

def loadCursor (state : System.FilePath) (lane : String) (binding : AuthorityRoute.Binding)
    (head : DB.Head) : IO ChangeCursor := do
  IO.ofExcept (checkName lane)
  let path := cursorPath state lane binding.authority binding.shard
  if (← FileSystem.symlinkMetadata? path).isNone then
    return {authority := binding.authority, route := head.identity, shard := binding.shard, next := 0}
  let bytes ← FileSystem.boundedBytes path 4096
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid sharing cursor encoding")
  let cursor : ChangeCursor ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless cursor.valid && cursor.authority == binding.authority &&
      cursor.route == head.identity && cursor.shard == binding.shard do
    throw (IO.userError "sharing cursor belongs to another authority route")
  pure cursor

def saveCursor (state : System.FilePath) (lane : String) (cursor : ChangeCursor) : IO Unit := do
  IO.ofExcept (checkName lane)
  unless cursor.valid do throw (IO.userError "invalid sharing cursor")
  let directory := cursorDirectory state lane cursor.authority
  FileSystem.durableDirectory directory
  FileSystem.atomicBytes (cursorPath state lane cursor.authority cursor.shard)
    (toJson cursor).compress.toUTF8

def changePage : Nat := 32

theorem change_page_positive : 0 < changePage := by decide

theorem change_page_bounded : changePage ≤ 256 := by decide

def pageStop (next total : Nat) : Nat := min total (next + changePage)

theorem page_width_bounded (next total : Nat) : pageStop next total - next ≤ changePage := by
  have bounded := Nat.min_le_right total (next + changePage)
  simp only [pageStop]
  omega

def currentChange (current entry : AuthorityRoute.ChatHead) : Bool :=
  decide (current = entry)

theorem current_change_exact (current entry : AuthorityRoute.ChatHead) :
    currentChange current entry = true ↔ current = entry := by simp [currentChange]

theorem superseded_not_current (current entry : AuthorityRoute.ChatHead)
    (different : current ≠ entry) : currentChange current entry = false := by
  simp [currentChange, different]

def ensureAuthority (source destination : System.FilePath) : IO IndexedAuthority.Manifest := do
  let manifest ← IndexedAuthority.require source
  IndexedAuthority.install destination manifest

def headMatches (head : DB.Head) (notice : IndexedAuthority.HeadNotice) : Bool :=
  head.identity == notice.database && head.generation == notice.generation && head.root == notice.root

def readBindingText (view : DB.ReadView.View) (ref : Storage.ObjectRef) : IO String := do
  unless ref.bytes ≤ 65536 do throw (IO.userError "authority chat binding is too large")
  let some text := String.fromUTF8? (← DB.readRange view.store ref 0 ref.bytes) |
    throw (IO.userError "authority chat binding is not UTF-8")
  pure text

/-- A digest is routing only. The copied root must contain the exact authority
and session binding whose hash names this chat, so a valid database cannot be
relabeled into another authority or chat by changing filenames. -/
def validateBinding (authority : System.FilePath) (manifest : IndexedAuthority.Manifest)
    (notice : IndexedAuthority.HeadNotice) (view : DB.ReadView.View) : IO Unit := do
  let some ref ← view.get "authority-chat-binding.v1" |
    throw (IO.userError "native chat has no authority binding")
  let .record "eggshell.authority-chat-binding.v1" [source, session] ← view.store.get ref |
    throw (IO.userError "invalid native chat authority binding")
  unless (← readBindingText view source) == manifest.identity do
    throw (IO.userError "native chat belongs to another authority")
  let sessionName ← readBindingText view session
  let expected ← IO.ofExcept (IndexedAuthority.chatPath authority sessionName)
  unless expected == authority / "chats" / notice.chat do
    throw (IO.userError "native chat route differs from its bound session")

/-- Copy or advance one chat before publishing its small routing marker. The
fixed chat digest chooses local paths; no path supplied by another replica is
ever interpreted. -/
def syncChat (source destination : System.FilePath)
    (notice : IndexedAuthority.HeadNotice) : IO Bool := do
  let sourceManifest ← IndexedAuthority.require source
  unless notice.authority == sourceManifest.identity do
    throw (IO.userError "chat notice authority differs from its source")
  let before ← IndexedAuthority.readHead? destination notice.chat
  let sourceChat := source / "chats" / notice.chat
  let destinationChat := destination / "chats" / notice.chat
  DB.ReadView.withOpen sourceChat fun sourceView => do
    validateBinding source sourceManifest notice sourceView
    unless headMatches sourceView.head notice do
      throw (IO.userError "chat notice differs from its committed source database")
    if (← FileSystem.symlinkMetadata? (DB.Segment.manifestPath destinationChat)).isNone then
      DB.Archive.publishView sourceView destinationChat
    else
      DB.Database.withOpen destinationChat fun target => do
        let imported ← DB.Archive.advanceCopy sourceView target
        unless headMatches imported notice || imported.generation > notice.generation do
          throw (IO.userError "native chat import did not cover its notice")
  let published ← IndexedAuthority.publishHead destination notice
  pure (before != some published)

/-- Copy one derived route database after its chat databases.  Route records
contain immutable foreign references; the source chat remains the authority
checked by retrieval.  Archive selection proves that replay cannot roll a
destination shard back. -/
def syncRouteShardView (destination : System.FilePath)
    (manifest : IndexedAuthority.Manifest) (shard : Nat)
    (sourceView : DB.ReadView.View) : IO Bool := do
  let destinationRoute := AuthorityRoute.shardDirectory destination shard
  let before ← if (← FileSystem.regularMetadata? (DB.Segment.manifestPath destinationRoute)).isSome then
      some <$> DB.ReadView.withOpen destinationRoute (fun view => pure view.head)
    else pure none
  let binding ← AuthorityRoute.readBindingWith sourceView
  unless binding.authority == manifest.identity && binding.shard == shard do
    throw (IO.userError "shared route shard binding differs from its authority")
  let expected ← match before with
    | none => pure sourceView.head
    | some current => IO.ofExcept (DB.Archive.selectHead current sourceView.head)
  if before.isNone then
    DB.Archive.publishView sourceView destinationRoute
  else
    DB.Database.withOpen destinationRoute fun target => do
      let imported ← DB.Archive.advanceCopy sourceView target
      unless imported == expected do
        throw (IO.userError "shared route shard import selected another head")
  DB.ReadView.withOpen destinationRoute fun imported => do
    unless imported.head == expected do
      throw (IO.userError "shared route shard read-back differs")
    let copied ← AuthorityRoute.readBindingWith imported
    unless copied == binding do
      throw (IO.userError "shared route shard changed its binding")
  AuthorityRoute.activateShard destination shard
  pure (before != some expected)

def routeChangeCount (view : DB.ReadView.View) : IO Nat := do
  DB.counter view.store (← view.get AuthorityRoute.changeOrdinalKey)

def routeChange (view : DB.ReadView.View) (ordinal : Nat) : IO AuthorityRoute.ChatHead := do
  let root := DB.TableRoot.fromIndex (← view.get (DB.tableKey AuthorityRoute.changesTable))
  let some reference ← DB.OrderedTable.get view.store root ordinal |
    throw (IO.userError "authority route change log has a missing ordinal")
  let entry ← IO.ofExcept (AuthorityRoute.ChatHead.decode (← view.store.get reference))
  pure entry

def headNotice (entry : AuthorityRoute.ChatHead) : IndexedAuthority.HeadNotice := {
  authority := entry.authority
  chat := entry.chat
  database := entry.head.identity
  generation := entry.head.generation
  root := entry.head.root }

/-- Read at most `changePage` durable route changes per active shard.  The
cursor advances only after the referenced chat generation is present at the
destination.  The route snapshot is published only after every ordinal in
that snapshot has been copied, so a crash can repeat work but cannot expose a
route to an absent chat. -/
def streamRoute (state : System.FilePath) (lane : String) (source destination : System.FilePath)
    (manifest : IndexedAuthority.Manifest) (shard : Nat) : IO Nat := do
  let route := AuthorityRoute.shardDirectory source shard
  DB.ReadView.withOpen route fun sourceView => do
    let binding ← AuthorityRoute.readBindingWith sourceView
    unless binding.authority == manifest.identity && binding.shard == shard do
      throw (IO.userError "shared route shard binding differs from its authority")
    let total ← routeChangeCount sourceView
    let mut cursor ← loadCursor state lane binding sourceView.head
    unless cursor.next ≤ total do
      throw (IO.userError "sharing cursor exceeds the source change log")
    let stop := pageStop cursor.next total
    let mut changed := 0
    for ordinal in [cursor.next:stop] do
      let entry ← routeChange sourceView ordinal
      unless entry.authority == binding.authority &&
          AuthorityRoute.shardForChat entry.chat == binding.shard do
        throw (IO.userError "authority route change belongs to another shard")
      let some current ← AuthorityRoute.chatHeadWith sourceView.store sourceView.get entry.chat |
        throw (IO.userError "authority route change has no current chat head")
      unless current.authority == entry.authority && current.chat == entry.chat do
        throw (IO.userError "authority route current chat binding differs")
      -- Several corrections of one chat may accumulate while a replica is
      -- offline. Only the last head visible in this fixed route snapshot is
      -- required; older ordinals are durable ordering evidence, not a demand
      -- to reconstruct generations the source has already reclaimed.
      if currentChange current entry then
        if ← syncChat source destination (headNotice entry) then changed := changed + 1
      cursor := {cursor with next := ordinal + 1}
      saveCursor state lane cursor
    if cursor.next == total then
      let _ ← syncRouteShardView destination manifest shard sourceView
    pure changed

def streamHeads (state : System.FilePath) (lane : String)
    (source destination : System.FilePath) : IO Nat := do
  let sourceManifest ← IndexedAuthority.require source
  let installed ← ensureAuthority source destination
  unless installed == sourceManifest do throw (IO.userError "authority installation changed identity")
  let mut changed := 0
  for shard in ← AuthorityRoute.activeShards source do
    changed := changed + (← streamRoute state lane source destination sourceManifest shard)
  pure changed

structure Result where
  published : Nat := 0
  received : Nat := 0
  failed : Nat := 0
  errors : List String := []
  deriving ToJson

def Result.addError (result : Result) (message : String) : Result :=
  {result with
    failed := result.failed + 1
    errors := if result.errors.length < 32 then result.errors ++ [message] else result.errors}

def openMembers (state : System.FilePath) : IO FileSystem.DirectoryHandle := do
  let directory := memberDirectory state
  let handle ← FileSystem.openDirectory directory.toString
  pure handle

def validateMemberEntry (state : System.FilePath) (peer : String) : IO Unit := do
  IO.ofExcept (checkName peer)
  let bytes ← FileSystem.boundedBytes (memberPath state peer) 64
  unless bytes == "eggshell.member.v1".toUTF8 do
    throw (IO.userError "invalid member authorization entry")

/-- A sync is sequential and streaming. Client count and retained database
capacity have no fixed product limit; only the returned diagnostic sample is
bounded, so many failures cannot exhaust process memory. -/
def sync (state : System.FilePath) : IO Result := withState state fun settings => do
  let source := System.FilePath.mk settings.source
  let exchange := System.FilePath.mk settings.exchange
  unless (← readExchange exchange) == settings.exchangeId do
    throw (IO.userError "native exchange identity changed")
  let result ← IO.mkRef ({} : Result)
  try
    let count ← streamHeads state ("publish-" ++ settings.replica)
      source (replicaAuthority settings settings.replica)
    result.modify fun value => {value with published := count}
  catch error => result.modify (·.addError s!"publish: {error}")
  let members ← openMembers state
  let scan : IO Unit := do
    repeat
      let some peer ← FileSystem.nextDirectory members | break
      let valid ← try validateMemberEntry state peer; pure true
        catch error => result.modify (·.addError s!"member {peer}: {error}"); pure false
      if valid && peer != settings.replica then
        let remote := replicaAuthority settings peer
        if (← FileSystem.symlinkMetadata? (IndexedAuthority.manifestPath remote)).isSome then
          try
            let count ← streamHeads state ("receive-" ++ peer) remote (viewAuthority state peer)
            result.modify fun value => {value with received := value.received + count}
          catch error => result.modify (·.addError s!"receive {peer}: {error}")
  try scan
  finally FileSystem.closeDirectory members
  result.get

def peerNames (state : System.FilePath) (self : String) : IO (List String) := do
  let members ← openMembers state
  let mut peers := []
  try
    repeat
      let some peer ← FileSystem.nextDirectory members | break
      validateMemberEntry state peer
      if peer != self then peers := peer :: peers
  finally FileSystem.closeDirectory members
  pure peers.reverse

def memberCount (state : System.FilePath) : IO Nat := do
  let members ← openMembers state
  let mut count := 0
  try
    repeat
      let some peer ← FileSystem.nextDirectory members | break
      validateMemberEntry state peer
      count := count + 1
  finally FileSystem.closeDirectory members
  pure count

def engineConfig (state : System.FilePath) (settings : Settings) : IO String := do
  let others ← peerNames state settings.replica
  let names := "work" :: others.map ("shared_" ++ ·)
  pure ("default = \"shared\"\n[eggs]\nwork = \"" ++ settings.source ++ "\"\n" ++
    String.join (others.map fun peer =>
      s!"shared_{peer} = \"{viewAuthority state peer}\"\n") ++
    "[profiles.shared]\nread = [" ++
    ", ".intercalate (names.map fun name => "\"" ++ name ++ "\"") ++
    "]\nwrite = \"work\"\n")

def status (state : System.FilePath) : IO Json := do
  let settings ← loadSettings state
  let members ← memberCount state
  pure (Json.mkObj [
    ("schema", toJson settings.schema),
    ("project", toJson settings.project),
    ("replica", toJson settings.replica),
    ("source", toJson settings.source),
    ("member_count", toJson members)])

end Eggshell.Sharing.Native
