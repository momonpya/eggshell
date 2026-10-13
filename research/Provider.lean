module

public import research.AllUnion
public import research.FrontierOrder
public import Eggshell.SearchProvider

@[expose] public section

namespace Eggshell.Research.Provider
open Lean WeightedUnion

/-- The prototype operates on a demanded numerical pool. It does not create
new evidence, index a second graph, or encode every pair in the whole DB. -/
def poolSize : Nat := 16

structure Node where
  document : Nat
  text : String
  vectors : Json

structure WorkGraph where
  works : List (Nat × Value)
  all : List AllEdge

/-- Received from the source-owned, pinned reader after a bounded ordinal
pull. The provider has no DB path and cannot choose another publication. -/
def readGraph (stdin stdout : IO.FS.Stream) (base : Json) (pool : List Nat) : IO (Option WorkGraph) := do
  stdout.putStrLn (Json.mkObj [("need_work_graph", Json.mkObj [
    ("indices", toJson pool), ("observation", base)])]).compress
  stdout.flush
  let json ← IO.ofExcept (Json.parse (← stdin.getLine))
  if (json.getObjVal? "graph_skipped").isOk then return none
  let rows ← IO.ofExcept (json.getObjValAs? (List Json) "works")
  let works ← rows.mapM fun row => do
    let document ← IO.ofExcept (row.getObjValAs? Nat "document")
    let work ← IO.ofExcept (Persistence.valueFromJson (row.compress.length + 1) (row.getObjValD "work"))
    pure (document, work)
  unless works.map Prod.fst == pool do throw (IO.userError "Work pull did not preserve the requested owners")
  let all ← (← IO.ofExcept (json.getObjValAs? (List Json) "all")).mapM fun row => do
    let value ← IO.ofExcept (Persistence.valueFromJson (row.compress.length + 1) row)
    let some edge := AllEdge.fromValue? value | throw (IO.userError "source pull contains a partial All")
    pure edge
  let nodes := (works.map Prod.snd ++ all.flatMap (fun edge => edge.parent :: edge.children)).eraseDups
  unless nodes.length ≤ 64 && nodes.foldl (fun size work => size + work.structuralSize) 0 ≤ 262144 do
    throw (IO.userError "source Work projection exceeds the demanded resource budget")
  pure (some ⟨works, all⟩)

def affinity (score : Float) : Score :=
  let value := min 1000 (if !score.isFinite || score ≤ 0 then 0
    else if score ≥ 1 then 1000 else (score * 1000).toUInt64.toNat)
  ⟨value, by
    have bound : value ≤ 1000 := Nat.min_le_left _ _
    omega⟩

structure Observations (count : Nat) where
  values : Array Score
  complete : values.size = count

def Observations.at (scores : Observations count) (index : Fin count) : Score :=
  scores.values[index.val]'(by rw [scores.complete]; exact index.isLt)

def indexNode (options : SearchProvider.Options) (documents : Array Json)
    (response : Json) (index : Nat) : IO Node := do
  let some document := documents[index]? | throw (IO.userError "foreign research document")
  let windows ← IO.ofExcept (document.getObjValAs? (List String) "windows")
  let evidence ← IO.ofExcept (response.getObjValAs? (List SemanticMatcher.WindowChoice) "evidence")
  let position := (evidence.find? (·.document == index)).bind (·.indices.head?) |>.getD 0
  let some digest := windows[position]? | throw (IO.userError "foreign research window")
  let vector ← SearchProvider.indexedVectors options [digest]
  let cached ← SearchProvider.loadVector (options.cache / "vectors" /
    (SearchProvider.windowCacheKey options.model digest ++ ".json"))
  unless cached.model == options.model && Persistence.Store.windowKey cached.text == digest do
    throw (IO.userError "research source locator mismatch")
  pure ⟨index, cached.text, vector⟩

def scoreNodes (child : SearchProvider.Encoder) (query : Json) (nodes : Array Node) :
    IO (Observations nodes.size) := do
  let response ← SearchProvider.exchange child (Json.mkObj [
    ("queries", query), ("candidates", .arr (nodes.map (·.vectors)))])
  let scores ← IO.ofExcept (response.getObjValAs? (Array Json) "scores")
  let values ← IO.ofExcept (scores.mapM fun score => affinity <$> SearchProvider.number score)
  if complete : values.size = nodes.size then pure ⟨values, complete⟩
  else throw (IO.userError "research affinity count mismatch")

/-- Max/min inference: every generated association has a checked threshold
layer. A weak link cannot become strong just by taking a longer path.
The original candidate positions and evidence windows remain authoritative. -/
def refine (options : SearchProvider.Options) (child : SearchProvider.Encoder)
    (request base : Json) (readWorkGraph : List Nat → IO (Option WorkGraph)) : IO Json := do
  let query ← IO.ofExcept ((request.getObjValD "query").getObjValAs? String "text")
  let ranked ← IO.ofExcept (base.getObjValAs? (List Nat) "ranked")
  let related ← IO.ofExcept (base.getObjValAs? (List Nat) "related")
  let count := match request.getObjValAs? (Array Json) "documents" with
    | .ok docs => docs.size
    | .error _ => (request.getObjValD "candidates").getArr?.toOption.map Array.size |>.getD 0
  let pool := (related ++ ranked).eraseDups.take poolSize
  if pool.isEmpty then return base
  let queryVectors ← SearchProvider.vectors options query
  let nodes ← match request.getObjValAs? (Array Json) "documents" with
    | .ok documents => pool.toArray.mapM (indexNode options documents base)
    | .error _ => do
        let documents ← IO.ofExcept (request.getObjValAs? (Array Json) "candidates")
        pool.toArray.mapM fun index => do
          let some document := documents[index]? | throw (IO.userError "foreign research owner")
          let text ← IO.ofExcept (document.getObjValAs? String "text")
          -- Select the same best original query window as the indexed lane;
          -- taking the first window would change the seed scoring experiment.
          let windows ← (SearchRank.windows text).toArray.mapM fun window => do
            let some vector ← SearchProvider.readVector options window |
              throw (IO.userError "missing original research window embedding")
            pure (⟨index, window, .arr #[vector]⟩ : Node)
          let scores ← scoreNodes child queryVectors windows
          let ordered := (List.finRange windows.size).mergeSort fun a b =>
            (scores.at a).val > (scores.at b).val ||
              ((scores.at a).val == (scores.at b).val && a.val ≤ b.val)
          let some best := ordered.head? | throw (IO.userError "empty research source")
          pure windows[best]
  let inquiry := Value.text query
  let direct ← scoreNodes child queryVectors nodes
  let some graph ← readWorkGraph pool | do
    SearchProvider.trace options (Json.mkObj [("graph_skipped", .str "source projection resource budget")])
    return base
  let works := (graph.works.map Prod.snd ++ graph.all.flatMap (fun edge => edge.parent :: edge.children)).eraseDups
  let roots := inquiry :: works
  -- Embed the actual Work lane, including complete All children. Outcome
  -- window affinity remains an independent evidence-ranking tie break.
  let workNodes ← works.toArray.mapM fun work => do
    let text := String.intercalate "\n" (work.semanticNodes.filterMap Matcher.atomText?)
    SearchProvider.store options child [text]
    pure ({document := 0, text, vectors := ← SearchProvider.vectors options text} : Node)
  let workDirect ← scoreNodes child queryVectors workNodes
  let mut seeds : List (Hypothesis inquiry) := []
  let floor := (affinity options.threshold).val
  for index in List.finRange workNodes.size do
    let score := (workDirect.at index).val
    if score ≥ floor && score > 0 then
      let some work := works[index.val]? | throw (IO.userError "Work embedding lost its source")
      if let some seed := hypothesis? inquiry inquiry work score then
        seeds := seed :: seeds
  -- Pair affinities are computed only in this bounded demanded pool.
  for index in List.finRange workNodes.size do
    let scores ← scoreNodes child workNodes[index].vectors workNodes
    for other in List.finRange workNodes.size do
      let score := (scores.at other).val
      if index.val < other.val && score ≥ floor && score > 0 then
        let some left := works[index.val]? | throw (IO.userError "Work embedding lost its left source")
        let some right := works[other.val]? | throw (IO.userError "Work embedding lost its right source")
        if let some seed := hypothesis? inquiry left right score then
          seeds := seed :: seeds
  let some layers := AllUnion.saturate? roots graph.all seeds |
    throw (IO.userError "source-backed All congruence certification failed")
  let scored : List (Nat × Nat × Nat) := (List.finRange nodes.size).map fun index =>
    let node := nodes[index]
    let work := (graph.works.find? (·.1 == node.document)).map Prod.snd
    let score := work.map (AllUnion.strength layers inquiry) |>.getD 0
    let score := max score (direct.at index).val
    (score, node.document, (direct.at index).val)
  -- A saturated component can share one bottleneck. Retain the original
  -- query affinity inside a tie rather than rank by source insertion order.
  let ordered := scored.mergeSort fun a b => a.1 > b.1 || (a.1 == b.1 &&
    (a.2.2 > b.2.2 || (a.2.2 == b.2.2 && a.2.1 ≤ b.2.1)))
  let semantic := (ordered.filter (fun row => row.1 ≥ floor && row.1 > 0)).map (·.2.1)
  let lexical ← match request.getObjValAs? (List Nat) "lexical" with
    | .ok lexical => pure lexical
    | .error _ => do
        let candidates ← IO.ofExcept (request.getObjValAs? (Array Json) "candidates")
        let texts ← IO.ofExcept (candidates.toList.mapM (·.getObjValAs? String "text"))
        pure ((SearchRank.Corpus.build texts).rank query)
  let anchors := request.getObjValAs? (List Nat) "anchors" |>.toOption |>.getD []
  let baseRank := if options.mode == "hybrid" then SearchRank.fused [lexical, semantic]
    else if options.mode == "lexical" then lexical else semantic
  let selected := SearchRank.select count options.topK (anchors.take options.anchorK) baseRank
  -- The baseline order is already fused. Re-fusing it globally moves owners
  -- outside the observed graph. Refine only the selected positions once.
  let frontierLexical := lexical.filter pool.contains
  let frontier := if options.mode == "hybrid" then
      SearchRank.fused [ordered.map (·.2.1), frontierLexical]
    else if options.mode == "lexical" then frontierLexical else ordered.map (·.2.1)
  let some refinement := FrontierOrder.Checked.make? pool ranked frontier |
    throw (IO.userError "structural refinement changed its observed owner set")
  let baselineRanked := ranked
  let ranked := refinement.result
  let research := Json.mkObj [
    ("scope", .str "inquiry-local approximate congruence; not factual equality"),
    ("query", .str query),
    ("pool", toJson pool), ("work_nodes", toJson works.length),
    ("source_all", toJson graph.all.length), ("hypotheses", toJson seeds.length),
    ("layers", toJson layers.length),
    ("structural_unions", toJson (layers.map fun layer => layer.supported.length -
      (AllUnion.initial graph.all seeds layer.level).length)),
    ("source_graph", Json.mkObj [
      ("works", toJson (graph.works.map fun (document, work) => Json.mkObj [
        ("document", toJson document), ("work", Persistence.valueToJson work)])),
      ("all", toJson (graph.all.map (Persistence.valueToJson ∘ AllEdge.relation)))]),
    ("scores", toJson (scored.map fun (score, document, direct) =>
      Json.mkObj [("document", toJson document), ("direct", toJson direct), ("saturated", toJson score)])),
    ("baseline_related", toJson related), ("candidate_related", toJson selected),
    ("baseline_ranked", toJson baselineRanked), ("candidate_ranked", toJson ranked)]
  SearchProvider.trace options research
  pure (Json.mkObj [("related", toJson selected), ("ranked", toJson ranked),
    ("evidence", base.getObjVal? "evidence" |>.toOption |>.getD (.arr #[])), ("research", research)])

/-- Separate executable, identical search protocol. Existing production code
does not import this experiment, and default installations cannot enable it. -/
def run (args : List String) : IO UInt32 := do
  let layout := MiniLM.layout (← Paths.installRoot) (← Paths.dataRoot)
  let options ← IO.ofExcept (SearchProvider.parse {cache := layout.vectors, models := layout.models} args)
  if options.mode == "lexical" then throw (IO.userError "weighted Union requires embeddings")
  let child ← SearchProvider.encoder options
  let previous ← IO.mkRef (none : Option SearchProvider.RetainedCorpus)
  try
    let stdin ← IO.getStdin
    let stdout ← IO.getStdout
    let repair : SearchProvider.RepairWindows := fun document windows => do
      stdout.putStrLn (Json.mkObj [("need_windows", Json.mkObj [
        ("document", toJson document), ("indices", toJson (windows.map Prod.fst))])]).compress
      stdout.flush
      IO.ofExcept ((← IO.ofExcept (Json.parse (← stdin.getLine))).getObjValAs? (List String) "windows")
    repeat
      let line ← stdin.getLine
      if line.isEmpty then break
      try
        let request ← IO.ofExcept (Json.parse line)
        if let some base ← SearchProvider.handle options (some child) previous request repair then
          let response ← if (request.getObjVal? "index").isOk ||
              request.getObjValD "work_graph" != toJson true then pure base
            else refine options child request base (readGraph stdin stdout base)
          stdout.putStrLn response.compress
          stdout.flush
      catch error =>
        stdout.putStrLn (Json.mkObj [("error", .str (toString error))]).compress
        stdout.flush
    pure 0
  finally
    let (_, exited) ← child.takeStdin
    let _ ← exited.wait
    pure ()

end Eggshell.Research.Provider

def main (args : List String) : IO UInt32 := Eggshell.Research.Provider.run args
