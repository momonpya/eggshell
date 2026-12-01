module

public import Eggshell.SearchUnicode
public import Lean.Data.Json
public import Std.Data.HashMap.Lemmas

@[expose] public section

namespace Eggshell.SearchRank

@[extern "log1p"] opaque log1p (x : Float) : Float

def asciiTerm (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9') || "_./:-".contains c

def singleTerm (c : Char) : Bool :=
  (0x3040 ≤ c.toNat && c.toNat ≤ 0x30ff) || (0x3400 ≤ c.toNat && c.toNat ≤ 0x9fff)

def terms (text : String) : List String := Id.run do
  let folded := text.toList.flatMap (SearchUnicode.fold · |>.toList)
  let mut result := []
  let mut current := ""
  for c in folded do
    if asciiTerm c then current := current.push c
    else
      if !current.isEmpty then result := result ++ [current]; current := ""
      if singleTerm c then result := result ++ [String.singleton c]
  if !current.isEmpty then result := result ++ [current]
  return result.eraseDups

def anchor (term : String) : Bool :=
  term.toList.any fun c => "_/:.".contains c || SearchUnicode.isDigit c

def scoreOrder (a b : Float × Nat) : Bool :=
  a.1 > b.1 || (a.1 == b.1 && a.2 ≤ b.2)

/-- Query-local statistics are computed once, not once per matching document.
The values are counts, so score evaluation keeps the original Float order. -/
def countCache (count : String → Nat) (keys : List String)
    (initial : Std.HashMap String Nat := {}) : Std.HashMap String Nat :=
  keys.foldl (fun cache key => cache.insert key (count key)) initial

theorem countCache_lookup (count : String → Nat) (keys : List String)
    (initial : Std.HashMap String Nat) (key : String) :
    (countCache count keys initial).getD key 0 =
      if keys.contains key then count key else initial.getD key 0 := by
  induction keys generalizing initial with
  | nil => rfl
  | cons head tail ih =>
    simp only [countCache, List.foldl_cons]
    rw [← countCache, ih]
    by_cases hit : key ∈ tail
    · simp [hit]
    · by_cases same : head = key
      · subst head; simp [hit]
      · simp [hit, same, Ne.symm same, Std.HashMap.getD_insert]

def foldCounts (step : α → String → Nat → α) (count : String → Nat)
    (wanted : List String) (initial : α) : α :=
  wanted.foldl (fun state term => step state term (count term)) initial

theorem foldCounts_congr (step : α → String → Nat → α) (left right : String → Nat)
    (wanted : List String) (initial : α) (same : ∀ term ∈ wanted, left term = right term) :
    foldCounts step left wanted initial = foldCounts step right wanted initial := by
  induction wanted generalizing initial with
  | nil => rfl
  | cons head tail ih =>
    simp only [foldCounts, List.foldl_cons]
    rw [same head (by simp)]
    exact ih _ (fun term member => same term (by simp [member]))

def documentScore (population : Nat) (count : String → Nat)
    (wanted document : List String) (initial : Float := 0) : Float :=
  foldCounts (fun total term count => if document.contains term then
    total + log1p (population.toFloat / count.toFloat) else total) count wanted initial

theorem documentScore_congr (population : Nat) (left right : String → Nat)
    (wanted document : List String) (initial : Float)
    (same : ∀ term ∈ wanted, left term = right term) :
    documentScore population left wanted document initial =
      documentScore population right wanted document initial :=
  foldCounts_congr _ _ _ _ _ same

def rankDocuments (population : Nat) (count : String → Nat)
    (wanted : List String) (documents : List (List String)) : List Nat :=
  let scores := documents.zipIdx.filterMap fun (document, index) =>
    let score := documentScore population count wanted document
    if score > 0 then some (score, index) else none
  (scores.mergeSort scoreOrder).map (·.2)

theorem rankDocuments_congr (population : Nat) (left right : String → Nat)
    (wanted : List String) (documents : List (List String))
    (same : ∀ term ∈ wanted, left term = right term) :
    rankDocuments population left wanted documents =
      rankDocuments population right wanted documents := by
  simp only [rankDocuments, documentScore_congr population left right wanted _ 0 same]

def documentCount (documents : List (List String)) (term : String) : Nat :=
  documents.countP (·.contains term)

theorem documentCount_exact (documents : List (List String)) (term : String) :
    documentCount documents term = (documents.filter (·.contains term)).length :=
  List.countP_eq_length_filter

def cachedRanking (wanted : List String) (documents : List (List String)) : List Nat :=
  let counts := countCache (documentCount documents) wanted
  rankDocuments documents.length (fun term => counts.getD term 0) wanted documents

/-- This equates complete rankings, not merely their candidate membership.
There is no reassociation of Float additions and tie order is unchanged. -/
theorem cachedRanking_exact (wanted : List String) (documents : List (List String)) :
    cachedRanking wanted documents =
      rankDocuments documents.length (documentCount documents) wanted documents := by
  apply rankDocuments_congr
  intro term member
  simp [countCache_lookup, member]

def lexical (query : String) (candidates : List String) (anchors := false) : List Nat :=
  cachedRanking ((terms query).filter fun term => !anchors || anchor term) (candidates.map terms)

/-- The provider's two lexical lanes share document tokenization and counts. -/
def lexicalPair (query : String) (candidates : List String) : List Nat × List Nat :=
  let wanted := terms query
  let documents := candidates.map terms
  let population := documents.length
  let counts := countCache (documentCount documents) wanted
  let rank := rankDocuments population (fun term => counts.getD term 0)
  (rank wanted documents, rank (wanted.filter anchor) documents)

theorem lexicalPair_exact (query : String) (candidates : List String) :
    lexicalPair query candidates = (lexical query candidates, lexical query candidates true) := by
  apply Prod.ext
  · change cachedRanking (terms query) (candidates.map terms) = lexical query candidates
    unfold lexical
    have all : (terms query).filter (fun term => !false || anchor term) = terms query := by simp
    rw [all]
  · have selected : (terms query).filter (fun term => !true || anchor term) =
        (terms query).filter anchor := by simp
    change rankDocuments (candidates.map terms).length
      (fun term => (countCache (documentCount (candidates.map terms)) (terms query)).getD term 0)
      ((terms query).filter anchor) (candidates.map terms) = lexical query candidates true
    unfold lexical
    rw [selected, cachedRanking_exact]
    apply rankDocuments_congr
    intro term member
    have present := (List.mem_filter.mp member).1
    simp [countCache_lookup, present]

/-- Later insertions win, so folding from the right retains the first rank of
an ID, exactly like find?. Duplicate IDs in a provider lane are not summed. -/
def rankIndex (entries : List (Nat × Nat)) : Std.HashMap Nat Nat :=
  entries.foldr (fun entry index => index.insert entry.1 entry.2) {}

theorem rankIndex_lookup (entries : List (Nat × Nat)) (id : Nat) :
    (rankIndex entries)[id]? = (entries.find? (·.1 == id)).map (·.2) := by
  induction entries with
  | nil => simp [rankIndex]
  | cons entry rest ih =>
    simp only [rankIndex, List.foldr_cons, Std.HashMap.getElem?_insert]
    rw [← rankIndex, ih]
    by_cases same : entry.1 = id <;> simp [same]

def reciprocalScore (ranks : List (Option Nat)) : Float :=
  ranks.foldl (fun score rank => match rank with
    | some rank => score + 1 / (61 + rank).toFloat
    | none => score) (0 : Float)

def fuseRanks (ids : List Nat) (ranks : Nat → List (Option Nat)) : List Nat :=
  ((ids.map fun id => (reciprocalScore (ranks id), id)).mergeSort scoreOrder).map (·.2)

/-- Build an inverse index once per lane, instead of searching every lane
again for each candidate. Float additions retain their original lane order. -/
def fused (rankings : List (List Nat)) : List Nat :=
  let indexes := rankings.map fun ranking => rankIndex ranking.zipIdx
  fuseRanks rankings.flatten.eraseDups (fun id => indexes.map (fun index => index[id]?))

theorem fused_exact (rankings : List (List Nat)) :
    fused rankings = fuseRanks rankings.flatten.eraseDups
      (fun id => rankings.map fun ranking => (ranking.zipIdx.find? (·.1 == id)).map (·.2)) := by
  dsimp only [fused]
  apply congrArg (fuseRanks rankings.flatten.eraseDups)
  funext id
  simp only [List.map_map, Function.comp_def, rankIndex_lookup]

theorem reciprocalScore_map (rankings : List (List Nat)) (id : Nat) :
    reciprocalScore (rankings.map fun ranking =>
      (ranking.zipIdx.find? (·.1 == id)).map (·.2)) =
    rankings.foldl (fun score ranking => match ranking.zipIdx.find? (·.1 == id) with
      | some (_, rank) => score + 1 / (61 + rank).toFloat
      | none => score) (0 : Float) := by
  simp only [reciprocalScore, List.foldl_map]
  apply congrArg (fun step => rankings.foldl step (0 : Float))
  funext score ranking
  cases ranking.zipIdx.find? (·.1 == id) <;> rfl

/-- Complete equality to the original reciprocal-rank fusion, including its
first-occurrence rule, Float evaluation order and score/index tie order. -/
theorem fused_reference (rankings : List (List Nat)) :
    fused rankings =
      ((rankings.flatten.eraseDups.map fun id =>
        (rankings.foldl (fun score ranking => match ranking.zipIdx.find? (·.1 == id) with
          | some (_, rank) => score + 1 / (61 + rank).toFloat
          | none => score) (0 : Float), id)).mergeSort scoreOrder).map (·.2) := by
  rw [fused_exact]
  simp only [fuseRanks, reciprocalScore_map]

/-- All provider output goes through this constructor. It cannot invent an
    index, duplicate an outcome, or exceed the selected context budget. -/
def select (count limit : Nat) (anchors ranking : List Nat) : List Nat :=
  ((anchors ++ ranking).eraseDups.filter (· < count)).take limit

theorem unique_indices (xs : List Nat) : xs.eraseDups.Nodup := by
  match xs with
  | [] => simp
  | x :: tail =>
    rw [List.eraseDups_cons, List.nodup_cons]
    constructor
    · simp
    · exact unique_indices (tail.filter fun y => !y == x)
termination_by xs.length
decreasing_by
  have := List.length_filter_le (fun y => !y == x) tail
  simp only [List.length_cons]
  omega

theorem selected_no_duplicates (n k : Nat) (a r : List Nat) : (select n k a r).Nodup := by
  exact (List.take_sublist k _).nodup (List.filter_sublist.nodup (unique_indices (a ++ r)))

theorem selected_within_budget (n k : Nat) (a r : List Nat) :
    (select n k a r).length ≤ k := by simp [select, List.length_take, Nat.min_le_left]

theorem selected_is_existing (n k : Nat) (a r : List Nat) (id : Nat)
    (member : id ∈ select n k a r) : id < n := by
  have h := List.mem_of_mem_take member
  have filtered := List.mem_filter.mp h
  simpa using filtered.2

theorem selected_was_ranked (n k : Nat) (a r : List Nat) (id : Nat)
    (member : id ∈ select n k a r) : id ∈ a ∨ id ∈ r := by
  have h := List.mem_of_mem_take member
  have filtered := (List.mem_filter.mp h).1
  simpa using filtered

theorem zero_budget_is_empty (n : Nat) (a r : List Nat) : select n 0 a r = [] := rfl

def windows (text : String) : List String :=
  let characters := text.toList
  (List.range ((max 1 characters.length + 383) / 384)).map fun index =>
    String.ofList ((characters.drop (index * 384)).take 512)

end Eggshell.SearchRank
