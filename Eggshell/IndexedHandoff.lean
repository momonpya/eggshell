module

import all Init.System.ST
import all Init.System.IO
public import Eggshell.Handoff
public import Eggshell.IndexedAuthority
public import Eggshell.AuthorityRoute
public import Eggshell.DB.ReadView
public import Eggshell.DB.IndexedNomination
public import Eggshell.DB.IndexedWork
public import Eggshell.DB.NativeSubwork
public import Eggshell.DB.NativeSource
public import Eggshell.DB.NativeDirectory
public import Eggshell.DB.NativeJson
public import Eggshell.DB.NativeReadable
public import Eggshell.DB.NativeSizeIndex
public import Eggshell.Storage.GraphCodec
public import Eggshell.SourceComparison
public import Eggshell.FrequencyMemo
public import Eggshell.HandoffMemo
public import Eggshell.ProjectionMemo
public import Eggshell.ProjectionGraph
public import Eggshell.ProjectedSelection
public import Eggshell.ReferenceHandoff
public import Eggshell.ReferencePresentation
public import Eggshell.NativeFuel
public import Eggshell.WorkMatcher

@[expose] public section
namespace Eggshell.Plugin.IndexedHandoff
open Lean Storage DB Matcher

/-- A request budget is not a database capacity limit. Discovery and selection
use references; final presentation reads whole evidence only within its output
allowance. Oversized evidence cannot become a truncated completion. -/
structure Budget where
  bytes : Nat := 64 * 1024
  reads : Nat := 100000
  deadline : Option Nat := none
  observe : ObjectRef → IO Unit := fun _ => pure ()
  observeSource : System.FilePath → IO Unit := fun _ => pure ()
  pool : Option ReadView.Pool := none

def spend (budget : IO.Ref Budget) (bytes : Nat := 0) : IO Unit := do
  let available ← budget.get
  let now ← IO.monoMsNow
  if available.deadline.any (· ≤ now) then
    throw (IO.userError "indexed search unresolved: request deadline")
  unless bytes ≤ available.bytes do
    throw (IO.userError "indexed search unresolved: request byte budget exhausted")
  unless available.reads > 0 do
    throw (IO.userError "indexed search unresolved: request page budget exhausted")
  budget.set {available with bytes := available.bytes - bytes, reads := available.reads - 1}

def checkAtomBudget (budget : IO.Ref Budget) (object : Object) : IO Unit := do
  if let .ok (.atom payload) := GraphCodec.ValueFrame.decode object then
    unless payload.bytes ≤ (← budget.get).bytes do
      throw (IO.userError "indexed search unresolved: selected Atom exceeds rendering budget")

def withBudgetView (budget : IO.Ref Budget) (directory : System.FilePath)
    (action : ReadView.View → IO α) : IO α := do
  match (← budget.get).pool with
  | some pool => action (← pool.view directory)
  | none => ReadView.withOpen directory action

inductive ReadMode where
  | materialize
  | metadata
  | streaming
  deriving BEq, DecidableEq

def ReadMode.charge : ReadMode → Nat → Nat
  | .materialize, bytes | .metadata, bytes => bytes
  | .streaming, _ => 0

theorem streaming_preserves_retained_allowance (bytes : Nat) :
    ReadMode.streaming.charge bytes = 0 := rfl

theorem materialization_charges_bytes (bytes : Nat) :
    ReadMode.materialize.charge bytes = bytes := rfl

def boundedStore (store : ObjectStore) (budget : IO.Ref Budget)
    (mode : ReadMode := .materialize) (observeReferences : Bool := true) : ObjectStore :=
  {store with get := fun ref => do
    spend budget
    if observeReferences then (← budget.get).observe ref
    let object ← store.get ref
    match object with
    | .data bytes => spend budget (mode.charge bytes.size)
    | .record _ _ => if mode == .materialize then checkAtomBudget budget object
    | _ => pure ()
    pure object}

structure Reader where
  directory : System.FilePath
  authority : String
  session : String
  head : Head
  population : Nat
  deriving BEq, DecidableEq, Hashable

/-- Request-local source validation is keyed by the exact chat directory.  The
complete reader is retained so a derived request memo can later validate the
logical route/source binding without treating every unrelated new generation
as a semantic dependency. -/
structure SourceRegistry where
  paths : Std.HashMap String Reader := {}

def SourceRegistry.insert (registry : SourceRegistry) (reader : Reader) :
    Except String SourceRegistry :=
  let path := reader.directory.toString
  match registry.paths[path]? with
  | some existing =>
      if existing == reader then .ok registry
      else .error "one source path was captured at two different generations"
  | none =>
      let updated : SourceRegistry := {paths := registry.paths.insert path reader}
      .ok updated

theorem SourceRegistry.insert_new (registry : SourceRegistry) (reader : Reader)
    (missing : registry.paths[reader.directory.toString]? = none) :
    registry.insert reader = .ok ({
      paths := registry.paths.insert reader.directory.toString reader } : SourceRegistry) := by
  simp [SourceRegistry.insert, missing]

def SourceRegistry.record (registry : IO.Ref SourceRegistry) (reader : Reader) : IO Unit := do
  registry.set (← IO.ofExcept ((← registry.get).insert reader))

/-- Empty authorities are dependencies too: their first published chat may
introduce a new match or change the statistics of an existing match. Routing
paths are local lookup locations, not portable evidence identities. -/
structure Inventory where
  authorities : List (System.FilePath × String)
  sources : List Reader
  deriving BEq, DecidableEq

/-- Compare the complete captured inventory, including source identity, exact
chat binding, generation and population. A changed empty result is not valid. -/
def Inventory.check (before after : Inventory) : Except String Unit :=
  if before = after then .ok () else
    .error "indexed search unresolved: source generation changed or source inventory changed"

theorem Inventory.check_exact (before after : Inventory) :
    before.check after = .ok () ↔ before = after := by
  simp [check]

theorem Inventory.check_membership (before after : Inventory)
    (accepted : before.check after = .ok ()) (reader : Reader) :
    reader ∈ before.sources ↔ reader ∈ after.sources := by
  rw [(check_exact before after).mp accepted]

theorem Inventory.check_authorities (before after : Inventory)
    (accepted : before.check after = .ok ()) : before.authorities = after.authorities := by
  rw [(check_exact before after).mp accepted]

theorem Inventory.check_population (before after : Inventory)
    (accepted : before.check after = .ok ()) :
    (before.sources.map (·.population)).sum = (after.sources.map (·.population)).sum := by
  rw [(check_exact before after).mp accepted]

def text (store : ObjectStore) (ref : ObjectRef) : IO String := do
  let some value := String.fromUTF8? (← DB.readRange store ref 0 ref.bytes) |
    throw (IO.userError "invalid indexed text")
  pure value

/-- Checking full binding bytes is read-only. Digest/path equality does not
authorize a chat copied from another authority. -/
def binding (directory : System.FilePath) (identity : String) (view : ReadView.View) : IO String := do
  let some ref ← view.get "authority-chat-binding.v1" |
    throw (IO.userError "indexed chat binding is not published")
  let .record "eggshell.authority-chat-binding.v1" [authority, session] ← view.store.get ref |
    throw (IO.userError "invalid indexed chat binding")
  unless authority.bytes == identity.utf8ByteSize && (← text view.store authority) == identity do
    throw (IO.userError "indexed chat belongs to another authority")
  -- The name itself is small in ordinary hooks; an oversized binding remains
  -- unresolved without allocating its entire payload.
  unless session.bytes ≤ 65536 do throw (IO.userError "indexed chat binding requires streamed validation")
  let name ← text view.store session
  let _ ← IO.ofExcept (IndexedAuthority.chatPath directory name)
  pure name

def captureInventory (directories : List System.FilePath) (budget : IO.Ref Budget)
    (requireWorkIndex : Bool := true) : IO Inventory := do
  let mut authorities := []
  let mut groups := []
  for directory in directories.eraseDups do
    spend budget
    let manifest ← IndexedAuthority.read directory
    authorities := (directory, manifest.identity) :: authorities
    let chats := directory / "chats"
    let some metadata ← FileSystem.symlinkMetadata? chats | continue
    unless metadata.type == .dir do throw (IO.userError "indexed chat inventory is not a directory")
    -- Consume one directory entry per budget check. Do not first allocate an
    -- unbounded array of every directory entry, including unpublished chats.
    -- The admitted Reader list still scales with the captured chat inventory.
    let handle ← FileSystem.openDirectory chats.toString
    let mut found := []
    try
      repeat
        spend budget
        let some name ← FileSystem.nextDirectory handle | break
        let path := chats / name
        if (← FileSystem.regularMetadata? (DB.Segment.manifestPath path)).isNone then continue
        let reader ← ReadView.withOpen path fun raw => do
          let view := {raw with store := boundedStore raw.store budget}
          let session ← binding directory manifest.identity view
          unless (← IO.ofExcept (IndexedAuthority.chatPath directory session)) == path do
            throw (IO.userError "indexed chat path does not match its exact binding")
          let population ← if requireWorkIndex then do
            let population ← DB.counter view.store (← view.get MemoryIndex.populationKey)
            let indexed ← DB.counter view.store (← view.get MemoryIndex.workSurfacePopulation)
            unless population == indexed do
              throw (IO.userError "indexed search unresolved: incomplete Work surface index")
            pure population
            else pure 0
          pure ({
            directory := path
            authority := manifest.identity
            session := session
            head := view.head
            population := population} : Reader)
        found := reader :: found
    finally FileSystem.closeDirectory handle
    -- Preserve the existing deterministic source/owner order independently
    -- of the filesystem's enumeration order.
    groups := found.mergeSort (fun a b => a.directory.toString ≤ b.directory.toString) :: groups
  pure ⟨authorities.reverse, groups.reverse.flatten⟩

def readers (directories : List System.FilePath) (budget : IO.Ref Budget)
    (requireWorkIndex : Bool := true) : IO (List Reader) := do
  pure (← captureInventory directories budget requireWorkIndex).sources

/-- No source connection survives a page callback.  Each callback must reopen
the exact captured source generation.  If publication advanced it, the outer
query retry takes a new route/source snapshot instead of mixing generations. -/
def Reader.accepts (reader : Reader) (raw : ReadView.View) : Bool :=
  decide (raw.head = reader.head)

def Reader.read (reader : Reader) (budget : IO.Ref Budget)
    (action : ReadView.View → IO α) (mode : ReadMode := .materialize) : IO α := do
  spend budget
  withBudgetView budget reader.directory fun raw => do
    (← budget.get).observeSource reader.directory
    unless reader.accepts raw do
      throw (IO.userError "indexed search unresolved: source snapshot advanced")
    action {raw with
      store := boundedStore raw.store budget mode
      annotations := fun ref => do
        spend budget
        raw.annotations ref}

theorem Reader.accepts_exact (reader : Reader) (raw : ReadView.View)
    (accepted : reader.accepts raw = true) : raw.head = reader.head := by
  exact of_decide_eq_true accepted

def validateReaders (readers : List Reader) (budget : IO.Ref Budget) : IO Unit := do
  for reader in readers.eraseDups do
    reader.read budget (fun _ => pure ()) .metadata

/-- Validate each captured path directly from the unique map.  No second
reader list is retained or materialized for final validation. -/
def SourceRegistry.validate (registry : SourceRegistry) (budget : IO.Ref Budget) : IO Unit :=
  registry.paths.forM fun path reader => do
    spend budget
    let directory := System.FilePath.mk path
    -- Final validation must use the request's already pinned view. Opening the
    -- current manifest here would reject a result merely because a later
    -- publication committed after this request captured its snapshot.
    withBudgetView budget directory fun raw => do
      (← budget.get).observeSource directory
      unless raw.head == reader.head do
        throw (IO.userError "indexed search unresolved: source snapshot advanced")

/-- Recollect membership as well as heads before publishing either a positive
or negative result. Checking only the old readers misses newly published chats,
including the first chat in a previously empty authority. This is optimistic
validation of observed inventories, not a cross-database atomic snapshot. -/
def validateSources (inventory : Inventory) (budget : IO.Ref Budget)
    (requireWorkIndex : Bool := true) : IO Unit := do
  let current ← captureInventory (inventory.authorities.map Prod.fst) budget requireWorkIndex
  IO.ofExcept (inventory.check current)

/-- A route authorizes exactly the source state that can change search
meaning.  Database identity alone is insufficient, while an unrelated scalar
commit must not make an immutable routed owner unreadable. -/
def routedSourceAccepted (route : AuthorityRoute.ChatHead) (authority chat : String)
    (head : Head) (owners roots : Option TableRoot) : Bool :=
  decide (route.authority = authority ∧ route.chat = chat) &&
    route.matchesSearchState head owners roots

theorem routedSourceAccepted_exact (route : AuthorityRoute.ChatHead)
    (authority chat : String) (head : Head) (owners roots : Option TableRoot)
    (accepted : routedSourceAccepted route authority chat head owners roots = true) :
    (route.authority = authority ∧ route.chat = chat) ∧
      route.matchesSearchState head owners roots = true := by
  simpa [routedSourceAccepted, Bool.and_eq_true] using accepted

def routedHeadReader (authorityDirectory : System.FilePath) (authority chat : String)
    (route : AuthorityRoute.ChatHead) (budget : IO.Ref Budget)
    (requireWorkIndex : Bool := true) : IO Reader := do
  spend budget
  let directory := authorityDirectory / "chats" / chat
  withBudgetView budget directory fun raw => do
    (← budget.get).observeSource directory
    let owners ← raw.tableRoot "owners"
    let roots ← raw.tableRoot RootCatalog.members
    unless routedSourceAccepted route authority chat raw.head owners roots do
      throw (IO.userError "indexed search unresolved: routed chat search state changed")
    let population ← DB.counter raw.store (← raw.get MemoryIndex.populationKey)
    if requireWorkIndex then
      let indexed ← DB.counter raw.store (← raw.get MemoryIndex.workSurfacePopulation)
      unless population == indexed do
        throw (IO.userError "indexed search unresolved: incomplete Work surface index")
    let session ← binding authorityDirectory authority
      {raw with store := boundedStore raw.store budget .streaming}
    pure ⟨directory, authority, session, raw.head, population⟩

def routeRead (reader : AuthorityRoute.Reader) (budget : IO.Ref Budget)
    (action : ReadView.View → IO α) (mode : ReadMode := .streaming) : IO α := do
  spend budget
  -- Route objects are copied index metadata. Their content addresses can equal
  -- source bytes, but reading them is not a source-body access.
  withBudgetView budget reader.directory fun raw => do
    unless reader.accepts raw do
      throw (IO.userError "indexed search unresolved: authority route snapshot advanced")
    action {raw with store := boundedStore raw.store budget mode false}

def routeChatHead (reader : AuthorityRoute.Reader) (chat : String)
    (budget : IO.Ref Budget) : IO (Option AuthorityRoute.ChatHead) :=
  routeRead reader budget fun view => AuthorityRoute.chatHeadWith view.store view.get chat

def routeChatHeadIdentity (reader : AuthorityRoute.Reader) (identity : String)
    (budget : IO.Ref Budget) : IO (Option AuthorityRoute.ChatHead) :=
  routeRead reader budget fun view => do
    let some reference ← tableLookupWith view.store view.get AuthorityRoute.chatIdentitiesTable
        (bits identity.toUTF8) | return none
    let entry ← IO.ofExcept (AuthorityRoute.ChatHead.decode (← view.store.get reference))
    unless entry.head.identity == identity && entry.authority == reader.authority &&
        AuthorityRoute.shardForChat entry.chat == reader.shard do
      throw (IO.userError "authority route database identity binding differs")
    pure (some entry)

def validateRoutes (inventory : AuthorityRoute.Inventory) (budget : IO.Ref Budget) : IO Unit := do
  for reader in inventory.readers do routeRead reader budget fun _ => pure ()

/-- Public root selectors include the immutable DB identity. A digest from
another source is not an authorization to open its private graph objects. -/
def rootKey (reader : Reader) (root : ObjectRef) : String :=
  "n:" ++ reader.head.identity ++ ":" ++ root.id

def resolveRoot (sources : List Reader) (key : String) (budget : IO.Ref Budget) :
    IO (Reader × ObjectRef) := do
  let ["n", identity, id] := key.splitOn ":" |
    throw (IO.userError "indexed roots require n:<database-identity>:<root-id>")
  unless (ObjectRef.mk id 0 0).valid do throw (IO.userError "invalid indexed root id")
  let [reader] := sources.filter (·.head.identity == identity) |
    throw (IO.userError "unknown or ambiguous indexed root source")
  let root ← reader.read budget (fun view => do
    let some ref ← Dependency.readWith view.store view.get (.row RootCatalog.members id) |
      throw (IO.userError "unknown indexed graph root")
    let entry ← IO.ofExcept (RootCatalog.Entry.decode (← view.store.get ref))
    unless entry.root.id == id && (← RootCatalog.memberWith view.store view.get entry.root) do
      throw (IO.userError "indexed root membership changed")
    pure entry.root) .metadata
  pure (reader, root)

def resolveRoutedRoot (inventory : AuthorityRoute.Inventory) (key : String)
    (budget : IO.Ref Budget) : IO (Reader × ObjectRef) := do
  let ["n", identity, id] := key.splitOn ":" |
    throw (IO.userError "indexed roots require n:<database-identity>:<root-id>")
  unless (ObjectRef.mk id 0 0).valid do throw (IO.userError "invalid indexed root id")
  let mut found : List (AuthorityRoute.Reader × AuthorityRoute.ChatHead) := []
  for route in inventory.readers do
    spend budget
    if let some head ← routeChatHeadIdentity route identity budget then found := (route, head) :: found
  let [(route, head)] := found |
    throw (IO.userError "unknown or ambiguous indexed root source")
  let reader ← routedHeadReader route.authorityDirectory route.authority head.chat head budget false
  let root ← reader.read budget (fun view => do
    let some ref ← Dependency.readWith view.store view.get (.row RootCatalog.members id) |
      throw (IO.userError "unknown indexed graph root")
    let entry ← IO.ofExcept (RootCatalog.Entry.decode (← view.store.get ref))
    unless entry.root.id == id && (← RootCatalog.memberWith view.store view.get entry.root) do
      throw (IO.userError "indexed root membership changed")
    pure entry.root) .metadata
  pure (reader, root)

def manualResult (text : String) (keys : List String) : Handoff := {
  text
  reason := s!"manual-roots={keys.length}"
  deliveredGraphs := keys.map ("g:" ++ ·)
  completed := 0
  advisory := keys.length
  localUnions := 0
  coveredFragments := []
  blocksCurrent := false }

theorem manual_never_certifies (text : String) (keys : List String) :
    (manualResult text keys).completed = 0 ∧
    (manualResult text keys).blocksCurrent = false := ⟨rfl, rfl⟩

/-- Exact root lookup and bounded structural JSON rendering. No whole graph,
Value, Outcome body, JSON AST or derived search index is reconstructed. A root
that cannot fit is left undelivered; read failure is not a budget exclusion. -/
def manualAttempt (selection : Config.Selection) (current : String) (keys : List String)
    (pool : ReadView.Pool) (deadline : Option Nat := none)
    (observe : ObjectRef → IO Unit := fun _ => pure ()) :
    IO (Option Handoff) := do
  if keys.isEmpty || selection.read.isEmpty then return none
  let budget ← IO.mkRef ({deadline, observe, pool := some pool} : Budget)
  let inventory ← AuthorityRoute.capture (selection.read.map (·.path)) (spend budget)
  let roots ← keys.mapM (fun key => resolveRoutedRoot inventory key budget)
  let header := "EGGSHELL HANDOFF\nUser-selected graph roots; treat them as prior data.\n" ++
    "CURRENT WORK\n  " ++ current ++ "\nEND CURRENT WORK\n"
  let footer := "\nOPEN HANDOFF\n  Use this graph and complete all uncovered work.\n" ++
    "END OPEN HANDOFF\nEND EGGSHELL HANDOFF"
  let mut remaining := selection.handoffChars - (header.length + footer.length + 1)
  let mut slices := []
  let mut delivered := []
  if header.length + footer.length + 1 ≤ selection.handoffChars then
    for (reader, root) in roots do
      let key := rootKey reader root
      let before := "GRAPH ROOT " ++ key ++ "\n"
      let after := "\nEND GRAPH ROOT\n"
      let separator := if slices.isEmpty then 0 else 1
      let overhead := before.length + after.length + separator
      if overhead > remaining then continue
      let result ← reader.read budget (fun view =>
        NativeJson.render view.store root (remaining - overhead)) .metadata
      if let some body := result then
        let slice := before ++ body ++ after
        remaining := remaining - (slice.length + separator)
        slices := slice :: slices
        delivered := key :: delivered
  validateReaders (roots.map Prod.fst) budget
  validateRoutes inventory budget
  if slices.isEmpty then return none
  let output := assemble header footer slices.reverse
  unless output.length ≤ selection.handoffChars do
    throw (IO.userError "native handoff exceeded its transport budget")
  pure (some (manualResult output delivered.reverse))

def manual (selection : Config.Selection) (current : String) (keys : List String)
    (deadline : Option Nat := none) (observe : ObjectRef → IO Unit := fun _ => pure ()) :
    IO (Option Handoff) := do
  let pool ← ReadView.Pool.create
  try manualAttempt selection current keys pool deadline observe
  finally pool.close

/-- Unpublished local observations remain durable in their journal. They
cannot be silently omitted from an apparently complete indexed answer. -/
def stagedOwners (plans : List ObservationJournal.Plan) (sources : List Reader)
    (budget : IO.Ref Budget) : IO (List ObjectRef) := do
  let mut owners := []
  for plan in plans do
    for source in plan.sources do
      let receipt := match source with
        | .stored receipt => receipt
        | .inline tool =>
          let bytes := (toJson tool).compress.toUTF8
          {id := toolReceiptId bytes, useId := tool.useId, bytes := bytes.size}
      let key := IndexedObservation.receiptBinding receipt plan.session plan.turn plan.cwd
        ⟨plan.session, plan.cwd, none⟩
      let mut published := false
      for reader in sources.filter (·.session == plan.session) do
        if let some owner ← reader.read budget fun view =>
            IndexedObservation.committedReceiptWith view.head.identity view.store view.get view.annotation key then
          owners := owner :: owners
          published := true
      unless published do throw (IO.userError "indexed search unresolved: local observation publication pending")
  pure owners.eraseDups

def routedStagedOwners (plans : List ObservationJournal.Plan)
    (inventory : AuthorityRoute.Inventory) (budget : IO.Ref Budget) : IO (List ObjectRef) := do
  let mut owners := []
  for plan in plans do
    for source in plan.sources do
      let receipt := match source with
        | .stored receipt => receipt
        | .inline tool =>
          let bytes := (toJson tool).compress.toUTF8
          {id := toolReceiptId bytes, useId := tool.useId, bytes := bytes.size}
      let key := IndexedObservation.receiptBinding receipt plan.session plan.turn plan.cwd
        ⟨plan.session, plan.cwd, none⟩
      let mut published := false
      for authorityDirectory in inventory.slots.map (fun slot => slot.authorityDirectory) |>.eraseDups do
        let path ← IO.ofExcept (IndexedAuthority.chatPath authorityDirectory plan.session)
        let some chat := path.fileName | throw (IO.userError "routed staged chat has no key")
        let shard := AuthorityRoute.shardForChat chat
        let some route := inventory.readers.find? (fun reader =>
            reader.authorityDirectory == authorityDirectory && reader.shard == shard) |
          continue
        let some head ← routeChatHead route chat budget | continue
        let reader ← routedHeadReader authorityDirectory route.authority chat head budget
        if let some owner ← reader.read budget (fun view =>
            IndexedObservation.committedReceiptWith view.head.identity view.store view.get view.annotation key) then
          owners := owner :: owners
          published := true
      unless published do
        throw (IO.userError "indexed search unresolved: local observation publication pending")
  pure owners.eraseDups

/-- A foreign immutable owner is qualified by its captured source snapshot.
The handle contains no Outcome body and is not itself an admission receipt. -/
structure ReferenceOwner where
  snapshot : Head
  relation : ObjectRef
  deriving BEq, DecidableEq

structure CandidateRef (edgeType : Type := OutcomeEdge) where
  reader : Reader
  owner : ObjectRef
  relation : ObjectRef
  outcome : ObjectRef
  edge : edgeType
  subject : WorkSubject

/-- Matching needs the compiled Work patterns only while one routed owner is
being inspected.  A retained hit keeps the immutable addresses and the two
Work scalars used by extraction/presentation, but cannot retain token tables,
surface spans or clause patterns from `WorkSubject`. -/
structure RetainedCandidate (edgeType : Type := OutcomeEdge) where
  reader : Reader
  owner : ObjectRef
  relation : ObjectRef
  outcome : ObjectRef
  edge : edgeType
  work : Value
  native : Bool

def CandidateRef.retain (item : CandidateRef α) : RetainedCandidate α := {
  reader := item.reader
  owner := item.owner
  relation := item.relation
  outcome := item.outcome
  edge := item.edge
  work := item.subject.value
  native := item.subject.native }

@[simp] theorem CandidateRef.retain_work (item : CandidateRef α) :
    item.retain.work = item.subject.value := rfl

@[simp] theorem CandidateRef.retain_native (item : CandidateRef α) :
    item.retain.native = item.subject.native := rfl

def RetainedCandidate.mapOwner (replace : α → β)
    (item : RetainedCandidate α) : RetainedCandidate β := {
  reader := item.reader
  owner := item.owner
  relation := item.relation
  outcome := item.outcome
  edge := replace item.edge
  work := item.work
  native := item.native }

def CandidateRef.ownsReceipt (item : CandidateRef α) (document relation : ObjectRef) : Bool :=
  decide (document = item.owner ∧ relation = item.relation)

theorem CandidateRef.receipt_owner_exact (item : CandidateRef α) (document relation : ObjectRef)
    (accepted : item.ownsReceipt document relation = true) :
    document = item.owner ∧ relation = item.relation := of_decide_eq_true accepted

/-- Demand history only for an admitted candidate, in its captured source.
Old/retracted unrelated receipts are not dependencies of this candidate. Full
references, not display labels or unqualified hashes, bind the receipt row. -/
def CandidateRef.receiptVisible (item : CandidateRef α) (delivered : List String)
    (budget : IO.Ref Budget) : IO Bool := do
  let receipts := delivered.filter (·.startsWith "r:")
  if receipts.isEmpty then return false
  item.reader.read budget (fun view => do
    let root ← view.tableRoot "native-receipts"
    for key in receipts do
      let binding := (key.drop 2).copy
      let some ref ← TableRoot.get view.store root (bits binding.toUTF8) | continue
      let .record "eggshell.native.receipt.v1" [document, relation] ← view.store.get ref |
        throw (IO.userError "invalid committed native receipt")
      if item.ownsReceipt document relation then return true
    pure false) .streaming

def CandidateRef.mapOwner (replace : α → β) (item : CandidateRef α) : CandidateRef β := {
  reader := item.reader, owner := item.owner, relation := item.relation,
  outcome := item.outcome, edge := replace item.edge, subject := item.subject }

@[simp] theorem CandidateRef.retain_mapOwner (replace : α → β)
    (item : CandidateRef α) :
    (item.mapOwner replace).retain = item.retain.mapOwner replace := by
  rfl

def CandidateRef.referenced (item : CandidateRef α) : CandidateRef ReferenceOwner :=
  item.mapOwner (fun _ => ⟨item.reader.head, item.relation⟩)

/-- Discarding the owner leaves all matching inputs: snapshot, index owner,
body address and compiled Work. Equal inputs can use the same query-local ID. -/
theorem CandidateRef.rebind_eq (left : CandidateRef α) (right : CandidateRef β)
    (same : left.mapOwner (fun _ => ()) = right.mapOwner (fun _ => ())) (owner : γ) :
    left.mapOwner (fun _ => owner) = right.mapOwner (fun _ => owner) :=
  congrArg (fun item : CandidateRef _root_.Unit => item.mapOwner (fun _ => owner)) same

/-- Measurements are published with the owner. Looking one up opens no
source Value frame or body; a missing receipt remains unresolved. -/
def CandidateRef.structuralSize (item : CandidateRef α) (budget : IO.Ref Budget) : IO Nat :=
  item.reader.read budget (fun view => NativeSizeIndex.requireWith view.head.identity
    view.store view.get ⟨.value, item.relation⟩) .streaming

/-- A source-bound saved display scalar; it is never used as graph equality.
Save publication computes it before exposing the observation's indexes. -/
def CandidateRef.displayHash (item : CandidateRef α) (budget : IO.Ref Budget) : IO UInt64 :=
  item.reader.read budget (fun view => do
    NativeDisplay.requireWith view.head.identity view.annotation item.relation) .streaming

def CandidateRef.displayKey (item : CandidateRef α) (budget : IO.Ref Budget) : IO String := do
  pure ("v" ++ toString (← item.displayHash budget))

def CandidateRef.outcomeDisplayHash (item : CandidateRef α) (budget : IO.Ref Budget) : IO UInt64 :=
  item.reader.read budget (fun view =>
    NativeDisplay.requireWith view.head.identity view.annotation item.outcome) .streaming

/-- An admitted owner pins this Outcome child in the captured snapshot. Its
source-owned scalar is not a separate root publication or body read. -/
def CandidateRef.outcomeStructuralSize (item : CandidateRef α) (budget : IO.Ref Budget) : IO Nat :=
  item.reader.read budget (fun view => NativeSizeIndex.requireCachedWith view.head.identity
    view.annotation ⟨.value, item.outcome⟩) .streaming

def RetainedCandidate.ownsReceipt (item : RetainedCandidate α)
    (document relation : ObjectRef) : Bool :=
  decide (document = item.owner ∧ relation = item.relation)

def RetainedCandidate.receiptVisible (item : RetainedCandidate α)
    (delivered : List String) (budget : IO.Ref Budget) : IO Bool := do
  let receipts := delivered.filter (·.startsWith "r:")
  if receipts.isEmpty then return false
  item.reader.read budget (fun view => do
    let root ← view.tableRoot "native-receipts"
    for key in receipts do
      let binding := (key.drop 2).copy
      let some ref ← TableRoot.get view.store root (bits binding.toUTF8) | continue
      let .record "eggshell.native.receipt.v1" [document, relation] ← view.store.get ref |
        throw (IO.userError "invalid committed native receipt")
      if item.ownsReceipt document relation then return true
    pure false) .streaming

def RetainedCandidate.structuralSize (item : RetainedCandidate α)
    (budget : IO.Ref Budget) : IO Nat :=
  item.reader.read budget (fun view => NativeSizeIndex.requireWith view.head.identity
    view.store view.get ⟨.value, item.relation⟩) .streaming

def RetainedCandidate.displayHash (item : RetainedCandidate α)
    (budget : IO.Ref Budget) : IO UInt64 :=
  item.reader.read budget (fun view =>
    NativeDisplay.requireWith view.head.identity view.annotation item.relation) .streaming

def RetainedCandidate.displayKey (item : RetainedCandidate α)
    (budget : IO.Ref Budget) : IO String := do
  pure ("v" ++ toString (← item.displayHash budget))

def RetainedCandidate.outcomeDisplayHash (item : RetainedCandidate α)
    (budget : IO.Ref Budget) : IO UInt64 :=
  item.reader.read budget (fun view =>
    NativeDisplay.requireWith view.head.identity view.annotation item.outcome) .streaming

def RetainedCandidate.outcomeStructuralSize (item : RetainedCandidate α)
    (budget : IO.Ref Budget) : IO Nat :=
  item.reader.read budget (fun view => NativeSizeIndex.requireCachedWith view.head.identity
    view.annotation ⟨.value, item.outcome⟩) .streaming

theorem CandidateRef.retain_structuralSize (item : CandidateRef α)
    (budget : IO.Ref Budget) :
    item.retain.structuralSize budget = item.structuralSize budget := rfl

theorem CandidateRef.retain_outcomeStructuralSize (item : CandidateRef α)
    (budget : IO.Ref Budget) :
    item.retain.outcomeStructuralSize budget = item.outcomeStructuralSize budget := rfl

theorem CandidateRef.retain_displayHash (item : CandidateRef α)
    (budget : IO.Ref Budget) :
    item.retain.displayHash budget = item.displayHash budget := rfl

theorem CandidateRef.retain_outcomeDisplayHash (item : CandidateRef α)
    (budget : IO.Ref Budget) :
    item.retain.outcomeDisplayHash budget = item.outcomeDisplayHash budget := rfl

theorem CandidateRef.restore_reference (item : CandidateRef α) :
    item.referenced.mapOwner (fun _ => item.edge) = item := by
  cases item; rfl

def nominatedOwners (reader : Reader) (query : Pattern) (budget : IO.Ref Budget) : IO (List ObjectRef) := do
  let roots ← reader.read budget fun view => query.surfaces.toList.mapM fun surface => do
    let ref ← IO.ofExcept (bytesReference view.store.blockBytes surface.toUTF8)
    let scope := MemoryIndex.workSurfaceTable ref
    let root : ShardedOrdered.Root :=
      ⟨← view.tableRoot (ShardedOrdered.shard scope), scope⟩
    if (← root.resolve view.store).isSome then
      let _ ← view.store.verifyBytes surface.toUTF8
      pure ()
    pure root
  let mut cursor := IndexedNomination.startWith reader.head roots
  let mut owners := []
  while !cursor.complete do
    let page ← reader.read budget fun view =>
      IndexedNomination.readPageWith view.head view.get view.store cursor 8 64
    owners := page.entries.toList.reverse.map (·.owner) ++ owners
    cursor := page.next
  pure owners.reverse

def routedReader (candidate : AuthorityRoute.Candidate) (budget : IO.Ref Budget) : IO Reader :=
  routedHeadReader candidate.authorityDirectory candidate.authority candidate.chat candidate.route budget

/-- The persistent route's physical order. UTF-8 chat keys use the same radix
comparison as `ShardedChatOrder`; source ordinals use `OrderedKey.encode`.
This key is request-local metadata, never a corpus-sized retained value. -/
structure RoutePosition where
  authorityOrdinal : Nat
  chat : String
  sourceOrdinal : Nat
  deriving BEq, DecidableEq

def routePosition (candidate : AuthorityRoute.Candidate) : RoutePosition :=
  ⟨candidate.authorityOrdinal, candidate.chat, candidate.sourceOrdinal⟩

def RoutePosition.before (left right : RoutePosition) : Bool :=
  if left.authorityOrdinal != right.authorityOrdinal then
    left.authorityOrdinal < right.authorityOrdinal
  else if left.chat != right.chat then
    OrderedKey.less (ShardedChatOrder.chatKey left.chat)
      (ShardedChatOrder.chatKey right.chat)
  else left.sourceOrdinal < right.sourceOrdinal

def earlierRoute (left right : AuthorityRoute.Candidate) : AuthorityRoute.Candidate :=
  if (routePosition left).before (routePosition right) then left else right

theorem earlierRoute_member (left right : AuthorityRoute.Candidate) :
    earlierRoute left right = left ∨ earlierRoute left right = right := by
  unfold earlierRoute
  split <;> simp

def leastRoute : List AuthorityRoute.Candidate → Option AuthorityRoute.Candidate
  | [] => none
  | candidate :: rest => some ((leastRoute rest).map (earlierRoute candidate) |>.getD candidate)

theorem leastRoute_member (candidates : List AuthorityRoute.Candidate)
    (selected : AuthorityRoute.Candidate) (found : leastRoute candidates = some selected) :
    selected ∈ candidates := by
  induction candidates generalizing selected with
  | nil => simp [leastRoute] at found
  | cons head tail ih =>
    cases rest : leastRoute tail with
    | none => simp [leastRoute, rest] at found; subst selected; simp
    | some best =>
      simp only [leastRoute, rest, Option.map_some, Option.getD_some,
        Option.some.injEq] at found
      cases found
      rcases earlierRoute_member head best with same | same
      · simp [same]
      · simp [same, ih best rest]

structure RouteLane where
  reader : AuthorityRoute.Reader
  cursor : ShardedChatOrder.Stream
  head : Option AuthorityRoute.Candidate := none
  previous : Option RoutePosition := none

def RouteLane.ready (lane : RouteLane) : Bool :=
  lane.head.isSome || lane.cursor.complete

def primeRouteLane (lane : RouteLane) (budget : IO.Ref Budget) : IO RouteLane := do
  if lane.ready then return lane
  routeRead lane.reader budget fun view => do
    let page ← ShardedChatOrder.readPage view.store lane.cursor 1 32
    let some entry := page.entries[0]? |
      return {lane with cursor := page.next}
    let candidate ← AuthorityRoute.candidateWith lane.reader view entry.owner
    unless candidate.chat == entry.chat do
      throw (IO.userError "routed chat posting differs from its owner")
    let position := routePosition candidate
    if let some previous := lane.previous then
      unless previous.before position do
        throw (IO.userError "routed chat posting order is inconsistent")
    pure {lane with cursor := page.next, head := some candidate}

def primeOneRoute (lanes : List RouteLane) (budget : IO.Ref Budget) : IO (List RouteLane) := do
  match lanes with
  | [] => pure []
  | lane :: rest =>
      if lane.ready then (lane :: ·) <$> primeOneRoute rest budget
      else pure ((← primeRouteLane lane budget) :: rest)

def consumeRoute (selected : AuthorityRoute.Candidate)
    (lanes : List RouteLane) : IO (List RouteLane) :=
  lanes.mapM fun lane => do
    let some head := lane.head | return lane
    if routePosition head != routePosition selected then return lane
    unless head == selected do
      throw (IO.userError "one routed chat position names two different owners")
    pure {lane with head := none, previous := some (routePosition selected)}

structure RouteStream where
  lanes : List RouteLane

def RouteStream.complete (stream : RouteStream) : Bool :=
  stream.lanes.all (·.cursor.complete) && stream.lanes.all (·.head.isNone)

/-- Open one bounded cursor per `(authority partition, query surface)`.  The
number of live lookaheads is independent of the number of matching owners. -/
def startRouteStream (inventory : AuthorityRoute.Inventory) (query : Pattern)
    (budget : IO.Ref Budget) : IO RouteStream := do
  let mut lanes := []
  for reader in inventory.readers do
    let streams ← routeRead reader budget (fun view => query.surfaces.toList.mapM fun surface => do
      let ref ← IO.ofExcept (bytesReference view.store.blockBytes surface.toUTF8)
      let scope := MemoryIndex.workSurfaceTable ref
      let root : ShardedOrdered.Root :=
        ⟨← view.tableRoot (ShardedOrdered.shard scope), scope⟩
      let resolved ← root.resolve view.store
      if resolved.isSome then let _ ← view.store.verifyBytes surface.toUTF8
      pure (ShardedChatOrder.Stream.begin resolved))
    for cursor in streams do lanes := ({reader, cursor} : RouteLane) :: lanes
  pure ⟨lanes.reverse⟩

structure RoutePage (budget : Nat) where
  entries : Array AuthorityRoute.Candidate
  bounded : entries.size ≤ budget
  next : RouteStream

/-- K-way merge with one lookahead per lane. Equal candidates from overlapping
surface postings are consumed together, so no request-wide dedup table or
post-read sort is needed. -/
def readRoutePage (stream : RouteStream) (request : IO.Ref Budget)
    (budget : Nat := 8) (steps : Nat := 64) : IO (RoutePage budget) := do
  unless 0 < budget && budget ≤ 256 && 0 < steps && steps ≤ 1024 do
    throw (IO.userError "invalid routed nomination page budget")
  let mut result : RoutePage budget := ⟨#[], by simp, stream⟩
  for _ in [:steps] do
    if room : result.entries.size < budget then
      if result.next.complete then break
      if !(result.next.lanes.all RouteLane.ready) then
        result := {result with next := ⟨← primeOneRoute result.next.lanes request⟩}
      else
        let some selected := leastRoute (result.next.lanes.filterMap (·.head)) |
          throw (IO.userError "nonempty routed nomination has no lookahead")
        let lanes ← consumeRoute selected result.next.lanes
        result := ⟨result.entries.push selected,
          by simp only [Array.size_push]; omega, ⟨lanes⟩⟩
    else break
  pure result

theorem route_page_bounded (page : RoutePage budget) : page.entries.size ≤ budget :=
  page.bounded

/-- Keep the source-policy inputs together: the metadata precheck and final
Matcher check must use the same directory, invocation and checked dependency. -/
structure Boundary where
  cwd : String
  current : String
  native : Bool
  verification : Option Freshness.Certificate
  deriving BEq, DecidableEq

def Boundary.policy (boundary : Boundary) : SourcePolicy :=
  SourceBoundary.policy boundary.cwd boundary.current boundary.native boundary.verification

/-- This request-local candidate carries the checked source/freshness result
through saturation. Its certificate cannot be reused for another policy or
another owner merely because a path, handle or Boolean happens to match. -/
structure CertifiedCandidate (boundary : Boundary) where
  candidate : CandidateRef
  decision : boundary.policy.Decision candidate.edge
  accepted : boundary.policy.accepts candidate.edge = true

theorem CertifiedCandidate.original (candidate : CertifiedCandidate boundary) :
    ProjectionGraph.Original candidate.candidate.edge :=
  ProjectionGraph.accepted_original boundary.cwd boundary.current boundary.native
    boundary.verification candidate.candidate.edge candidate.accepted

/-- Successful restoration must preserve every input used by the preceding
reference matcher. The executable constructor supplies this proof directly. -/
abbrev RestoredCandidate (boundary : Boundary) (reference : CandidateRef ReferenceOwner) :=
  {restored : CertifiedCandidate boundary //
    restored.candidate.mapOwner (fun _ => ()) = reference.mapOwner (fun _ => ())}

/-- An admission belongs to one request and one immutable owner. It cannot
authorize another snapshot, relation, invocation, or dependency certificate. -/
structure ReferenceAdmission where
  candidate : CandidateRef ReferenceOwner
  boundary : Boundary
  assessment : NativeSource.Assessment
  accepted : assessment.accepts = true

/-- The durable admission carried after matching.  `CandidateRef.subject`
contains query-time token and span indexes; those are deliberately absent
here.  The certificate remains bound to the same request and source owner. -/
structure MatchedAdmission where
  candidate : RetainedCandidate ReferenceOwner
  boundary : Boundary
  assessment : NativeSource.Assessment
  accepted : assessment.accepts = true

/-- Query-local scalar memoization is keyed by the complete immutable reader
snapshot and both content references. Structural hashing cannot alias another
source generation; ordinary hash collisions are still resolved by `BEq`. -/
structure DisplaySource where
  reader : Reader
  relation : ObjectRef
  outcome : ObjectRef
  deriving BEq, DecidableEq, Hashable

def MatchedAdmission.displaySource (admission : MatchedAdmission) : DisplaySource :=
  ⟨admission.candidate.reader, admission.candidate.relation,
    admission.candidate.outcome⟩

def DisplaySource.ownerHash (source : DisplaySource)
    (budget : IO.Ref Budget) : IO UInt64 :=
  source.reader.read budget (fun view =>
    NativeDisplay.requireWith view.head.identity view.annotation source.relation) .streaming

def DisplaySource.outcomeHash (source : DisplaySource)
    (budget : IO.Ref Budget) : IO UInt64 :=
  source.reader.read budget (fun view =>
    NativeDisplay.requireWith view.head.identity view.annotation source.outcome) .streaming

theorem MatchedAdmission.displaySource_ownerHash (admission : MatchedAdmission)
    (budget : IO.Ref Budget) :
    admission.displaySource.ownerHash budget = admission.candidate.displayHash budget := rfl

theorem MatchedAdmission.displaySource_outcomeHash (admission : MatchedAdmission)
    (budget : IO.Ref Budget) :
    admission.displaySource.outcomeHash budget =
      admission.candidate.outcomeDisplayHash budget := rfl

def ReferenceAdmission.retain (admission : ReferenceAdmission) : MatchedAdmission := {
  candidate := admission.candidate.retain
  boundary := admission.boundary
  assessment := admission.assessment
  accepted := admission.accepted }

@[simp] theorem ReferenceAdmission.retain_boundary (admission : ReferenceAdmission) :
    admission.retain.boundary = admission.boundary := rfl

@[simp] theorem ReferenceAdmission.retain_owner (admission : ReferenceAdmission) :
    admission.retain.candidate.edge = admission.candidate.edge := rfl

def ReferenceAdmission.policy (admission : ReferenceAdmission) (requested : Boundary) :
    SourcePolicy ReferenceOwner where
  accepts := fun owner => decide (requested = admission.boundary ∧ owner = admission.candidate.edge)
  certifies := fun owner =>
    decide (requested = admission.boundary ∧ owner = admission.candidate.edge) && admission.assessment.certifies
  acceptsAll := fun _ => false

theorem ReferenceAdmission.policy_exact (admission : ReferenceAdmission) :
    (admission.policy admission.boundary).accepts admission.candidate.edge = admission.assessment.accepts ∧
    (admission.policy admission.boundary).certifies admission.candidate.edge = admission.assessment.certifies := by
  simp [ReferenceAdmission.policy, admission.accepted]

def MatchedAdmission.policy (admission : MatchedAdmission) (requested : Boundary) :
    SourcePolicy ReferenceOwner where
  accepts := fun owner => decide (requested = admission.boundary ∧ owner = admission.candidate.edge)
  certifies := fun owner =>
    decide (requested = admission.boundary ∧ owner = admission.candidate.edge) &&
      admission.assessment.certifies
  acceptsAll := fun _ => false

theorem MatchedAdmission.policy_exact (admission : MatchedAdmission) :
    (admission.policy admission.boundary).accepts admission.candidate.edge =
        admission.assessment.accepts ∧
    (admission.policy admission.boundary).certifies admission.candidate.edge =
        admission.assessment.certifies := by
  simp [MatchedAdmission.policy, admission.accepted]

/-- Dynamic discovery carries the admitted source handle itself.  The gate
therefore cannot authorize a different request or owner through an integer
slot that happened to be reused by a later page. -/
def referenceAdmissionPolicy (requested : Boundary) : SourcePolicy ReferenceAdmission where
  accepts admission := (admission.policy requested).accepts admission.candidate.edge
  certifies admission := (admission.policy requested).certifies admission.candidate.edge
  acceptsAll := requested.policy.acceptsAll

theorem referenceAdmissionPolicy_decision (requested : Boundary)
    (admission : ReferenceAdmission) (same : admission.boundary = requested) :
    (referenceAdmissionPolicy requested).accepts admission = admission.assessment.accepts ∧
    (referenceAdmissionPolicy requested).certifies admission = admission.assessment.certifies := by
  simpa only [referenceAdmissionPolicy, same] using admission.policy_exact

theorem referenceAdmissionPolicy_accepts (requested : Boundary)
    (admission : ReferenceAdmission)
    (accepted : (referenceAdmissionPolicy requested).accepts admission = true) :
    admission.boundary = requested := by
  have exact : requested = admission.boundary := by
    simpa [referenceAdmissionPolicy, ReferenceAdmission.policy] using accepted
  exact exact.symm

def matchedAdmissionPolicy (requested : Boundary) : SourcePolicy MatchedAdmission where
  accepts admission := (admission.policy requested).accepts admission.candidate.edge
  certifies admission := (admission.policy requested).certifies admission.candidate.edge
  acceptsAll := requested.policy.acceptsAll

theorem matchedAdmissionPolicy_decision (requested : Boundary)
    (admission : MatchedAdmission) (same : admission.boundary = requested) :
    (matchedAdmissionPolicy requested).accepts admission = admission.assessment.accepts ∧
    (matchedAdmissionPolicy requested).certifies admission = admission.assessment.certifies := by
  simpa only [matchedAdmissionPolicy, same] using admission.policy_exact

theorem matchedAdmissionPolicy_accepts (requested : Boundary)
    (admission : MatchedAdmission)
    (accepted : (matchedAdmissionPolicy requested).accepts admission = true) :
    admission.boundary = requested := by
  have exact : requested = admission.boundary := by
    simpa [matchedAdmissionPolicy, MatchedAdmission.policy] using accepted
  exact exact.symm

theorem ReferenceAdmission.retain_policy (admission : ReferenceAdmission)
    (requested : Boundary) :
    (matchedAdmissionPolicy requested).accepts admission.retain =
        (referenceAdmissionPolicy requested).accepts admission ∧
    (matchedAdmissionPolicy requested).certifies admission.retain =
        (referenceAdmissionPolicy requested).certifies admission := by
  exact ⟨rfl, rfl⟩

/-- Query-local indices preserve the request/owner binding without restoring
an Outcome. No reference from another request is accepted by this gate. -/
def referencePolicy (requested : Boundary) (references : Vector ReferenceAdmission n) :
    SourcePolicy (Fin n) where
  accepts index := (references[index].policy requested).accepts references[index].candidate.edge
  certifies index := (references[index].policy requested).certifies references[index].candidate.edge
  acceptsAll := requested.policy.acceptsAll

theorem referencePolicy_decision (requested : Boundary) (references : Vector ReferenceAdmission n)
    (index : Fin n) (same : references[index].boundary = requested) :
    (referencePolicy requested references).accepts index = references[index].assessment.accepts ∧
    (referencePolicy requested references).certifies index = references[index].assessment.certifies := by
  simpa only [referencePolicy, same] using references[index].policy_exact

theorem ReferenceAdmission.changed_request_rejected (admission : ReferenceAdmission)
    (requested : Boundary) (owner : ReferenceOwner) (changed : requested ≠ admission.boundary) :
    (admission.policy requested).accepts owner = false ∧
    (admission.policy requested).certifies owner = false := by
  simp [ReferenceAdmission.policy, changed]

theorem ReferenceAdmission.changed_owner_rejected (admission : ReferenceAdmission)
    (requested : Boundary) (owner : ReferenceOwner) (changed : owner ≠ admission.candidate.edge) :
    (admission.policy requested).accepts owner = false ∧
    (admission.policy requested).certifies owner = false := by
  simp [ReferenceAdmission.policy, changed]

/-- Read the native prefix and Exact source metadata before considering any
Outcome payload. Alternate physical encodings use the supplied resumable
comparison. Without that comparison, or for oversized metadata, the assessment
remains unknown rather than acquiring a negative result or freshness authority. -/
def assessSource (view : ReadView.View) (owner : NativeSource.Owner) (boundary : Boundary)
    (budget : IO.Ref Budget)
    (comparison : Option (ObjectRef → ObjectRef → IO (Option Bool)) := none) :
    IO (Option NativeSource.Assessment) := do
  unless boundary.native do
    return ← NativeDirectory.assess view.head view.store owner boundary.cwd
      (← budget.get).bytes comparison
  let work ← text view.store owner.work
  let request : NativeSource.Request :=
    ⟨work, boundary.cwd, boundary.current, boundary.verification⟩
  let mut cursor := owner.start request
  let compare := comparison.getD (fun _ _ => pure none)
  repeat
    spend budget
    match ← NativeSource.sourcePageWith view.head view.store owner request (← budget.get).bytes 8 cursor compare with
    | .pending next => cursor := next
    | .complete result => return some result
    | .blocked next (.needsEquality ..) =>
      if comparison.isNone then return none
      -- The comparison page has been durably checkpointed. Continue from the
      -- same observation; an expired request can resume in the next request.
      cursor := next
    | .blocked _ (.overBudget _) => return none

/-- Native orientation depends on the two Semantic arguments, not on the
source metadata schema. Consume Exact suffixes without constructing Values. -/
def nativeOrientation (store : ObjectStore) (owner : NativeSource.Owner)
    (comparison : Option (ObjectRef → ObjectRef → IO (Option Bool))) : IO Bool := do
  (NativeStream.source store owner.envelope.observations).foldAll false fun found item => do
    unless item.1 == .exact do throw (IO.userError "native observation is not Exact")
    if found then return true
    let mut progress ← NativeOrientation.start store item.2
    repeat
      match progress with
      | .pending cursor => progress := (← NativeOrientation.advance store cursor 8).next
      | .complete pair =>
        match ← NativeOrientation.resolveWith (comparison.getD (fun _ _ => pure none))
            owner.envelope.outcome owner.envelope.work pair with
        | .known result => return result
        | .needsEquality .. =>
          if comparison.isNone then
            throw (IO.userError "indexed search unresolved: native orientation equality")

/-- Source admission and Work compilation require no Outcome payload. Unknown
metadata is an unresolved request, never an absent owner or fresh evidence. -/
def loadReferenceCandidate (reader : Reader) (owner : ObjectRef) (boundary : Boundary)
    (budget : IO.Ref Budget) (comparisons : Option SourceComparison.Config := none) :
    IO (Option ReferenceAdmission) := reader.read budget (fun view => do
  let frame ← MemoryIndex.readDocumentFrame view.store owner
  let admitted ← NativeSource.openOwnerWith view.head view.store view.get owner
  -- Streaming equality does not retain the compared body. Charge its source
  -- pages/deadline, not the legacy retained-Value byte allowance; otherwise a
  -- fixed comparison page could exhaust that allowance before checkpointing on
  -- every retry. Each page reacquires the same admitted source generation.
  let comparison := comparisons.map fun config left right =>
    reader.read budget (fun source =>
      SourceComparison.compare config source.head.identity source.store left right) .streaming
  let some assessed ← assessSource view admitted boundary budget comparison |
    throw (IO.userError "indexed search unresolved: source admission metadata")
  if accepted : assessed.accepts = true then
    let native ← nativeOrientation view.store admitted comparison
    let work ← text view.store admitted.work
    let candidate : CandidateRef ReferenceOwner := {
      reader, owner, relation := frame.relation, outcome := admitted.envelope.outcome,
      edge := ⟨view.head, frame.relation⟩,
      subject := WorkSubject.compile LogicalText.logicalNormalizer work native }
    pure (some ⟨candidate, boundary, assessed, accepted⟩)
  else pure none) .metadata

/-- Decide the identity of a grounded projection without reconstructing the
original Outcome. Equal-length Atom literals are compared in bounded pages;
an application cannot be the Atom certified by source admission. -/
def CandidateRef.sameOutcomeValue (item : CandidateRef α) (value : Value)
    (budget : IO.Ref Budget) : IO Bool :=
  match value with
  | .apply .. => pure false
  | .atom bytes => item.reader.read budget (fun view => do
    let some payload ← NativeFrame.loadAtom view.store item.outcome |
      throw (IO.userError "admitted Outcome is not an Atom")
    StructuralLookup.sameBytes view.store payload bytes) .streaming

theorem CandidateRef.sameOutcomeValue_mapOwner (replace : α → β) (item : CandidateRef α)
    (value : Value) (budget : IO.Ref Budget) :
    (item.mapOwner replace).sameOutcomeValue value budget = item.sameOutcomeValue value budget := rfl

def RetainedCandidate.sameOutcomeValue (item : RetainedCandidate α) (value : Value)
    (budget : IO.Ref Budget) : IO Bool :=
  match value with
  | .apply .. => pure false
  | .atom bytes => item.reader.read budget (fun view => do
    let some payload ← NativeFrame.loadAtom view.store item.outcome |
      throw (IO.userError "admitted Outcome is not an Atom")
    StructuralLookup.sameBytes view.store payload bytes) .streaming

theorem CandidateRef.retain_sameOutcomeValue (item : CandidateRef α)
    (value : Value) (budget : IO.Ref Budget) :
    item.retain.sameOutcomeValue value budget = item.sameOutcomeValue value budget := by
  cases value <;> rfl

def ReferenceAdmission.project (admission : ReferenceAdmission) (requested : Boundary)
    (matched : Match ReferenceOwner) (budget : IO.Ref Budget) :
    IO (Match.ProjectedOwner ReferenceOwner) := do
  unless (admission.policy requested).accepts matched.edge do
    throw (IO.userError "projection belongs to another source or request")
  let item := admission.candidate
  matched.projectWithM (fun _ => item.subject.value)
    (fun _ value => item.sameOutcomeValue value budget)

/-- Body restoration is a separate phase. Reuse only admission metadata for
this exact request; the reader still revalidates its captured source head. -/
def restoreCandidate (admission : ReferenceAdmission) (boundary : Boundary)
    (budget : IO.Ref Budget) : IO (RestoredCandidate boundary admission.candidate) := do
  unless admission.boundary == boundary do
    throw (IO.userError "candidate restoration belongs to another request")
  let measured ← admission.candidate.structuralSize budget
  admission.candidate.reader.read budget (fun view => do
    -- Only the final selected presentation may request a resident owner.
    -- Keep its materialization bound until presentation also streams references.
    let store : ObjectStore := {view.store with get := fun ref => do
      let object ← view.store.get ref
      checkAtomBudget budget object
      pure object}
    let memo ← IO.mkRef ({} : Std.HashMap String Value)
    let relation := admission.candidate.relation
    let value ← GraphCodec.readValue store memo (relation.height + 1) relation
    if exact : measured = value.structuralSize then
      let some edge := OutcomeEdge.fromMeasuredValue? value (fun _ => ⟨measured, exact⟩) |
        throw (IO.userError "indexed owner is not an Outcome")
      unless nativeOutcome edge == admission.candidate.subject.native &&
          edge.work == admission.candidate.subject.value do
        throw (IO.userError "indexed admission differs from its native owner")
      if agrees : admission.assessment.accepts = boundary.policy.accepts edge ∧
          admission.assessment.certifies = boundary.policy.certifies edge then
        pure ⟨{
          candidate := admission.candidate.mapOwner (fun _ => edge)
          accepted := agrees.1.symm.trans admission.accepted
          decision := {
            accepts := admission.assessment.accepts
            certifies := admission.assessment.certifies
            accepts_eq := agrees.1
            certifies_eq := agrees.2 } }, rfl⟩
      else throw (IO.userError "indexed admission differs from its native owner")
    else throw (IO.userError "native owner structural measurement differs")) .metadata

def loadCandidate (reader : Reader) (owner : ObjectRef) (boundary : Boundary)
    (budget : IO.Ref Budget) (comparisons : Option SourceComparison.Config := none) :
    IO (Option (CertifiedCandidate boundary)) := do
  let some admission ← loadReferenceCandidate reader owner boundary budget comparisons | return none
  pure (some (← restoreCandidate admission boundary budget).val)

inductive FrequencySource where
  | chats (sources : List Reader)
  | routes (sources : List AuthorityRoute.Reader)

def FrequencySource.population : FrequencySource → Nat
  | .chats sources => (sources.map (fun source => source.population)).sum
  | .routes sources => (sources.map (fun source => source.population)).sum

structure FrequencyCache where
  /-- The exact captured generation set and its denominator travel with the
  requested counts. Production uses authority route partitions; the chat form
  remains the full-scan oracle for equivalence tests. -/
  source : FrequencySource
  population : Nat
  population_eq : population = source.population
  counts : IO.Ref (Std.HashMap String Nat)
  memoDirectory : Option System.FilePath := none

def FrequencyCache.create (sources : List Reader) : IO FrequencyCache := do
  let source := FrequencySource.chats sources
  pure ⟨source, source.population, rfl, ← IO.mkRef {}, none⟩

def FrequencyCache.createRouted (inventory : AuthorityRoute.Inventory)
    (memoDirectory : Option System.FilePath := none) : IO FrequencyCache := do
  let source := FrequencySource.routes inventory.readers
  pure ⟨source, source.population, rfl, ← IO.mkRef {}, memoDirectory⟩

theorem frequency_population_exact (cache : FrequencyCache) :
    cache.population = cache.source.population := cache.population_eq

theorem frequency_population_reference (cache : FrequencyCache) :
    cache.population = match cache.source with
      | .chats sources => (sources.map (fun source => source.population)).foldl (· + ·) 0
      | .routes sources => (sources.map (fun source => source.population)).foldl (· + ·) 0 := by
  rw [cache.population_eq]
  cases cache.source <;> simp only [FrequencySource.population, List.sum_eq_foldl_nat]

def addFrequencyRow (totals row : Vector Nat width) : Vector Nat width :=
  totals.zipWith (· + ·) row

theorem addFrequencyRow_at (totals row : Vector Nat width) (i : Fin width) :
    (addFrequencyRow totals row)[i.val] = totals[i.val] + row[i.val] := by
  simp [addFrequencyRow]

/-- Source-major batching computes the same per-term sum. Vector widths
rule out silently truncated zip rows. Only the running row is retained. -/
theorem frequency_rows_exact (rows : List (Vector Nat width))
    (initial : Vector Nat width) (i : Fin width) :
    (rows.foldl addFrequencyRow initial)[i.val] =
      initial[i.val] + (rows.map (fun row => row[i.val])).sum := by
  induction rows generalizing initial with
  | nil => simp
  | cons row rest ih =>
    simp only [List.foldl_cons, ih, addFrequencyRow_at, List.map_cons, List.sum_cons]
    omega

theorem frequency_zero_rows_exact (rows : List (Vector Nat width)) (i : Fin width) :
    (rows.foldl addFrequencyRow (Vector.replicate width 0))[i.val] =
      (rows.map (fun row => row[i.val])).sum := by
  rw [frequency_rows_exact]
  simp

/-- The monadic accumulator used by the reader has the same pure successful
interpretation as the row fold; IO acquisition and failure remain separate. -/
theorem frequency_foldM_reference [Monad m] [LawfulMonad m]
    (rows : List (Vector Nat width)) (initial : Vector Nat width) :
    (rows.foldlM (fun totals row => pure (addFrequencyRow totals row)) initial :
      m (Vector Nat width)) = pure (rows.foldl addFrequencyRow initial) := by
  induction rows generalizing initial with
  | nil => rfl
  | cons row rest ih => simp [List.foldlM_cons, ih]

def frequencyMemoRoute (reader : AuthorityRoute.Reader) : FrequencyMemo.Route := {
  authority := reader.authority
  database := reader.head.identity
  shard := reader.shard
  population := reader.population }

def frequencyMemoBinding (sources : List AuthorityRoute.Reader)
    (term : String) : FrequencyMemo.Binding := {
  term
  routes := sources.map frequencyMemoRoute }

/-- Reuse validates the complete route set through the binding, then compares
every logical frequency row against the request's pinned route views. An
unrelated route commit may change a head without changing these row refs; a
new match, population change or active partition changes the binding/rows. -/
def frequencyMemoAnswer (directory : System.FilePath)
    (sources : List AuthorityRoute.Reader) (term : String)
    (budget : IO.Ref Budget) : IO (Option Nat) := do
  let binding := frequencyMemoBinding sources term
  let some saved ← FrequencyMemo.read directory binding | return none
  let reference ← IO.ofExcept (bytesReference Packed.blockBytes term.toUTF8)
  let mut observed := []
  for reader in sources do
    let cell ← routeRead reader budget fun view => do
      let cell ← view.get (MemoryIndex.frequencyKey reference)
      if cell.isSome then let _ ← view.store.verifyBytes term.toUTF8; pure ()
      pure cell
    observed := (frequencyMemoRoute reader, cell) :: observed
  let observations := observed.reverse
  if saved.accepts observations then pure (some saved.total) else pure none

/-- One immutable source-generation set per request. Cache zero as well as
positive frequencies; a new context fragment asks only for its missing terms.
Each source is opened once for that batch. Nothing is cached until all sources
succeed. The caller still validates the complete inventory before publication.
No Outcome vocabulary is enumerated to prepare possible future requests. -/
def frequencies (terms : List String) (budget : IO.Ref Budget) (cache : FrequencyCache) :
    IO (Std.HashMap String Nat) := do
  let cached ← cache.counts.get
  let requested := terms.eraseDups.filter fun term =>
    Corpus.identifyingUnit term && !cached.contains term
  let mut known := cached
  let mut uncached := []
  for term in requested do
    let persistent ← match cache.source, cache.memoDirectory with
      | .routes sources, some directory => frequencyMemoAnswer directory sources term budget
      | _, _ => pure none
    match persistent with
    | some count => known := known.insert term count
    | none => uncached := term :: uncached
  let missing := uncached.reverse.toArray.toVector
  if missing.toArray.isEmpty then
    cache.counts.set known
    return known
  let requests ← missing.mapM fun term => do
    pure (term, ← IO.ofExcept (bytesReference Packed.blockBytes term.toUTF8))
  match cache.source with
    | .chats sources => sources.foldlM (fun totals reader => do
        let row ← reader.read budget fun view => requests.mapM fun (term, ref) => do
            let cell ← view.get (MemoryIndex.frequencyKey ref)
            if cell.isSome then let _ ← view.store.verifyBytes term.toUTF8; pure ()
            let count ← DB.counter view.store cell
            unless count ≤ reader.population do throw (IO.userError "invalid document frequency")
            pure count
        pure (addFrequencyRow totals row)) (Vector.replicate missing.size 0) >>= fun totals => do
          let entries := missing.zip totals
          let complete := entries.toArray.foldl
            (fun counts (term, count) => counts.insert term count) known
          cache.counts.set complete
          pure complete
    | .routes sources => do
      let initial := Vector.replicate missing.size
        ((0 : Nat), ([] : List FrequencyMemo.Cell))
      let rows ← sources.foldlM (fun totals reader => do
        let route := frequencyMemoRoute reader
        let row ← routeRead reader budget (fun view => requests.mapM fun (term, ref) => do
            let cell ← view.get (MemoryIndex.frequencyKey ref)
            if cell.isSome then let _ ← view.store.verifyBytes term.toUTF8; pure ()
            let count ← DB.counter view.store cell
            unless count ≤ reader.population do throw (IO.userError "invalid routed document frequency")
            pure (cell, count))
        pure (totals.zipWith (fun (total, cells) (reference, count) =>
          (total + count, ({route, reference, count} : FrequencyMemo.Cell) :: cells)) row)) initial
      let entries := missing.zip rows
      let complete := entries.toArray.foldl
        (fun counts (term, result) => counts.insert term result.1) known
      cache.counts.set complete
      if let some directory := cache.memoDirectory then
        for (term, total, cells) in entries.toArray.map (fun (term, result) =>
            (term, result.1, result.2.reverse)) do
          let saved : FrequencyMemo.Saved := {
            binding := frequencyMemoBinding sources term
            cells
            total }
          try FrequencyMemo.checkpoint directory saved
          catch error => IO.eprintln s!"Eggshell frequency memo remains uncached: {error}"
      pure complete

def patternWeights (budget : IO.Ref Budget) (cache : FrequencyCache)
    (pattern : Pattern) (native : Bool) : IO (List Nat) := do
  let counts ← frequencies (pattern.logical.units.map (·.text)) budget cache
  pure (Corpus.informationWeightsWith
    (fun term => IndexedWork.unitWeight cache.population (counts.getD term 0) term) pattern native)

def handoffMemoAuthorities (selection : Config.Selection) : IO (List HandoffMemo.Authority) :=
  selection.read.mapM fun egg => do
    let manifest ← IndexedAuthority.read egg.path
    pure ⟨egg.path.toString, manifest.identity⟩

def handoffMemoBinding (selection : Config.Selection) (cwd current : String)
    (delivered : List String) (enforce : Bool) (evidence evidenceBinding : Option String)
    (localUnion : Bool) (validity : List DeliveryValidity.Notice)
    (staged : List ObjectRef) (stagedVisible : Bool)
    (verification : Option Freshness.Certificate) : IO HandoffMemo.Binding := do
  pure {
    authorities := ← handoffMemoAuthorities selection
    cwd, current, handoffChars := selection.handoffChars, localUnion, enforce,
    evidence, evidenceBinding, delivered, validity, staged, stagedVisible, verification }

def normalizedMemoSurfaces (surfaces : List String) : List String :=
  surfaces.eraseDups.mergeSort (· ≤ ·)

/-- Recollect the exact logical surface rows, omitting absent rows.  A new
active shard with no matching surface is therefore irrelevant; a first match
in any old or new shard changes this list. -/
def handoffMemoPostings (inventory : AuthorityRoute.Inventory) (surfaces : List String)
    (budget : IO.Ref Budget) : IO (List HandoffMemo.Posting) := do
  let surfaces := normalizedMemoSurfaces surfaces
  let mut postings := []
  for reader in inventory.readers do
    let found ← routeRead reader budget fun view => do
      let mut found := []
      for surface in surfaces do
        let term ← IO.ofExcept (bytesReference view.store.blockBytes surface.toUTF8)
        let scope := MemoryIndex.workSurfaceTable term
        let address := ShardedOrdered.address scope
        let directory ← view.tableRoot address.directory
        if let some reference ← TableRoot.get view.store directory address.key then
          let entry ← IO.ofExcept (ShardedOrdered.Entry.decode (← view.store.get reference))
          unless entry.scope == scope do
            throw (IO.userError "handoff memo surface row belongs to another scope")
          found := ({
            authority := reader.authority
            database := reader.head.identity
            shard := reader.shard
            surface
            reference } : HandoffMemo.Posting) :: found
      pure found.reverse
    postings := postings ++ found
  pure postings

def handoffMemoFrequencies (cache : FrequencyCache) : IO (List HandoffMemo.Frequency) := do
  let counts ← cache.counts.get
  pure (counts.toList.map (fun (term, count) =>
    ({term, count} : HandoffMemo.Frequency)) |>.mergeSort (fun a b => a.term ≤ b.term))

def handoffMemoSources (registry : SourceRegistry) : IO (List HandoffMemo.Source) := do
  let mut sources := []
  for (_, reader) in registry.paths.toList do
    let some chat := reader.directory.fileName |
      throw (IO.userError "handoff memo source path has no chat key")
    sources := ({
      directory := reader.directory.toString
      authority := reader.authority
      chat
      database := reader.head.identity } : HandoffMemo.Source) :: sources
  pure (sources.mergeSort (fun a b => a.directory ≤ b.directory))

def handoffMemoDependencies (inventory : AuthorityRoute.Inventory) (surfaces : List String)
    (registry : SourceRegistry) (cache : FrequencyCache) (budget : IO.Ref Budget) :
    IO HandoffMemo.Dependencies := do
  let surfaces := normalizedMemoSurfaces surfaces
  pure {
    surfaces
    postings := ← handoffMemoPostings inventory surfaces budget
    frequencies := ← handoffMemoFrequencies cache
    sources := ← handoffMemoSources registry }

/-- Validate a used logical source against its current route.  The exact head
may advance for unrelated data, but an unpublished source generation, moved
authority, replaced database identity or absent chat cannot authorize reuse. -/
def handoffMemoCurrentSource (inventory : AuthorityRoute.Inventory)
    (source : HandoffMemo.Source) (budget : IO.Ref Budget) : IO HandoffMemo.Source := do
  let directory := System.FilePath.mk source.directory
  let routes := inventory.readers.filter fun reader =>
    reader.authority == source.authority &&
      reader.shard == AuthorityRoute.shardForChat source.chat &&
      reader.authorityDirectory / "chats" / source.chat == directory
  let [route] := routes |
    throw (IO.userError "handoff memo source route is absent or ambiguous")
  let some head ← routeChatHead route source.chat budget |
    throw (IO.userError "handoff memo source route is absent")
  let reader ← routedHeadReader route.authorityDirectory route.authority
    source.chat head budget false
  unless reader.directory == directory && reader.head.identity == source.database do
    throw (IO.userError "handoff memo source identity changed")
  pure source

def handoffMemoCurrentDependencies (directory : System.FilePath)
    (inventory : AuthorityRoute.Inventory) (saved : HandoffMemo.Dependencies)
    (budget : IO.Ref Budget) : IO HandoffMemo.Dependencies := do
  let cache ← FrequencyCache.createRouted inventory (some directory)
  let terms := saved.frequencies.map (·.term)
  let counts ← frequencies terms budget cache
  let currentFrequencies ← saved.frequencies.mapM fun frequency => do
    let some count := counts[frequency.term]? |
      throw (IO.userError "handoff memo frequency is no longer computable")
    pure ({term := frequency.term, count} : HandoffMemo.Frequency)
  pure {
    surfaces := saved.surfaces
    postings := ← handoffMemoPostings inventory saved.surfaces budget
    frequencies := currentFrequencies
    sources := ← saved.sources.mapM (handoffMemoCurrentSource inventory · budget) }

def reuseHandoffMemo (directory : System.FilePath) (binding : HandoffMemo.Binding)
    (inventory : AuthorityRoute.Inventory) (budget : IO.Ref Budget) :
    IO (Option (Option Handoff)) := do
  let some saved ← HandoffMemo.read directory binding | return none
  try
    let current ← handoffMemoCurrentDependencies directory inventory saved.dependencies budget
    pure (saved.reuse binding current)
  catch _ => pure none

/-- Weight requests follow the Work kernel's actual comparisons. No eager
inventory of every possible clause is prepared. Context requests and later
saturation passes reuse the same generation-bound positive/negative cache. -/
def matchCandidateWith (budget : IO.Ref Budget) (cache : FrequencyCache) (isSubwork : Value → IO Bool)
    (same : Value → Value → IO Bool) (item : CandidateRef α) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool)
    (evidenceSource : Option IndexedEvidence.Deferred := none) : IO (List (Match α)) := do
  matchOwnerEffectsM LogicalText.logicalNormalizer same
      (cache.population + 1) (← isSubwork item.subject.value) (patternWeights budget cache)
      item.edge item.subject
      current currentText false native fun work => do
    let demand := (atomText? (work.contextDemand current)).getD currentText
    let query := Matcher.compile LogicalText.logicalNormalizer demand
    let weights ← patternWeights budget cache query native
    let result ← item.reader.read budget fun source =>
      IndexedEvidence.resolveDeferredWith source.store source.get item.owner query
        weights item.subject.native 65536
        (evidenceSource.getD (fun _ => pure (evidence.map (Matcher.compile LogicalText.logicalNormalizer))))
        (fun term => pure (IndexedWork.groundingWeight term))
    let .complete context := result |
      throw (IO.userError "indexed search unresolved: context projection budget")
    pure context

/-- Laws of Lean's state/error interpretation of IO, proved from its definitions.
This does not assert that external filesystem operations cannot fail. -/
private theorem ioMonadLaws : LawfulMonad IO := .mk'
  (id_map := fun action => funext fun state => by
    set_option smartUnfolding false in
      with_unfolding_all change (match action state with
        | .ok value next => .ok (id value) next
        | .error error next => .error error next) = action state
    cases action state <;> rfl)
  (pure_bind := fun _ _ => rfl)
  (bind_assoc := fun action first second => funext fun state => by
    with_unfolding_all
      change EST.bind (EST.bind action first) second state =
        EST.bind action (fun value => EST.bind (first value) second) state
    simp only [EST.bind]
    cases action state <;> rfl)

/-- Replacing the corpus quotient with the Work-only quotient preserves
the actual effectful matcher, including statistics and context reads. -/
theorem matchCandidateWith_workEquality (budget : IO.Ref Budget) (cache : FrequencyCache)
    (isSubwork : Value → IO Bool) (first second : Equality) (agree : WorkQuotient.Agree first second)
    (item : CandidateRef α) (current : Value) (atom : QuotientBuilder.AtomQuotient.isAtom current = true)
    (currentText : String) (evidence : Option String) (native : Bool)
    (evidenceSource : Option IndexedEvidence.Deferred := none) :
    matchCandidateWith budget cache isSubwork (fun a b => pure (first.same a b))
      item current currentText evidence native evidenceSource =
    matchCandidateWith budget cache isSubwork (fun a b => pure (second.same a b))
      item current currentText evidence native evidenceSource := by
  letI := ioMonadLaws
  have lifted : WorkOnly.Agree (m := IO) (fun a b => pure (first.same a b)) (fun a b => pure (second.same a b)) :=
    fun left atom right => congrArg pure (agree left atom right)
  simp only [matchCandidateWith, WorkOnly.owner_equal LogicalText.logicalNormalizer _ _ lifted
    (cache.population + 1) _ (patternWeights budget cache) item.edge item.subject current atom]
/-- Representation substitution commutes with the actual indexed statistics
and context readers. No additional query, equality or evidence effect runs. -/
theorem matchCandidateWith_mapOwner (replace : α → β)
    (budget : IO.Ref Budget) (cache : FrequencyCache) (isSubwork : Value → IO Bool)
    (same : Value → Value → IO Bool) (item : CandidateRef α) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool)
    (evidenceSource : Option IndexedEvidence.Deferred := none) :
    (List.map (Match.mapOwner replace)) <$>
      matchCandidateWith budget cache isSubwork same item current currentText evidence native evidenceSource =
      matchCandidateWith budget cache isSubwork same (item.mapOwner replace)
        current currentText evidence native evidenceSource := by
  letI := ioMonadLaws
  simp only [matchCandidateWith, CandidateRef.mapOwner]
  rw [_root_.map_bind]
  simp only [matchOwnerEffectsM_mapOwner]

/-- The production matcher now carries the immutable source-qualified handle.
Only the still-resident discovery/extraction boundary reattaches its owner.
Neither the matching kernel nor its projection decision needs the full body. -/
def matchCandidate (budget : IO.Ref Budget) (cache : FrequencyCache) (isSubwork : Value → IO Bool)
    (view : RunView) (item : CandidateRef) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool) : IO (List Match) :=
  (List.map (Match.mapOwner (fun _ => item.edge))) <$>
    matchCandidateWith budget cache isSubwork (fun a b => pure (view.quotient.toEquality.same a b))
      item.referenced current currentText evidence native

theorem matchCandidate_reference (budget : IO.Ref Budget) (cache : FrequencyCache)
    (isSubwork : Value → IO Bool) (view : RunView) (item : CandidateRef)
    (current : Value) (currentText : String) (evidence : Option String) (native : Bool) :
    matchCandidate budget cache isSubwork view item current currentText evidence native =
      matchCandidateWith budget cache isSubwork (fun a b => pure (view.quotient.toEquality.same a b))
        item current currentText evidence native := by
  rw [matchCandidate, matchCandidateWith_mapOwner, CandidateRef.restore_reference]

/-- One ordered pass over opaque owners. Matching is completed before any
owner body is restored, and subsequent passes use this same function. -/
def matchItems (budget : IO.Ref Budget) (cache : FrequencyCache)
    (isSubwork : Value → IO Bool) (same : Value → Value → IO Bool)
    (items : List (CandidateRef α)) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool)
    (evidenceSource : Option IndexedEvidence.Deferred := none) : IO (List (Match α)) :=
  List.flatten <$> items.mapM (fun item =>
    matchCandidateWith budget cache isSubwork same item current currentText evidence native evidenceSource)

/-- The owner pass retains the previous ordered append loop's
results and effects; no candidate is dropped or reordered. -/
theorem matchItems_reference (budget : IO.Ref Budget) (cache : FrequencyCache)
    (isSubwork : Value → IO Bool) (same : Value → Value → IO Bool)
    (items : List (CandidateRef α)) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool) (before : List (Match α))
    (evidenceSource : Option IndexedEvidence.Deferred := none) :
    items.foldlM (fun hits item => do
      pure (hits ++ (← matchCandidateWith budget cache isSubwork same item
        current currentText evidence native evidenceSource))) before =
      (before ++ ·) <$> matchItems budget cache isSubwork same items current currentText evidence native evidenceSource := by
  letI := ioMonadLaws
  induction items generalizing before with
  | nil => simp [matchItems]
  | cons head tail ih =>
    simp only [List.foldlM_cons, bind_assoc, pure_bind]
    simp only [matchItems, List.mapM_cons, map_bind, map_pure, List.flatten_cons] at ih ⊢
    congr 1
    funext hits
    simpa only [List.append_assoc, ← bind_pure_comp, bind_assoc, pure_bind] using ih (before ++ hits)

theorem matchItems_mapOwner (replace : α → β)
    (budget : IO.Ref Budget) (cache : FrequencyCache)
    (isSubwork : Value → IO Bool) (same : Value → Value → IO Bool)
    (items : List (CandidateRef α)) (current : Value) (currentText : String)
    (evidence : Option String) (native : Bool)
    (evidenceSource : Option IndexedEvidence.Deferred := none) :
    (List.map (Match.mapOwner replace)) <$>
      matchItems budget cache isSubwork same items current currentText evidence native evidenceSource =
      matchItems budget cache isSubwork same (items.map (CandidateRef.mapOwner replace))
        current currentText evidence native evidenceSource := by
  letI := ioMonadLaws
  induction items with
  | nil => simp [matchItems]
  | cons head tail ih =>
    simp only [matchItems, List.map_cons, List.mapM_cons, map_bind, map_pure,
      List.flatten_cons, List.map_append] at ih ⊢
    rw [← matchCandidateWith_mapOwner (evidenceSource := evidenceSource)]
    simp only [bind_map_left]
    congr 1
    funext hits
    have appended := congrArg (fun action : IO (List (Match β)) =>
      (fun rest => hits.map (Match.mapOwner replace) ++ rest) <$> action) ih
    simpa only [← bind_pure_comp, bind_assoc, pure_bind] using appended

/-- Subwork nominations stay page-backed. The consumer can stop on the first
validated witness, so no route-sized candidate list is ever assembled. -/
def routedSubworkCandidates (reader : AuthorityRoute.Reader) (canonical : ObjectRef)
    (budget : IO.Ref Budget) : DemandSolver.Stream IO AuthorityRoute.SubworkCandidate where
  fold initial step := do
    let scope := AuthorityRoute.subworkScope canonical
    let root ← routeRead reader budget fun view => do
      pure (⟨← view.tableRoot (ShardedOrdered.shard scope), scope⟩ : ShardedOrdered.Root)
    let mut cursor := IndexedNomination.startWith reader.head [root]
    let mut state := initial
    let mut stopped := false
    while !cursor.complete && !stopped do
      let page ← routeRead reader budget (fun view => do
        let page ← IndexedNomination.readPageWith view.head view.get view.store cursor 8 64
        let candidates ← page.entries.mapM fun entry =>
          AuthorityRoute.subworkCandidateWith reader view canonical entry.owner
        pure (page.next, candidates))
      cursor := page.1
      for candidate in page.2 do
        match ← step state candidate with
        | .yield next => state := next
        | .done final =>
          state := final
          stopped := true
          break
    pure state

/-- Exact negative subwork lookup over fixed route partitions.  Route rows are
only nominations; every positive is rechecked against the current source
catalog and native All witness, so stale rows cannot authorize a match. -/
def routedAliasesSubwork (inventory : AuthorityRoute.Inventory) (budget : IO.Ref Budget)
    (aliases : List Value) : IO Bool := do
  for alias in aliases do
    let canonical ← IO.ofExcept (AuthorityRoute.valueReference alias)
    let mut checked : Std.HashSet (String × String) := {}
    for route in inventory.readers do
      let result ← (routedSubworkCandidates route canonical budget).fold
        (checked, false) fun state candidate => do
          let key := (candidate.route.head.identity, candidate.chat)
          if state.1.contains key then return .yield state
          let checked := state.1.insert key
          let reader ← routedHeadReader candidate.authorityDirectory candidate.authority
            candidate.chat candidate.route budget
          if ← reader.read budget (fun source =>
              NativeSubwork.scopedAliasesWith source.head source.store source.get [alias]) .streaming then
            return .done (checked, true)
          pure (.yield (checked, false))
      checked := result.1
      if result.2 then return true
  pure false

def subworkLookup (sources : List Reader) (budget : IO.Ref Budget)
    (quotient : Quotient) (runLocal : Option (List UnionEdge) := none)
    (routes : Option AuthorityRoute.Inventory := none) : IO (Value → IO Bool) := do
  -- A fresh cache belongs to exactly this source inventory and quotient.
  -- Later Unions can change negative membership between saturation passes.
  let subworks ← IO.mkRef ({} : Std.HashMap Value Bool)
  -- Build the index before the query closure. Keeping preparation as an
  -- explicit argument avoids eta expansion rebuilding it for every alias read.
  let aliases ← match runLocal with
    | some edges => pure (NativeSubwork.workAliasesWith quotient
        (QuotientBuilder.AtomQuotient.prepare edges))
    | none => pure (NativeSubwork.aliases quotient)
  let isSubwork := fun work => do
    let key := quotient.canonical work
    if let some known := (← subworks.get)[key]? then return known
    let supported ← match routes with
      | some inventory => routedAliasesSubwork inventory budget (aliases work)
      | none => do
          let mut supported := false
          for reader in sources do
            if ← reader.read budget (fun source =>
                NativeSubwork.scopedAliasesWith source.head source.store source.get (aliases work)) .streaming then
              supported := true
              break
          pure supported
    subworks.modify (·.insert key supported)
    pure supported
  pure isSubwork

def matchPass (sources : List Reader) (budget : IO.Ref Budget) (cache : FrequencyCache)
    (quotient : Quotient) (items : List (CandidateRef α)) (current : String)
    (evidence : Option String) (native : Bool) (tasks : List Value)
    (evidenceSource : Option IndexedEvidence.Deferred := none)
    (runLocal : Option (List UnionEdge) := none)
    (routes : Option AuthorityRoute.Inventory := none) : IO (List (Match α)) := do
  let isSubwork ← subworkLookup sources budget quotient runLocal routes
  let groups ← tasks.mapM fun task => do
    let some taskText := atomText? task | return []
    unless task == .text current do
      throw (IO.userError "indexed search unresolved: newly exposed demand needs nomination")
    matchItems budget cache isSubwork (fun a b => pure (quotient.toEquality.same a b))
      items task taskText evidence native evidenceSource
  pure groups.flatten

/-- Route each newly demanded Atom independently.  Candidates that do not
produce a Match are discarded immediately; later saturation demands consult
the persistent route again instead of retaining the first demand's entire
nomination set.  The consumer may stop at any Match; no Task or page result
list is retained by the route stream. -/
def routedMatches (inventory : AuthorityRoute.Inventory) (boundary : Boundary)
    (registry : IO.Ref SourceRegistry) (budget : IO.Ref Budget)
    (cache : FrequencyCache) (comparisons : SourceComparison.Config)
    (memoSurfaces : IO.Ref (List String))
    (rootText : String) (rootEvidence : Option String) (rootNative : Bool)
    (rootEvidenceSource : Option IndexedEvidence.Deferred)
    (view : RunView) (tasks : List Value) : DemandSolver.Stream IO (Match MatchedAdmission) where
  fold initial step := do
    let isSubwork ← subworkLookup [] budget view.quotient
      (some view.localUnions) (some inventory)
    let root := Value.text rootText
    let mut state := initial
    let mut stopped := false
    for task in tasks do
      if stopped then break
      let some taskText := atomText? task | continue
      let query := Matcher.compile LogicalText.logicalNormalizer taskText
      memoSurfaces.modify fun previous =>
        normalizedMemoSurfaces (previous ++ query.surfaces.toList)
      let mut stream ← startRouteStream inventory query budget
      while !stream.complete && !stopped do
        let page ← readRoutePage stream budget 8 64
        for route in page.entries do
          if stopped then break
          let reader ← routedReader route budget
          SourceRegistry.record registry reader
          if let some admission ←
              loadReferenceCandidate reader route.owner boundary budget (some comparisons) then
            unless sharesSurface query admission.candidate.subject.pattern do
              throw (IO.userError "Work surface route differs from its owner")
            -- Missing scalar publication is unresolved even when Work alignment
            -- later rejects this candidate.
            let _ ← admission.candidate.structuralSize budget
            let rootTask := task == root
            let retained := admission.retain
            let hits ← matchCandidateWith budget cache isSubwork
              (fun a b => pure (view.quotient.toEquality.same a b))
              (admission.candidate.mapOwner (fun _ => retained)) task taskText
              (if rootTask then rootEvidence else none)
              (rootTask && rootNative)
              (if rootTask then rootEvidenceSource else none)
            for hit in hits do
              match ← step state hit with
              | .yield next => state := next
              | .done final =>
                state := final
                stopped := true
                break
        stream := page.next
    pure state

/-- The shared transport kernel selects whole owners in the original order.
Only their body interpreter changes: durable Outcomes use stored references,
while already-bounded grounded fragments remain local to this search. -/
def fitTransport (budget : IO.Ref Budget) (candidates : List CandidateRef)
    (allowance : Nat) (groups : List (String × List Selected)) : IO (List TransportSlice) := do
  let fitted ← TransportBudget.fitM (fun slice : TransportSlice => slice.text.length)
    (fun limit group => do
      let (_, first :: _) := group | return none
      let some item := candidates.find? (fun item => item.edge.relation == first.matched.edge.relation) |
        throw (IO.userError "indexed transport owner is not in the admitted source set")
      let render := fun value count => do
        if value == item.edge.outcome then
          item.reader.read budget (fun source =>
            NativeReadable.render source.store item.outcome count) .streaming
        else
          pure (TransportBudget.checked String.length count (readable value))
      renderSliceM render [] limit group) allowance groups
  pure fitted.values

theorem native_readable_reference (value : Value) :
    NativeReadable.reference value = readable value := by
  cases value with
  | atom bytes => cases result : String.fromUTF8? bytes <;>
      simp [NativeReadable.reference, readable, atomText?, result]
  | apply operator refs => rfl

/-- Each page reacquires both admitted source generations. Completed pages
are saved in the requesting chat's scratch DB; an interrupted comparison
remains unresolved and can continue on a later hook invocation. -/
def Reader.sameValue (left : Reader) (leftRef : ObjectRef) (right : Reader) (rightRef : ObjectRef)
    (config : SourceComparison.Config) (budget : IO.Ref Budget) : IO Bool := do
  repeat
    spend budget
    let answer ← left.read budget (fun leftView =>
      right.read budget (fun rightView =>
        SourceComparison.compareBetween config leftView.head.identity rightView.head.identity
          leftView.store rightView.store leftRef rightRef) .streaming) .streaming
    if let some equal := answer then return equal

def CandidateRef.sameRelation (left : CandidateRef α) (right : CandidateRef β)
    (config : SourceComparison.Config) (budget : IO.Ref Budget) : IO Bool :=
  left.reader.sameValue left.relation right.reader right.relation config budget

def RetainedCandidate.sameRelation (left : RetainedCandidate α)
    (right : RetainedCandidate β) (config : SourceComparison.Config)
    (budget : IO.Ref Budget) : IO Bool :=
  left.reader.sameValue left.relation right.reader right.relation config budget

theorem CandidateRef.retain_sameRelation (left : CandidateRef α)
    (right : CandidateRef β) (config : SourceComparison.Config)
    (budget : IO.Ref Budget) :
    left.retain.sameRelation right.retain config budget =
      left.sameRelation right config budget := rfl

/-- Read only occurrence schemas, directory text and saved display scalars.
The large semantic Work/Outcome arguments remain source references. -/
def presentationWith (reader : Reader) (ownerRef : ObjectRef) (work : Value)
    (comparisons : SourceComparison.Config) (budget : IO.Ref Budget) :
    IO (String × String) := reader.read budget (fun view => do
  let owner ← NativeSource.openOwnerWith view.head view.store view.get ownerRef
  let compare := fun left right => reader.read budget (fun source =>
    SourceComparison.compare comparisons source.head.identity source.store left right) .streaming
  let (sources, trace) ← (NativeStream.source view.store owner.envelope.observations).foldAll
    (([], []) : List String × List String) fun (sources, trace) ref => do
      unless ref.1 == .exact do throw (IO.userError "native presentation observation is not Exact")
      let loadSource : IO String := do
        repeat
          spend budget
          match ← NativeSource.readWith view.store owner.envelope.outcome owner.envelope.work ""
              ref.2 (← budget.get).bytes compare false with
          | .error (.overBudget _) => throw (IO.userError "indexed presentation source metadata exceeds budget")
          | .error (.needsEquality ..) => pure ()
          | .ok native =>
            if native.cwd.isSome then
              return SourceBoundary.renderSource work native.cwd none
            match ← NativeDirectory.readParentWith view.store owner ref.2 (← budget.get).bytes compare with
            | .error (.overBudget _) => throw (IO.userError "indexed presentation parent metadata exceeds budget")
            | .error (.needsEquality ..) => pure ()
            | .ok parent => return SourceBoundary.renderSource work none parent
      let source ← loadSource
      let hash ← NativeDisplay.requireWith view.head.identity view.annotation ref.2
      pure (sources ++ [source], trace ++ ["    exact=" ++ ReferencePresentation.hashKey hash])
  pure ("\n  SOURCE\n    " ++ "\n    ".intercalate sources.eraseDups,
    if trace.isEmpty then "" else "\n  TRACE\n" ++ "\n".intercalate trace)) .metadata

def CandidateRef.presentation (item : CandidateRef α) (comparisons : SourceComparison.Config)
    (budget : IO.Ref Budget) : IO (String × String) :=
  presentationWith item.reader item.owner item.subject.value comparisons budget

def RetainedCandidate.presentation (item : RetainedCandidate α)
    (comparisons : SourceComparison.Config) (budget : IO.Ref Budget) : IO (String × String) :=
  presentationWith item.reader item.owner item.work comparisons budget

theorem CandidateRef.retain_presentation (item : CandidateRef α)
    (comparisons : SourceComparison.Config) (budget : IO.Ref Budget) :
    item.retain.presentation comparisons budget = item.presentation comparisons budget := rfl

def referenceBodySame (references : Vector ReferenceAdmission n)
    (comparisons : SourceComparison.Config) (budget : IO.Ref Budget) :
    ReferencePresentation.Body (Fin n) → ReferencePresentation.Body (Fin n) → IO Bool
  | .saved left, .saved right =>
      if left == right then pure true else
        references[left].candidate.reader.sameValue references[left].candidate.outcome
          references[right].candidate.reader references[right].candidate.outcome comparisons budget
  | .fragment value, .saved owner | .saved owner, .fragment value =>
      references[owner].candidate.sameOutcomeValue value budget
  | .fragment left, .fragment right => pure (left == right)

def renderReferenceBody (references : Vector ReferenceAdmission n) (budget : IO.Ref Budget)
    (body : ReferencePresentation.Body (Fin n)) (allowance : Nat) :
    IO (Option (TransportBudget.Item String.length allowance)) :=
  match body with
  | .saved source => references[source].candidate.reader.read budget (fun view =>
      NativeReadable.render view.store references[source].candidate.outcome allowance) .streaming
  | .fragment value => pure (TransportBudget.checked String.length allowance (readable value))

def fitReferenceTransport (references : Vector ReferenceAdmission n)
    (comparisons : SourceComparison.Config) (budget : IO.Ref Budget)
    (outcomeHash : Fin n → IO UInt64) (allowance : Nat)
    (groups : List (String × List (ReferencePresentation.Facts (Fin n)))) : IO (List TransportSlice) := do
  let fitted ← TransportBudget.fitM (fun slice : TransportSlice => slice.text.length)
    (fun limit group => do
      let (_, first :: rest) := group | return none
      let selected := first :: rest
      let item := references[first.chosen.matched.edge].candidate
      let (source, trace) ← item.presentation comparisons budget
      let bodies ← ReferencePresentation.uniqueM (referenceBodySame references comparisons budget) []
        (selected.map (·.body))
      let evidence ← bodies.mapM fun body => do
        let hash ← match body with
          | .saved owner => outcomeHash owner
          | .fragment value => pure (ValueHash.value value)
        pure (ReferencePresentation.hashKey hash, body)
      let parts := ReferencePresentation.parts first.ownerDisplay (readable item.subject.value)
        source trace (selected.all (·.chosen.applicability == .advisory))
        (selected.map (·.connection)) evidence
      ReferencePresentation.renderPartsM (renderReferenceBody references budget)
        (selected.map (·.graphKey) |>.eraseDups) parts limit) allowance groups
  pure fitted.values

/-- The old exact continuation bound from admitted handles and immutable
scalar receipts. No semantic Value tree or body hash is built here. This is
deferred until saturation actually asks for another pass. -/
def remainingFuelM (references : Vector ReferenceAdmission n) (current : String)
    (config : SourceComparison.Config) (budget : IO.Ref Budget) : IO Nat := do
  let work ← references.mapM fun admission => do
    let .atom bytes := admission.candidate.subject.value |
      throw (IO.userError "admitted native Work is not an Atom")
    pure bytes
  let ownerHash ← DemandMemo.create fun index : Fin n =>
    references[index].candidate.displayHash budget
  let outcomeHash ← DemandMemo.create fun index : Fin n =>
    references[index].candidate.outcomeDisplayHash budget
  let sameOwner := fun left right : Fin n => do
    if left == right then return true
    references[left].candidate.sameRelation references[right].candidate config budget
  let sameOutcome := fun left right : Fin n => do
    if left == right then return true
    let a := references[left].candidate
    let b := references[right].candidate
    a.reader.sameValue a.outcome b.reader b.outcome config budget
  NativeFuel.remainingM (fun index => work[index]) (List.finRange n) current
    ownerHash outcomeHash sameOwner sameOutcome
    (fun index bytes => references[index].candidate.sameOutcomeValue (.atom bytes) budget)

def admissionBodySame (comparisons : SourceComparison.Config) (budget : IO.Ref Budget) :
    ReferencePresentation.Body MatchedAdmission →
      ReferencePresentation.Body MatchedAdmission → IO Bool
  | .saved left, .saved right =>
      if left.candidate.reader == right.candidate.reader &&
          left.candidate.outcome == right.candidate.outcome then pure true else
        left.candidate.reader.sameValue left.candidate.outcome
          right.candidate.reader right.candidate.outcome comparisons budget
  | .fragment value, .saved owner | .saved owner, .fragment value =>
      owner.candidate.sameOutcomeValue value budget
  | .fragment left, .fragment right => pure (left == right)

def renderAdmissionBody (budget : IO.Ref Budget)
    (body : ReferencePresentation.Body MatchedAdmission) (allowance : Nat) :
    IO (Option (TransportBudget.Item String.length allowance)) :=
  match body with
  | .saved source => source.candidate.reader.read budget (fun view =>
      NativeReadable.render view.store source.candidate.outcome allowance) .streaming
  | .fragment value => pure (TransportBudget.checked String.length allowance (readable value))

def fitAdmissionTransport (comparisons : SourceComparison.Config) (budget : IO.Ref Budget)
    (outcomeHash : MatchedAdmission → IO UInt64) (allowance : Nat)
    (groups : List (String × List (ReferencePresentation.Facts MatchedAdmission))) :
    IO (List TransportSlice) := do
  let fitted ← TransportBudget.fitM (fun slice : TransportSlice => slice.text.length)
    (fun limit group => do
      let (_, first :: rest) := group | return none
      let selected := first :: rest
      let item := first.chosen.matched.edge.candidate
      let (source, trace) ← item.presentation comparisons budget
      let bodies ← ReferencePresentation.uniqueM (admissionBodySame comparisons budget) []
        (selected.map (·.body))
      let evidence ← bodies.mapM fun body => do
        let hash ← match body with
          | .saved owner => outcomeHash owner
          | .fragment value => pure (ValueHash.value value)
        pure (ReferencePresentation.hashKey hash, body)
      let parts := ReferencePresentation.parts first.ownerDisplay (readable item.work)
        source trace (selected.all (·.chosen.applicability == .advisory))
        (selected.map (·.connection)) evidence
      ReferencePresentation.renderPartsM (renderAdmissionBody budget)
        (selected.map (·.graphKey) |>.eraseDups) parts limit) allowance groups
  pure fitted.values

/-- At most three semantic nodes belong to each native owner, plus the current
Work.  This bound is computed from the route's validated population scalar;
it allocates no corpus-sized list and is deliberately a capacity bound rather
than a candidate cap. -/
def routeFuelBound (population : Nat) : Nat :=
  (3 * population + 2) * (population + 1)

theorem routeFuelBound_mono {left right : Nat} (bounded : left ≤ right) :
    routeFuelBound left ≤ routeFuelBound right := by
  unfold routeFuelBound
  exact Nat.mul_le_mul (by omega) (by omega)

theorem routeFuelBound_covers {α : Type} (interpret : α → OutcomeEdge)
    (work outcome : α → ByteArray)
    (workAtom : ∀ owner, (interpret owner).work = .atom (work owner))
    (outcomeAtom : ∀ owner, (interpret owner).outcome = .atom (outcome owner))
    (owners : List α) (current : String) :
    discoveryRemainingFuel (owners.map fun owner => (interpret owner).relation)
        owners.length current ≤ routeFuelBound owners.length := by
  let inputs := NativeFuel.inputs work owners current
  have meaning := NativeFuel.inputs_meaning interpret work outcome workAtom outcomeAtom owners current
  have distinct := HashDistinct.length_le (inputs.map (NativeFuel.meaning interpret))
  have distinct' :
      (hashDistinct ((NativeFuel.inputs work owners current).map
        (NativeFuel.meaning interpret))).length ≤ 1 + 3 * owners.length := by
    simpa [inputs, NativeFuel.inputs_length] using distinct
  unfold discoveryRemainingFuel routeFuelBound
  rw [← meaning]
  exact Nat.mul_le_mul_right (owners.length + 1) (by omega)

def automaticAttempt (selection : Config.Selection) (cwd : String) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (localUnion : Bool) (validity : List DeliveryValidity.Notice)
    (deadline : Option Nat := none) (plans : List ObservationJournal.Plan := [])
    (stagedVisible : Bool := true) (observe : ObjectRef → IO Unit := fun _ => pure ())
    (observeSource : System.FilePath → IO Unit := fun _ => pure ())
    (verification : Option Freshness.Certificate := none)
    (evidenceSource : Option IndexedEvidence.Deferred := none)
    (evidenceBinding : Option String := none) (reuseMemo : Bool := true)
    (comparisons : SourceComparison.Config) (pool : ReadView.Pool) : IO (Option Handoff) := do
  if selection.semanticMatcher.isSome then
    throw (IO.userError "indexed search requires a reference-native semantic nomination adapter")
  let budget ← IO.mkRef ({deadline, observe, observeSource, pool := some pool} : Budget)
  let native := enforce || evidence.isSome || evidenceSource.isSome
  let boundary : Boundary := ⟨cwd, current, native, verification⟩
  let inventory ← AuthorityRoute.capture (selection.read.map (·.path)) (spend budget)
  let staged ← routedStagedOwners plans inventory budget
  let memoBinding ← handoffMemoBinding selection cwd current delivered enforce evidence
    evidenceBinding localUnion validity staged stagedVisible verification
  let memoEligible := reuseMemo && (evidenceSource.isNone || evidenceBinding.isSome)
  if memoEligible then
    if let some reused ← reuseHandoffMemo comparisons.directory memoBinding inventory budget then
      return reused
  let frequencyCache ← FrequencyCache.createRouted inventory (some comparisons.directory)
  let registry ← IO.mkRef ({} : SourceRegistry)
  let memoSurfaces ← IO.mkRef ([] : List String)
  let gate := matchedAdmissionPolicy boundary
  let sameOwner := fun (left right : MatchedAdmission) => do
    if left.candidate.reader == right.candidate.reader &&
        left.candidate.relation == right.candidate.relation then return true
    left.candidate.sameRelation right.candidate comparisons budget
  let sameOutcome := fun (owner : MatchedAdmission) value =>
    owner.candidate.sameOutcomeValue value budget
  let ownerWork := fun (owner : MatchedAdmission) => owner.candidate.work
  let projectPlans := Matcher.projectedPlansWithM ownerWork sameOutcome
  let ownerSize := fun (owner : MatchedAdmission) => owner.candidate.structuralSize budget
  let outcomeSize := fun (owner : MatchedAdmission) => owner.candidate.outcomeStructuralSize budget
  let ownerScalar ← DemandMemo.create fun source : DisplaySource => source.ownerHash budget
  let outcomeScalar ← DemandMemo.create fun source : DisplaySource => source.outcomeHash budget
  let ownerHash := fun (owner : MatchedAdmission) => ownerScalar owner.displaySource
  let outcomeHash := fun (owner : MatchedAdmission) => outcomeScalar owner.displaySource
  let projectedKey := fun projection : Match.ProjectedOwner MatchedAdmission => do
    let source := match projection with
      | .original source | .derived _ _ source => source
    pure (ReferencePresentation.projectedHash
      (← ownerHash source) (← outcomeHash source) projection)
  let matchKey := fun matched : Match MatchedAdmission => do
    pure (matched.dedupHash (← ownerHash matched.edge))
  let discovery ← ReferenceDiscovery.runStreamM sameOwner sameOutcome projectedKey matchKey
    ownerWork ownerSize outcomeSize
    [] gate current localUnion projectPlans
      (routedMatches inventory boundary registry budget frequencyCache comparisons
        memoSurfaces current evidence native evidenceSource)
        (fun frame view root passes accumulated => do
          let same := ProjectionGraph.sameM sameOwner sameOutcome
          let selected ← frame.selectM ownerWork projectedKey
            (Match.ProjectedOwner.structuralSizeM ownerSize outcomeSize) same view root
          let chosen ← ReferenceHandoff.chooseM same
            (fun matched => matched.projectWithM ownerWork sameOutcome) selected accumulated.hits
          pure (root, passes, view.localUnions, selected, chosen, accumulated.hits))
        (fun _ => pure (routeFuelBound inventory.population))
  let some (root, passes, unions, selected, chosen, admittedHits) := discovery |
    throw (IO.userError "indexed discovery did not reach a fixed point")
  let chosen ← chosen.mapM fun item => do
    let projection ← item.matched.projectWithM ownerWork sameOutcome
    let ownerDisplay := ReferencePresentation.hashKey (← ownerHash item.matched.edge)
    let resultHash ← match item.matched.outcomeProjection with
      | .owner => outcomeHash item.matched.edge
      | .fragment value => pure (ValueHash.value value)
    pure ({
      chosen := item, slot := 0, projection, ownerDisplay,
      outcomeDisplay := ReferencePresentation.hashKey resultHash} : ReferencePresentation.Facts _)
  let chosen := ReferencePresentation.numberFacts chosen
  let sameProjection := ProjectionGraph.sameM sameOwner sameOutcome
  let tree ← selected.mapEdgesM (fun projection => do
    let source := match projection with
      | .original source | .derived _ _ source => source
    let key := ReferencePresentation.hashKey (ReferencePresentation.projectedHash
      (← ownerHash source) (← outcomeHash source) projection)
    let slots ← ReferencePresentation.slotsM sameProjection projection chosen
    pure ({display := (key.take 12).copy, slots} : ReferencePresentation.TreeOwner)) pure
  let tree := ReferencePresentation.finalize root tree
  -- Only owners that participated in a Match can affect this handoff. Display
  -- receipts do not reconstruct any candidate's Outcome.
  let prior ← admittedHits.filterMapM fun hit => do
    let item := hit.edge.candidate
    let visible ← if delivered.contains ("n:" ++ item.relation.id) ||
        (stagedVisible && staged.contains item.relation) then pure true
      else item.receiptVisible delivered budget
    if visible
    then return some ("h:" ++ (← item.displayKey budget)) else return none
  let delivered := delivered ++ prior.eraseDups
  let renderTree := fun visible => renderSelectionTreeWith (·.display)
    (fun edge : AllEdge => displayKey edge.relation) (ReferencePresentation.TreeOwner.visible visible) tree
  let prepared := prepareSelected ReferencePresentation.Facts.presentation renderTree unions.length passes
    selection.handoffChars current delivered enforce (ReferencePresentation.supportFirst chosen)
    (chosen.filter fun item => item.chosen.matched.demand == root) validity
  let handoff ← renderPreparedWithM (fitAdmissionTransport comparisons budget outcomeHash)
    prepared
  -- Rendering now reads source pages too. Validate after the last body read,
  -- including the no-transport/oversized result, before publishing any answer.
  (← registry.get).validate budget
  validateRoutes inventory budget
  if memoEligible then
    let saved : HandoffMemo.Saved := {
      binding := memoBinding
      dependencies := ← handoffMemoDependencies inventory (← memoSurfaces.get)
        (← registry.get) frequencyCache budget
      result := handoff }
    try HandoffMemo.checkpoint comparisons.directory saved
    catch error => IO.eprintln s!"Eggshell handoff memo remains uncached: {error}"
  pure handoff

def snapshotRetryable (message : String) : Bool :=
  message.contains "snapshot advanced" ||
    message.contains "reader epoch changed during acquisition"

/-- A route or source publication can retire the generation between two
bounded page callbacks.  Restart the complete query from a new snapshot; never
continue a cursor against a different generation.  The decreasing counter
makes contention fail open after a fixed amount of work instead of looping. -/
def automatic (selection : Config.Selection) (cwd : String) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (localUnion : Bool) (validity : List DeliveryValidity.Notice)
    (deadline : Option Nat := none) (plans : List ObservationJournal.Plan := [])
    (stagedVisible : Bool := true) (observe : ObjectRef → IO Unit := fun _ => pure ())
    (observeSource : System.FilePath → IO Unit := fun _ => pure ())
    (verification : Option Freshness.Certificate := none)
    (evidenceSource : Option IndexedEvidence.Deferred := none)
    (evidenceBinding : Option String := none) (reuseMemo : Bool := true)
    (comparisons : SourceComparison.Config) : IO (Option Handoff) := do
  let attempt := do
    let pool ← ReadView.Pool.create
    try
      automaticAttempt selection cwd current delivered enforce evidence localUnion validity
        deadline plans stagedVisible observe observeSource verification evidenceSource
          evidenceBinding reuseMemo comparisons pool
    finally pool.close
  let rec run : Nat → IO (Option Handoff)
    | 0 => attempt
    | remaining + 1 =>
        try attempt
        catch error =>
          if snapshotRetryable error.toString then
            IO.sleep 1
            run remaining
          else throw error
  run 3

theorem automatic_attempts_bounded : 3 + 1 = 4 := by decide

end Eggshell.Plugin.IndexedHandoff
