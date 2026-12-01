module

public import Eggshell.Worker
import Eggshell.ContractAudit

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def reader (path : String) : ToolEvent := {
  name := "read_file", useId := "observed-source"
  input := (Json.mkObj [("path", .str path)]).compress
  response := (Json.mkObj [("output", .str "SOURCE_BOUNDARY_MARKER: old limit is 10")]).compress
}

def fetcher (uri : String) : ToolEvent := { reader "" with
  name := "fetch"
  input := (Json.mkObj [("url", .str uri)]).compress
}

def pending (cwd : String) (tool : ToolEvent) : PendingTurn := {
  sessionId := "source-observed", turnId := "source-turn", cwd
  prompt := "Inspect the product limit", profile := "work"
  semanticMatcher := none, read := [], write := none, handoffChars := 16000
  projection := .automatic, tools := [tool]
}

def probe (oldCwd newCwd : String) (oldTool newTool : ToolEvent)
    (native := true) (nominate := false) : IO (Option Handoff × Matcher.Discovery) := do
  let old := pending oldCwd oldTool
  let (values, _) ← IO.ofExcept (compileRoots old "shared.egg")
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let work := if native then canonicalToolWork newTool else old.prompt
  let semantic : Matcher.SemanticNominations :=
    if nominate then { related := graph.outcomes.map (·.relation) } else {}
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
    values [] graph corpus work none semantic true native
    (SourceBoundary.policy newCwd work native) |
      throw (IO.userError "source fixture failed to reach a discovery result")
  return (renderAutomatic [] 16000 work [] native true discovery, discovery)

def rejects (label oldCwd newCwd : String) (oldTool newTool : ToolEvent) : IO Unit := do
  for nominated in [false, true] do
    let (handoff, discovery) ← probe oldCwd newCwd oldTool newTool true nominated
    require (!handoff.any (·.blocksCurrent)) (label ++ ": suppressed the current read")
    require (!handoff.any (·.text.contains "SOURCE_BOUNDARY_MARKER"))
      (label ++ ": delivered a foreign source")
    require discovery.hits.isEmpty (label ++ ": foreign source entered saturation")
    require discovery.view.localUnions.isEmpty (label ++ ": foreign source created Local Union")
  IO.println ("PASS " ++ label)

def unitTests : IO Unit := do
  let relative := reader "src/limits.h"
  rejects "same relative path in different product versions"
    "/products/v1" "/products/v2" relative relative
  rejects "different absolute paths in one cwd" "/products" "/products"
    (reader "/products/v1/src/limits.h") (reader "/products/v2/src/limits.h")
  rejects "URI version query is part of identity" "/repo" "/repo"
    (fetcher "https://source.test/limits?version=1") (fetcher "https://source.test/limits?version=2")
  rejects "URI-looking text in a path field remains a relative file" "/v1" "/v2"
    (reader "sources/http://cached") (reader "sources/http://cached")
  rejects "unknown historical cwd is not the current cwd" "" "/repo" relative relative
  let shell : ToolEvent := { relative with
    name := "shell"
    input := "{\"command\":\"cat /products/v1/src/limits.h\"}" }
  rejects "opaque shell arguments cannot cross source paths" "/products" "/products"
    shell { shell with input := "{\"command\":\"cat /products/v2/src/limits.h\"}" }
  for (label, cwd, tool) in [
      ("same relative source", "/products/v1", relative),
      ("same absolute source", "/products", reader "/products/v1/src/limits.h"),
      ("same URI source", "/repo", fetcher "https://source.test/limits?version=1"),
      ("same opaque invocation", "/products", shell)] do
    let (handoff, _) ← probe cwd cwd tool tool
    require (handoff.any (·.text.contains "SOURCE_BOUNDARY_MARKER")) (label ++ ": lost reuse")
    require (handoff.any (·.text.contains "SOURCE")) (label ++ ": missing source attribution")
  require (SourceBoundary.same
      (SourceBoundary.binding "/repo" (canonicalToolWork (reader "src/limits.h")))
      (SourceBoundary.binding "/elsewhere" (canonicalToolWork (reader "/repo/src/limits.h"))))
    "relative path and its exact absolute spelling did not resolve to the same source"
  require (SourceBoundary.binding "/repo" (canonicalToolWork (fetcher "urn:product:version:1")) ==
      some (.read "fetch" (.uri "urn:product:version:1"))) "URI without // lost its identity"
  let (advice, discovery) ← probe "/products/v1" "/products/v1" relative relative false true
  require (advice.any (·.text.contains "SOURCE_BOUNDARY_MARKER")) "unspecified request lost attributed advice"
  require (!advice.any (·.blocksCurrent)) "unspecified target suppressed an operation"
  require (discovery.hits.all (·.retrieved)) "unspecified target was certified"
  require discovery.view.localUnions.isEmpty "unspecified target created equality"
  IO.println "PASS same-source reuse, relative/absolute identity, and advisory unspecified target"

def main : IO UInt32 := do
  unitTests
  return 0
