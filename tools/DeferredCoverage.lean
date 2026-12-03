module
public import tools.SharedCoverage
@[expose] public section

namespace SharedCoverage.Deferred
open Eggshell
variable {p : Problem} {prior : Selection p}

/-- Membership is fixed for one scan. Every lookup is tied to the actual
selected list; no unchecked cached membership can reject an offer. -/
structure Known (prior : Selection p) where
  selected : Std.HashMap (Fin p.offers.size) Unit
  exact : ∀ index, selected.contains index = prior.selected.contains index

def known (prior : Selection p) : Known prior := {
  selected := prior.selected.foldl (fun found index => found.insert index ()) {}
  exact := by intro index; simp [HashDistinct.fold_contains]}

def Known.fresh (seen : Known prior) (index : Fin p.offers.size) : Decidable (index ∉ prior.selected) :=
  if present : seen.selected.contains index = true then
    isFalse (by
      have member : index ∈ prior.selected := List.contains_iff_mem.mp (by rwa [seen.exact] at present)
      exact fun absent => absent member)
  else isTrue (by
    intro member
    apply present
    rw [seen.exact]
    exact List.contains_iff_mem.mpr member)

theorem Known.fresh_exact (seen : Known prior) (index : Fin p.offers.size) :
    seen.fresh index = (inferInstance : Decidable (index ∉ prior.selected)) := Subsingleton.elim _ _

/-- Losing candidates carry only an index and scalar score. Construct the
extended selected list once, after choosing the winner. -/
structure Score (prior : Selection p) (cached : Evaluation prior) where
  index : Fin p.offers.size
  fresh : index ∉ prior.selected
  fits : (cached.afterCost index).1 ≤ p.limit.1 ∧ (cached.afterCost index).2 ≤ p.limit.2
  gain : Nat
  positive : 0 < gain
  charge : Nat

def Score.proposal (score : Score prior cached) : Proposal prior := {
  result := {
    selected := prior.selected ++ [score.index]
    unique := by
      apply List.nodup_append.mpr
      refine ⟨prior.unique,by simp,?_⟩
      intro a present b singleton same
      have last : b = score.index := List.mem_singleton.mp singleton
      exact score.fresh ((same.trans last) ▸ present)
    charsFit := by rw [← cached.afterCost_exact score.index]; exact score.fits.1
    bytesFit := by rw [← cached.afterCost_exact score.index]; exact score.fits.2}
  gain := score.gain,positive := score.positive,charge := score.charge}

def score? (prior : Selection p) (cached : Evaluation prior) (seen : Known prior)
    (index : Fin p.offers.size) : Option (Score prior cached) :=
  letI : Decidable (index ∉ prior.selected) := seen.fresh index
  if fresh : index ∉ prior.selected then
    let after := cached.afterCost index
    if fits : after.1 ≤ p.limit.1 ∧ after.2 ≤ p.limit.2 then
      let gain := cached.afterBenefit index-cached.beforeBenefit
      if positive : 0 < gain then
        some ⟨index,fresh,fits,gain,positive,
          max ((after.1-cached.beforeCost.1)*p.limit.2) ((after.2-cached.beforeCost.2)*p.limit.1)⟩
      else none
    else none
  else none

theorem score_exact (cached : Evaluation prior) (seen : Known prior) (index : Fin p.offers.size) :
    (score? prior cached seen index).map Score.proposal = proposalCached? prior cached index := by
  unfold score? proposalCached? extendCached?
  by_cases fresh : index ∉ prior.selected
  · by_cases fits : (cached.afterCost index).1 ≤ p.limit.1 ∧ (cached.afterCost index).2 ≤ p.limit.2
    · by_cases positive : 0 < cached.afterBenefit index-cached.beforeBenefit
      · simp [fresh,fits,positive,Score.proposal]
      · simp [fresh,fits,positive]
    · simp [fresh,fits]
  · simp [fresh]

def betterScore (next previous : Score prior cached) : Bool :=
  if next.charge == 0 then previous.charge != 0 || previous.gain < next.gain
  else if previous.charge == 0 then false
  else previous.gain*next.charge < next.gain*previous.charge

theorem betterScore_exact (next previous : Score prior cached) :
    betterScore next previous = better next.proposal previous.proposal := rfl

def keepScore {cached : Evaluation prior}
    (found next : Option (Score prior cached)) : Option (Score prior cached) :=
  match next,found with
  | none,_ => found
  | some next,none => some next
  | some next,some previous => if betterScore next previous then some next else found

def step (prior : Selection p) (cached : Evaluation prior) (seen : Known prior)
    (found : Option (Score prior cached)) (index : Fin p.offers.size) : Option (Score prior cached) :=
  keepScore found (score? prior cached seen index)

def referenceStep (prior : Selection p) (cached : Evaluation prior)
    (found : Option (Proposal prior)) (index : Fin p.offers.size) : Option (Proposal prior) :=
  match proposalCached? prior cached index,found with
  | none,_ => found
  | some next,none => some next
  | some next,some previous => if better next previous then some next else found

theorem step_exact (cached : Evaluation prior) (seen : Known prior)
    (found : Option (Score prior cached)) (index : Fin p.offers.size) :
    (step prior cached seen found index).map Score.proposal =
      referenceStep prior cached (found.map Score.proposal) index := by
  unfold step keepScore referenceStep
  rw [← score_exact cached seen index]
  cases current : score? prior cached seen index with
  | none => cases found <;> rfl
  | some next =>
      cases found with
      | none => rfl
      | some previous =>
          cases selected : betterScore next previous <;>
            simp [selected, ← betterScore_exact]

theorem scan_exact (cached : Evaluation prior) (seen : Known prior)
    (pending : List (Fin p.offers.size)) (found : Option (Score prior cached)) :
    (pending.foldl (step prior cached seen) found).map Score.proposal =
      pending.foldl (referenceStep prior cached) (found.map Score.proposal) := by
  induction pending generalizing found with
  | nil => rfl
  | cons head tail ih =>
      simp only [List.foldl_cons,ih,step_exact]

def bestDeferred (prior : Selection p) : Option (Proposal prior) :=
  let cached := evaluation prior
  let seen := known prior
  ((List.finRange p.offers.size).foldl (step prior cached seen) none).map Score.proposal

theorem bestDeferred_exact (prior : Selection p) : bestDeferred prior = best prior := by
  rw [best_cached_compiled]
  unfold bestDeferred bestCached
  rw [scan_exact]
  rfl

def fillDeferred (fuel : Nat) (prior : Selection p) : Selection p :=
  match fuel with
  | 0 => prior
  | fuel+1 => match bestDeferred prior with
    | none => prior
    | some next => fillDeferred fuel next.result

theorem fillDeferred_exact (fuel : Nat) (prior : Selection p) :
    fillDeferred fuel prior = fill fuel prior := by
  induction fuel generalizing prior with
  | zero => rfl
  | succ fuel ih =>
      simp only [fillDeferred,fill,bestDeferred_exact]
      cases best prior with
      | none => rfl
      | some next => exact ih next.result

def chooseDeferred? (p : Problem) : Option (Selection p) := do
  let initial ← empty? p
  pure (prefer (fillDeferred p.offers.size initial) (bestSingleton initial))

@[csimp] theorem choose_deferred_compiled : @choose? = @chooseDeferred? := by
  funext p
  simp only [choose?,chooseFrom,chooseDeferred?,fillDeferred_exact]

def membership (xs : List (Fin size)) : Vector Bool size :=
  xs.foldl (fun marked index => marked.set index.val true index.isLt) (Vector.replicate size false)

theorem membership_fold (xs : List (Fin size)) (marked : Vector Bool size) (i : Fin size) :
    (xs.foldl (fun seen index => seen.set index.val true index.isLt) marked)[i.val] =
      (marked[i.val] || xs.contains i) := by
  induction xs generalizing marked with
  | nil => simp
  | cons head tail ih =>
    simp only [List.foldl_cons, ih, Vector.getElem_set, List.contains_cons]
    by_cases same : head = i
    · subst head; simp
    · have different : head.val ≠ i.val := fun eq => same (Fin.ext eq)
      have notEqual : (i == head) = false := beq_eq_false_iff_ne.mpr (Ne.symm same)
      simp [different, notEqual]

theorem membership_exact (xs : List (Fin size)) (i : Fin size) :
    (membership xs)[i.val] = xs.contains i := by
  simp [membership, membership_fold]

def uniqueOffer (offer : Offer nodeCount cueCount) : Offer nodeCount cueCount :=
  ⟨hashDistinct offer.closure,hashDistinct offer.covers⟩

structure Prepared (p : Problem) where
  offers : Vector (Offer p.costs.size p.weights.size) p.offers.size
  exact : ∀ index : Fin p.offers.size, offers[index.val] = uniqueOffer p.offers[index]

def prepare (p : Problem) : Prepared p :=
  ⟨Vector.ofFn fun i => uniqueOffer p.offers[i],by intro i; simp⟩

/-- IDs are bounded by the packet's own tables. Each scan tests membership
with array indexing and adds only unpaid nodes and uncovered cues. -/
structure Dense (prior : Selection p) where
  paid : Vector Bool p.costs.size
  paidExact : ∀ i : Fin p.costs.size, paid[i.val] = (nodes p prior.selected).contains i
  covered : Vector Bool p.weights.size
  coveredExact : ∀ i : Fin p.weights.size, covered[i.val] = (cues p prior.selected).contains i
  selected : Vector Bool p.offers.size
  selectedExact : ∀ i : Fin p.offers.size, selected[i.val] = prior.selected.contains i
  before : Nat × Nat
  beforeExact : before = cost p prior.selected

def dense (prior : Selection p) : Dense prior :=
  let paid := nodes p prior.selected
  ⟨membership paid, membership_exact paid,
    membership (cues p prior.selected), membership_exact _,
    membership prior.selected, membership_exact _,
    paid.foldl (fun total index => (total.1 + p.costs[index].1, total.2 + p.costs[index].2)) p.fixed, rfl⟩

private theorem filter_unique_perm {α : Type} [BEq α] [LawfulBEq α] [Hashable α]
    (xs : List α) (keep : α → Bool) :
    ((hashDistinct xs).filter keep).Perm (hashDistinct (xs.filter keep)) := by
  apply (List.perm_ext_iff_of_nodup ((HashDistinct.nodup xs).filter _) (HashDistinct.nodup _)).mpr
  intro x
  simp [HashDistinct.mem]

private theorem foldl_charge (costs : α → Nat × Nat) (xs : List α) (start : Nat × Nat) :
    xs.foldl (fun total index => (total.1 + (costs index).1, total.2 + (costs index).2)) start =
      (start.1 + (xs.map fun i => (costs i).1).sum, start.2 + (xs.map fun i => (costs i).2).sum) := by
  induction xs generalizing start with
  | nil => cases start; simp
  | cons head tail ih => simp [ih, Nat.add_assoc]

private theorem foldl_gain (weights : α → Nat) (xs : List α) (start : Nat) :
    xs.foldl (fun total i => total + weights i) start = start + (xs.map weights).sum := by
  induction xs generalizing start with
  | nil => simp
  | cons head tail ih => simp [ih, Nat.add_assoc]

private theorem perm_sum {xs ys : List Nat} (perm : xs.Perm ys) : xs.sum = ys.sum := by
  induction perm with
  | nil => rfl
  | cons head _ ih => simp [ih]
  | swap x y tail => simp [Nat.add_left_comm]
  | trans _ _ first second => exact first.trans second

private theorem select_flip (test : Bool) (yes no : α) :
    (if test then yes else no) = (if !test then no else yes) := by
  cases test <;> rfl

def Dense.afterCost (scan : Dense prior) (offer : Offer p.costs.size p.weights.size) : Nat × Nat :=
  offer.closure.foldl (fun total i =>
    if scan.paid[i.val] then total
    else (total.1 + p.costs[i].1, total.2 + p.costs[i].2)) scan.before

def Dense.gain (scan : Dense prior) (offer : Offer p.costs.size p.weights.size) : Nat :=
  offer.covers.foldl (fun total i => if scan.covered[i.val] then total else total + p.weights[i]) 0

theorem Dense.afterCost_exact (scan : Dense prior) (input : Prepared p) (i : Fin p.offers.size) :
    scan.afterCost input.offers[i.val] = (evaluation prior).afterCost i := by
  unfold Dense.afterCost Evaluation.afterCost
  rw [input.exact i]
  simp only [uniqueOffer]
  let keep := fun j : Fin p.costs.size => !scan.paid[j.val]
  let price := fun (total : Nat × Nat) (j : Fin p.costs.size) =>
    (total.1 + p.costs[j].1, total.2 + p.costs[j].2)
  have folded :
      (hashDistinct p.offers[i].closure).foldl
        (fun total j => if scan.paid[j.val] then total else price total j) scan.before =
      ((hashDistinct p.offers[i].closure).filter keep).foldl price scan.before := by
    rw [List.foldl_filter]
    congr 1
    funext total j
    exact select_flip (scan.paid[j.val]) total (price total j)
  have exactKeep : (fun j : Fin p.costs.size => !(evaluation prior).nodeIndex.contains j) = keep := by
    funext j
    simp only [keep, (evaluation prior).nodesExact j, scan.paidExact j]
  rw [exactKeep, folded]
  have perm := filter_unique_perm p.offers[i].closure keep
  simp only [price, foldl_charge, scan.beforeExact, (evaluation prior).costExact,
    perm_sum (perm.map fun j => p.costs[j].1), perm_sum (perm.map fun j => p.costs[j].2)]

theorem Dense.gain_exact (scan : Dense prior) (input : Prepared p) (i : Fin p.offers.size) :
    scan.gain input.offers[i.val] = (evaluation prior).afterBenefit i - (evaluation prior).beforeBenefit := by
  unfold Dense.gain Evaluation.afterBenefit
  rw [input.exact i]
  simp only [uniqueOffer]
  let keep := fun j : Fin p.weights.size => !scan.covered[j.val]
  have folded :
      (hashDistinct p.offers[i].covers).foldl
        (fun total j => if scan.covered[j.val] then total else total + p.weights[j]) 0 =
      ((hashDistinct p.offers[i].covers).filter keep).foldl (fun total j => total + p.weights[j]) 0 := by
    rw [List.foldl_filter]
    congr 1
    funext total j
    exact select_flip (scan.covered[j.val]) total (total + p.weights[j])
  have exactKeep : (fun j : Fin p.weights.size => !(evaluation prior).cueIndex.contains j) = keep := by
    funext j
    simp only [keep, (evaluation prior).cuesExact j, scan.coveredExact j]
  rw [exactKeep, folded, foldl_gain]
  simp only [Nat.zero_add, Nat.add_sub_cancel_left,
    perm_sum ((filter_unique_perm p.offers[i].covers keep).map fun j => p.weights[j])]

def denseScore (input : Prepared p) (scan : Dense prior) (index : Fin p.offers.size) :
    Option (Score prior (evaluation prior)) :=
  if present : scan.selected[index.val] then none else
    let offer := input.offers[index.val]
    let after := scan.afterCost offer
    if fits : after.1 ≤ p.limit.1 ∧ after.2 ≤ p.limit.2 then
      let gain := scan.gain offer
      if positive : 0 < gain then
        some ⟨index, by
          intro member
          apply present
          rw [scan.selectedExact index]
          exact List.contains_iff_mem.mpr member,
          by rwa [← scan.afterCost_exact input index], gain, positive,
          max ((after.1-scan.before.1)*p.limit.2) ((after.2-scan.before.2)*p.limit.1)⟩
      else none
    else none

theorem denseScore_exact (input : Prepared p) (scan : Dense prior) (index : Fin p.offers.size) :
    denseScore input scan index = score? prior (evaluation prior) (known prior) index := by
  unfold denseScore score?
  simp only [scan.selectedExact index, List.contains_iff_mem, scan.afterCost_exact input index,
    scan.gain_exact input index, scan.beforeExact, (evaluation prior).costExact]
  by_cases member : index ∈ prior.selected <;> simp [member]

def bestDense (input : Prepared p) (prior : Selection p) : Option (Proposal prior) :=
  let scan := dense prior
  ((List.finRange p.offers.size).foldl
    (fun found index => keepScore found (denseScore input scan index)) none).map Score.proposal

theorem bestDense_exact (input : Prepared p) (prior : Selection p) :
    bestDense input prior = bestDeferred prior := by
  simp only [bestDense, bestDeferred, denseScore_exact]
  rfl

def fillDense (input : Prepared p) (fuel : Nat) (prior : Selection p) : Selection p :=
  match fuel with
  | 0 => prior
  | fuel+1 => match bestDense input prior with
    | none => prior
    | some next => fillDense input fuel next.result

theorem fillDense_exact (input : Prepared p) (fuel : Nat) (prior : Selection p) :
    fillDense input fuel prior = fillDeferred fuel prior := by
  induction fuel generalizing prior with
  | zero => rfl
  | succ fuel ih =>
      simp only [fillDense, fillDeferred, bestDense_exact]
      cases bestDeferred prior with
      | none => rfl
      | some next => exact ih next.result

@[noinline] def chooseDense? (p : Problem) : Option (Selection p) := do
  let initial ← empty? p
  pure (prefer (fillDense (prepare p) p.offers.size initial) (bestSingleton initial))

theorem chooseDense_exact (p : Problem) : chooseDense? p = choose? p := by
  rw [choose_deferred_compiled]
  simp only [chooseDense?, chooseDeferred?, fillDense_exact]

end SharedCoverage.Deferred
