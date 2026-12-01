module

public import Eggshell.OperatorCodec

@[expose] public section

namespace Eggshell.ValueJson

/-- JSON text is emitted in small pieces. Atom bytes never become a retained
array of JSON numbers. `encode` still materializes its requested text result;
this fold also supports bounded accumulators without constructing a JSON AST. -/
def bytesStep (emit : α → String → α) (state : Bool × α) (byte : UInt8) : Bool × α :=
  (false, emit (if state.1 then state.2 else emit state.2 ",") (toString byte.toNat))

def bytesFold (emit : α → String → α) (bytes : ByteArray) (initial : α) : α :=
  (bytes.data.foldl (bytesStep emit) (true, initial)).2

theorem bytesFold_map (f : α → β) (left : α → String → α) (right : β → String → β)
    (compatible : ∀ a s, f (left a s) = right (f a) s) (bytes : ByteArray) (initial : α) :
    f (bytesFold left bytes initial) = bytesFold right bytes (f initial) := by
  have mapped := Array.foldl_hom (fun state : Bool × α => (state.1, f state.2))
    (g₁ := bytesStep left) (g₂ := bytesStep right) (xs := bytes.data) (init := (true, initial))
    (by intro state byte; cases state with | mk first result => cases first <;> simp [bytesStep, compatible])
  exact (congrArg Prod.snd mapped).symm

mutual

def fold (emit : α → String → α) : Value → α → α
  | .atom bytes, state => emit (bytesFold emit bytes (emit state "[\"atom\",[")) "]]"
  | .apply operator refs, state =>
      emit (foldRefs emit refs true
        (emit state ("[\"apply\",\"" ++ Operator.name operator ++ "\",["))) "]]"

def foldRefs (emit : α → String → α) : Refs → Bool → α → α
  | .nil, _, state => state
  | .semantic value rest, first, state =>
      foldRefs emit rest false (emit (fold emit value
        (emit state ((if first then "" else ",") ++ "[\"semantic\","))) "]")
  | .exact value rest, first, state =>
      foldRefs emit rest false (emit (fold emit value
        (emit state ((if first then "" else ",") ++ "[\"exact\","))) "]")

end

mutual

theorem fold_map (f : α → β) (left : α → String → α) (right : β → String → β)
    (compatible : ∀ a s, f (left a s) = right (f a) s) : (value : Value) → (initial : α) →
    f (fold left value initial) = fold right value (f initial)
  | .atom bytes, _ => by simp [fold, compatible, bytesFold_map f left right compatible]
  | .apply operator refs, _ => by simp [fold, compatible, foldRefs_map f left right compatible refs]

theorem foldRefs_map (f : α → β) (left : α → String → α) (right : β → String → β)
    (compatible : ∀ a s, f (left a s) = right (f a) s) : (refs : Refs) → (first : Bool) → (initial : α) →
    f (foldRefs left refs first initial) = foldRefs right refs first (f initial)
  | .nil, _, _ => rfl
  | .semantic value rest, _, _ => by
      simp [foldRefs, foldRefs_map f left right compatible rest,
        fold_map f left right compatible value, compatible]
  | .exact value rest, _, _ => by
      simp [foldRefs, foldRefs_map f left right compatible rest,
        fold_map f left right compatible value, compatible]

end

def encode (value : Value) : String := fold (· ++ ·) value ""

/-- The streaming sink and the materialized sequence of JSON text chunks have
identical output. The opaque Lean JSON printer is separately compatibility-tested. -/
theorem encode_exact (value : Value) :
    encode value = String.join (fold (fun chunks text => chunks ++ [text]) value []) := by
  have mapped := fold_map String.join (fun chunks text => chunks ++ [text]) (· ++ ·)
    (by intro chunks text; simp [String.join_append]) value []
  simpa only [encode, String.join_nil] using mapped.symm

end Eggshell.ValueJson
