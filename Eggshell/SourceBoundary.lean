module

public import Eggshell.PluginModel
public import Eggshell.Matcher

@[expose] public section

namespace Eggshell.Plugin.SourceBoundary

open Lean

/-- These are lexical source names, not claims about filesystem aliases or
unchanged contents. In particular we do not collapse symlinks, `..`, URI query
strings, case, or version components. -/
inductive Resource where
  | path (absolute : String)
  | uri (value : String)
  deriving Repr, DecidableEq, BEq

def resolve (cwd name : String) : Option Resource :=
  if name.isEmpty then none
  else if (System.FilePath.mk name).isAbsolute then some (.path name)
  else if (System.FilePath.mk cwd).isAbsolute && !name.startsWith "~" then
    some (.path ((System.FilePath.mk cwd / name).toString))
  else none

inductive Binding where
  | read (tool : String) (source : Resource)
  | opaque (cwd invocation : String)
  deriving Repr, DecidableEq, BEq

def same (left right : Option Binding) : Bool :=
  match left, right with
  | some left, some right => decide (left = right)
  | _, _ => false

theorem same_has_identity {left right : Option Binding} (equal : same left right = true) :
    ∃ source, left = some source ∧ right = some source := by
  cases left <;> cases right <;> simp_all [same]

theorem different_sources_rejected (tool : String) (left right : Resource)
    (different : left ≠ right) :
    same (some (.read tool left)) (some (.read tool right)) = false := by
  simp [same, different]

theorem unknown_not_identical (right : Option Binding) : same none right = false := by
  cases right <;> rfl

def splitWork (work : String) : Option (String × Json) := do
  let pos := work.find '\n'
  if h : pos.IsAtEnd then none else
    let name := (work.sliceTo pos).toString
    let input ← (Json.parse (work.sliceFrom (pos.next h)).toString).toOption
    pure (name, input)

/-- Only known single-file reader schemas may share a source across different
read ranges. Everything else retains the complete invocation as its identity;
an arbitrary shell program is not parsed heuristically for filenames. -/
def readerSource (tool : String) (input : Json) : Option (Bool × String) := do
  let (uri, key) ← if tool == "read_file" then some (false, "path")
    else if tool == "Read" then some (false, "file_path")
    else if ["fetch", "fetch_url", "web_fetch"].contains tool then some (true, "url")
    else if tool == "read_resource" then some (true, "uri") else none
  let fields ← input.getObj? |>.toOption
  if !fields.toList.all (fun (field, _) =>
      [key, "offset", "limit", "start_line", "end_line"].contains field) then none else
    return (uri, ← input.getObjValAs? String key |>.toOption)

def binding (cwd work : String) : Option Binding := do
  let (tool, input) ← splitWork work
  match readerSource tool input with
  | some (true, uri) => if uri.isEmpty then none else some (.read tool (.uri uri))
  | some (false, path) => return .read tool (← resolve cwd path)
  | none =>
      if !(System.FilePath.mk cwd).isAbsolute then none
      else some (.opaque cwd work)

/-- Only the occurrence's Exact metadata is authoritative for the base path.
Older native records without it remain unscoped; the current cwd is never
retroactively attached to them. -/
def nativeCwd (edge : OutcomeEdge) (observation : Value) : Option String := do
  if !Matcher.nativeOccurrenceFor edge observation then none else
    match observation with
    | .apply .occurrence arguments =>
        let (_, exact) ← Relation.splitOccurrence arguments.toList
        match exact with
        | [_, _, _, cwd, _] => Matcher.atomText? cwd
        | [_, _, _, cwd] => Matcher.atomText? cwd
        | [_, _, _] => some ""
        | _ => none
    | _ => none

def parentCwd (edge : OutcomeEdge) (observation : Value) : Option String := do
  match observation with
  | .apply .occurrence arguments =>
      let (semantic, exact) ← Relation.splitOccurrence arguments.toList
      if semantic != [edge.work, edge.outcome] then none else
        match exact with
        | [_, _, cwd] => Matcher.atomText? cwd
        | _ => none
  | _ => none

def nativeBindings (edge : OutcomeEdge) : List (Option Binding) :=
  edge.observations.map fun observation => do
    let cwd ← nativeCwd edge observation
    let work ← Matcher.atomText? edge.work
    binding cwd work

def sameSource (cwd current : String) (edge : OutcomeEdge) : Bool :=
  !edge.observations.isEmpty &&
    (nativeBindings edge).all (same (binding cwd current))

theorem same_source_observation_has_identity {cwd current edge}
    (certified : sameSource cwd current edge = true)
    (old : Option Binding) (member : old ∈ nativeBindings edge) :
    ∃ source, binding cwd current = some source ∧ old = some source := by
  simp only [sameSource, Bool.and_eq_true] at certified
  exact same_has_identity ((List.all_eq_true.mp certified.2) old member)

def expectedFile (cwd work : String) : Option (String × String) := do
  let (name, input) ← splitWork work
  let path ← Freshness.fullReader name input
  let relative ← Freshness.relativeName cwd path
  pure (name, relative)

def decodeCertificate (name relative encoded : String) : Option Freshness.Certificate := do
  let certificate ← (Lean.Json.parse encoded >>= Lean.fromJson?).toOption
  if certificate.reader == name && certificate.relative == relative && Freshness.valid certificate then
    some certificate
  else none

/-- Shared by whole-Value compatibility reads and the indexed metadata
reader. A valid digest cannot authorize another reader or relative file. -/
def recordedCertificate (cwd work encoded : String) : Option Freshness.Certificate := do
  let (name, relative) ← expectedFile cwd work
  decodeCertificate name relative encoded

def recordedFreshness (edge : OutcomeEdge) (observation : Value) : Option Freshness.Certificate := do
  let cwd ← nativeCwd edge observation
  let work ← Matcher.atomText? edge.work
  let (name, relative) ← expectedFile cwd work
  match observation with
  | .apply .occurrence arguments =>
    let (_, exact) ← Relation.splitOccurrence arguments.toList
    let [_, _, _, _, evidence] := exact | none
    let encoded ← Matcher.atomText? evidence
    decodeCertificate name relative encoded
  | _ => none

def freshFor (current : Option Freshness.Certificate) (edge : OutcomeEdge) : Bool :=
  !edge.observations.isEmpty && edge.observations.all
    (fun observation => Freshness.agrees (recordedFreshness edge observation) current)

theorem fresh_requires_rechecked_evidence {current edge}
    (fresh : freshFor current edge = true) (observation : Value)
    (member : observation ∈ edge.observations) :
    ∃ certificate, recordedFreshness edge observation = some certificate ∧
      current = some certificate ∧ Freshness.valid certificate = true := by
  simp only [freshFor, Bool.and_eq_true] at fresh
  exact Freshness.agrees_has_evidence (List.all_eq_true.mp fresh.2 observation member)

theorem unchecked_never_fresh (edge : OutcomeEdge) : freshFor none edge = false := by
  cases observations : edge.observations with
  | nil => simp [freshFor, observations]
  | cons first rest => simp [freshFor, observations, Freshness.unknown_never_current]

/-- Free-text requests have no machine-checked source selection. They may see
attributed history from the same directory, but cannot certify a native read.
The later native hook checks the actual structured operation. -/
def sameDirectory (cwd : String) (edge : OutcomeEdge) : Bool :=
  (System.FilePath.mk cwd).isAbsolute && !edge.observations.isEmpty &&
    edge.observations.all (fun observation =>
      (nativeCwd edge observation <|> parentCwd edge observation) == some cwd)

def policy (cwd current : String) (native : Bool)
    (verification : Option Freshness.Certificate := none) : Matcher.SourcePolicy where
  accepts := if native then fun edge => sameSource cwd current edge || freshFor verification edge
    else sameDirectory cwd
  certifies := if native then freshFor verification else fun _ => false
  -- Historical All edges have no source owner of their own. They cannot
  -- introduce a different directory's operations as the current task's plan.
  -- Run-local continuations are still derived from checked Outcome matches.
  acceptsAll := fun _ => false

theorem native_certification_requires_freshness {cwd current edge verification}
    (accepted : (policy cwd current true verification).certifies edge = true) :
    freshFor verification edge = true := accepted

/-- The final saturated extraction, not merely first-pass retrieval, must
retain the dependency check of its durable Outcome owner. -/
theorem completion_requires_fresh_owner {cwd current verification}
    {discovery : Matcher.Discovery} {demand : Value} {edge : OutcomeEdge}
    (sourceChecked : discovery.sourcePolicy = policy cwd current true verification)
    (used : (demand, edge) ∈ (Matcher.extraction discovery).selection.completedUses) :
    ∃ matched ∈ discovery.hits, matched.projectedEdge.relation = edge.relation ∧
      freshFor verification matched.edge = true := by
  obtain ⟨matched, member, relation, _, certified⟩ :=
    Matcher.extraction_completed_has_certified_source used
  rw [sourceChecked] at certified
  exact ⟨matched, member, relation, certified⟩

theorem unchecked_cannot_complete {cwd current} {discovery : Matcher.Discovery}
    {demand : Value} {edge : OutcomeEdge}
    (sourceChecked : discovery.sourcePolicy = policy cwd current true none)
    (used : (demand, edge) ∈ (Matcher.extraction discovery).selection.completedUses) : False := by
  obtain ⟨matched, _, _, fresh⟩ := completion_requires_fresh_owner sourceChecked used
  rw [unchecked_never_fresh] at fresh
  contradiction

theorem unspecified_target_is_advisory (cwd current : String) (hits : List Matcher.Match)
    (hit : Matcher.Match) (member : hit ∈ (policy cwd current false).apply hits) :
    hit.retrieved = true :=
  Matcher.SourcePolicy.uncertified_is_retrieved _ _ _ member rfl

def renderResource : Resource → String
  | .path path => "PATH " ++ path
  | .uri uri => "URI " ++ uri

def inspectCurrent (cwd current : String) (budgetMs : Nat := 250) : IO (Option Freshness.Certificate) := do
  let some (name, input) := splitWork current | return none
  Freshness.inspect cwd name input.compress ((← IO.monoMsNow) + budgetMs)

def renderSource (work : Value) (native parent : Option String) : String :=
    match native with
    | some cwd =>
        match (Matcher.atomText? work).bind (binding cwd) with
        | some (.read _ source) => renderResource source
        | some (.opaque base _) => "CWD " ++ base ++ " (exact invocation above)"
        | none => "UNKNOWN (historical source was not recorded)"
    | none => match parent with
      | some cwd => "CWD " ++ cwd ++ " (task summary; target unverified)"
      | none => "UNKNOWN (historical source was not recorded)"

def render (edge : OutcomeEdge) : String :=
  let sources := edge.observations.map fun observation =>
    renderSource edge.work (nativeCwd edge observation) (parentCwd edge observation)
  "\n  SOURCE\n    " ++ "\n    ".intercalate sources.eraseDups

end Eggshell.Plugin.SourceBoundary
