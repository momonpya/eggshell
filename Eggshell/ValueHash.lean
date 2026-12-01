module

public import Eggshell.OperatorCodec
public import Lean.Data.Json

@[expose] public section

namespace Eggshell.ValueHash
open Lean

/-- The array fold in Lean's JSON hash. The JSON library's opaque runtime hash
is a compatibility boundary; `reference` spells out its array equations without
assuming injectivity. Display hashes never establish Value equality. -/
def arrayHash (items : List UInt64) : UInt64 :=
  mixHash 23 (items.foldl mixHash 7)

def tag (text : String) : UInt64 := hash (Json.str text)
def byteHash (byte : UInt8) : UInt64 := hash (byte.toNat : Json)

mutual

/-- Allocation-heavy reference specification, used only in proofs/small tests. -/
def reference : Value → UInt64
  | .atom bytes => arrayHash [tag "atom", arrayHash (bytes.data.toList.map byteHash)]
  | .apply operator refs =>
      arrayHash [tag "apply", tag (Operator.name operator), arrayHash (referenceRefs refs)]

def referenceRefs : Refs → List UInt64
  | .nil => []
  | .semantic value rest => arrayHash [tag "semantic", reference value] :: referenceRefs rest
  | .exact value rest => arrayHash [tag "exact", reference value] :: referenceRefs rest

end

/-- Fold the existing packed bytes directly; no byte list, JSON array, or JSON
serialization is allocated. Only the fixed-size running hash is retained. -/
def bytesHash (bytes : ByteArray) : UInt64 :=
  mixHash 23 (bytes.data.foldl (fun state byte => mixHash state (byteHash byte)) 7)

theorem bytesHash_reference (bytes : ByteArray) :
    bytesHash bytes = arrayHash (bytes.data.toList.map byteHash) := by
  simp [bytesHash, arrayHash, List.foldl_map, Array.foldl_toList]

mutual

def value : Value → UInt64
  | .atom bytes => arrayHash [tag "atom", bytesHash bytes]
  | .apply operator refs =>
      arrayHash [tag "apply", tag (Operator.name operator), mixHash 23 (references refs 7)]

/-- Consume each reference immediately instead of retaining an array of hashes. -/
def references : Refs → UInt64 → UInt64
  | .nil, state => state
  | .semantic child rest, state =>
      references rest (mixHash state (arrayHash [tag "semantic", value child]))
  | .exact child rest, state =>
      references rest (mixHash state (arrayHash [tag "exact", value child]))

end

mutual

theorem value_reference : (input : Value) → value input = reference input
  | .atom bytes => by simp [value, reference, bytesHash_reference]
  | .apply operator refs => by
      simp [value, reference, references_reference refs, arrayHash]

theorem references_reference : (refs : Refs) → (state : UInt64) →
    references refs state = (referenceRefs refs).foldl mixHash state
  | .nil, _ => rfl
  | .semantic child rest, _ => by
      simp [references, referenceRefs, references_reference rest, value_reference child]
  | .exact child rest, _ => by
      simp [references, referenceRefs, references_reference rest, value_reference child]

end

end Eggshell.ValueHash
