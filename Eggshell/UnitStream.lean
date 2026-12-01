module

public import Eggshell.LogicalText

@[expose] public section
namespace Eggshell.LogicalText

/-- Only the normalized length and final byte are needed to locate the next
unit. The normalized document itself need not be kept in working memory. -/
structure Layout where
  bytes : Nat := 0
  last : Option UInt8 := none
  pendingSpace : Bool := false
  deriving Repr, DecidableEq

def Layout.ofBuilder (builder : Builder) : Layout :=
  ⟨builder.output.size, builder.output.data.back?, builder.pendingSpace⟩

def Layout.separator (layout : Layout) : Bool :=
  layout.pendingSpace && layout.last.any (· != 32)

def Layout.step (layout : Layout) (piece : Piece) : Layout × Option Unit :=
  if whitespacePiece piece then ({layout with pendingSpace := true}, none)
  else if piece.text.isEmpty then (layout, none)
  else
    let start := layout.bytes + if layout.separator then 1 else 0
    let bytes := piece.text.toUTF8
    (⟨start + bytes.size, bytes.data.back?.or
        (if layout.separator then some 32 else layout.last), false⟩,
      some ⟨⟨start, start + bytes.size⟩, piece.source, piece.text⟩)

structure UnitStream (α : Type) where
  layout : Layout := {}
  result : α

def UnitStream.step (emit : α → Unit → α) (stream : UnitStream α)
    (piece : Piece) : UnitStream α :=
  let (layout, unit) := stream.layout.step piece
  ⟨layout, match unit with | none => stream.result | some unit => emit stream.result unit⟩

def foldUnits (normalizer : Normalizer) (text : String)
    (emit : α → Unit → α) (initial : α) : α :=
  (normalizer.fold text (UnitStream.step emit) {result := initial}).result

theorem builder_separator (builder : Builder) :
    (builder.pendingSpace && !builder.output.isEmpty &&
        builder.output.get! (builder.output.size - 1) != 32) =
      (Layout.ofBuilder builder).separator := by
  rcases builder with ⟨⟨bytes⟩, units, pending⟩
  by_cases empty : bytes.size = 0
  · have eq : bytes = #[] := Array.size_eq_zero_iff.mp empty
    subst bytes
    simp [Layout.ofBuilder, Layout.separator, ByteArray.isEmpty, ByteArray.size]
  · obtain ⟨bytes, byte, rfl⟩ := Array.eq_push_of_size_ne_zero empty
    simp [Layout.ofBuilder, Layout.separator, ByteArray.isEmpty, ByteArray.size,
      ByteArray.get!]

theorem layout_step_exact (builder : Builder) (piece : Piece) :
    (builder.step piece).units = builder.units ++ (Layout.step (Layout.ofBuilder builder) piece).2.toArray ∧
      Layout.ofBuilder (builder.step piece) = (Layout.step (Layout.ofBuilder builder) piece).1 := by
  simp only [Builder.step, Layout.step]
  split
  · simp [Layout.ofBuilder]
  · split
    · simp
    · rw [builder_separator]
      cases space : (Layout.ofBuilder builder).separator <;>
        simp [Layout.ofBuilder, ByteArray.data_append, ByteArray.data_push,
          ByteArray.size_append, ByteArray.size_push, Array.append_singleton]

def UnitStream.ofBuilder (emit : α → Unit → α) (initial : α) (builder : Builder) : UnitStream α :=
  ⟨Layout.ofBuilder builder, builder.units.foldl emit initial⟩

theorem unit_stream_step_exact (emit : α → Unit → α) (initial : α)
    (builder : Builder) (piece : Piece) :
    UnitStream.ofBuilder emit initial (builder.step piece) =
      (UnitStream.ofBuilder emit initial builder).step emit piece := by
  have fields := layout_step_exact builder piece
  simp only [UnitStream.ofBuilder, UnitStream.step, fields.1, fields.2]
  cases step : Layout.step (Layout.ofBuilder builder) piece with
  | mk layout unit => cases unit <;> simp

/-- Complete compatibility: every unit, logical byte offset, source offset and
fold order equals the previous full-document builder. Only the sink changes. -/
theorem foldUnits_exact (normalizer : Normalizer) (text : String)
    (emit : α → Unit → α) (initial : α) :
    foldUnits normalizer text emit initial =
      (build normalizer text).units.foldl emit initial := by
  have mapped := List.foldl_hom (UnitStream.ofBuilder emit initial)
    (g₁ := Builder.step) (g₂ := UnitStream.step emit) (l := normalizer text)
    (init := {}) (fun builder piece => (unit_stream_step_exact emit initial builder piece).symm)
  have same := congrArg UnitStream.result mapped
  simpa [foldUnits, normalizer.fold_exact, UnitStream.ofBuilder, Layout.ofBuilder,
    build_exact, Builder.finish, Array.foldl_toList] using same

end Eggshell.LogicalText
