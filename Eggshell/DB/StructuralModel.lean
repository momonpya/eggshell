module

public import Eggshell.DB.StructuralIntern
public import Eggshell.DB.CongruenceIndex

@[expose] public section
namespace Eggshell.DB.StructuralModel
open Storage GraphCodec StructuralIntern

abbrev Memo := Input → Option ObjectRef

def Same (meaning : Equality.Meaning) (input : Input) (canonical : ObjectRef) : Prop :=
  match input.kind with
  | .bytes => meaning.bytes input.reference = meaning.bytes canonical
  | .value => meaning.value input.reference = meaning.value canonical
  | .refs => meaning.refs input.reference = meaning.refs canonical

def Memo.Sound (memo : Memo) (meaning : Equality.Meaning) : Prop :=
  ∀ input canonical, memo input = some canonical → Same meaning input canonical

def Memo.canonical (memo : Memo) (input : Input) : ObjectRef := (memo input).getD input.reference

def Memo.remember (memo : Memo) (input : Input) (canonical : ObjectRef) : Memo :=
  fun other => if other = input then some canonical else memo other

theorem remember_sound (memo : Memo) (meaning : Equality.Meaning) (input : Input) (canonical : ObjectRef)
    (sound : memo.Sound meaning) (checked : Same meaning input canonical) :
    (memo.remember input canonical).Sound meaning := by
  intro other value found
  by_cases same : other = input
  · subst other
    simp only [Memo.remember, ↓reduceIte, Option.some.injEq] at found
    exact found ▸ checked
  · exact sound other value (by simpa [Memo.remember, same] using found)

def Extends (before after : Memo) : Prop :=
  ∀ input canonical, before input = some canonical → after input = some canonical

/-- The runtime never replaces an established mapping. A newly admitted
source preserves every completed child key used by an older shape witness. -/
theorem remember_extends (memo : Memo) (input : Input) (canonical : ObjectRef)
    (absent : memo input = none) : Extends memo (memo.remember input canonical) := by
  intro other value found
  by_cases same : other = input
  · subst other
    rw [absent] at found
    cases found
  · simpa [Memo.remember, same] using found

theorem canonical_stable (before after : Memo) (extension : Extends before after)
    (input : Input) (known : (before input).isSome) : before.canonical input = after.canonical input := by
  cases found : before input with
  | none => simp [found] at known
  | some canonical => simp [Memo.canonical, found, extension input canonical found]

theorem shape_stable (before after : Memo) (extension : Extends before after) (shape : Shape)
    (known : ∀ child ∈ shape.children, (before child).isSome) :
    shape.rekey before.canonical = shape.rekey after.canonical := by
  unfold Shape.rekey
  congr 1
  apply List.map_congr_left
  intro child member
  rw [canonical_stable before after extension child (known child member)]

def CanonicalSound (meaning : Equality.Meaning) (canonical : Input → ObjectRef) : Prop :=
  (∀ ref, meaning.bytes ref = meaning.bytes (canonical ⟨.bytes, ref⟩)) ∧
  (∀ ref, meaning.value ref = meaning.value (canonical ⟨.value, ref⟩)) ∧
  (∀ ref, meaning.refs ref = meaning.refs (canonical ⟨.refs, ref⟩))

/-- Unmapped inputs are used only to totalize the proof interpretation;
the IO shape builder requires each child lookup to be present. -/
theorem memo_canonical_sound (memo : Memo) (meaning : Equality.Meaning) (sound : memo.Sound meaning) :
    CanonicalSound meaning memo.canonical := by
  have same : ∀ input, Same meaning input (memo.canonical input) := by
    intro input
    cases found : memo input with
    | none => cases kind : input.kind <;> simp [Same, Memo.canonical, found, kind]
    | some canonical => simpa [Memo.canonical, found] using sound input canonical found
  exact ⟨fun ref => same ⟨.bytes, ref⟩, fun ref => same ⟨.value, ref⟩, fun ref => same ⟨.refs, ref⟩⟩

theorem byte_key_sound (meaning : Equality.Meaning) (canonical : Input → ObjectRef)
    (sound : CanonicalSound meaning canonical) (a b : ObjectRef)
    (same : canonical ⟨.bytes, a⟩ = canonical ⟨.bytes, b⟩) : meaning.bytes a = meaning.bytes b := by
  rw [sound.1 a, sound.1 b, same]

theorem value_key_sound (meaning : Equality.Meaning) (canonical : Input → ObjectRef)
    (sound : CanonicalSound meaning canonical) (a b : ObjectRef)
    (same : canonical ⟨.value, a⟩ = canonical ⟨.value, b⟩) : meaning.value a = meaning.value b := by
  rw [sound.2.1 a, sound.2.1 b, same]

theorem refs_key_sound (meaning : Equality.Meaning) (canonical : Input → ObjectRef)
    (sound : CanonicalSound meaning canonical) (a b : ObjectRef)
    (same : canonical ⟨.refs, a⟩ = canonical ⟨.refs, b⟩) : meaning.refs a = meaning.refs b := by
  rw [sound.2.2 a, sound.2.2 b, same]

/-- Hash equality is not a premise. This is the whole-stream equality
established by a completed NativeEquality byte task, including empty bytes. -/
theorem byte_comparison_sound (meaning : Equality.Meaning) (a b : ObjectRef)
    (sizedA : (meaning.bytes a).size = a.bytes) (sizedB : (meaning.bytes b).size = b.bytes)
    (size : a.bytes = b.bytes) (checked : (Equality.Task.bytes a b 0 0 a.bytes).holds meaning) :
    meaning.bytes a = meaning.bytes b := by
  have aFull : (meaning.bytes a).extract 0 a.bytes = meaning.bytes a := by rw [← sizedA]; simp
  have bFull : (meaning.bytes b).extract 0 a.bytes = meaning.bytes b := by rw [size, ← sizedB]; simp
  simpa [Equality.Task.holds, aFull, bFull] using checked

theorem operator_tag_injective (a b : Operator) (same : operatorTag a = operatorTag b) : a = b := by
  have decoded := congrArg parseOperator same
  simpa only [operator_roundtrip, Except.ok.injEq] using decoded

/-- The exact small shape used by the runtime index preserves native Value
meaning when its completed children are structurally interned. -/
theorem value_shape_sound (meaning : Equality.Meaning) (canonical : Input → ObjectRef)
    (sound : CanonicalSound meaning canonical) (left right : ValueFrame)
    (same : (valueShape left).rekey canonical = (valueShape right).rekey canonical) :
    Equality.valueMeaning meaning left = Equality.valueMeaning meaning right := by
  cases left with
  | atom a =>
    cases right with
    | atom b =>
      have keys : canonical ⟨.bytes, a⟩ = canonical ⟨.bytes, b⟩ := by
        simpa [valueShape, Shape.rekey] using same
      exact congrArg Value.atom (byte_key_sound meaning canonical sound a b keys)
    | apply operator args => cases operator <;> simp [valueShape, Shape.rekey, operatorTag] at same
  | apply op args =>
    cases right with
    | atom b => cases op <;> simp [valueShape, Shape.rekey, operatorTag] at same
    | apply other rest =>
      have keys : operatorTag op = operatorTag other ∧
          canonical ⟨.refs, args⟩ = canonical ⟨.refs, rest⟩ := by
        simpa [valueShape, Shape.rekey] using same
      have operators := operator_tag_injective op other keys.1
      subst other
      exact congrArg (Value.apply op) (refs_key_sound meaning canonical sound args rest keys.2)

/-- Exact heads are interned only by full structural equality. Authority,
position and tail are all part of the key; semantic Union is never consulted. -/
theorem refs_shape_sound (meaning : Equality.Meaning) (canonical : Input → ObjectRef)
    (sound : CanonicalSound meaning canonical) (left right : RefFrame)
    (same : (refsShape left).rekey canonical = (refsShape right).rekey canonical) :
    Equality.refsMeaning meaning left = Equality.refsMeaning meaning right := by
  cases left with
  | nil =>
    cases right with
    | nil => rfl
    | cons authority value tail => cases authority <;> simp [refsShape, Shape.rekey] at same
  | cons authority value tail =>
    cases right with
    | nil => cases authority <;> simp [refsShape, Shape.rekey] at same
    | cons other next rest =>
      cases authority <;> cases other <;> simp only [refsShape, Shape.rekey] at same
      all_goals simp at same
      all_goals
        have heads := value_key_sound meaning canonical sound value next same.1
        have tails := refs_key_sound meaning canonical sound tail rest same.2
        simp [Equality.refsMeaning, heads, tails]

/-- Replacing a literal in a congruence frame cannot change its native
interpretation, provided the structural interner has checked its meaning. -/
theorem literal_replacement_sound (form : CongruenceIndex.Frame) (canonical : ObjectRef)
    (meaning : Equality.Meaning)
    (value : UnionFind.Node → Value) (refs : UnionFind.Node → Refs)
    (bytesSound : ∀ bytes, form = .atom bytes → meaning.bytes bytes = meaning.bytes canonical)
    (valueSound : ∀ body tail, form = .exact body tail → meaning.value body = meaning.value canonical) :
    form.interpret meaning.bytes meaning.value value refs =
      (form.withLiteral canonical).interpret meaning.bytes meaning.value value refs := by
  cases form with
  | atom bytes => simp [CongruenceModel.Form.interpret, CongruenceIndex.Frame.withLiteral, bytesSound bytes rfl]
  | exact body tail => simp [CongruenceModel.Form.interpret, CongruenceIndex.Frame.withLiteral, valueSound body tail rfl]
  | _ => rfl

/-- Structural progress may cross unrelated database commits because its
sources are immutable. A source/request mismatch cannot reuse its cursor. -/
theorem job_matches_exact (job : Job) (source : String) (input : Input) :
    job.matches source input = true ↔ job.source = source ∧ job.request = input := by
  simp [Job.matches]

end Eggshell.DB.StructuralModel
