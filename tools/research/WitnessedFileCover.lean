import tools.research.RepeatedSourceRuns
import tools.research.RawPacketFit

namespace Eggshell.Research.WitnessedFileCover
open Lean System Synapses Extraction CanonicalSource

/-- One suffix of consecutive lines in a single observed response. -/
private structure Suffix where
  owner : String
  endLine : Nat
  raw : Range

private def preferred (a b : Suffix) : Bool :=
  let left := a.raw.last-a.raw.first
  let right := b.raw.last-b.raw.first
  if a.endLine != b.endLine then a.endLine > b.endLine
  else if left != right then left < right
  else if a.owner != b.owner then a.owner < b.owner
  else a.raw.first < b.raw.first

private structure Page where
  works : Std.HashSet String := {}
  starts : Std.HashMap Nat Suffix := {}
  deriving Inhabited

def audit (docs : Array Document) (reads : Array Read) (actual : Array Range)
    (frozen : RequiredDelivery.Frozen) (workspace : FilePath) : IO Json := do
  let (runs,skipped) ← RepeatedSourceRuns.runs docs none workspace
  let mut pages : Std.HashMap File Page := {}
  for run in runs do
    let mut next : Option (Nat × Suffix) := none
    for row in run.reverse do
      let #[source] := row.sources | throw (IO.userError "expected one original line")
      let .original id := source.subject | throw (IO.userError "line missing native identity")
      let n := row.key.line
      let mut item : Suffix := ⟨row.owner,n,source⟩
      if let some (m,later) := next then
        if n+1 == m && source.subject == later.raw.subject && row.owner == later.owner &&
            source.last+1 == later.raw.first then
          item := {item with endLine := later.endLine, raw := {source with last := later.raw.last}}
      next := some (n,item)
      let page := pages.getD row.key.file {}
      let starts := if (page.starts[n]?).all (preferred item) then page.starts.insert n item else page.starts
      pages := pages.insert row.key.file ⟨page.works.insert id.work,starts⟩
  let ranked := pages.toArray.qsort fun (fa,a) (fb,b) =>
    if a.works.size != b.works.size then a.works.size > b.works.size else
    if a.starts.size != b.starts.size then a.starts.size > b.starts.size else
    if fa.relative != fb.relative then fa.relative < fb.relative else
    if fa.fingerprint != fb.fingerprint then fa.fingerprint < fb.fingerprint else fa.bytes < fb.bytes
  let some (file,page) := ranked[0]? | throw (IO.userError "no observed file coverage")
  let mut cursor := 0
  let mut taken := 0
  let mut selected : Std.HashMap String (Array Range) := {}
  for (line,suffix) in page.starts.toArray.qsort (fun a b => a.1 < b.1) do
    if line < cursor then continue
    cursor := suffix.endLine+1
    taken := taken+cursor-line
    selected := selected.insert suffix.owner ((selected.getD suffix.owner #[]).push suffix.raw)
  unless taken == page.starts.size do throw (IO.userError "observed file coverage differs")
  let body ← IO.ofExcept (RawPacketFit.renderOriginals docs selected)
  let shown := presented body docs reads
  for (owner,rs) in selected do
    for r in rs do
      let .original id := r.subject | throw (IO.userError "foreign source")
      unless shown.coversBinding ⟨"",owner,id.work,r.first-1,r.last⟩ do throw (IO.userError "original-byte replay differs")
  let spans := shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source)
  return Json.mkObj [("file",toJson file),("observedFiles",toJson pages.size),("distinctWorks",toJson page.works.size),
    ("skippedOwners",toJson skipped),("distinctLines",toJson taken),("bytes",toJson body.utf8ByteSize),
    ("chars",toJson body.length),("bodySha256",toJson (Sha256.hex body.toUTF8)),
    ("standalone",toJson (RequiredDelivery.assess frozen spans)),
    ("includingActual",toJson (RequiredDelivery.assess frozen (actual ++ spans)))]

end Eggshell.Research.WitnessedFileCover
