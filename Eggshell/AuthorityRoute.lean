module

public import Eggshell.IndexedAuthority
public import Eggshell.DB.ReadView
public import Eggshell.DB.IndexedNomination
public import Eggshell.DB.NativeSubwork
public import Eggshell.DB.RootCatalog
public import Eggshell.DB.ShardedOrdered
public import Eggshell.DB.ShardedChatOrder

@[expose] public section
namespace Eggshell.Plugin.AuthorityRoute

open Lean Storage DB

/-- Route partitions bound query fanout independently of the number of chats.
The value is a physical layout parameter, not a client or corpus limit.  A
future layout generation may add partitions without changing stored graph
identity. -/
def shardCount : Nat := 64

def shardForChat (chat : String) : Nat :=
  let digest := Blake3.digest "eggshell.authority-route-shard.v1".toUTF8 [chat.toUTF8]
  Nat.mod (digest.get! 0).toNat shardCount

theorem shardForChat_lt (chat : String) : shardForChat chat < shardCount := by
  unfold shardForChat shardCount
  exact Nat.mod_lt _ (by decide)

def routeRoot (authority : System.FilePath) : System.FilePath := authority / "route-v3"

def shardDirectory (authority : System.FilePath) (shard : Nat) : System.FilePath :=
  routeRoot authority / toString shard

def activeShardDirectory (authority : System.FilePath) : System.FilePath :=
  routeRoot authority / "active"

def activeShardPath (authority : System.FilePath) (shard : Nat) : System.FilePath :=
  activeShardDirectory authority / toString shard

def activateShard (authority : System.FilePath) (shard : Nat) : IO Unit := do
  unless shard < shardCount do throw (IO.userError "authority route shard is outside its layout")
  FileSystem.immutableBytes (activeShardPath authority shard) "eggshell-active-route-v1".toUTF8

/-- The active set grows monotonically with immutable one-byte-scale markers.
Concurrent chat publishers never rewrite a shared bitmap or acquire an
authority-wide lock. Directory streaming retains no per-chat inventory. -/
def activeShards (authority : System.FilePath) : IO (List Nat) := do
  let directory := activeShardDirectory authority
  let some metadata ← FileSystem.symlinkMetadata? directory | return []
  unless metadata.type == .dir do throw (IO.userError "active route catalog is not a directory")
  let handle ← FileSystem.openDirectory directory.toString
  let mut shards := []
  try
    repeat
      let some name ← FileSystem.nextDirectory handle | break
      let some shard := name.toNat? |
        throw (IO.userError "invalid active route shard marker")
      unless shard < shardCount do throw (IO.userError "active route shard marker is outside its layout")
      let bytes ← FileSystem.boundedBytes (directory / name) 64
      unless bytes == "eggshell-active-route-v1".toUTF8 do
        throw (IO.userError "invalid active route shard marker")
      shards := shard :: shards
  finally FileSystem.closeDirectory handle
  pure (shards.eraseDups.mergeSort (· ≤ ·))

theorem active_shard_bound (shard : Nat) (accepted : shard < shardCount) :
    shard < shardCount := accepted

def bindingKey : String := "authority-route-binding.v1"
def chatHeadsTable : String := "authority-route-chat-heads.v1"
def chatIdentitiesTable : String := "authority-route-chat-identities.v2"
def ownersTable : String := "authority-route-owners.v2"
def populationKey : String := "authority-route-population.v1"
def changeOrdinalKey : String := "authority-route-next-change-ordinal.v1"
def changesTable : String := "authority-route-changes.v1"
def subworkOrdinalKey : String := "authority-route-next-subwork-ordinal.v1"
def subworksTable : String := "authority-route-subworks.v1"
def routedAllTable : String := "authority-route-all.v1"

structure Binding where
  format : String := "eggshell.authority-route-binding.v1"
  authority : String
  shard : Nat
  shards : Nat := shardCount
  deriving Repr, ToJson, FromJson, BEq, DecidableEq

def Binding.valid (binding : Binding) : Bool :=
  binding.format == "eggshell.authority-route-binding.v1" &&
    IndexedAuthority.validId binding.authority && binding.shards == shardCount &&
    binding.shard < binding.shards

def Binding.encode (binding : Binding) : Object :=
  .record (toJson binding).compress []

def Binding.decode (object : Object) : Except String Binding := do
  let .record metadata [] := object | throw "invalid authority route binding"
  let binding : Binding ← Json.parse metadata >>= fromJson?
  unless binding.valid do throw "unsupported authority route binding"
  pure binding

structure ChatHead where
  format : String := "eggshell.authority-route-chat.v2"
  authority : String
  chat : String
  head : Head
  owners : Option TableRoot
  roots : Option TableRoot
  deriving ToJson, FromJson, BEq, DecidableEq

def ChatHead.valid (entry : ChatHead) : Bool :=
  entry.format == "eggshell.authority-route-chat.v2" &&
    IndexedAuthority.validId entry.authority && IndexedAuthority.validId entry.chat &&
    entry.head.format == "eggshell.db.v6" && IndexedAuthority.validId entry.head.identity &&
    entry.head.root.all ObjectRef.valid

/-- The route depends on the source state that can change search meaning, not
on unrelated keys sharing the same physical database generation.  Table roots
are Merkle commitments, so equality covers every row without enumerating it. -/
def ChatHead.matchesSearchState (entry : ChatHead) (head : Head)
    (owners roots : Option TableRoot) : Bool :=
  decide (entry.head.identity = head.identity ∧ entry.owners = owners ∧ entry.roots = roots)

theorem ChatHead.matches_published_state (entry : ChatHead) :
    entry.matchesSearchState entry.head entry.owners entry.roots = true := by
  simp [ChatHead.matchesSearchState]

def ChatHead.encode (entry : ChatHead) : Object :=
  -- Chat roots are foreign immutable references.  They are data in this
  -- routing record, never dependencies in the route shard's object graph.
  .record (toJson entry).compress []

def ChatHead.decode (object : Object) : Except String ChatHead := do
  let .record metadata [] := object | throw "invalid authority route chat head"
  let entry : ChatHead ← Json.parse metadata >>= fromJson?
  unless entry.valid do throw "unsupported authority route chat head"
  pure entry

def ChatHead.select (current incoming : ChatHead) : Except String ChatHead := do
  if current.authority = incoming.authority && current.chat = incoming.chat &&
      current.head.identity = incoming.head.identity then
    if incoming.head.generation < current.head.generation then .ok current
    else if incoming.head.generation == current.head.generation then
      if incoming = current then .ok current
      else .error "conflicting authority route chat head at one generation"
    else .ok incoming
  else .error "authority route chat owner differs"

theorem ChatHead.select_idempotent (entry : ChatHead) : entry.select entry = .ok entry := by
  simp [ChatHead.select]

theorem ChatHead.selected_generation_never_decreases (current incoming selected : ChatHead)
    (accepted : current.select incoming = .ok selected) :
    current.head.generation ≤ selected.head.generation := by
  unfold ChatHead.select at accepted
  split at accepted <;> try contradiction
  split at accepted
  · cases accepted; omega
  · split at accepted
    · split at accepted <;> try contradiction
      cases accepted; omega
    · cases accepted; omega

structure Owner where
  format : String := "eggshell.authority-route-owner.v2"
  authority : String
  chat : String
  owner : ObjectRef
  sourceOrdinal : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Owner.valid (entry : Owner) : Bool :=
  entry.format == "eggshell.authority-route-owner.v2" &&
    IndexedAuthority.validId entry.authority && IndexedAuthority.validId entry.chat && entry.owner.valid

def Owner.encode (entry : Owner) : Object := .record (toJson entry).compress []

def Owner.decode (object : Object) : Except String Owner := do
  let .record metadata [] := object | throw "invalid authority route owner"
  let entry : Owner ← Json.parse metadata >>= fromJson?
  unless entry.valid do throw "unsupported authority route owner"
  pure entry

def ownerKey (chat : String) (owner : ObjectRef) : String :=
  (toJson ("authority-route-owner.v2", chat, owner)).compress

def allKey (chat : String) (owner : ObjectRef) : String :=
  (toJson ("authority-route-all.v1", chat, owner)).compress

def routedOwnerTermsTable (route : ObjectRef) : String :=
  (toJson ("authority-route-owner-terms.v1", route.id)).compress

def routedOwnerSurfacesTable (route : ObjectRef) : String :=
  (toJson ("authority-route-owner-work-surfaces.v1", route.id)).compress

def subworkScope (canonical : ObjectRef) : String :=
  (toJson ("authority-route-subwork-postings.v1", canonical)).compress

mutual

/-- Compute the native content address of a resident Value without writing it.
This is a lookup key only; a positive route still reopens its source and
checks the native witness. -/
def valueReference : Value → Except String ObjectRef
  | .atom bytes => do
      let payload ← bytesReference Packed.blockBytes bytes
      pure (GraphCodec.ValueFrame.atom payload).encode.reference
  | .apply operator refs => do
      let arguments ← refsReference refs
      pure (GraphCodec.ValueFrame.apply operator arguments).encode.reference

def refsReference : Refs → Except String ObjectRef
  | .nil => pure GraphCodec.RefFrame.nil.encode.reference
  | .semantic value tail => do
      let head ← valueReference value
      let rest ← refsReference tail
      pure (GraphCodec.RefFrame.cons .semantic head rest).encode.reference
  | .exact value tail => do
      let head ← valueReference value
      let rest ← refsReference tail
      pure (GraphCodec.RefFrame.cons .exact head rest).encode.reference

end

theorem refsReference_nil :
    refsReference .nil = .ok GraphCodec.RefFrame.nil.encode.reference := rfl

theorem valueReference_atom (bytes : ByteArray) (payload : ObjectRef)
    (found : bytesReference Packed.blockBytes bytes = .ok payload) :
    valueReference (.atom bytes) = .ok (GraphCodec.ValueFrame.atom payload).encode.reference := by
  unfold valueReference
  rw [found]
  rfl

structure Subwork where
  format : String := "eggshell.authority-route-subwork.v1"
  authority : String
  chat : String
  parent : ObjectRef
  canonical : ObjectRef
  ordinal : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Subwork.valid (entry : Subwork) : Bool :=
  entry.format == "eggshell.authority-route-subwork.v1" &&
    IndexedAuthority.validId entry.authority && IndexedAuthority.validId entry.chat &&
    entry.parent.valid && entry.canonical.valid

def Subwork.encode (entry : Subwork) : Object := .record (toJson entry).compress []

def Subwork.decode (object : Object) : Except String Subwork := do
  let .record metadata [] := object | throw "invalid authority route subwork"
  let entry : Subwork ← Json.parse metadata >>= fromJson?
  unless entry.valid do throw "unsupported authority route subwork"
  pure entry

def copyBytes (source target : ObjectStore) (reference : ObjectRef) : IO ObjectRef := do
  let cursor ← IO.mkRef (rangeCursor reference 0 reference.bytes)
  let copied ← target.ingestFrom fun requested => do
    repeat
      let page ← source.readPage (← cursor.get) requested.toNat 64
      cursor.set page.next
      if !page.data.isEmpty || page.complete then return page.data
  unless copied == reference do
    throw (IO.userError "authority route byte copy changed its content address")
  pure copied

def foldTable (snapshot : DB.Snapshot) (table : String) (initial : α)
    (step : α → ObjectRef → IO α) : IO α := do
  let mut state := initial
  let mut cursor := Cursor.begin (← snapshot.tableRoot table)
  while !cursor.todo.isEmpty do
    let page ← rows snapshot.db.objects.store cursor
    for value in page.values do state ← step state value
    cursor := page.next
  pure state

/-- Add one already-committed native owner to its authority partition.  The
owner's term and Work-surface directories are traversed once; neither its
Outcome body nor any older owner is read.  Population, frequencies, routing
postings and owner membership are committed together. -/
def addOwner (source : DB.Snapshot) (authority chat : String)
    (tx : DB.Transaction) (owner : ObjectRef) : IO DB.Transaction := do
  if (← tx.tableGet ownersTable (ownerKey chat owner)).isSome then return tx
  unless (← source.tableGet "owners" owner.id).isSome do
    throw (IO.userError "authority route owner is absent from the committed chat")
  let some sourceOrdinalRef ← source.get (MemoryIndex.ordinalKey owner) |
    throw (IO.userError "authority route owner lacks its source ordinal")
  let sourceOrdinal ← counter source.db.objects.store (some sourceOrdinalRef)
  let entry : Owner := {authority, chat, owner, sourceOrdinal}
  unless entry.valid do
    throw (IO.userError s!"invalid authority route owner: format={entry.format}, authority={authority}, chat={chat}, owner={owner.id}")
  let route ← tx.base.db.objects.store.put entry.encode
  let mut next ← tx.tableSet ownersTable (ownerKey chat owner) (some route)
  next ← foldTable source ("owner-terms:" ++ owner.id) next fun current term => do
    let copied ← copyBytes source.db.objects.store current.base.db.objects.store term
    let count ← current.count (MemoryIndex.frequencyKey copied)
    let current ← current.setCount (MemoryIndex.frequencyKey copied) (count + 1)
    current.tableSet (routedOwnerTermsTable route) copied.id (some copied)
  next ← foldTable source (MemoryIndex.ownerSurfacesTable owner .work) next fun current surface => do
    let copied ← copyBytes source.db.objects.store current.base.db.objects.store surface
    let current ← ShardedChatOrder.set current
      (MemoryIndex.workSurfaceTable copied) chat sourceOrdinal (some route)
    current.tableSet (routedOwnerSurfacesTable route) copied.id (some copied)
  next.setCount populationKey ((← next.count populationKey) + 1)

/-- Remove one routed owner using the route's own compact term/surface
directories.  Retraction does not reopen an Outcome and does not require an
old source snapshot whose physical pages may already have been reclaimed. -/
def removeOwner (authority chat : String) (tx : DB.Transaction)
    (owner : ObjectRef) : IO DB.Transaction := do
  let some route ← tx.tableGet ownersTable (ownerKey chat owner) | return tx
  let entry ← IO.ofExcept (Owner.decode (← tx.base.db.objects.store.get route))
  unless entry.authority == authority && entry.chat == chat && entry.owner == owner do
    throw (IO.userError "authority route retraction owner binding differs")
  let mut next := tx
  next ← foldTable tx.base (routedOwnerTermsTable route) next fun current term => do
    let count ← current.count (MemoryIndex.frequencyKey term)
    unless count > 0 do
      throw (IO.userError "authority route retraction found an inconsistent term frequency")
    current.setCount (MemoryIndex.frequencyKey term) (count - 1)
  next ← foldTable tx.base (routedOwnerSurfacesTable route) next fun current surface =>
    ShardedChatOrder.set current (MemoryIndex.workSurfaceTable surface)
      chat entry.sourceOrdinal none
  let population ← next.count populationKey
  unless population > 0 do
    throw (IO.userError "authority route retraction found an inconsistent population")
  next ← next.set (tableKey (routedOwnerTermsTable route)) none
  next ← next.set (tableKey (routedOwnerSurfacesTable route)) none
  -- The two-level index removes an empty chat/posting tree entirely; no
  -- tombstone rank or route-global counter remains reachable.
  next ← next.tableSet ownersTable (ownerKey chat owner) none
  next.setCount populationKey (population - 1)

/-- Route a validated All's literal children.  The route is nomination only:
the source chat still checks catalog membership, All validity and exact
structural equality before a positive subwork answer.  Stale postings can
therefore cost IO but cannot authorize reuse. -/
def addAll (source : DB.Snapshot) (authority chat : String)
    (tx : DB.Transaction) (parent : ObjectRef) : IO DB.Transaction := do
  if (← tx.tableGet routedAllTable (allKey chat parent)).isSome then return tx
  let assessment ← NativeAll.assessWith source.db.objects.store source.get
    source.head.identity parent
  let mut next := tx
  if assessment.accepted == some true then
    let header ← NativeChildren.loadHeader source.db.objects.store parent
    let mut cursor := header.children
    repeat
      match ← NativeStream.load source.db.objects.store cursor with
      | .nil => break
      | .cons authorityTag child tail _ =>
          unless authorityTag == .semantic do
            throw (IO.userError "routed All contains a non-Semantic child")
          let some canonical ← StructuralIntern.lookupWith source.db.objects.store source.get
              ⟨.value, child⟩ |
            throw (IO.userError "routed All child lacks its structural index")
          let memberKey := (toJson (chat, parent, canonical)).compress
          if (← next.tableGet subworksTable memberKey).isNone then
            let ordinal ← next.count subworkOrdinalKey
            let entry : Subwork := {authority, chat, parent, canonical, ordinal}
            unless entry.valid do throw (IO.userError "invalid authority route subwork")
            let reference ← next.base.db.objects.store.put entry.encode
            next ← next.tableSet subworksTable memberKey (some reference)
            next ← next.setCount (MemoryIndex.ordinalKey reference) ordinal
            next ← ShardedOrdered.set next (subworkScope canonical) ordinal (some reference)
            next ← next.setCount subworkOrdinalKey (ordinal + 1)
          cursor := tail
  let marker ← next.base.db.objects.store.put
    (.record (toJson ("eggshell.authority-route-all.v1", chat, parent)).compress [])
  next.tableSet routedAllTable (allKey chat parent) (some marker)

def readBinding (snapshot : DB.Snapshot) : IO Binding := do
  let some reference ← snapshot.get bindingKey |
    throw (IO.userError "authority route shard has no binding")
  IO.ofExcept (Binding.decode (← snapshot.db.objects.store.get reference))

def ensureBinding (db : DB.Database) (authority : String) (shard : Nat) : IO DB.Snapshot := do
  let snapshot ← db.snapshot
  if let some reference ← snapshot.get bindingKey then
    let observed ← IO.ofExcept (Binding.decode (← db.objects.store.get reference))
    unless observed == ({authority, shard} : Binding) do
      throw (IO.userError "authority route shard binding differs")
    return snapshot
  unless snapshot.head.generation == 0 && snapshot.head.root.isNone do
    throw (IO.userError "refusing to adopt an unbound authority route shard")
  let binding : Binding := {authority, shard}
  unless binding.valid do throw (IO.userError "invalid authority route shard binding")
  let reference ← db.objects.store.put binding.encode
  let tx ← (DB.Transaction.begin snapshot).set bindingKey (some reference)
  tx.commit

/-- A busy partition is a scheduling result, never a wait.  The caller keeps
its durable save queue entry and retries; no hook blocks behind another chat. -/
def withShard (directory : System.FilePath) (authority : String) (shard : Nat)
    (action : DB.Database → IO α) : IO α := do
  unless shard < shardCount do throw (IO.userError "authority route shard is outside its layout")
  activateShard directory shard
  DB.Database.withOpenOr (shardDirectory directory shard)
    (throw (IO.userError "authority route shard busy; durable chat save remains queued")) fun db => do
      let _ ← ensureBinding db authority shard
      action db

/-- Publish one chat generation and every owner completed by this save in one
partition transaction.  Replaying after a crash is idempotent.  A route head
never advances until all supplied owners and their statistics are present. -/
def publish (directory : System.FilePath) (session : String) (source : DB.Database)
    (owners : List ObjectRef) (parents : List ObjectRef := [])
    (removed : List ObjectRef := []) : IO ChatHead := do
  let manifest ← IndexedAuthority.read directory
  let path ← IO.ofExcept (IndexedAuthority.chatPath directory session)
  let some chat := path.fileName | throw (IO.userError "authority route chat has no key")
  unless source.directory == path do throw (IO.userError "authority route source path differs")
  let sourceSnapshot ← source.snapshot
  let incoming : ChatHead := {
    authority := manifest.identity
    chat
    head := sourceSnapshot.head
    owners := ← sourceSnapshot.tableRoot "owners"
    roots := ← sourceSnapshot.tableRoot RootCatalog.members }
  unless incoming.valid do throw (IO.userError "invalid authority route chat head")
  withShard directory manifest.identity (shardForChat chat) fun route => do
    let snapshot ← route.snapshot
    let mut changed := true
    if let some previousRef ← snapshot.tableGet chatHeadsTable chat then
      let previous ← IO.ofExcept (ChatHead.decode (← route.objects.store.get previousRef))
      let selected ← IO.ofExcept (previous.select incoming)
      -- An older durable retry cannot apply either additions or removals to a
      -- newer partition. Exact replay continues through idempotent mutations.
      if decide (selected = previous) && decide (selected ≠ incoming) then return previous
      changed := decide (previous ≠ incoming)
    let mut tx := (DB.Transaction.begin snapshot).buffer
    for owner in removed.eraseDups do tx ← removeOwner manifest.identity chat tx owner
    for owner in owners.eraseDups do tx ← addOwner sourceSnapshot manifest.identity chat tx owner
    for parent in parents.eraseDups do tx ← addAll sourceSnapshot manifest.identity chat tx parent
    let reference ← route.objects.store.put incoming.encode
    tx ← tx.tableSet chatHeadsTable chat (some reference)
    if let some existing ← tx.tableGet chatIdentitiesTable incoming.head.identity then
      let entry ← IO.ofExcept (ChatHead.decode (← route.objects.store.get existing))
      unless entry.authority == incoming.authority && entry.chat == incoming.chat do
        throw (IO.userError "authority route database identity names another chat")
    tx ← tx.tableSet chatIdentitiesTable incoming.head.identity (some reference)
    if changed then
      let ordinal ← tx.count changeOrdinalKey
      tx ← OrderedTable.set tx changesTable ordinal (some reference)
      tx ← tx.setCount changeOrdinalKey (ordinal + 1)
    let _ ← tx.commit
    pure incoming

/-- Every logical route change receives exactly one fresh ordinal in the same
transaction as the new chat head. Exact replay leaves the ordinal unchanged;
the ordered table therefore serves as a durable synchronization cursor. -/
theorem next_change_advances (ordinal : Nat) : ordinal < ordinal + 1 := by omega

structure Reader where
  authorityDirectory : System.FilePath
  directory : System.FilePath
  authorityOrdinal : Nat
  authority : String
  shard : Nat
  head : Head
  population : Nat
  deriving BEq, DecidableEq

structure Slot where
  authorityDirectory : System.FilePath
  authorityOrdinal : Nat
  authority : String
  shard : Nat
  head : Option Head
  population : Nat
  deriving BEq, DecidableEq

structure Inventory where
  slots : List Slot
  readers : List Reader
  deriving BEq, DecidableEq

def readBindingWith (view : ReadView.View) : IO Binding := do
  let some reference ← view.get bindingKey |
    throw (IO.userError "authority route shard has no binding")
  IO.ofExcept (Binding.decode (← view.store.get reference))

/-- Capture only immutable active-shard markers, then the corresponding route
heads. A shard activated concurrently belongs to the next request; a marker
published before an empty/busy shard is retained as an explicit absent slot. -/
def capture (directories : List System.FilePath) (spend : IO Unit := pure ()) : IO Inventory := do
  let mut slots : List Slot := []
  let mut readers : List Reader := []
  for (authorityDirectory, authorityOrdinal) in directories.eraseDups.zipIdx do
    spend
    let manifest ← IndexedAuthority.read authorityDirectory
    for shard in ← activeShards authorityDirectory do
      spend
      let directory := shardDirectory authorityDirectory shard
      if (← FileSystem.regularMetadata? (Segment.manifestPath directory)).isNone then
        slots := (⟨authorityDirectory, authorityOrdinal, manifest.identity, shard, none, 0⟩ : Slot) :: slots
      else
        let reader ← ReadView.withOpen directory fun view => do
          let binding ← readBindingWith view
          unless binding.authority == manifest.identity && binding.shard == shard do
            throw (IO.userError "authority route shard binding differs")
          let population ← counter view.store (← view.get populationKey)
          pure (⟨authorityDirectory, directory, authorityOrdinal,
            manifest.identity, shard, view.head, population⟩ : Reader)
        slots := (⟨authorityDirectory, authorityOrdinal, manifest.identity, shard,
          some reader.head, reader.population⟩ : Slot) :: slots
        readers := reader :: readers
  pure ⟨slots.reverse, readers.reverse⟩

def Inventory.check (before after : Inventory) : Except String Unit :=
  if before.slots = after.slots then .ok ()
  else .error "indexed search unresolved: authority route generation changed"

theorem Inventory.check_exact (before after : Inventory) :
    before.check after = .ok () ↔ before.slots = after.slots := by
  simp [Inventory.check]

def Reader.accepts (reader : Reader) (live : ReadView.View) : Bool :=
  decide (live.head = reader.head)

def Reader.read (reader : Reader) (action : ReadView.View → IO α) : IO α :=
  ReadView.withOpen reader.directory fun live => do
    -- A short-lived epoch guard protects exactly the physical generation that
    -- it opens.  Never combine that store with an older logical root: logical
    -- collection may already have removed an object reachable only from that
    -- root.  The caller retries the whole request from a fresh route snapshot.
    unless reader.accepts live do
      throw (IO.userError "indexed search unresolved: authority route snapshot advanced")
    action live

theorem Reader.accepts_exact (reader : Reader) (live : ReadView.View)
    (accepted : reader.accepts live = true) : live.head = reader.head := by
  exact of_decide_eq_true accepted

def validate (inventory : Inventory) (spend : IO Unit := pure ()) : IO Unit := do
  -- Every callback must still open the exact captured generation.  A change
  -- causes the bounded outer retry to restart the complete query; no result is
  -- assembled from pages belonging to different route generations.
  for reader in inventory.readers do
    spend
    reader.read fun _ => pure ()

def chatHeadWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (chat : String) : IO (Option ChatHead) := do
  let some reference ← tableLookupWith store getKey chatHeadsTable (bits chat.toUTF8) | return none
  some <$> IO.ofExcept (ChatHead.decode (← store.get reference))

def Reader.chatHead (reader : Reader) (chat : String) : IO (Option ChatHead) :=
  reader.read fun view => chatHeadWith view.store view.get chat

def Reader.chatHeadIdentity (reader : Reader) (identity : String) : IO (Option ChatHead) :=
  reader.read fun view => do
    let some reference ← tableLookupWith view.store view.get chatIdentitiesTable
        (bits identity.toUTF8) | return none
    let entry ← IO.ofExcept (ChatHead.decode (← view.store.get reference))
    unless entry.head.identity == identity && entry.authority == reader.authority &&
        shardForChat entry.chat == reader.shard do
      throw (IO.userError "authority route database identity binding differs")
    pure (some entry)

def Inventory.population (inventory : Inventory) : Nat :=
  (inventory.readers.map (fun reader => reader.population)).sum

theorem Inventory.population_exact (inventory : Inventory) :
    inventory.population = (inventory.readers.map (fun reader => reader.population)).sum := rfl

structure Candidate where
  authorityDirectory : System.FilePath
  authorityOrdinal : Nat
  authority : String
  chat : String
  route : ChatHead
  owner : ObjectRef
  sourceOrdinal : Nat
  deriving BEq, DecidableEq

def candidateWith (reader : Reader) (view : ReadView.View) (reference : ObjectRef) : IO Candidate := do
  let owner ← IO.ofExcept (Owner.decode (← view.store.get reference))
  unless owner.authority == reader.authority && shardForChat owner.chat == reader.shard do
    throw (IO.userError "authority route owner belongs to another partition")
  let some current ← chatHeadWith view.store view.get owner.chat |
    throw (IO.userError "authority route owner has no current chat head")
  unless current.authority == reader.authority && current.chat == owner.chat do
    throw (IO.userError "authority route owner chat binding differs")
  pure ⟨reader.authorityDirectory, reader.authorityOrdinal, reader.authority, owner.chat, current,
    owner.owner, owner.sourceOrdinal⟩

structure SubworkCandidate where
  authorityDirectory : System.FilePath
  authorityOrdinal : Nat
  authority : String
  chat : String
  route : ChatHead
  parent : ObjectRef
  deriving BEq, DecidableEq

def subworkCandidateWith (reader : Reader) (view : ReadView.View)
    (canonical reference : ObjectRef) : IO SubworkCandidate := do
  let entry ← IO.ofExcept (Subwork.decode (← view.store.get reference))
  unless entry.authority == reader.authority && entry.canonical == canonical &&
      shardForChat entry.chat == reader.shard do
    throw (IO.userError "authority route subwork belongs to another partition")
  let some current ← chatHeadWith view.store view.get entry.chat |
    throw (IO.userError "authority route subwork has no current chat head")
  pure ⟨reader.authorityDirectory, reader.authorityOrdinal,
    reader.authority, entry.chat, current, entry.parent⟩

end Eggshell.Plugin.AuthorityRoute
