module

public import Eggshell.DB.Query
public import Eggshell.DB.StoredMeaning
public import Eggshell.Relation

@[expose] public section
namespace Eggshell.DB.NativeFrame
open Storage GraphCodec StoredMeaning

/-- A native Outcome prefix. The tail remains an authority-tagged immutable
reference list; inspecting the prefix never opens either Atom payload. -/
structure Outcome where
  owner : ObjectRef
  work : ObjectRef
  outcome : ObjectRef
  observations : ObjectRef
  deriving DecidableEq, BEq

abbrev Inspection := Query.Plan ObjectRef Object (Except String (Option Outcome))

def missing : Inspection := .done (.error "missing native graph object")

def inspectTail (owner work tail : ObjectRef) : Inspection :=
  .read tail fun object => match object with
    | none => missing
    | some object => match RefFrame.decode object with
      | .error error => .done (.error error)
      | .ok (.cons .semantic outcome observations) =>
        .done (.ok (some ⟨owner, work, outcome, observations⟩))
      | .ok _ => .done (.ok none)

def inspectArguments (owner arguments : ObjectRef) : Inspection :=
  .read arguments fun object => match object with
    | none => missing
    | some object => match RefFrame.decode object with
      | .error error => .done (.error error)
      | .ok (.cons .semantic work tail) => inspectTail owner work tail
      | .ok _ => .done (.ok none)

/-- One Value frame and two reference frames suffice, independent of body
size and observation depth. Invalid storage is an error, not an empty hit. -/
def inspect (owner : ObjectRef) : Inspection :=
  .read owner fun object => match object with
    | none => missing
    | some object => match ValueFrame.decode object with
      | .error error => .done (.error error)
      | .ok (.apply .outcome arguments) => inspectArguments owner arguments
      | .ok _ => .done (.ok none)

def load (store : ObjectStore) (owner : ObjectRef) : IO (Option Outcome) := do
  let result ← Query.runM (m := IO) (fun ref => some <$> store.get ref) (inspect owner)
  IO.ofExcept result.value

def atom (ref : ObjectRef) : Query.Plan ObjectRef Object (Except String (Option ObjectRef)) :=
  .read ref fun object => match object with
    | none => .done (.error "missing native Atom frame")
    | some object => .done do
      match ← ValueFrame.decode object with
      | .atom payload => pure (some payload)
      | .apply .. => pure none

def loadAtom (store : ObjectStore) (ref : ObjectRef) : IO (Option ObjectRef) := do
  let result ← Query.runM (m := IO) (fun ref => some <$> store.get ref) (atom ref)
  IO.ofExcept result.value

theorem inspectTail_reads (database : ObjectRef → Option Object) (owner work tail : ObjectRef) :
    (Query.run database (inspectTail owner work tail)).reads.length ≤ 1 := by
  cases present : database tail with
  | none => simp [inspectTail, Query.run, present, missing]
  | some object =>
    cases decoded : RefFrame.decode object with
    | error => simp [inspectTail, Query.run, present, decoded]
    | ok frame =>
      cases frame with
      | nil => simp [inspectTail, Query.run, present, decoded]
      | cons authority result observations =>
        cases authority <;> simp [inspectTail, Query.run, present, decoded]

theorem inspectArguments_reads (database : ObjectRef → Option Object) (owner arguments : ObjectRef) :
    (Query.run database (inspectArguments owner arguments)).reads.length ≤ 2 := by
  cases present : database arguments with
  | none => simp [inspectArguments, Query.run, present, missing]
  | some object =>
    cases decoded : RefFrame.decode object with
    | error => simp [inspectArguments, Query.run, present, decoded]
    | ok frame =>
      cases frame with
      | nil => simp [inspectArguments, Query.run, present, decoded]
      | cons authority work tail =>
        cases authority with
        | exact => simp [inspectArguments, Query.run, present, decoded]
        | semantic =>
          simpa only [inspectArguments, Query.run, present, decoded, List.length_cons,
            Nat.succ_le_succ_iff] using inspectTail_reads database owner work tail

/-- The bound covers positive, negative and malformed metadata. Body length
does not occur in it; this is a read-count bound, not a wall-clock guarantee. -/
theorem inspect_reads (database : ObjectRef → Option Object) (owner : ObjectRef) :
    (Query.run database (inspect owner)).reads.length ≤ 3 := by
  cases present : database owner with
  | none => simp [inspect, Query.run, present, missing]
  | some object =>
    cases decoded : ValueFrame.decode object with
    | error => simp [inspect, Query.run, present, decoded]
    | ok frame =>
      cases frame with
      | atom => simp [inspect, Query.run, present, decoded]
      | apply operator arguments =>
        cases operator <;> try simp [inspect, Query.run, present, decoded]
        simpa only [inspect, Query.run, present, decoded, List.length_cons,
          Nat.succ_le_succ_iff] using inspectArguments_reads database owner arguments

/-- These three stored facts describe the exact frames read by `inspect`.
No content-hash injectivity or observation-body equality is assumed. -/
def Prefix (image : Image) (outcome : Outcome) : Prop :=
  ∃ arguments tail,
    At image outcome.owner (ValueFrame.apply .outcome arguments).encode ∧
    At image arguments (RefFrame.cons .semantic outcome.work tail).encode ∧
    At image tail (RefFrame.cons .semantic outcome.outcome outcome.observations).encode

theorem inspectTail_sound (image : Image) (owner work tail : ObjectRef) (outcome : Outcome)
    (found : (Query.run (fun ref => image ref.id) (inspectTail owner work tail)).value =
      .ok (some outcome)) :
    outcome.owner = owner ∧ outcome.work = work ∧
      At image tail (RefFrame.cons .semantic outcome.outcome outcome.observations).encode := by
  cases stored : image tail.id with
  | none => simp [inspectTail, Query.run, stored, missing] at found
  | some object =>
    cases decoded : RefFrame.decode object with
    | error error => simp [inspectTail, Query.run, stored, decoded] at found
    | ok frame =>
      cases frame with
      | nil => simp [inspectTail, Query.run, stored, decoded] at found
      | cons authority result observations =>
        cases authority with
        | exact => simp [inspectTail, Query.run, stored, decoded] at found
        | semantic =>
          have same : Outcome.mk owner work result observations = outcome := by
            simpa [inspectTail, Query.run, stored, decoded] using found
          cases same
          refine ⟨rfl, rfl, ?_⟩
          change image tail.id = _
          rw [reference_frame_decode_sound object _ decoded]
          exact stored

theorem inspectArguments_sound (image : Image) (owner arguments : ObjectRef) (outcome : Outcome)
    (found : (Query.run (fun ref => image ref.id) (inspectArguments owner arguments)).value =
      .ok (some outcome)) :
    ∃ tail, outcome.owner = owner ∧
      At image arguments (RefFrame.cons .semantic outcome.work tail).encode ∧
      At image tail (RefFrame.cons .semantic outcome.outcome outcome.observations).encode := by
  cases stored : image arguments.id with
  | none => simp [inspectArguments, Query.run, stored, missing] at found
  | some object =>
    cases decoded : RefFrame.decode object with
    | error error => simp [inspectArguments, Query.run, stored, decoded] at found
    | ok frame =>
      cases frame with
      | nil => simp [inspectArguments, Query.run, stored, decoded] at found
      | cons authority work tail =>
        cases authority with
        | exact => simp [inspectArguments, Query.run, stored, decoded] at found
        | semantic =>
          have result : (Query.run (fun ref => image ref.id) (inspectTail owner work tail)).value =
              .ok (some outcome) := by
            simpa only [inspectArguments, Query.run, stored, decoded] using found
          obtain ⟨ownerEq, workEq, tailAt⟩ := inspectTail_sound image owner work tail outcome result
          refine ⟨tail, ownerEq, ?_, tailAt⟩
          change image arguments.id = _
          rw [workEq, reference_frame_decode_sound object _ decoded]
          exact stored

/-- Soundness of the same read plan that the IO adapter executes. Accepted
metadata cannot invent Work, Outcome or change a reference's authority. -/
theorem inspect_sound (image : Image) (owner : ObjectRef) (outcome : Outcome)
    (found : (Query.run (fun ref => image ref.id) (inspect owner)).value = .ok (some outcome)) :
    outcome.owner = owner ∧ Prefix image outcome := by
  cases stored : image owner.id with
  | none => simp [inspect, Query.run, stored, missing] at found
  | some object =>
    cases decoded : ValueFrame.decode object with
    | error error => simp [inspect, Query.run, stored, decoded] at found
    | ok frame =>
      cases frame with
      | atom payload => simp [inspect, Query.run, stored, decoded] at found
      | apply operator arguments =>
        cases operator <;> try simp [inspect, Query.run, stored, decoded] at found
        have result : (Query.run (fun ref => image ref.id) (inspectArguments owner arguments)).value =
            .ok (some outcome) := by
          simpa only [inspect, Query.run, stored, decoded] using found
        obtain ⟨tail, ownerEq, workAt, outcomeAt⟩ :=
          inspectArguments_sound image owner arguments outcome result
        refine ⟨ownerEq, arguments, tail, ?_, workAt, outcomeAt⟩
        change image outcome.owner.id = _
        rw [ownerEq, value_frame_decode_sound object _ decoded]
        exact stored

theorem inspect_prefix (image : Image) (outcome : Outcome) (valid : Prefix image outcome) :
    (Query.run (fun ref => image ref.id) (inspect outcome.owner)).value = .ok (some outcome) := by
  rcases outcome with ⟨owner, work, result, observations⟩
  rcases valid with ⟨arguments, tail, ownerFrame, workFrame, outcomeFrame⟩
  simp only [At] at ownerFrame workFrame outcomeFrame
  simp [inspect, inspectArguments, inspectTail, Query.run, ownerFrame, workFrame,
    outcomeFrame, value_frame_roundtrip, reference_frame_preserves_authority_and_order]

/-- The same reference prefix denotes the first two native Semantic values
and the untouched remainder of the native reference list. -/
theorem prefix_meaning (image : Image) (outcome : Outcome) (valid : Prefix image outcome)
    (native : ValueAt image outcome.owner value) :
    ∃ work result observations,
      ValueAt image outcome.work work ∧ ValueAt image outcome.outcome result ∧
      RefsAt image outcome.observations observations ∧
      value = .apply .outcome (.semantic work (.semantic result observations)) := by
  rcases valid with ⟨arguments, tail, ownerFrame, workFrame, outcomeFrame⟩
  cases native with
  | atom other _ => cases value_frame_unique ownerFrame other
  | apply other refs =>
    have same := ValueFrame.apply.inj (value_frame_unique ownerFrame other)
    rcases same with ⟨rfl, rfl⟩
    cases refs with
    | nil other => cases refs_frame_unique workFrame other
    | cons other head rest =>
      have same := RefFrame.cons.inj (refs_frame_unique workFrame other)
      rcases same with ⟨rfl, rfl, rfl⟩
      cases rest with
      | nil other => cases refs_frame_unique outcomeFrame other
      | cons other result observations =>
        have same := RefFrame.cons.inj (refs_frame_unique outcomeFrame other)
        rcases same with ⟨rfl, rfl, rfl⟩
        exact ⟨_, _, _, head, result, observations, rfl⟩

theorem atom_meaning (image : Image) (ref payload : ObjectRef)
    (stored : At image ref (ValueFrame.atom payload).encode)
    (native : ValueAt image ref value) :
    ∃ bytes, Bytes image payload bytes ∧ value = .atom bytes := by
  cases native with
  | atom other body =>
    have same := ValueFrame.atom.inj (value_frame_unique stored other)
    subst same
    exact ⟨_, body, rfl⟩
  | apply other _ => cases value_frame_unique stored other

end Eggshell.DB.NativeFrame
