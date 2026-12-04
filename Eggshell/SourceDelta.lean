module
public import Eggshell.GraphStore

@[expose] public section
namespace Eggshell.SourceDelta
open DB Persistence.Store

def linked (parent child : PageMap.Head) : Bool :=
  parent.identity == child.identity && parent.authority == child.authority &&
    parent.revision+1 == child.revision && parent.bytes < child.bytes

inductive Lineage : PageMap.Head → PageMap.Head → Prop where
  | same (head) : Lineage head head
  | step {first parent child} : Lineage first parent → linked parent child = true → Lineage first child

theorem Lineage.same_identity (chain : Lineage first last) : first.identity = last.identity := by
  induction chain with
  | same => rfl
  | step _ link ih =>
    simp only [linked, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at link
    exact ih.trans link.1.1.1

theorem Lineage.revision_le (chain : Lineage first last) : first.revision ≤ last.revision := by
  induction chain with
  | same => omega
  | step _ link ih =>
    simp only [linked, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at link
    omega

theorem Lineage.trans (earlier : Lineage first middle) (later : Lineage middle last) :
    Lineage first last := by
  induction later with
  | same => exact earlier
  | step _ link ih => exact .step ih link

private structure Ancestor (target : PageMap.Head) where
  head : PageMap.Head
  lineage : Lineage head target

/-- Historical requests share checked cuts of the pinned source. The chain
cache is needed when the source has no publisher-owned parent row. -/
structure Ancestry (source : PageMap.Snapshot) where
  private mk ::
  private oldest : IO.Ref (Ancestor source.head)
  private seen : IO.Ref (Std.HashMap Nat (Ancestor source.head))
  private indexed : IO.Ref (Std.HashMap Nat PageMap.Head)

@[no_expose] def Ancestry.new (source : PageMap.Snapshot) : IO (Ancestry source) := do
  let latest : Ancestor source.head := ⟨source.head, .same _⟩
  return ⟨← IO.mkRef latest, ← IO.mkRef (({} : Std.HashMap Nat (Ancestor source.head)).insert
    source.head.revision latest), ← IO.mkRef {}⟩

def Ancestry.allowance : Nat := 4096

private def Ancestry.find? (chain : Ancestry source) (basis : PageMap.Head) :
    IO (Option (PLift (Lineage basis source.head))) := do
  unless basis.identity == source.head.identity && basis.authority == source.head.authority &&
      basis.revision ≤ source.head.revision && source.head.revision-basis.revision ≤ allowance do return none
  if let some saved := (← chain.seen.get)[basis.revision]? then
    if exact : saved.head = basis then return some ⟨exact ▸ saved.lineage⟩
    else return none
  let mut current ← chain.oldest.get
  while basis.revision < current.head.revision do
    let some pinned ← PageMap.HistoryReader.make? source current.head | return none
    let publication ← readPublication pinned.snapshot current.head.revision
    let parent := publication.parent
    if step : linked parent current.head = true then
      current := ⟨parent, (Lineage.step (.same parent) step).trans current.lineage⟩
    else return none
    chain.oldest.set current
    chain.seen.modify (·.insert parent.revision current)
  if exact : current.head = basis then return some ⟨exact ▸ current.lineage⟩
  return none

@[no_expose] def Ancestry.at? (chain : Ancestry source) (basis : PageMap.Head) :
    IO (Option (PageMap.HistoryReader source basis)) := do
  unless basis.identity == source.head.identity && basis.authority == source.head.authority &&
      basis.revision ≤ source.head.revision && basis.bytes ≤ source.head.bytes do return none
  let seen := ((← chain.seen.get)[basis.revision]?).map (·.head)
  let saved := seen.or (← chain.indexed.get)[basis.revision]?
  if let some exact := saved then
    if exact == basis then return ← PageMap.HistoryReader.make? source basis
    else return none
  if let some encoded ← source.get (PageMap.publicationParentKey (basis.revision + 1)) then
    unless encoded == (PageMap.headCodec.encode basis).toByteArray do return none
    let result ← PageMap.HistoryReader.make? source basis
    if result.isSome then chain.indexed.modify (·.insert basis.revision basis)
    return result
  let some _ ← chain.find? basis | return none
  PageMap.HistoryReader.make? source basis

structure Delta (first last : PageMap.Head) where
  owners : List Nat
  records : Nat
  bytes : Nat
  lineage : Lineage first last

/-- The pinned target authenticates every publication. Replay follows actual
parent heads back to the exact saved head, not just matching revision numbers.
Bounds apply before decoding each journal payload. Failure is a full-plan
decision, never a claim that there were no source changes. -/
private def walk (source : PageMap.Snapshot) (first current : PageMap.Head)
    (remaining : Nat) (byteBudget : Nat) : IO (Option (Delta first current)) := do
  if same : first = current then return some ⟨[],0,0,by rw [← same]; exact .same first⟩
  match remaining with
  | 0 => return none
  | remaining+1 =>
    if current.revision ≤ first.revision then return none
    let historical := {source with head := current}
    let bytes ← IO.ofExcept (payloadSize (← historical.get (key "change" current.revision)))
    if bytes > byteBudget then return none
    -- Read this record through its own child head. A later revision must not
    -- replace an older journal entry and thereby rewrite the replayed past.
    let publication ← readPublication historical current.revision
    if publication.change.added.length + publication.change.removed.length > 8192 then return none
    if valid : linked publication.parent current = true then
      let some previous ← walk source first publication.parent remaining (byteBudget-bytes) | return none
      let owners := hashDistinct (publication.change.added ++ publication.change.removed ++ previous.owners)
      if owners.length > 4096 then return none
      return some ⟨owners,previous.records+1,previous.bytes+bytes,.step previous.lineage valid⟩
    else return none

opaque read? (source : PageMap.Snapshot) (basis : PageMap.Head) : IO (Option (Delta basis source.head)) := do
  try
    unless basis.identity == source.head.identity && basis.authority == source.head.authority &&
        basis.revision ≤ source.head.revision && basis.bytes ≤ source.head.bytes do return none
    let result ← walk source basis source.head 4096 (8*1024*1024)
    let nodes ← getNat source.get "nodes"
    if result.any (fun delta => !delta.owners.all (· < nodes)) then return none
    return result
  catch _ => return none

/-- Every authenticated step in this chain changes only derived data. In
particular a Union edit cannot borrow a prepared view across the edit. -/
inductive NeutralLineage : PageMap.Head → PageMap.Head → Prop where
  | same (head) : NeutralLineage head head
  | step {first child : PageMap.Head} {publication : Publication} :
      NeutralLineage first publication.parent →
      linked publication.parent child = true →
      publication.change.neutral = true →
      NeutralLineage first child

theorem NeutralLineage.lineage (chain : NeutralLineage first last) : Lineage first last := by
  induction chain with
  | same => exact .same _
  | step _ link _ earlier => exact .step earlier link

private def neutralWalk (extent : PageMap.Snapshot) (first : PageMap.Head) :
    Nat → (current : PageMap.Head) → IO (Option (PLift (NeutralLineage first current)))
  | 0, current => do
    if same : first = current then
      return some ⟨by rw [← same]; exact .same first⟩
    return none
  | fuel+1, current => do
    if same : first = current then
      return some ⟨by rw [← same]; exact .same first⟩
    if current.revision ≤ first.revision then return none
    let cut := {extent with head := current}
    let size ← IO.ofExcept (payloadSize (← cut.get (key "change" current.revision)))
    if size > 16384 then return none
    let publication ← readPublication cut current.revision
    if link : linked publication.parent current = true then
      if neutral : publication.change.neutral = true then
        let some earlier ← neutralWalk extent first fuel publication.parent | return none
        return some ⟨.step earlier.down link neutral⟩
    return none

/-- A prepared view can be published after the reader pinned its source.
Reopen only to authenticate the retained later extent, and read the journal
at each actual child root. The caller's source head is never changed. -/
opaque neutralBetween? (source : PageMap.Snapshot) (basis : PageMap.Head) (limit : Nat := 16) :
    IO (Option (PLift (NeutralLineage basis source.head ∨ NeutralLineage source.head basis))) := do
  try
    if basis.revision ≤ source.head.revision then
      let some chain ← neutralWalk source basis limit source.head | return none
      return some ⟨.inl chain.down⟩
    unless basis.revision-source.head.revision ≤ limit do return none
    let latest ← PageMap.pin source.directory
    unless latest.head.revision-basis.revision ≤ limit do return none
    unless (← read? latest basis).isSome do return none
    let some retained ← PageMap.HistoryReader.make? latest basis | return none
    let some chain ← neutralWalk retained.snapshot source.head limit basis | return none
    return some ⟨.inr chain.down⟩
  catch _ => return none

def sameSources (source : PageMap.Snapshot) (basis : PageMap.Head) (limit : Nat := 16) : IO Bool := do
  return (← neutralBetween? source basis limit).isSome

def candidateOwners (membership : List (Nat × Bool × Bool)) : List Nat :=
  membership.filterMap fun (owner,before,after) =>
    if before || after then some owner else none

theorem candidateOwners_mem (membership : List (Nat × Bool × Bool)) (owner : Nat) :
    owner ∈ candidateOwners membership ↔
      ∃ entry ∈ membership, (entry.2.1 || entry.2.2) = true ∧ entry.1 = owner := by
  simp only [candidateOwners,List.mem_filterMap]
  constructor
  · rintro ⟨⟨id,before,after⟩,entry,selected⟩
    split at selected
    · rename_i eligible
      exact ⟨(id,before,after),entry,eligible,Option.some.inj selected⟩
    · contradiction
  · rintro ⟨⟨id,before,after⟩,entry,eligible,equal⟩
    exact ⟨(id,before,after),entry,by simpa [eligible] using equal⟩

structure CandidateDelta (first last : PageMap.Head) where
  original : Delta first last
  owners : List Nat

/-- The posting overlay only materializes candidates. Test both immutable
ends so a retracted candidate still removes its old lexical and vector rows. -/
def candidates (basis source : PageMap.Snapshot) (delta : Delta basis.head source.head) :
    IO (CandidateDelta basis.head source.head) := do
  let membership ← delta.owners.mapM fun owner => do
    let address := key "candidate" owner
    let before := (← basis.get address).isSome
    let after := (← source.get address).isSome
    pure (owner,before,after)
  return ⟨delta,candidateOwners membership⟩

/-- Only nominated live candidates are read; no directory of all owners and
no complete candidate-domain payload is opened by this path. -/
def documents (source : PageMap.Snapshot) (owners : List Nat) : IO (List SearchDocument) := do
  let mut rows := []
  for owner in owners do
    let candidate ← source.get (key "candidate" owner)
    if candidate.isNone then continue
    unless (← IO.ofExcept (payloadSize candidate)) == 1 do
      throw (IO.userError "invalid changed search candidate")
    let located ← locateOutcome source owner
    let ordinal ← getNat source.get (key "member" owner)
    unless (← IO.ofExcept (payloadSize (← source.get (key "searchCandidate" ordinal)))) == owner do
      throw (IO.userError "changed search candidate disagrees with its reverse directory")
    let encoded ← readChunks source source.get "searchWindows" owner
    let (windows,tail) ← IO.ofExcept (windowCodec.decode encoded.toList)
    unless tail.isEmpty && !windows.isEmpty &&
        windows.all (fun value => PageMap.validIdentity value) do
      throw (IO.userError "invalid changed window directory")
    rows := ⟨owner,located.header.work,windows,some (Sidecar.Owner.ofSnapshot source)⟩ :: rows
  return rows.reverse

end Eggshell.SourceDelta
