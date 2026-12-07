module
public import Eggshell.Retrieval.SearchRank
public import Eggshell.Retrieval.IdentifierParts
@[expose] public section

namespace Eggshell.QueryLiterals

def nameChar (c : Char) : Bool := RetrievalResearch.Unicode.letterNumber c || c == '_'

/-- Option-shaped text from the current question is a retrieval hint. Negative
numbers, prose-internal hyphens and standalone list markers supply no hint. -/
def query (text : String) : List (List String) := Id.run do
  let chars := text.toList.toArray
  let mut result := []
  for i in [:chars.size] do
    if chars[i]! != '-' || (i > 0 && (nameChar chars[i-1]! || chars[i-1]! == '-')) then continue
    let mut first := i
    while first < chars.size && chars[first]! == '-' do first := first + 1
    if first == chars.size || !RetrievalResearch.Unicode.letterNumber chars[first]! || chars[first]!.isDigit then continue
    let mut last := first
    while last < chars.size && (nameChar chars[last]! || chars[last]! == '-') do last := last + 1
    let parts := IdentifierParts.parts (fun _ => false) (String.ofList (chars.extract first last).toList)
    if !parts.isEmpty && !result.contains parts then result := result ++ [parts]
  return result

def identifiers (text : String) : List (List String) := Id.run do
  let mut result : Array (List String) := #[]
  let mut current : List Char := []
  for c in text.toList do
    if nameChar c then current := c :: current
    else if !current.isEmpty then
      result := result.push (IdentifierParts.parts (fun _ => false) (String.ofList current.reverse))
      current := []
  if !current.isEmpty then
    result := result.push (IdentifierParts.parts (fun _ => false) (String.ofList current.reverse))
  return result.toList

/-- Match complete trailing identifier components, preserving component order.
This is advice only; no prefix vocabulary, option alias table or Work identity
is inferred from a spelling resemblance. -/
def suffix (literal identifier : List String) : Bool :=
  literal.length ≤ identifier.length && identifier.drop (identifier.length-literal.length) == literal

structure Focus where
  windows : List Nat
  anchors : List Nat

def matchingPositions (rows : List α) (matching : α → Bool) : List Nat :=
  ((rows.zipIdx).filter (fun (row,_) => matching row)).map Prod.snd

theorem matching_positions_map (rows : List α) (project : α → β) (matching : β → Bool) :
    matchingPositions (rows.map project) matching =
      matchingPositions rows (matching ∘ project) := by
  simp [matchingPositions, List.zipIdx_map, List.filter_map, List.map_map, Function.comp_def]

def focusUsing (slots : Nat) (literals : List (List String)) (ranked : List Nat)
    (matchingPositions : List String → List Nat) : Focus :=
  let channels := literals.map fun literal =>
    let matching := matchingPositions literal
    (ranked.filter matching.contains ++ matching.filter (fun index => !ranked.contains index)).toArray
  let hints := (List.range slots).flatMap fun rank => channels.filterMap (·[rank]?)
  let selected := SearchRank.select slots ranked.length [] (hints ++ ranked)
  {windows := selected, anchors := selected.filter hints.contains}

def focus (question : String) (documents : List String) (ranked : List Nat) : Focus :=
  let literals := query question
  let words := if literals.isEmpty then [] else documents.map identifiers
  focusUsing documents.length literals ranked fun literal =>
    matchingPositions words fun names => names.any fun identifier =>
      literal.length < identifier.length && suffix literal identifier

/-- Keep just the complete trailing components the existing matcher can use.
A whole identifier and its proper suffixes are different search predicates. -/
def properSuffixes (identifier : List String) : List (List String) :=
  (List.range identifier.length).map fun skipped => identifier.drop (skipped+1)

theorem proper_suffix_exact (literal identifier : List String) :
    (properSuffixes identifier).contains literal =
      (literal.length < identifier.length && suffix literal identifier) := by
  apply Bool.eq_iff_iff.mpr
  simp only [List.contains_iff_mem, properSuffixes, List.mem_map, List.mem_range,
    Bool.and_eq_true, decide_eq_true_eq, suffix, beq_iff_eq]
  constructor
  · rintro ⟨skipped, bound, spelled⟩
    have len : literal.length = identifier.length-(skipped+1) := by
      rw [← spelled, List.length_drop]
    exact ⟨by omega, by omega, by rwa [show identifier.length-literal.length = skipped+1 by omega]⟩
  · rintro ⟨shorter, _, spelling⟩
    exact ⟨identifier.length-literal.length-1, by omega, by
      rwa [show identifier.length-literal.length-1+1 = identifier.length-literal.length by omega]⟩

def windowSuffixes (window : String) : List (List String) :=
  ((identifiers window).flatMap properSuffixes).eraseDups

theorem window_suffix_exact (window : String) (literal : List String) :
    (windowSuffixes window).contains literal =
      (identifiers window).any (fun name => literal.length < name.length && suffix literal name) := by
  apply Bool.eq_iff_iff.mpr
  simp [windowSuffixes, List.mem_flatMap, List.any_eq_true, ← proper_suffix_exact]

def focusPublished (rows : List (List (List String))) (question : String) (ranked : List Nat) : Focus :=
  focusUsing rows.length (query question) ranked fun literal =>
    matchingPositions rows (·.contains literal)

theorem focus_published_exact (documents : List String) (question : String) (ranked : List Nat) :
    focusPublished (documents.map windowSuffixes) question ranked = focus question documents ranked := by
  unfold focusPublished focus
  cases literals : query question with
  | nil => simp [focusUsing]
  | cons first rest =>
    simp only [List.length_map, List.isEmpty_cons, Bool.false_eq_true, if_false]
    congr 1
    funext literal
    rw [matching_positions_map, matching_positions_map]
    exact congrArg (matchingPositions documents) (funext (window_suffix_exact · literal))

def windows (question : String) (documents : List String) (ranked : List Nat) : List Nat :=
  (focus question documents ranked).windows

theorem window_is_original (question : String) (documents : List String) (ranked : List Nat)
    (index : Nat) (present : index ∈ windows question documents ranked) : index < documents.length :=
  SearchRank.selected_is_existing _ _ _ _ _ present

theorem window_count_bounded (question : String) (documents : List String) (ranked : List Nat) :
    (windows question documents ranked).length ≤ ranked.length :=
  SearchRank.selected_within_budget _ _ _ _

theorem windows_distinct (question : String) (documents : List String) (ranked : List Nat) :
    (windows question documents ranked).Nodup := SearchRank.selected_no_duplicates _ _ _ _

theorem anchors_are_selected (question : String) (documents : List String) (ranked : List Nat)
    (index : Nat) (present : index ∈ (focus question documents ranked).anchors) :
    index ∈ (focus question documents ranked).windows :=
  (List.mem_filter.mp present).1

end Eggshell.QueryLiterals
