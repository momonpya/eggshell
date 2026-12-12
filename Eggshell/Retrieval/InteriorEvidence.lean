module

public import Eggshell.Retrieval.DeliveryPacket
public import Eggshell.Retrieval.IndexedCharacters

@[expose] public section

namespace Eggshell.Plugin.InteriorEvidence

structure Offer where
  part : Nat
  fragment : DeliveryFragment
  support : Nat
  chars : Nat
  bytes : Nat

def originalFragment (index : IndexedCharacters raw) (first stop : Nat) (decoded : Bool) : DeliveryFragment :=
  {first, original := index.slice first (stop-first), decoded}

theorem originalFragment_exact (index : IndexedCharacters raw) (first stop : Nat) (decoded : Bool) :
    (originalFragment index first stop decoded).original = ((raw.drop first).take (stop-first)).copy :=
  index.slice_exact _ _

/-- Interpolate only between selected excerpts of one immutable outcome. A receipt
for any part of the gap rules it out. Path-addressed object fields are separate. -/
def between (index : IndexedCharacters raw) (inString : Bool)
    (prior : List DeliveryInterval) (part : Nat) (l r : FragmentRun) : Option Offer := do
  guard (l.limit < r.first && r.limit ≤ raw.length && l.joinable && r.joinable &&
    l.path.isNone && r.path.isNone && l.decoded == r.decoded && (!l.decoded || inString))
  let gap := r.first-l.limit
  let support := min (l.limit-l.first) (r.limit-r.first)
  guard (gap ≤ min support 2048 && !prior.any (fun i => l.limit < i.stop && i.start < r.first))
  let f := originalFragment index l.limit r.first l.decoded
  let (body,decoded) := f.presentation
  guard (decoded == l.decoded)
  -- The new outer caption uses the start of the left and the end of the right.
  -- Their internal coordinates, one separator and one caption disappear.
  let saved := (s!"  CHARS [{r.first},{l.limit})" ++ (if decoded then " decoded\n" else "\n") ++ "\n").length
  return ⟨part,f,support,body.length-saved,body.utf8ByteSize-saved⟩

/-- Original character support on both sides per additional rendered character.
Tie order is stable within the already selected packet. -/
def before (a b : Offer) : Bool :=
  let x := a.support * max 1 b.chars
  let y := b.support * max 1 a.chars
  x > y || (x == y && (a.bytes < b.bytes || (a.bytes == b.bytes &&
    (a.part < b.part || (a.part == b.part && a.fragment.first ≤ b.fragment.first)))))

/-- A whole bridge can be too large even though several complete records
immediately following the left excerpt fit. End at a real newline, retain
the exact original spelling (including escapes), and charge the new endpoint.
No such opportunity exists for a single overlong line. -/
def Offer.prefixWithin (o : Offer) (chars bytes : Nat) :
    Option {p : Offer // o.fragment.original.startsWith p.fragment.original = true} := do
  guard (chars > 0 && bytes > 0)
  let f := o.fragment
  let digits := (toString (f.first+f.original.length)).length - (toString f.first).length
  let rows := f.presentation.1.splitOn "\n"
  let mut held := #[]
  let mut used := (digits,digits)
  for row in rows.dropLast do
    let cost := (used.1+row.length+1,used.2+row.utf8ByteSize+1)
    if cost.1 > chars || cost.2 > bytes then break
    used := cost
    held := held.push row
  guard (!held.isEmpty)
  let text := "\n".intercalate held.toList ++ "\n"
  let original := if f.decoded then (((Lean.Json.str text).compress.drop 1).dropEnd 1).toString else text
  guard (!original.isEmpty && original.length < f.original.length)
  if same : f.original.startsWith original = true then
    return ⟨{o with fragment := {f with original},chars := used.1,bytes := used.2},same⟩
  else none

def select (offers : Array Offer) (chars bytes : Nat) : Std.HashMap (Nat × Nat) DeliveryFragment := Id.run do
  let mut selected := {}
  let mut remaining := (chars,bytes)
  for o in offers.qsort before do
    let some used := (if o.chars ≤ remaining.1 && o.bytes ≤ remaining.2 then some o else
      (o.prefixWithin remaining.1 remaining.2).map Subtype.val) | continue
    remaining := (remaining.1-used.chars,remaining.2-used.bytes)
    selected := selected.insert (used.part,used.fragment.first) used.fragment
  return selected

/-- Use each accepted interval once, at its actual neighboring source
fragments. Alternate views with the same endpoint do not duplicate its receipt. -/
def insertSelected (picked : Std.HashMap (Nat × Nat) DeliveryFragment) (part : Nat)
    (fragments : List DeliveryFragment) : List DeliveryFragment := Id.run do
  let mut seen : Std.HashSet Nat := {}
  let mut out := #[]
  for (f,next) in fragments.zip ((fragments.drop 1).map some ++ [none]) do
    out := out.push f
    let some r := next | continue
    let stop := f.first + f.original.length
    let some gap := picked[(part,stop)]? | continue
    if !seen.contains stop && f.path.isNone && r.path.isNone && f.decoded == gap.decoded &&
        gap.decoded == r.decoded && gap.first == stop && stop+gap.original.length ≤ r.first then
      seen := seen.insert stop
      out := out.push gap
  return out.toList
end Eggshell.Plugin.InteriorEvidence
