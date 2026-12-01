module

public import Eggshell.DB.NativeSource

@[expose] public section
namespace Eggshell.DB.NativeSource
open Plugin

def Metadata.map (interpret : α → β) (metadata : Metadata α) : Metadata β :=
  ⟨interpret metadata.first, interpret metadata.second,
    metadata.cwd.map interpret, metadata.certificate.map interpret⟩

theorem decode_map (interpret : α → β) (refs : List (Authority × α)) :
    decode (refs.map (fun ref => (ref.1, interpret ref.2))) =
      (decode refs).map (Metadata.map interpret) := by
  rcases refs with _ | ⟨⟨a, first⟩, refs⟩
  · rfl
  rcases refs with _ | ⟨⟨b, second⟩, refs⟩
  · cases a <;> rfl
  rcases refs with _ | ⟨⟨c, third⟩, refs⟩
  · cases a <;> cases b <;> rfl
  rcases refs with _ | ⟨⟨d, fourth⟩, refs⟩
  · cases a <;> cases b <;> cases c <;> rfl
  rcases refs with _ | ⟨⟨e, fifth⟩, refs⟩
  · cases a <;> cases b <;> cases c <;> cases d <;> rfl
  rcases refs with _ | ⟨⟨f, sixth⟩, refs⟩
  · cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> rfl
  rcases refs with _ | ⟨⟨g, seventh⟩, refs⟩
  · cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> rfl
  cases refs with
  | nil => cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> cases g <;> rfl
  | cons => cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> cases g <;> rfl

/-- Changing opaque references to their meanings commutes with the executed
decision program. Only the metadata readers and pair comparison need an
interpretation; no Outcome body is an input to this program. -/
theorem readEvidenceM_map [Monad m] [LawfulMonad m] (interpret : α → β)
    (metadata : Option (Metadata α)) (work : String)
    (orient : Metadata β → m (Except ε Bool))
    (text : β → m (Except ε (Option String))) (certificate : Bool) :
    readEvidenceM (metadata.map (Metadata.map interpret)) work orient text certificate =
      readEvidenceM metadata work (orient ∘ Metadata.map interpret) (text ∘ interpret) certificate := by
  cases metadata with
  | none => rfl
  | some metadata =>
    rcases metadata with ⟨first, second, cwd, cert⟩
    cases cwd <;> cases cert <;>
      simp only [Option.map, Metadata.map, readEvidenceM, Function.comp_def]

def metadataEvidence (text : α → Option String) (work : String)
    (oriented : Metadata α → Bool) (metadata : Option (Metadata α))
    (certificate : Bool) : Evidence :=
  ⟨metadata.bind (fun item => if oriented item then cwdFrom text item else none),
    if certificate then metadata.bind (fun item =>
      if oriented item then certificateFrom text work item else none) else none⟩

/-- Complete metadata effects return precisely the original certificate
decoder's result. Missing/invalid directory text never enables a certificate,
and directory-only reads do not inspect certificate bytes. -/
theorem readEvidenceM_pure [Monad m] [LawfulMonad m]
    (text : α → Option String) (work : String) (oriented : Metadata α → Bool)
    (metadata : Option (Metadata α)) (certificate : Bool) :
    readEvidenceM (m := m) (ε := ε) metadata work
      (fun item => pure (.ok (oriented item))) (fun ref => pure (.ok (text ref))) certificate =
      pure (.ok (metadataEvidence text work oriented metadata certificate)) := by
  cases metadata with
  | none => cases certificate <;> rfl
  | some item =>
    cases orientation : oriented item with
    | false => simp [readEvidenceM, metadataEvidence, orientation]
    | true =>
      rcases item with ⟨first, second, cwd, cert⟩
      cases cwd with
      | none =>
        cases certificate <;> cases cert with
        | none =>
          simp [readEvidenceM, metadataEvidence, orientation, cwdFrom, certificateFrom]
        | some key =>
          cases expected : SourceBoundary.expectedFile "" work <;>
            cases encoded : text key <;>
            simp_all [readEvidenceM, metadataEvidence, cwdFrom,
              certificateFrom, SourceBoundary.recordedCertificate]
      | some ref =>
        cases cwdText : text ref with
        | none =>
          simp [readEvidenceM, metadataEvidence, orientation, cwdFrom,
            certificateFrom, cwdText]
        | some directory =>
          cases certificate <;> cases cert with
          | none =>
            simp [readEvidenceM, metadataEvidence, orientation, cwdFrom,
              certificateFrom, cwdText]
          | some key =>
            cases expected : SourceBoundary.expectedFile directory work <;>
              cases encoded : text key <;>
              simp_all [readEvidenceM, metadataEvidence, cwdFrom,
                certificateFrom, SourceBoundary.recordedCertificate]

/-- A successful schema contains exactly the two Semantic references and an
Exact suffix. This connects the bounded probe to the original occurrence
parser even when an imported record is malformed or has a wrong orientation. -/
theorem decode_shape (refs : List (Authority × α)) (metadata : Metadata α)
    (found : decode refs = some metadata) :
    ∃ exact : List α, refs = [(.semantic, metadata.first), (.semantic, metadata.second)] ++
      exact.map (fun ref => (Authority.exact, ref)) := by
  unfold decode at found
  split at found
  all_goals
    first
    | contradiction
    | cases found; exact ⟨[_, _, _], rfl⟩
    | cases found; exact ⟨[_, _, _, _], rfl⟩
    | cases found; exact ⟨[_, _, _, _, _], rfl⟩

def occurrenceMetadata : Value → Option (Metadata Value)
  | .apply .occurrence refs => decode refs.toList
  | _ => none

def orientation (edge : OutcomeEdge) (metadata : Metadata Value) : Bool :=
  metadata.first == edge.outcome && metadata.second == edge.work

theorem decode_pair (first second : α) (exact : List α) (metadata : Metadata α)
    (found : decode ([(.semantic, first), (.semantic, second)] ++
      exact.map (fun ref => (Authority.exact, ref))) = some metadata) :
    metadata.first = first ∧ metadata.second = second := by
  obtain ⟨suffix, shape⟩ := decode_shape _ metadata found
  simp only [List.cons_append, List.nil_append, List.cons.injEq, Prod.mk.injEq,
    true_and] at shape
  exact ⟨shape.1.symm, shape.2.1.symm⟩

theorem decode_oriented (edge : OutcomeEdge) (first second : Value) (exact : List Value)
    (field : Metadata Value → Option α) :
    (decode ([Ref.semantic first, Ref.semantic second] ++ exact.map Ref.exact)).bind
      (fun metadata => if orientation edge metadata then field metadata else none) =
    if first == edge.outcome && second == edge.work then
      (decode ([Ref.semantic first, Ref.semantic second] ++ exact.map Ref.exact)).bind field else none := by
  cases found : decode ([Ref.semantic first, Ref.semantic second] ++ exact.map Ref.exact) with
  | none => simp
  | some metadata =>
    obtain ⟨firstEq, secondEq⟩ := decode_pair first second exact metadata found
    simp [orientation, firstEq, secondEq]

/-- Arbitrary occurrence orientation and every Exact suffix are covered.
Only an equal pair can grant source authority; schema arity and certificate
validation then agree with the existing SourceBoundary implementation. -/
theorem evidence_pair (edge : OutcomeEdge) (work : String)
    (workText : Matcher.atomText? edge.work = some work)
    (first second : Value) (exact : List Value) (certificate : Bool) :
    metadataEvidence Matcher.atomText? work (orientation edge)
      (occurrenceMetadata (nativeOccurrence second first exact)) certificate =
      ⟨SourceBoundary.nativeCwd edge (nativeOccurrence second first exact),
        if certificate then SourceBoundary.recordedFreshness edge (nativeOccurrence second first exact)
        else none⟩ := by
  simp only [metadataEvidence, occurrenceMetadata, nativeOccurrence, Value.applyList,
    Refs.toList_ofList, decode_oriented]
  by_cases oriented : (first == edge.outcome && second == edge.work) = true
  · have pair := oriented
    simp only [Bool.and_eq_true, beq_iff_eq] at pair
    obtain ⟨rfl, rfl⟩ := pair
    simp only [beq_self_eq_true, Bool.and_self, ↓reduceIte]
    rw [native_cwd_exact, native_certificate_exact edge work exact workText]
    rfl
  · have negative : (first == edge.outcome && second == edge.work) = false := by
      simpa using oriented
    have parsed := split_occurrence_pair first second exact
    simp only [List.cons_append, List.nil_append] at parsed
    simp [negative, SourceBoundary.nativeCwd, SourceBoundary.recordedFreshness,
      Matcher.nativeOccurrenceFor, parsed]

theorem decode_absent_of_split (refs : List Ref)
    (invalid : Relation.splitOccurrence refs = none) : decode refs = none := by
  cases found : decode refs with
  | none => rfl
  | some metadata =>
    obtain ⟨exact, shape⟩ := decode_shape refs metadata found
    have parsed := split_occurrence_pair metadata.first metadata.second exact
    rw [shape] at invalid
    change Relation.splitOccurrence
      ([Ref.semantic metadata.first, Ref.semantic metadata.second] ++ exact.map Ref.exact) = none at invalid
    rw [parsed] at invalid
    contradiction

theorem decode_absent_of_arity (refs : List Ref) (meanings exact : List Value)
    (parsed : Relation.splitOccurrence refs = some (meanings, exact))
    (arity : meanings.length ≠ 2) : decode refs = none := by
  cases found : decode refs with
  | none => rfl
  | some metadata =>
    obtain ⟨suffix, shape⟩ := decode_shape refs metadata found
    rw [shape] at parsed
    change Relation.splitOccurrence
      ([Ref.semantic metadata.first, Ref.semantic metadata.second] ++ suffix.map Ref.exact) =
        some (meanings, exact) at parsed
    rw [split_occurrence_pair] at parsed
    have lengths := congrArg (fun pair : List Value × List Value => pair.1.length)
      (Option.some.inj parsed)
    exact False.elim (arity lengths.symm)

/-- The executed metadata program agrees with the old full-Value source
evidence for all Values, not only well-shaped observations generated locally. -/
theorem metadataEvidence_reference (edge : OutcomeEdge) (work : String)
    (workText : Matcher.atomText? edge.work = some work) (observation : Value)
    (certificate : Bool) :
    metadataEvidence Matcher.atomText? work (orientation edge)
      (occurrenceMetadata observation) certificate =
      ⟨SourceBoundary.nativeCwd edge observation,
        if certificate then SourceBoundary.recordedFreshness edge observation else none⟩ := by
  cases observation with
  | atom bytes => cases certificate <;> rfl
  | apply operator args =>
    cases operator <;> try (cases certificate <;> rfl)
    cases parsed : Relation.splitOccurrence args.toList with
    | none =>
      have absent := decode_absent_of_split args.toList parsed
      simp [occurrenceMetadata, metadataEvidence, absent, SourceBoundary.nativeCwd,
        Matcher.nativeOccurrenceFor, SourceBoundary.recordedFreshness, parsed]
    | some fields =>
      rcases fields with ⟨meanings, exact⟩
      cases meanings with
      | nil =>
        have absent := decode_absent_of_arity args.toList [] exact parsed (by simp)
        simp [occurrenceMetadata, metadataEvidence, absent, SourceBoundary.nativeCwd,
          Matcher.nativeOccurrenceFor, SourceBoundary.recordedFreshness, parsed]
      | cons first tail =>
        cases tail with
        | nil =>
          have absent := decode_absent_of_arity args.toList [first] exact parsed (by simp)
          simp [occurrenceMetadata, metadataEvidence, absent, SourceBoundary.nativeCwd,
            Matcher.nativeOccurrenceFor, SourceBoundary.recordedFreshness, parsed]
        | cons second tail =>
          cases tail with
          | nil =>
            have shape := NativeOrientation.split_sound args.toList [first, second] exact parsed
            have original := Refs.ofList_toList args
            rw [shape] at original
            rw [← original]
            exact evidence_pair edge work workText first second exact certificate
          | cons third rest =>
            have absent := decode_absent_of_arity args.toList (first :: second :: third :: rest)
              exact parsed (by simp)
            simp [occurrenceMetadata, metadataEvidence, absent, SourceBoundary.nativeCwd,
              Matcher.nativeOccurrenceFor, SourceBoundary.recordedFreshness, parsed]

/-- This theorem covers the executed effectful program, including the flag
used by the free-text directory gate. It assumes primitive metadata meanings,
not agreement of the completed admission or final handoff. -/
theorem readEvidenceM_reference [Monad m] [LawfulMonad m] (edge : OutcomeEdge)
    (work : String) (workText : Matcher.atomText? edge.work = some work)
    (observation : Value) (certificate : Bool) :
    readEvidenceM (m := m) (ε := ε) (occurrenceMetadata observation) work
      (fun metadata => pure (.ok (orientation edge metadata)))
      (fun value => pure (.ok (Matcher.atomText? value))) certificate =
    pure (.ok ⟨SourceBoundary.nativeCwd edge observation,
      if certificate then SourceBoundary.recordedFreshness edge observation else none⟩) := by
  rw [readEvidenceM_pure, metadataEvidence_reference edge work workText]

/-- Opaque metadata references may be interpreted independently of an owner
body. Pair comparison and text reads are the only semantic adapter premises;
the resulting source decision is a consequence, not an assumed equality. -/
theorem readEvidenceM_interpreted [Monad m] [LawfulMonad m]
    (interpret : α → Value) (metadata : Option (Metadata α))
    (edge : OutcomeEdge) (work : String)
    (workText : Matcher.atomText? edge.work = some work) (observation : Value)
    (schema : metadata.map (Metadata.map interpret) = occurrenceMetadata observation)
    (certificate : Bool) :
    readEvidenceM (m := m) (ε := ε) metadata work
      (fun item => pure (.ok (orientation edge (item.map interpret))))
      (fun ref => pure (.ok (Matcher.atomText? (interpret ref)))) certificate =
    pure (.ok ⟨SourceBoundary.nativeCwd edge observation,
      if certificate then SourceBoundary.recordedFreshness edge observation else none⟩) := by
  have mapped := readEvidenceM_map (m := m) (ε := ε) interpret metadata work
    (fun item => pure (.ok (orientation edge item)))
    (fun value => pure (.ok (Matcher.atomText? value))) certificate
  rw [schema] at mapped
  exact mapped.symm.trans (readEvidenceM_reference edge work workText observation certificate)

/-- The bounded physical prefix and its schema decoder preserve the selected
metadata meanings. The bound does not assume the imported suffix is short:
an overlong suffix is rejected by exactly the same schema as the full list. -/
theorem prefix_metadata_interpreted
    (read : (owner : Storage.ObjectRef) → NativeStream.Step owner)
    (chain : NativeStream.Chain read root refs) (interpret : Storage.ObjectRef → Value)
    (values : Refs)
    (meaning : refs.map (fun ref => (ref.1, interpret ref.2)) = values.toList) :
    (((prefixM (m := Id) (fun ref => pure (read ref)) metadataArity root).run.items.bind decode).map
      (Metadata.map interpret)) = occurrenceMetadata (.apply .occurrence values) := by
  rw [prefix_decode_exact read chain, ← decode_map, meaning]
  rfl

theorem prefix_evidence_reference
    (read : (owner : Storage.ObjectRef) → NativeStream.Step owner)
    (chain : NativeStream.Chain read root refs) (interpret : Storage.ObjectRef → Value)
    (values : Refs)
    (meaning : refs.map (fun ref => (ref.1, interpret ref.2)) = values.toList)
    (edge : OutcomeEdge) (work : String)
    (workText : Matcher.atomText? edge.work = some work) (certificate : Bool) :
    (readEvidenceM (m := Id) (ε := Need)
      ((prefixM (m := Id) (fun ref => pure (read ref)) metadataArity root).run.items.bind decode) work
      (fun item => pure (.ok (orientation edge (item.map interpret))))
      (fun ref => pure (.ok (Matcher.atomText? (interpret ref)))) certificate).run =
    .ok ⟨SourceBoundary.nativeCwd edge (.apply .occurrence values),
      if certificate then SourceBoundary.recordedFreshness edge (.apply .occurrence values) else none⟩ := by
  exact readEvidenceM_interpreted interpret _ edge work workText _
    (prefix_metadata_interpreted read chain interpret values meaning) certificate

/-- Complete paged native admission refines the existing policy. The list
correspondence is the store's ordered Exact-reference interpretation, not a
source-policy or final-answer premise. No Outcome payload is read by inspect. -/
theorem sourcePage_metadata_reference
    (read : (owner : Storage.ObjectRef) → NativeStream.Step owner)
    (interpret : Storage.ObjectRef → Value) (owner : Owner) (cwd current work : String)
    (checked : Option Freshness.Certificate) (edge : OutcomeEdge)
    (workText : Matcher.atomText? edge.work = some work)
    (refs : List (Authority × Storage.ObjectRef))
    (chain : NativeStream.Chain read owner.envelope.observations refs)
    (allExact : refs.all (fun ref => ref.1 == .exact) = true)
    (observations : refs.map (fun ref => interpret ref.2) = edge.observations)
    (steps : Nat) (enough : refs.length < steps) :
    (sourcePageM (m := Id) (fun ref => pure (read ref))
      (fun ref => readEvidenceM (occurrenceMetadata (interpret ref)) work
        (fun metadata => pure (.ok (orientation edge metadata)))
        (fun value => pure (.ok (Matcher.atomText? value))))
      steps (owner.start ⟨work, cwd, current, checked⟩)).run =
    .ok (.complete ⟨(SourceBoundary.policy cwd current true checked).accepts edge,
      (SourceBoundary.policy cwd current true checked).certifies edge⟩) := by
  simp only [readEvidenceM_reference (m := Id) edge work workText]
  rw [sourcePage_complete read _ steps _ refs chain allExact enough]
  simp only [Cursor.completeFor, Owner.start, ite_true]
  have mapped : refs.map (fun ref =>
      facts cwd current work checked
        ⟨SourceBoundary.nativeCwd edge (interpret ref.2),
          SourceBoundary.recordedFreshness edge (interpret ref.2)⟩) =
    edge.observations.map (fun observation => facts cwd current work checked
      ⟨SourceBoundary.nativeCwd edge observation, SourceBoundary.recordedFreshness edge observation⟩) := by
    rw [← observations, List.map_map]
    rfl
  rw [mapped, native_policy_exact cwd current work checked edge workText]

end Eggshell.DB.NativeSource
