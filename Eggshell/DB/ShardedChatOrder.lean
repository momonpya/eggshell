module

public import Eggshell.DB.ShardedOrdered
public import Eggshell.DB.KeyCodec

@[expose] public section
namespace Eggshell.DB.ShardedChatOrder

open Lean Storage

/-- One surface owns a radix directory of exact UTF-8 chat keys.  Each chat
then owns an ordinal radix tree.  Retrieval therefore visits
`chat × sourceOrdinal` order directly instead of materializing and sorting all
matching owners after the read. -/
structure ChatRoot where
  format : String := "eggshell.sharded-chat-order.v1"
  chat : String
  postings : ObjectRef
  deriving BEq, DecidableEq

def ChatRoot.valid (entry : ChatRoot) : Bool :=
  entry.format == "eggshell.sharded-chat-order.v1" && entry.postings.valid

def ChatRoot.encode (entry : ChatRoot) : Object :=
  .record (toJson (entry.format, entry.chat)).compress [entry.postings]

def ChatRoot.decode (object : Object) : Except String ChatRoot := do
  let .record metadata [postings] := object |
    throw "invalid sharded chat posting root"
  let (format, chat) : String × String ← Json.parse metadata >>= fromJson?
  let entry : ChatRoot := {format, chat, postings}
  unless entry.valid do throw "unsupported sharded chat posting root"
  pure entry

def chatKey (chat : String) : Radix.Key := bits chat.toUTF8

/-- Full UTF-8 is the routing identity.  No digest, basename or path alias can
merge two chats in this index. -/
theorem chatKey_injective {left right : String} (same : chatKey left = chatKey right) :
    left = right := by
  have encoded : left.toUTF8 = right.toUTF8 := bits_injective same
  exact String.toByteArray_inj.mp (by
    simpa only [String.toUTF8_eq_toByteArray] using encoded)

def chatRootAt (store : ObjectStore) (surface : Option ObjectRef)
    (chat : String) : IO (Option ChatRoot) := do
  let some reference ← DB.get store surface (chatKey chat) | return none
  let entry ← IO.ofExcept (ChatRoot.decode (← store.get reference))
  unless entry.chat == chat do
    throw (IO.userError "sharded chat key differs from its exact chat")
  pure (some entry)

/-- Update one exact `(surface, chat, sourceOrdinal)` cell.  Empty ordinal
trees remove their chat and empty chat directories remove the surface route;
there are no tombstone-only search trees. -/
def set (tx : Transaction) (scope chat : String) (ordinal : Nat)
    (value : Option ObjectRef) : IO Transaction := do
  let store := tx.base.db.objects.store
  let route := ShardedOrdered.address scope
  let surface ← ShardedOrdered.rootRefAt tx scope route
  let current ← chatRootAt store surface chat
  let postings := current.map (·.postings)
  let key := OrderedKey.encode ordinal
  let previous ← DB.get store postings key
  if previous == value then return tx
  if previous.isSome && value.isSome then
    throw (IO.userError "sharded chat rank already belongs to another owner")
  let postings ← DB.edit store postings key value
  let chatEntry ← postings.mapM fun root =>
    store.put (ChatRoot.encode {chat, postings := root})
  let surface ← DB.edit store surface (chatKey chat) chatEntry
  let directoryEntry ← surface.mapM fun root =>
    store.put (ShardedOrdered.Entry.encode ⟨scope, root⟩)
  tx.nestedSet (tableKey route.directory) route.key directoryEntry

def root (getKey : String → IO (Option ObjectRef)) (scope : String) : IO ShardedOrdered.Root := do
  pure ⟨← tableRootWith getKey (ShardedOrdered.shard scope), scope⟩

structure Current where
  chat : String
  postings : Cursor
  deriving ToJson, FromJson

/-- At most one posting cursor is live in addition to the chat radix cursor.
Neither previously emitted owners nor unopened chats are retained. -/
structure Stream where
  chats : Cursor
  current : Option Current := none
  deriving ToJson, FromJson

def Stream.begin (surface : Option TableRoot) : Stream :=
  ⟨Cursor.begin surface, none⟩

def start (store : ObjectStore) (root : ShardedOrdered.Root) : IO Stream := do
  pure (Stream.begin (← root.resolve store))

def Stream.complete (stream : Stream) : Bool :=
  stream.current.isNone && stream.chats.todo.isEmpty

structure Entry where
  chat : String
  owner : ObjectRef
  deriving BEq, DecidableEq

structure Page (budget : Nat) where
  entries : Array Entry
  bounded : entries.size ≤ budget
  next : Stream

/-- Bounded traversal of the two-level index.  One transition either advances
one bounded radix page or emits one owner; a caller can checkpoint `next`
without retaining the emitted prefix. -/
def readPage (store : ObjectStore) (stream : Stream) (budget : Nat := 32)
    (steps : Nat := 128) : IO (Page budget) := do
  unless 0 < budget && budget ≤ 256 && 0 < steps && steps ≤ 1024 do
    throw (IO.userError "invalid sharded chat traversal budget")
  let mut result : Page budget := ⟨#[], by simp, stream⟩
  for _ in [:steps] do
    if room : result.entries.size < budget then
      match result.next.current with
      | some current =>
          let page ← rows store current.postings 1 32
          if let some owner := page.values[0]? then
            result := ⟨result.entries.push ⟨current.chat, owner⟩,
              by simp only [Array.size_push]; omega,
              {result.next with current := some {current with postings := page.next}}⟩
          else if page.next.todo.isEmpty then
            result := {result with next := {result.next with current := none}}
          else
            result := {result with next :=
              {result.next with current := some {current with postings := page.next}}}
      | none =>
          if result.next.chats.todo.isEmpty then break
          let page ← rows store result.next.chats 1 32
          if let some reference := page.values[0]? then
            let entry ← IO.ofExcept (ChatRoot.decode (← store.get reference))
            result := {result with next := {
              chats := page.next
              current := some ⟨entry.chat, Cursor.begin
                (TableRoot.fromIndex (some entry.postings))⟩ }}
          else
            result := {result with next := {result.next with chats := page.next}}
    else break
  pure result

theorem page_bounded (page : Page budget) : page.entries.size ≤ budget := page.bounded

/-- A chat-directory edit cannot change any other complete UTF-8 key. -/
theorem chat_edit_separates (resolve : ρ → Radix.Key → Option α)
    (tree : Radix.Tree α ρ) (chat other : String) (value : Option α)
    (next : Radix.Node α ρ)
    (accepted : Radix.update tree (chatKey chat) value = .ok next)
    (different : other ≠ chat) :
    Radix.lookup resolve next.tree (chatKey other) =
      Radix.lookup resolve tree (chatKey other) := by
  rw [Radix.update_lookup resolve tree (chatKey chat) value next accepted]
  have unequal : chatKey other ≠ chatKey chat := by
    intro same
    exact different (chatKey_injective same)
  simp [unequal]

end Eggshell.DB.ShardedChatOrder
