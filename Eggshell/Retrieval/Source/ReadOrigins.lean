module
public import Eggshell.Retrieval.Synapses.Synapses
public import Lean.Data.Json.Parser
@[expose] public section
namespace Eggshell.Synapses.ReadOrigins
open Lean

abbrev ReadId := String × String × String × Occurrence
abbrev Member := String × String × String

structure Scope where
  database : String
  session : String
  turn : String
  deriving DecidableEq, ToJson, FromJson

structure Group where
  scope : Scope
  reads : List Member
  deriving ToJson, FromJson

def scope (r : ReadId) : Scope := ⟨r.1,r.2.2.2.session,r.2.2.2.turn⟩
def member (r : ReadId) : Member := (r.2.1,r.2.2.1,r.2.2.2.useId)
def restore (s : Scope) (m : Member) : ReadId := (s.database,m.1,m.2.1,⟨s.session,s.turn,m.2.2⟩)
def expand (groups : List Group) := groups.flatMap (fun g => g.reads.map (restore g.scope))

def prepend (r : ReadId) : List Group → List Group
  | [] => [⟨scope r,[member r]⟩]
  | g :: gs => if g.scope = scope r then {g with reads := member r :: g.reads} :: gs
    else ⟨scope r,[member r]⟩ :: g :: gs

def pack (rs : List ReadId) := rs.foldr prepend []

theorem restore_member (r : ReadId) : restore (scope r) (member r) = r := rfl

theorem expand_pack (rs : List ReadId) : expand (pack rs) = rs := by
  induction rs with
  | nil => rfl
  | cons r rs ih =>
    change expand (prepend r (pack rs)) = r :: rs
    have step (gs : List Group) : expand (prepend r gs) = r :: expand gs := by
      cases gs with
      | nil => simp [prepend, expand, restore_member]
      | cons g gs =>
        by_cases eq : g.scope = scope r
        · simp [prepend, eq, expand, restore_member]
        · simp [prepend, eq, expand, restore_member]
    rw [step, ih]

def fullMarker := "ORIGINAL READS "
def groupMarker := "ORIGINAL READ GROUPS "

def full (rs : List ReadId) :=
  fullMarker ++ (toJson (rs.map (fun r => (toJson r).compress))).compress

def parse? (line : String) : Option (List ReadId) := do
  if let some tail := line.dropPrefix? fullMarker then
    let entries ← (Json.parse tail.toString >>= fromJson? (α := List String)).toOption
    return ← entries.mapM (fun e => (Json.parse e >>= fromJson? (α := ReadId)).toOption)
  let tail ← line.dropPrefix? groupMarker
  let gs ← (Json.parse tail.toString >>= fromJson? (α := List Group)).toOption
  return expand gs

/-- Only replace a canonical line for which the original bytes can be recovered. -/
def compact (line : String) : String := Id.run do
  unless line.startsWith fullMarker do return line
  let some rs := parse? line | return line
  if full rs != line then return line
  let encoded := groupMarker ++ (toJson (pack rs)).compress
  return if encoded.utf8ByteSize < line.utf8ByteSize && encoded.length < line.length then encoded else line

def unpack (line : String) : String := Id.run do
  unless line.startsWith groupMarker do return line
  let some rs := parse? line | return line
  return full rs

end Eggshell.Synapses.ReadOrigins
