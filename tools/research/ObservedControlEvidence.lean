import Eggshell.ObservedFileRuns
import Eggshell.ControlEvidence
import tools.research.RawPacketFit

namespace Eggshell.Research.ObservedControlEvidence
open Lean System DB Synapses CanonicalSource Extraction ControlEvidence

/-- Replay only. The native writer has structured parts; saved first packets
    have text. Restrict the reversible transformation to a file-frame header. -/
def rewriteHeaders (body : String) (rewrite : String → String) := Id.run do
  let lines := (body.splitOn "\n").toArray
  let mut output := lines
  let mut frame := false
  for i in [:lines.size] do
    let line := lines[i]!
    if line == "EGGSHELL SHARED SOURCE DATA" then frame := true
    if line == "END EGGSHELL SHARED SOURCE DATA" then frame := false
    if frame && i > 0 && lines[i-1]!.startsWith "SOURCE {" &&
        (lines[i+1]? == some "CODE" || lines[i+1]? == some ContinuedRows.marker) then
      output := output.set! i (rewrite line)
  return String.intercalate "\n" output.toList

structure Decision where
  entry : Nat
  guardLine : Nat
  effect : Nat
  directReturn : Bool
  deriving BEq, Hashable, ToJson, FromJson

def matcherArgs (followInput : Bool) := #["-c","set bind-root false",
  "-c",if followInput then "match functionDecl(isExpansionInMainFile(),unless(cxxMethodDecl(ofClass(cxxRecordDecl(isLambda())))),hasBody(compoundStmt(hasAnySubstatement(stmt().bind(\"first\")),hasAnySubstatement(declStmt(equalsBoundNode(\"first\"),hasSingleDecl(varDecl(hasInitializer(expr(hasDescendant(declRefExpr(to(parmVarDecl().bind(\"input\"))))))).bind(\"local\")))),hasAnySubstatement(ifStmt(hasCondition(expr(hasDescendant(declRefExpr(to(varDecl(equalsBoundNode(\"local\"))))))),hasThen(stmt(anyOf(compoundStmt(hasAnySubstatement(stmt().bind(\"effect\"))),stmt(unless(compoundStmt())).bind(\"effect\"))))).bind(\"guard\")))),hasAnyParameter(parmVarDecl(equalsBoundNode(\"input\")))).bind(\"entry\")"
       else "match functionDecl(isExpansionInMainFile(),hasBody(compoundStmt(hasAnySubstatement(ifStmt(hasThen(stmt(anyOf(compoundStmt(hasAnySubstatement(stmt().bind(\"effect\"))),stmt(unless(compoundStmt())).bind(\"effect\"))))).bind(\"guard\"))))).bind(\"entry\")",
  "-c","match ifStmt(isExpansionInMainFile(),hasCondition(expr().bind(\"guard\")),hasThen(returnStmt().bind(\"effect\"))).bind(\"entry\")"]

/-- clang-query delimits each command with a match count. A partial listing
    must never be mistaken for a complete relation. -/
def parse (location : String → Except String (Option (String × (Nat × Nat)))) (out : String) (followInput : Bool) :
    Except String (Array Decision) := do
  let mut decisions := #[]
  let mut phase := 0
  let mut seen := 0
  let mut fields : Std.HashMap String Nat := {}
  let mut active := false
  for line in out.splitOn "\n" do
    let next := line.startsWith "Match #" && line.endsWith ":"
    let terminal := (line.dropSuffix? " matches." <|> line.dropSuffix? " match.").bind (·.toString.toNat?)
    if next || terminal.isSome then
      if active then
        let some e := fields["entry"]? | throw "missing statement entry"
        let some g := fields["guard"]? | throw "missing condition"
        let some r := fields["effect"]? | throw "missing controlled statement"
        if followInput && phase == 0 then
          let some first := fields["first"]? | throw "missing first statement"
          let some localLine := fields["local"]? | throw "missing declaration"
          let some input := fields["input"]? | throw "missing parameter"
          unless fields.size == 6 && e ≤ input && input ≤ first && first ≤ localLine && localLine ≤ g do
            throw "foreign parameter or local declaration"
        else unless fields.size == 3 do throw "unexpected binding"
        if e ≤ g && g ≤ r then decisions := decisions.push ⟨e,g,r,phase == 1⟩
        seen := seen+1
      fields := {}
      active := next
      if let some n := terminal then
        unless n == seen && phase < 2 do throw "unexpected matcher count"
        phase := phase+1
        seen := 0
    else if let some (tag,pos) ← location line then
      unless active && !fields.contains tag do throw "duplicate or unframed location"
      fields := fields.insert tag pos.1
  unless phase == 2 && !active do throw "incomplete matcher output"
  return decisions


/-- Resolve the complete interval inside one stored read. Gaps in file
    coordinates, provenance changes and non-monotone raw offsets reject it. -/
def interval? (rows : Array ObservedFileRuns.Row) (offset : Nat) (d : Decision) : Option Span := do
  guard (d.entry > 0 && d.entry ≤ d.guardLine && d.guardLine ≤ d.effect)
  let start ← rows[offset]?
  guard (start.key.line == d.entry)
  let size := d.effect-d.entry+1
  guard (offset+size ≤ rows.size)
  let #[beginSpan] := start.sources | none
  let mut endPos := beginSpan.first-1
  let mut before := ""
  let mut guards := ""
  let mut terminal := ""
  for j in [:size] do
    let row ← rows[offset+j]?
    let #[span] := row.sources | none
    guard (span.valid && span.subject == beginSpan.subject && endPos < span.first &&
      row.key.file == start.key.file && row.owner == start.owner && row.key.line == d.entry+j)
    endPos := span.last
    if row.key.line < d.guardLine then before := before ++ row.code ++ "\n"
    if row.key.line ≥ d.guardLine && row.key.line ≤ d.effect then
      guards := guards ++ (if row.key.line == d.effect then (row.code.splitOn "return").head! else row.code) ++ "\n"
    terminal := row.code
  if d.directReturn then guard (terminal.trimAscii.endsWith ";")
  let names := if d.directReturn then [] else ObservedCalls.callNames ((before.splitOn "(").head! ++ "(")
  let ids := if d.directReturn then QueryLiterals.identifiers guards else []
  return ⟨start.key.file,d.entry,d.effect,start.owner,{beginSpan with last := endPos},names,ids,d.directReturn⟩

def materialize (runs : Array (Array ObservedFileRuns.Row)) (relations : Array (File × Array Decision)) : Array Span := Id.run do
  let mut starts : Std.HashMap Key (Array Decision) := {}
  for (file,ds) in relations do
    for d in ds do
      let k := Key.mk file d.entry
      starts := starts.insert k ((starts.getD k #[]).push d)
  let mut out := #[]
  for run in runs do
    for (row,i) in run.zipIdx do
      for d in starts.getD row.key #[] do
        if let some span := interval? run i d then out := out.push span
  return out


end Eggshell.Research.ObservedControlEvidence
