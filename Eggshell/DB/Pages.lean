module

public import Eggshell.DB.RadixPage

@[expose] public section
namespace Eggshell.DB
open Lean Storage

def byteBits (byte : UInt8) : Radix.Key :=
  (List.range 8).map fun bit =>
    byte.toNat / 2 ^ (7 - bit) % 2 == 1

def bits (bytes : ByteArray) : Radix.Key := bytes.data.toList.flatMap byteBits

def stemBytes (key : Radix.Key) : ByteArray :=
  ByteArray.mk (key.toArray.map fun bit => if bit then 1 else 0)

def stemBits (bytes : ByteArray) : Except String Radix.Key := do
  unless bytes.data.all (fun byte => byte == 0 || byte == 1) do
    throw "invalid radix key encoding"
  pure (bytes.data.toList.map (· == 1))

def putBytes (store : ObjectStore) (bytes : ByteArray) : IO ObjectRef :=
  store.putBytes bytes

def readRange (store : ObjectStore) (ref : ObjectRef) (start count : Nat) : IO ByteArray := do
  unless start + count ≤ ref.bytes do throw (IO.userError "radix range exceeds immutable object")
  let mut cursor := rangeCursor ref start count
  let mut result := ByteArray.empty
  repeat
    let page ← store.readPage cursor
    result := result ++ page.data
    if page.complete then return result
    cursor := page.next

def readStemRange (store : ObjectStore) (stem : Stem) (offset count : Nat) : IO Radix.Key := do
  unless stem.valid && offset + count ≤ stem.count do
    throw (IO.userError "invalid radix stem range")
  stem.readM (fun source start count => do
    IO.ofExcept (stemBits (← readRange store source start count))) offset count

def readStem (store : ObjectStore) (stem : Stem) (limit : Nat) : IO Radix.Key :=
  readStemRange store stem 0 (min limit stem.count)

/-- Co-locate ordinary prefixes with their node. Only oversized keys create
a separate chunked object; a tree split preserves the immutable slice. -/
def saveStemM [Monad m] (save : Radix.Key → m ObjectRef) (key : Radix.Key) : m Stem := do
  if key.length ≤ inlineStemBits then return Stem.embedded key
  let reference ← save key
  pure ⟨.external reference, 0, key.length⟩

theorem saveStemM_inline [Monad m] (save : Radix.Key → m ObjectRef) (key : Radix.Key)
    (small : key.length ≤ inlineStemBits) :
    saveStemM save key = pure (Stem.embedded key) := by
  simp [saveStemM, small]

def suffix : Radix.Key → Radix.Key → Option Radix.Key
  | [], key => some key
  | _ :: _, [] => none
  | expected :: stem, bit :: key => if bit = expected then suffix stem key else none

theorem suffix_length {stem key rest : Radix.Key} (found : suffix stem key = some rest) :
    stem.length + rest.length = key.length := by
  induction stem generalizing key with
  | nil => simp only [suffix, Option.some.injEq] at found; subst rest; simp
  | cons bit stem ih =>
    cases key with
    | nil => simp [suffix] at found
    | cons head key =>
      simp only [suffix] at found
      split at found
      · have := ih found; simp only [List.length_cons]; omega
      · contradiction

theorem suffix_tail_lt {stem key tail : Radix.Key} {bit : Bool}
    (found : suffix stem key = some (bit :: tail)) : tail.length < key.length := by
  have consumed := suffix_length found
  simp only [List.length_cons] at consumed
  omega

abbrev Tree := Radix.Tree ObjectRef ObjectRef
def linked (ref : Option ObjectRef) : Tree := ref.map Radix.Tree.link |>.getD .empty

/-- This observer counts actual node reads; it never changes traversal. -/
abbrev Observe := ObjectRef → IO Unit

def loadPage (store : ObjectStore) (ref : ObjectRef) (observe : Observe) : IO Page := do
  observe ref
  IO.ofExcept (Page.decode (← store.get ref))

/-- Costs of the executed lookup, including a negative read. These bounds
cover index nodes and stem bits, not filesystem latency or process RSS. -/
structure LookupResult (keyLength : Nat) where
  value : Option ObjectRef
  nodes : Nat
  keyBits : Nat
  nodes_bound : nodes ≤ keyLength + 1
  keyBits_bound : keyBits ≤ keyLength

/-- Read only the query path. Every successful execution carries a proof of
its traversal bounds; early failure is never reported as an absent key. -/
def lookup (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key)
    (observe : Observe := fun _ => pure ()) : IO (LookupResult key.length) := do
  let some ref := root | return ⟨none, 0, 0, by omega, by omega⟩
  let page ← loadPage store ref observe
  if page.stem.count > key.length then return ⟨none, 1, 0, by omega, by omega⟩
  let stem ← readStem store page.stem key.length
  if within : stem.length ≤ key.length then
    match found : suffix stem key with
    | none => return ⟨none, 1, stem.length, by omega, within⟩
    | some remaining =>
      have consumed := suffix_length found
      match shape : remaining with
      | [] => return ⟨page.value, 1, stem.length, by omega, within⟩
      | bit :: rest =>
        have smaller : rest.length < key.length := by
          rw [shape] at consumed
          simp only [List.length_cons] at consumed
          omega
        let tail ← lookup store (if bit then page.one else page.zero) rest observe
        return ⟨tail.value, tail.nodes + 1, stem.length + tail.keyBits, by
          have := tail.nodes_bound
          omega, by
          have := tail.keyBits_bound
          rw [shape] at consumed
          simp only [List.length_cons] at consumed
          omega⟩
  else throw (IO.userError "radix stem decoder exceeded the requested key length")
termination_by key.length

theorem lookup_nodes_bounded (result : LookupResult keyLength) :
    result.nodes ≤ keyLength + 1 := result.nodes_bound

theorem lookup_stem_bits_bounded (result : LookupResult keyLength) :
    result.keyBits ≤ keyLength := result.keyBits_bound

/-- Production snapshots use the cost-certified traversal, including absent
keys. The proof fields erase at compilation; no corpus-size counter is read. -/
def get (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key)
    (observe : Observe := fun _ => pure ()) : IO (Option ObjectRef) := do
  pure (← lookup store root key observe).value

/-- Expand precisely the nodes needed by the proved pure editor. Very long
existing stems are split by reference, reading at most the new key plus one
bit. Untouched descendants and old payloads remain immutable links. -/
def expand (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key)
    (observe : Observe := fun _ => pure ()) : IO Tree := do
  let some ref := root | return .empty
  let page ← loadPage store ref observe
  if page.stem.count > key.length then
    let head ← readStem store page.stem (key.length + 1)
    let some bit := head[key.length]? | throw (IO.userError "short radix stem")
    let tail : Page := { page with stem := page.stem.drop (key.length + 1) }
    let saved ← store.put tail.encode
    return .node (head.take key.length) none
      (if bit then .empty else .link saved) (if bit then .link saved else .empty)
  let stem ← readStem store page.stem key.length
  let zero := linked page.zero
  let one := linked page.one
  match found : suffix stem key with
  | none | some [] => return .node stem page.value zero one
  | some (bit :: rest) =>
    have _smaller := suffix_tail_lt found
    let child ← expand store (if bit then page.one else page.zero) rest observe
    return .node stem page.value (if bit then zero else child) (if bit then child else one)
termination_by key.length

def persist (store : ObjectStore) : Tree → IO (Option ObjectRef)
  | .empty => pure none
  | .link ref => pure (some ref)
  | .node stem value zero one => do
    let savedStem ← saveStemM (fun key => putBytes store (stemBytes key)) stem
    let zero ← persist store zero
    let one ← persist store one
    let page : Page := { stem := savedStem, value, zero, one }
    pure (some (← store.put page.encode))

/-- The persistent write path uses the proved editor and removes exhausted
branches. In particular an empty posting list has no traversal root. -/
def edit (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key)
    (value : Option ObjectRef) (observe : Observe := fun _ => pure ()) : IO (Option ObjectRef) := do
  let tree ← expand store root key observe
  let edited ← IO.ofExcept ((Radix.update tree key value).mapError fun _ =>
    "radix edit encountered an unexpanded query path")
  persist store (Radix.prune edited.tree)

/-- Insertion-only callers require a nonempty root. Deletion callers use
`edit`, whose optional root represents complete removal rather than a tombstone. -/
def set (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key)
    (value : Option ObjectRef) (observe : Observe := fun _ => pure ()) : IO ObjectRef := do
  let some root ← edit store root key value observe |
    throw (IO.userError "radix insertion requires a nonempty result")
  pure root

end Eggshell.DB
