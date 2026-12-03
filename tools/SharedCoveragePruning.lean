module
public import tools.DeferredCoverage
@[expose] public section

namespace SharedCoverage.Pruning

private theorem sum_filter_le (keep : α → Bool) (weight : α → Nat) (items : List α) :
    ((items.filter keep).map weight).sum ≤ (items.map weight).sum := by
  induction items with
  | nil => simp
  | cons item tail ih =>
    cases h : keep item <;> simp [h] <;> omega

private theorem sum_perm (weight : α → Nat) {a b : List α} (same : a.Perm b) :
    (a.map weight).sum = (b.map weight).sum := by
  induction same with
  | nil => rfl
  | cons _ _ ih => simp [ih]
  | swap => simp [Nat.add_left_comm]
  | trans _ _ left right => exact left.trans right

private theorem sum_subset [BEq α] [LawfulBEq α] (weight : α → Nat) {a b : List α}
    (uniqueA : a.Nodup) (uniqueB : b.Nodup) (included : a ⊆ b) :
    (a.map weight).sum ≤ (b.map weight).sum := by
  have same : a.Perm (b.filter (a.contains ·)) := by
    apply (List.perm_ext_iff_of_nodup uniqueA (List.Pairwise.filter _ uniqueB)).2
    intro item
    simp only [List.mem_filter, List.contains_eq_mem, decide_eq_true_eq]
    exact ⟨fun h => ⟨included h,h⟩, And.right⟩
  rw [sum_perm weight same]
  exact sum_filter_le _ _ _

private theorem charge_sum (weight : α → Nat × Nat) (items : List α) (initial : Nat × Nat) :
    items.foldl (fun total key => (total.1+(weight key).1,total.2+(weight key).2)) initial =
      (initial.1 + (items.map fun key => (weight key).1).sum,
       initial.2 + (items.map fun key => (weight key).2).sum) := by
  induction items generalizing initial with
  | nil => simp
  | cons item tail ih => simp [ih, Nat.add_assoc]

private theorem union_subset [BEq α] [LawfulBEq α] (parts : β → List α)
    {a b : List β} (included : a ⊆ b) : (a.flatMap parts).eraseDups ⊆ (b.flatMap parts).eraseDups := by
  intro item present
  simp only [List.mem_eraseDups, List.mem_flatMap] at present ⊢
  obtain ⟨key, inA, part⟩ := present
  exact ⟨key, included inA, part⟩

private theorem cost_monotone (p : Problem) {a b : List (Fin p.offers.size)} (included : a ⊆ b) :
    (cost p a).1 ≤ (cost p b).1 ∧ (cost p a).2 ≤ (cost p b).2 := by
  have counts : nodes p a ⊆ nodes p b := union_subset _ included
  have aUnique := duplicate_payload_charged_once p a
  have bUnique := duplicate_payload_charged_once p b
  unfold cost
  rw [charge_sum, charge_sum]
  exact ⟨Nat.add_le_add_left (sum_subset (fun i => p.costs[i].1) aUnique bUnique counts) _,
    Nat.add_le_add_left (sum_subset (fun i => p.costs[i].2) aUnique bUnique counts) _⟩

private def newCues (p : Problem) (selected : List (Fin p.offers.size)) (index : Fin p.offers.size) :
    List (Fin p.weights.size) :=
  (p.offers[index].covers.removeAll (cues p selected)).eraseDups

private theorem new_cues_nodup (p : Problem) (selected : List (Fin p.offers.size)) (index : Fin p.offers.size) :
    (newCues p selected index).Nodup := by
  have once := duplicate_cue_scored_once p (selected ++ [index])
  rw [cues_append_one] at once
  exact (List.nodup_append.mp once).2.1

private theorem gain_decreases (p : Problem) {a b : List (Fin p.offers.size)} (included : a ⊆ b)
    (index : Fin p.offers.size) :
    benefit p (b ++ [index]) - benefit p b ≤ benefit p (a ++ [index]) - benefit p a := by
  have union : cues p a ⊆ cues p b := union_subset _ included
  have smaller : newCues p b index ⊆ newCues p a index := by
    intro item member
    simp only [newCues, List.mem_eraseDups, List.removeAll, List.mem_filter, Bool.not_eq_true',
      List.elem_eq_contains, List.contains_eq_mem, decide_eq_false_iff_not] at member ⊢
    exact ⟨member.1, fun h => member.2 (union h)⟩
  unfold benefit
  rw [cues_append_one p b, cues_append_one p a, List.map_append, List.map_append, List.sum_append, List.sum_append]
  have totals := sum_subset (fun i => p.weights[i]) (new_cues_nodup p b index)
    (new_cues_nodup p a index) smaller
  simp only [Nat.add_sub_cancel_left]
  exact totals

private theorem viable_earlier {p : Problem} (prior next : Selection p)
    (included : prior.selected ⊆ next.selected) (index : Fin p.offers.size)
    (viable : (proposal? next index).isSome = true) : (proposal? prior index).isSome = true := by
  by_cases fresh : index ∈ next.selected
  · simp [proposal?, extend?, fresh] at viable
  have priorFresh : index ∉ prior.selected := fun member => fresh (included member)
  by_cases fits : (cost p (next.selected ++ [index])).1 ≤ p.limit.1 ∧
      (cost p (next.selected ++ [index])).2 ≤ p.limit.2
  · have monotone := cost_monotone p (a := prior.selected ++ [index]) (b := next.selected ++ [index]) (by
      intro item member
      simp only [List.mem_append] at member ⊢
      exact member.imp (fun present => included present) id)
    have priorFits : (cost p (prior.selected ++ [index])).1 ≤ p.limit.1 ∧
        (cost p (prior.selected ++ [index])).2 ≤ p.limit.2 :=
      ⟨Nat.le_trans monotone.1 fits.1, Nat.le_trans monotone.2 fits.2⟩
    have positive : 0 < benefit p (next.selected ++ [index]) - benefit p next.selected := by
      by_cases gain : 0 < benefit p (next.selected ++ [index]) - benefit p next.selected
      · exact gain
      · simp [proposal?, extend?, fresh, fits, gain] at viable
    have priorPositive := Nat.lt_of_lt_of_le positive (gain_decreases p included index)
    simp [proposal?, extend?, priorFresh, priorFits, priorPositive]
  · simp [proposal?, extend?, fresh, fits] at viable

private def preferProposal (found next : Option (Proposal prior)) : Option (Proposal prior) :=
  match found,next with
  | _, none => found
  | none, some _ => next
  | some previous, some proposal => if better proposal previous then next else found

private def bestIn (prior : Selection p) (pending : List (Fin p.offers.size)) : Option (Proposal prior) :=
  pending.foldl (fun found index => preferProposal found (proposal? prior index)) none

private def viableIn (prior : Selection p) (pending : List (Fin p.offers.size)) : List (Fin p.offers.size) :=
  pending.filter (fun index => (proposal? prior index).isSome)

private def preferScore {cached : Evaluation prior} (found next : Option (Deferred.Score prior cached)) :
    Option (Deferred.Score prior cached) :=
  match found,next with
  | _, none => found
  | none, some _ => next
  | some previous, some score => if Deferred.betterScore score previous then next else found

private theorem prefer_score_exact {cached : Evaluation prior} (found next : Option (Deferred.Score prior cached)) :
    (preferScore found next).map Deferred.Score.proposal =
      preferProposal (found.map Deferred.Score.proposal) (next.map Deferred.Score.proposal) := by
  cases found <;> cases next <;> simp [preferScore, preferProposal, Deferred.betterScore_exact] <;> split <;> simp_all

private def scan (prior : Selection p) (pending : List (Fin p.offers.size)) :
    List (Fin p.offers.size) × Option (Proposal prior) :=
  let cached := evaluation prior
  let seen := Deferred.known prior
  let (alive,best) := pending.foldl (fun (alive,found) index =>
    let next := Deferred.score? prior cached seen index
    (if next.isSome then index :: alive else alive, preferScore found next)) ([],none)
  (alive.reverse,best.map Deferred.Score.proposal)

private theorem scan_spec (prior : Selection p) (pending : List (Fin p.offers.size)) :
    scan prior pending = (viableIn prior pending,bestIn prior pending) := by
  unfold scan viableIn bestIn
  generalize evaluation prior = cached
  generalize Deferred.known prior = seen
  suffices ∀ (alive : List (Fin p.offers.size)) (winner : Option (Deferred.Score prior cached)),
      (let (a,b) := pending.foldl (fun (verified,found) index =>
        let next := Deferred.score? prior cached seen index
        (if next.isSome then index :: verified else verified, preferScore found next)) (alive,winner)
       (a.reverse,b.map Deferred.Score.proposal)) = (alive.reverse ++ pending.filter (fun i => (proposal? prior i).isSome),
        pending.foldl (fun found index => preferProposal found (proposal? prior index)) (winner.map Deferred.Score.proposal)) by
    simpa using this [] none
  induction pending with
  | nil => simp
  | cons index tail ih =>
    intro alive winner
    rw [List.foldl_cons, List.foldl_cons, ih, prefer_score_exact]
    have exactScore := (Deferred.score_exact cached seen index).trans (proposalCached_exact cached index)
    simp only [List.filter_cons]
    rw [← exactScore]
    cases Deferred.score? prior cached seen index <;> simp [List.append_assoc]

private theorem bestIn_filters (prior : Selection p) (pending : List (Fin p.offers.size)) :
    bestIn prior (viableIn prior pending) = bestIn prior pending := by
  unfold bestIn viableIn
  rw [List.foldl_filter]
  congr 1
  funext winner index
  cases proposal? prior index <;> rfl

private theorem bestIn_reference (prior : Selection p) : bestIn prior (List.finRange p.offers.size) = best prior := by
  unfold bestIn best
  congr 1
  funext winner index
  cases proposal? prior index <;> cases winner <;> rfl

private theorem bestIn_witness (prior : Selection p) (pending : List (Fin p.offers.size))
    (winner : Option (Proposal prior)) (result : Proposal prior)
    (made : pending.foldl (fun found index => preferProposal found (proposal? prior index)) winner = some result) :
    winner = some result ∨ ∃ index ∈ pending, proposal? prior index = some result := by
  induction pending generalizing winner with
  | nil => exact Or.inl made
  | cons index tail ih =>
    rw [List.foldl_cons] at made
    rcases ih _ made with head | ⟨i,present,witness⟩
    · have source : winner = some result ∨ proposal? prior index = some result := by
        cases e : proposal? prior index <;> cases winner <;> simp_all [preferProposal] <;> split at head <;> simp_all
      exact source.imp id (fun h => ⟨index,by simp,h⟩)
    · exact Or.inr ⟨i,List.mem_cons_of_mem _ present,witness⟩

private theorem proposal_extends {p : Problem} {prior : Selection p} (index : Fin p.offers.size)
    {next : Proposal prior} (made : proposal? prior index = some next) : prior.selected ⊆ next.result.selected := by
  by_cases fresh : index ∉ prior.selected
  · by_cases fits : (cost p (prior.selected ++ [index])).1 ≤ p.limit.1 ∧
        (cost p (prior.selected ++ [index])).2 ≤ p.limit.2
    · simp only [proposal?, extend?, dif_pos fresh, dif_pos fits, bind, Option.bind] at made
      split at made
      · cases Option.some.inj made
        exact fun _ h => List.mem_append_left _ h
      · simp at made
    · simp [proposal?, extend?, fresh, fits] at made
  · simp [proposal?, extend?, fresh] at made

private theorem third_filter {p : Problem} (prior next : Selection p) (pending : List (Fin p.offers.size))
    (included : prior.selected ⊆ next.selected) : viableIn next (viableIn prior pending) = viableIn next pending := by
  unfold viableIn
  rw [List.filter_filter]
  apply List.filter_congr
  intro index _
  cases status : (proposal? next index).isSome
  · simp
  · simp [viable_earlier prior next included index status]

private def fillPruned (fuel : Nat) (prior : Selection p) (pending : List (Fin p.offers.size)) : Selection p :=
  match fuel with
  | 0 => prior
  | fuel+1 =>
    let (alive, next) := scan prior pending
    match next with
    | none => prior
    | some candidate => fillPruned fuel candidate.result alive

private theorem fillPruned_exact (fuel : Nat) (prior : Selection p) (pending : List (Fin p.offers.size))
    (complete : viableIn prior pending = viableIn prior (List.finRange p.offers.size)) :
    fillPruned fuel prior pending = fill fuel prior := by
  induction fuel generalizing prior pending with
  | zero => rfl
  | succ fuel ih =>
    have winner : bestIn prior pending = best prior := by
      rw [← bestIn_filters prior pending, complete, bestIn_filters, bestIn_reference]
    rw [fillPruned, fill, scan_spec, winner]
    change (match best prior with
      | none => prior
      | some candidate => fillPruned fuel candidate.result (viableIn prior pending)) = _
    cases made : best prior with
    | none => rfl
    | some result =>
      apply ih
      have found := bestIn_witness prior pending none result (winner.trans made)
      obtain ⟨index, _, chosen⟩ := found.resolve_left (by simp)
      rw [complete, third_filter prior result.result _ (proposal_extends index chosen)]

/-- Appending evidence only raises the total union cost and lowers an
unchosen offer's marginal gain. Scan only offers still viable last round. -/
@[no_expose] def fillIndexed (fuel : Nat) (prior : Selection p) : Selection p :=
  fillPruned fuel prior (List.finRange p.offers.size)

theorem fill_exact : @fill = @fillIndexed := by
  funext p fuel prior
  exact (fillPruned_exact fuel prior _ rfl).symm

def chooseIndexed? (p : Problem) : Option (Selection p) := do
  let initial ← empty? p
  pure (prefer (fillIndexed p.offers.size initial) (bestSingleton initial))

theorem choose_exact : @SharedCoverage.choose? = @chooseIndexed? := by
  funext p
  simp only [SharedCoverage.choose?, chooseIndexed?, chooseFrom, fill_exact]

end SharedCoverage.Pruning
