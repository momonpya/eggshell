module

public import Eggshell.DB.StructuralIntern
public import Eggshell.DB.Dependency

@[expose] public section
namespace Eggshell.DB.StructuralLookup
open Lean Storage GraphCodec StructuralIntern

/-- The reverse reader uses precisely the forward interner's shape key.
Missing children cannot be manufactured by a partial parent lookup. -/
def shapeWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (kind : Kind) (shape : Shape) : IO (Option ObjectRef) := do
  let key := (toJson (kind, shape)).compress
  let some reference ← Dependency.readWith store getKey (.row shapesTable key) | return none
  let .record metadata [canonical] ← store.get reference |
    throw (IO.userError "invalid structural shape witness")
  let (format, storedKind, storedShape) : String × Kind × Shape ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.structural.shape.v1" && storedKind == kind && storedShape == shape do
    throw (IO.userError "structural shape key changed")
  pure (some canonical)

/-- Compare a stored byte stream with an already retained query literal.
The output page is at most 4 KiB; the supplied store bounds its input blocks.
A hash only selects a bucket; byte comparison decides identity, including
an empty literal. The body is never accumulated into a resident byte stream. -/
def sameBytes (store : ObjectStore) (reference : ObjectRef) (bytes : ByteArray) : IO Bool := do
  if reference.bytes != bytes.size then return false
  let mut cursor := rangeCursor reference 0 reference.bytes
  let mut offset := 0
  repeat
    let page ← store.readPage cursor 4096 32
    if offset + page.data.size > bytes.size then
      throw (IO.userError "structural literal exceeds its declared size")
    if page.data != bytes.extract offset (offset + page.data.size) then return false
    offset := offset + page.data.size
    if page.complete then
      unless offset == bytes.size do throw (IO.userError "structural literal ended before its declared size")
      return true
    cursor := page.next

def bytesWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (bytes : ByteArray) : IO (Option ObjectRef) := do
  let digest := StructuralHash.referenceArray bytes
  let mut todo ← Dependency.readWith store getKey (.row bytesTable (bucketKey digest))
  while let some ref := todo do
    let candidate ← IO.ofExcept (Bucket.decode (← store.get ref))
    unless candidate.digest == digest && candidate.value.bytes == bytes.size do
      throw (IO.userError "structural byte bucket key changed")
    if ← sameBytes store candidate.value bytes then return some candidate.value
    if let some tail := candidate.tail then
      unless tail.height < ref.height do throw (IO.userError "structural bucket does not decrease")
    todo := candidate.tail
  pure none

mutual

/-- Inverse of save-time structural interning. This reads only the queried
literal's byte bucket and small shape rows; it never enumerates native roots
or reconstructs a stored Value. Exact positions keep their own authority. -/
def valueM [Monad m] (bytesLookup : ByteArray → m (Option ObjectRef))
    (shapeLookup : Kind → Shape → m (Option ObjectRef)) : Value → m (Option ObjectRef)
  | .atom bytes => do
    let some canonical ← bytesLookup bytes | return none
    shapeLookup .value ⟨"value.atom", [⟨.bytes, canonical⟩]⟩
  | .apply operator refs => do
    let some canonical ← refsM bytesLookup shapeLookup refs | return none
    shapeLookup .value ⟨operatorTag operator, [⟨.refs, canonical⟩]⟩

def refsM [Monad m] (bytesLookup : ByteArray → m (Option ObjectRef))
    (shapeLookup : Kind → Shape → m (Option ObjectRef)) : Refs → m (Option ObjectRef)
  | .nil => shapeLookup .refs ⟨"refs.nil", []⟩
  | .semantic value tail => do
    let some head ← valueM bytesLookup shapeLookup value | return none
    let some rest ← refsM bytesLookup shapeLookup tail | return none
    shapeLookup .refs ⟨"refs.semantic", [⟨.value, head⟩, ⟨.refs, rest⟩]⟩
  | .exact value tail => do
    let some head ← valueM bytesLookup shapeLookup value | return none
    let some rest ← refsM bytesLookup shapeLookup tail | return none
    shapeLookup .refs ⟨"refs.exact", [⟨.value, head⟩, ⟨.refs, rest⟩]⟩

end

def valueWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef)) :
    Value → IO (Option ObjectRef) :=
  valueM (bytesWith store getKey) (shapeWith store getKey)

/-- Forward registration witnesses the precise child keys and authority tags
written by the interner. This is a storage representation invariant, not an
assumption that distinct physical references denote distinct Values. -/
structure Index where
  bytes : ByteArray → Option ObjectRef
  shape : Kind → Shape → Option ObjectRef

mutual
inductive ValueEntry (index : Index) : Value → ObjectRef → Prop where
  | atom (bytes : index.bytes data = some body)
      (shape : index.shape .value ⟨"value.atom", [⟨.bytes, body⟩]⟩ = some canonical) :
      ValueEntry index (.atom data) canonical
  | apply (arguments : RefsEntry index refs args)
      (shape : index.shape .value ⟨operatorTag operator, [⟨.refs, args⟩]⟩ = some canonical) :
      ValueEntry index (.apply operator refs) canonical

inductive RefsEntry (index : Index) : Refs → ObjectRef → Prop where
  | nil (shape : index.shape .refs ⟨"refs.nil", []⟩ = some canonical) : RefsEntry index .nil canonical
  | semantic (value : ValueEntry index head first) (tail : RefsEntry index rest next)
      (shape : index.shape .refs ⟨"refs.semantic", [⟨.value, first⟩, ⟨.refs, next⟩]⟩ = some canonical) :
      RefsEntry index (.semantic head rest) canonical
  | exact (value : ValueEntry index head first) (tail : RefsEntry index rest next)
      (shape : index.shape .refs ⟨"refs.exact", [⟨.value, first⟩, ⟨.refs, next⟩]⟩ = some canonical) :
      RefsEntry index (.exact head rest) canonical
end

mutual
theorem value_registered (index : Index) (value : Value) (canonical : ObjectRef)
    (entry : ValueEntry index value canonical) :
    valueM (m := Id) index.bytes index.shape value = some canonical := by
  cases entry with
  | atom bytes shape => simpa [valueM, bytes, Id.run, bind, pure] using shape
  | apply arguments shape =>
    simpa [valueM, refs_registered index _ _ arguments, Id.run, bind, pure] using shape
termination_by sizeOf value

theorem refs_registered (index : Index) (refs : Refs) (canonical : ObjectRef)
    (entry : RefsEntry index refs canonical) :
    refsM (m := Id) index.bytes index.shape refs = some canonical := by
  cases entry with
  | nil shape => exact shape
  | semantic value tail shape =>
    simpa [refsM, value_registered index _ _ value, refs_registered index _ _ tail, Id.run, bind, pure] using shape
  | exact value tail shape =>
    simpa [refsM, value_registered index _ _ value, refs_registered index _ _ tail, Id.run, bind, pure] using shape
termination_by sizeOf refs
end

mutual
theorem valueM_lift [Monad m] [LawfulMonad m] (index : Index) (value : Value) :
    valueM (m := m) (fun bytes => pure (index.bytes bytes))
      (fun kind shape => pure (index.shape kind shape)) value =
      pure (valueM (m := Id) index.bytes index.shape value) := by
  cases value with
  | atom bytes =>
    cases found : index.bytes bytes <;> simp [valueM, found, bind, pure]
  | apply operator refs =>
    simp only [valueM, refsM_lift index refs, pure_bind]
    cases found : refsM (m := Id) index.bytes index.shape refs <;> rfl
termination_by sizeOf value

theorem refsM_lift [Monad m] [LawfulMonad m] (index : Index) (refs : Refs) :
    refsM (m := m) (fun bytes => pure (index.bytes bytes))
      (fun kind shape => pure (index.shape kind shape)) refs =
      pure (refsM (m := Id) index.bytes index.shape refs) := by
  cases refs with
  | nil => rfl
  | semantic value rest =>
    simp only [refsM, valueM_lift index value, pure_bind]
    cases head : valueM (m := Id) index.bytes index.shape value with
    | none => rfl
    | some first =>
      simp only [refsM_lift index rest, pure_bind]
      cases tail : refsM (m := Id) index.bytes index.shape rest <;> rfl
  | exact value rest =>
    simp only [refsM, valueM_lift index value, pure_bind]
    cases head : valueM (m := Id) index.bytes index.shape value with
    | none => rfl
    | some first =>
      simp only [refsM_lift index rest, pure_bind]
      cases tail : refsM (m := Id) index.bytes index.shape rest <;> rfl
termination_by sizeOf refs
end

theorem missing_excludes_registered (index : Index) (value : Value)
    (missing : valueM (m := Id) index.bytes index.shape value = none) :
    ∀ canonical, ¬ ValueEntry index value canonical := by
  intro canonical entry
  rw [value_registered index value canonical entry] at missing
  contradiction

end Eggshell.DB.StructuralLookup
