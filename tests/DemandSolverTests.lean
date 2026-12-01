module

public import Eggshell.DemandFrontier
public import Eggshell.DB.NativeStream
public import Eggshell.DB.NativeWrite
public import Eggshell.DB.NativeSize
public import Eggshell.Storage.GraphCodec
public import Eggshell.ValueJson
public import tests.ResourceGuard
public meta import Lean

public section
namespace DemandSolverTests
open Eggshell Eggshell.DemandSolver Eggshell.Storage

run_meta do
  for name in #[``Extract.solve_reference, ``Extract.chooseBetter_assoc,
      ``Extract.residualCost_exact, ``Extract.outcomesCost_exact, ``Extract.decomposedCost_exact,
      ``Extract.measuredCost_native, ``Extract.measuredCost_map, ``Extract.chooseBest_mapEdges,
      ``Extract.referenceSolve_sound, ``Extract.solve_sound, ``Extract.runCertified_reference,
      ``Extract.runCertified_sound,
      ``DemandSolver.BuilderMap.solve_map, ``Extract.Frontier.solve_exact, ``Extract.Frontier.run_exact,
      ``DemandSolver.collectStep_error,
      ``DB.NativeSize.decode_exact, ``DB.NativeSize.lookup_sound,
      ``DB.NativeSize.finish_sound, ``DB.NativeSize.result_sound,
      ``DB.NativeSize.expansion_bound, ``DB.NativeSize.pending_is_not_complete,
      ``DB.NativeStream.inspect_reads, ``DB.NativeStream.inspect_sound,
      ``DB.NativeStream.step_decreases, ``DB.NativeStream.cons_meaning,
      ``DB.NativeStream.fold_chain] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def counted (trace : IO.Ref (List String)) (label : String) (items : List Nat)
    (reject : Nat → Bool := fun _ => false) : Stream IO Nat where
  fold initial step := do
    trace.modify (· ++ [label])
    forIn items initial fun item state => do
      if reject item then throw (IO.userError "unrequested suffix was read")
      trace.modify (· ++ [s!"{label}:{item}"])
      step state item

def builder : Builder IO Nat Nat Nat Nat Nat Nat where
  emptyOutcomes := pure 0
  pushOutcome count _ := pure (count + 1)
  emptyChildren := pure 0
  pushChild count _ := pure (count + 1)
  residual _ _ := pure 800
  observed _ completed _ := pure (900 + completed)
  decomposed _ edge _ _ _ := pure edge
  better left right := pure (if left % 10 ≤ right % 10 then left else right)

def demandOnly : IO Unit := do
  let trace ← IO.mkRef []
  let provider : Provider IO Nat Nat Nat := {
    outcomes work := counted trace s!"outcomes:{work}" [1, 2, 3]
    decompositions work := counted trace s!"decompositions:{work}" [11, 21, 34]
    children edge := counted trace s!"children:{edge}" []
    classify _ edge := pure (if edge == 1 then .completed else if edge == 2 then .advisory else .irrelevant) }
  check ((← solve provider builder 4 [] 0) == some 11) "stream changed earliest equal-cost winner"
  check ((← trace.get) == ["outcomes:0", "outcomes:0:1", "outcomes:0:2", "outcomes:0:3",
    "decompositions:0", "decompositions:0:11", "children:11", "decompositions:0:21",
    "children:21", "decompositions:0:34", "children:34"])
    "solver queried an unrelated Work or reordered lazy reads"
  trace.set []
  check ((← solve provider builder 4 [0] 0).isNone && (← trace.get).isEmpty)
    "cycle performed metadata reads"
  check ((← solve provider builder 0 [] 0) == some 800 && (← trace.get).isEmpty)
    "zero-fuel residual performed metadata reads"
  IO.println "PASS demand-only reads, stable ties, no cycle/fuel-zero lookups"

def stoppedSuffix : IO Unit := do
  let trace ← IO.mkRef []
  let provider : Provider IO Nat Nat Nat := {
    outcomes work := counted trace s!"outcomes:{work}" [1]
    decompositions work := counted trace s!"decompositions:{work}" [55]
    children edge := counted trace s!"children:{edge}" [0, 1234] (· == 1234)
    classify _ _ := pure .completed }
  check ((← solve provider builder 4 [] 0) == some 901)
    "cycle changed fallback completed outcome"
  check ((← trace.get) == ["outcomes:0", "outcomes:0:1", "decompositions:0",
      "decompositions:0:55", "children:55", "children:55:0"])
    "cycle read a later child"
  let corrupt := {
    provider with
    decompositions := fun work => counted trace s!"decompositions:{work}" [11, 1234] (· == 1234) }
  let failed ← try
    let _ ← solve corrupt builder 4 [] 0
    pure false
  catch _ => pure true
  check failed "source error became a successful empty/partial result"
  IO.println "PASS child suffix stops at cycle; source failures propagate"

def lazyFilterStops : IO Unit := do
  let trace ← IO.mkRef []
  let source := counted trace "filter" [1, 2, 3, 4] (· == 3)
  let firstEven ← (source.filter (· % 2 == 0)).fold none fun _ item =>
    pure (.done (some item))
  check (firstEven == some 2) "lazy filter changed the first retained row"
  check ((← trace.get) == ["filter", "filter:1", "filter:2"])
    "lazy filter read the suffix after its consumer stopped"
  IO.println "PASS lazy provider filter allocates no filtered list and stops before the unread suffix"

def classificationEffects : IO Unit := do
  let trace ← IO.mkRef ([] : List String)
  let provider : Provider IO Nat Nat Nat := {
    outcomes _ := counted trace "owners" [1, 2, 3]
    decompositions _ := counted trace "decompositions" [4]
    children _ := counted trace "children" []
    classify _ edge := do
      trace.modify (· ++ [s!"classify:{edge}"])
      if edge == 2 then throw (IO.userError "owner comparison pending")
      pure .completed }
  let observedBuilder := {builder with
    pushOutcome := fun count edge => do
      trace.modify (· ++ [s!"retain:{edge}"])
      pure (count + 1)
    observed := fun _ completed _ => do
      trace.modify (· ++ ["publish"])
      pure (900 + completed) }
  let failed ← try
    let _ ← solve provider observedBuilder 4 [] 0
    pure false
  catch error => pure (error.toString.contains "owner comparison pending")
  check (failed && (← trace.get) ==
    ["owners", "owners:1", "classify:1", "retain:1", "owners:2", "classify:2"])
    "pending classification was swallowed, published a partial result or read a later row"
  trace.set []
  check ((← solve provider observedBuilder 4 [0] 0).isNone && (← trace.get).isEmpty)
    "cycle executed an effectful classification"
  check ((← solve provider observedBuilder 0 [] 0) == some 800 && (← trace.get).isEmpty)
    "zero fuel executed an effectful classification"
  IO.println "PASS effectful admission: pending comparison propagates before retention, suffix reads or publication"

def nativeReferences (directory : System.FilePath) : IO Unit := do
  let objects : Objects := ⟨directory, 4096⟩
  let store := objects.store
  store.validate
  let cache ← IO.mkRef {}
  let first ← GraphCodec.writeValue store cache (.text (String.ofList (List.replicate 4097 'x')))
  let second ← GraphCodec.writeValue store cache (.text "source-version-two")
  let refs := [(.semantic, first), (.exact, second), (.semantic, first)]
  let root ← DB.NativeWrite.writeReferences store refs
  let calls ← IO.mkRef (0 : Nat)
  let onlyCells : ObjectStore := {store with get := fun ref => do
    calls.modify (· + 1)
    let object ← store.get ref
    match GraphCodec.RefFrame.decode object with
    | .ok _ => pure object
    | .error _ => throw (IO.userError "reference stream opened a Value/body") }
  let actual ← (DB.NativeStream.source onlyCells root).foldAll [] (fun rows row => pure (row :: rows))
  check (actual.reverse == refs && (← calls.get) == 4)
    "native stream lost order/authority or reread a cell"
  calls.set 0
  let transformed ← IO.mkRef (0 : Nat)
  let source := (DB.NativeStream.source onlyCells root).mapM fun row => do
    transformed.modify (· + 1)
    pure row
  let firstOnly ← source.fold none (fun _ row => pure (.done (some row)))
  check (firstOnly == refs.head? && (← calls.get) == 1 && (← transformed.get) == 1)
    "early stop fetched/decoded the native suffix"
  calls.set 0
  let provider : Provider IO ObjectRef (Authority × ObjectRef) Unit := {
    outcomes _ := DB.NativeStream.source onlyCells root
    decompositions _ := .ofList []
    children _ := .ofList []
    classify _ _ := pure .completed }
  let storedBuilder : Builder IO ObjectRef (Authority × ObjectRef) Unit Nat Nat Nat := {
    emptyOutcomes := pure 0
    pushOutcome count _ := pure (count + 1)
    emptyChildren := pure 0
    pushChild count _ := pure (count + 1)
    residual _ _ := pure 0
    observed _ completed _ := pure completed
    decomposed _ _ _ _ children := pure children
    better left _ := pure left }
  check ((← solve provider storedBuilder 2 [] first) == some 3 && (← calls.get) == 4)
    "demand solver failed to use native references without bodies"
  let malicious : ObjectStore := {
    onlyCells with
    get := fun ref => pure (GraphCodec.RefFrame.cons .semantic first ref).encode }
  let refused ← try
    let _ ← (DB.NativeStream.source malicious root).foldAll 0 (fun n _ => pure (n + 1))
    pure false
  catch _ => pure true
  check refused "non-decreasing/cyclic reference metadata was accepted"
  IO.println "PASS native reference IO, exact authority/order, lazy stop, body-free solver and cycle rejection"

def compositionalCosts : IO Unit := do
  let work := Value.text "parent"
  let child := Value.text "child"
  let outcome := OutcomeEdge.make child (.text "result") [.text "exact owner"]
    (by simp) (by simp [maxOutcomeObservations])
  let some relation := AllEdge.fromValue? (.applyList .all [(.semantic, work), (.semantic, child)]) |
    throw (IO.userError "invalid cost fixture")
  let leaf := Extract.Solution.outcomes child [outcome] [outcome]
  let alternative := Extract.Solution.combine work relation [] [outcome] [leaf]
  let nested := Extract.Solution.combine work relation [outcome] [outcome] [alternative, leaf]
  check (nested.cost == Extract.selectionCost nested.selection)
    "incremental parent cost changed repeated Outcome/Exact/child multiplicities"
  IO.println "PASS compositional extraction cost equals the full frontier, including repeated evidence"

def nativeSizes (directory : System.FilePath) : IO Unit := do
  let store := (Objects.mk directory 4096).store
  let body := Value.text (String.ofList (List.replicate 4097 'z'))
  let work := Value.text "read_file\n{\"path\":\"clock.c\"}"
  let occurrence := Value.applyList .occurrence
    [(.semantic, body), (.semantic, work), (.exact, .text "chat"), (.exact, body)]
  let value := Value.applyList .outcome [(.semantic, work), (.semantic, body), (.exact, occurrence)]
  let root ← GraphCodec.writeValue store (← IO.mkRef {}) value
  let generation : DB.Head := {identity := "size-fixture", generation := 0, root := some root}
  let calls ← IO.mkRef ({} : Std.HashMap String Nat)
  let metadata : ObjectStore := {store with get := fun ref => do
    calls.modify (fun counts => counts.insert ref.id (counts.getD ref.id 0 + 1))
    let object ← store.get ref
    match object with
    | .record _ _ => pure object
    | _ => throw (IO.userError "native cost opened a payload block") }
  let mut cursor := DB.NativeSize.start generation ⟨.value, root⟩
  check ((← IO.ofExcept (DB.NativeSize.result cursor)).isNone) "pending size became zero"
  let unchanged ← DB.NativeSize.page generation metadata cursor 0
  check (unchanged.steps == 0 && (← calls.get).isEmpty) "zero-budget size page read metadata"
  for _ in [:256] do
    if cursor.todo.isEmpty then break
    let next ← DB.NativeSize.page generation metadata cursor 1
    check (next.steps == cursor.steps + 1) "size page exceeded its transition budget"
    cursor := next
  check ((← IO.ofExcept (DB.NativeSize.result cursor)) == some value.structuralSize)
    "native size differs from full Value cost"
  check ((← calls.get).toList.all (fun entry => entry.2 == 1))
    "shared native cost re-read a completed DAG frame"
  let before := (← calls.get).size
  cursor ← DB.NativeSize.page generation metadata cursor 10
  check ((← calls.get).size == before && (← IO.ofExcept (DB.NativeSize.result cursor)).isSome)
    "completed size job repeated its traversal"
  let refused ← try
    let _ ← DB.NativeSize.page {generation with generation := 1} metadata cursor 1
    pure false
    catch _ => pure true
  check refused "size cache crossed a source generation"
  let missing : DB.NativeSize.Frame := ⟨1, [⟨.value, root⟩], by simp⟩
  check (!(DB.NativeSize.finish {} ⟨.value, root⟩ missing).isOk)
    "unresolved child was counted as zero"
  let cyclic := {metadata with get := fun _ => pure (GraphCodec.ValueFrame.apply .all root).encode}
  let rejectedCycle ← try
    let _ ← DB.NativeSize.page generation cyclic
      (DB.NativeSize.start generation ⟨.value, root⟩) 1
    pure false
    catch _ => pure true
  check rejectedCycle "nondecreasing native cost dependency was accepted"
  let empty ← DB.NativeWrite.writeReferences store []
  let zero ← DB.NativeSize.page generation metadata
    (DB.NativeSize.start generation ⟨.refs, empty⟩) 2
  check ((← IO.ofExcept (DB.NativeSize.result zero)) == some 0) "empty refs lost their completed zero cost"
  IO.println "PASS native cost: no payload reads, exact structural multiplicities, DAG reuse and explicit pending"

structure SavedOutcome where
  reference : ObjectRef
  work : Value
  size : Nat

structure SavedAll where
  reference : ObjectRef
  parent : Value
  children : ObjectRef
  size : Nat

def selectionWire : Selection → Lean.Json
  | .residual work advisory => Lean.toJson
      ("residual", ValueJson.encode work, advisory.map (fun edge => ValueJson.encode edge.relation))
  | .outcomes work completed advisory =>
      Lean.toJson ("outcomes", ValueJson.encode work,
        completed.map (fun edge => ValueJson.encode edge.relation),
        advisory.map (fun edge => ValueJson.encode edge.relation))
  | .decomposed work edge completed advisory children =>
      Lean.toJson ("decomposed", ValueJson.encode work, ValueJson.encode edge.relation,
        completed.map (fun edge => ValueJson.encode edge.relation),
        advisory.map (fun edge => ValueJson.encode edge.relation), children.map selectionWire)
  | .handoff work prior => Lean.toJson ("handoff", ValueJson.encode work, selectionWire prior)

/-- Actual persisted reference cells and metadata costs feed the production
selection builder. The full Values below are only the independent oracle. -/
def referenceSelection (directory : System.FilePath) : IO Unit := do
  let store := (Objects.mk directory 4096).store
  let parent := Value.text "plan"
  let first := Value.text "read-a"
  let second := Value.text "read-b"
  let third := Value.text "read-c"
  let cycle := Value.text "cycle"
  let owner := fun (work body : Value) =>
    OutcomeEdge.make work body [.text "saved source"] (by simp) (by simp [maxOutcomeObservations])
  let costly := owner first (.text (String.ofList (List.replicate 4097 'z')))
  let cheap := owner second (.text "answer-b")
  let tied := owner third (.text "answer-c")
  let parentAdvice := owner parent (.text "prior plan")
  let owners := [costly, cheap, cheap, tied, tied, parentAdvice]
  let makeAll := fun (work : Value) (children : List Value) =>
    IO.ofExcept (match AllEdge.fromValue? (.applyList .all
      ((.semantic, work) :: children.map (.semantic, ·))) with
      | some edge => Except.ok edge
      | none => Except.error "invalid reference selection fixture")
  let edges ← [makeAll parent [first], makeAll parent [second], makeAll parent [third],
    makeAll parent [cycle], makeAll cycle [parent]].mapM id
  let some defaultEdge := edges.head? | throw (IO.userError "empty decomposition fixture")
  let memo ← IO.mkRef {}
  let generation : DB.Head := {identity := "reference-selection", generation := 0, root := none}
  let metadata := {store with get := fun ref => do
    let object ← store.get ref
    match object with
    | .record _ _ => pure object
    | _ => throw (IO.userError "selection measurement opened a payload")}
  let measure := fun ref => do
    let mut cursor := DB.NativeSize.start generation ⟨.value, ref⟩
    for _ in [:256] do
      if cursor.todo.isEmpty then break
      cursor ← DB.NativeSize.page generation metadata cursor 1
    let some result ← IO.ofExcept (DB.NativeSize.result cursor) |
      throw (IO.userError "reference selection measurement remained pending")
    pure result
  let savedOwners ← owners.mapM fun edge => do
    let reference ← GraphCodec.writeValue store memo edge.relation
    let size ← measure reference
    check (size == edge.relation.structuralSize) "owner metadata size changed exact provenance cost"
    pure ({reference, size, work := edge.work} : SavedOutcome)
  let savedAll ← edges.mapM fun edge => do
    let reference ← GraphCodec.writeValue store memo edge.relation
    let .apply .all arguments ← IO.ofExcept (GraphCodec.ValueFrame.decode (← store.get reference)) |
      throw (IO.userError "missing persisted All frame")
    let .cons .semantic _ children _ ← DB.NativeStream.load store arguments |
      throw (IO.userError "missing persisted All parent")
    let size ← measure reference
    check (size == edge.relation.structuralSize) "decomposition metadata cost changed"
    pure ({reference, size, parent := edge.parent, children} : SavedAll)
  let workPayloads ← [parent, first, second, third, cycle].mapM fun work => do
    let reference ← GraphCodec.writeValue store memo work
    let some payload ← DB.NativeFrame.loadAtom store reference |
      throw (IO.userError "missing Work Atom")
    pure payload
  let reads ← IO.mkRef 0
  let guarded := {store with get := fun ref => do
    reads.modify (· + 1)
    check (!(savedOwners.any (·.reference == ref))) "reference selection restored an owner"
    let object ← store.get ref
    match object with
    | .data _ => check (workPayloads.contains ref) "reference selection opened an Outcome body"
    | .branch _ _ => throw (IO.userError "reference selection opened a body branch")
    | _ => pure ()
    pure object}
  let measures : Extract.Measurements SavedOutcome SavedAll := ⟨(·.size), (·.size)⟩
  let ownerMeaning := fun (saved : SavedOutcome) =>
    ((savedOwners.zip owners).find? (fun pair => pair.1.reference == saved.reference)).map Prod.snd
      |>.getD costly
  let edgeMeaning := fun (saved : SavedAll) =>
    ((savedAll.zip edges).find? (fun pair => pair.1.reference == saved.reference)).map Prod.snd
      |>.getD defaultEdge
  let graph : WorkGraph := {outcomes := owners, all := edges}
  for mode in [0, 1, 2] do
    let classify := fun (work : Value) =>
      if mode == 2 then Applicability.irrelevant
      else if mode == 1 || work == parent then .advisory else .completed
    let provider : Provider IO Value SavedOutcome SavedAll := {
      outcomes work := .ofList (savedOwners.filter (·.work == work))
      decompositions work := .ofList (savedAll.filter (·.parent == work))
      children edge := (DB.NativeStream.source guarded edge.children).mapM fun (authority, child) => do
        check (authority == .semantic) "fixture child authority changed"
        let some payload ← DB.NativeFrame.loadAtom guarded child |
          throw (IO.userError "non-Atom fixture Work")
        pure (.atom (← DB.readRange guarded payload 0 payload.bytes))
      classify _ edge := pure (classify edge.work) }
    let policy : OutcomePolicy := ⟨fun _ edge => classify edge.work⟩
    let certified := Extract.runCertified graph Equality.exact policy parent
    let checked := Extract.runWithPolicy graph Equality.exact policy parent
    check (Extract.Frontier.run graph Equality.exact policy parent == checked.discovery)
      "frontier-only discovery changed root reopening or pending order"
    check (selectionWire certified.selection == selectionWire checked.selection &&
      certified.priorOutcomes == checked.priorOutcomes &&
      certified.advisoryOutcomes == checked.advisoryOutcomes &&
      certified.residual == checked.residual && certified.discovery == checked.discovery &&
      certified.support == checked.support)
      "certified extraction changed the checked full extraction result"
    for fuel in [0, 1, 2, 6] do
      for active in [[], [parent]] do
        let actual ← solve provider (Extract.measuredBuilder measures) fuel active parent
        let frontier ← solve provider (Extract.Frontier.builder measures) fuel active parent
        check (frontier == actual.map Extract.Frontier.project)
          "native frontier changed cycle/fuel resolution, stable choice cost or ordered pending Work"
        let expected := Extract.referenceSolve graph Equality.exact policy fuel active parent
        check (Extract.Frontier.solve graph Equality.exact policy fuel active parent ==
          expected.map Extract.Frontier.project)
          "resident frontier changed reference solver result"
        match actual, expected with
        | none, none => pure ()
        | some actual, some expected =>
            let interpreted := actual.selection.mapEdges ownerMeaning edgeMeaning
            check ((selectionWire interpreted).compress == (selectionWire expected.selection).compress &&
              actual.cost == expected.cost && actual.selection.openWork == expected.selection.openWork)
              "reference extraction changed the complete ordered tree, cost or open Work"
            check (interpreted.validFor graph Equality.exact policy parent)
              "stored-reference solver produced invalid membership, policy or child order"
            if mode == 0 && fuel == 6 && active.isEmpty then
              check (actual.selection.completedEdges.length == 2 &&
                actual.selection.completedEdges.all (·.work == second))
                "reference extraction lost duplicate owners, cheaper selection or earliest equal-cost choice"
        | _, _ => throw (IO.userError "reference extraction changed cycle/fuel resolution")
  check ((← reads.get) > 0) "reference selection never traversed stored child cells"
  let forged := owner parent (.text "not a stored outcome")
  check (!(Selection.outcomes parent [forged] []).validFor graph Equality.exact .allCompleted parent)
    "independent validation admitted an unowned Outcome"
  check (!(Selection.decomposed parent defaultEdge [] [] []).validFor graph Equality.exact .allCompleted parent)
    "independent validation admitted an incomplete All child sequence"
  IO.println "PASS production measured builder with native references: exact full selection tree/cost, no Outcome reads, repeated provenance, smaller alternatives, stable ties, advisory/irrelevant cases and cycles/fuel"
  IO.println "PASS certified extraction equals checked extraction; native-reference selections valid; unowned Outcomes and wrong child arity still rejected"
  IO.println "PASS frontier-only production builder: metadata/native references without Outcome reads, exact costs and open Work for all policies, ties, duplicate owners, cycles and fuel"

end DemandSolverTests

def main : IO UInt32 := do
  let directory := (← IO.FS.realPath "/tmp") / s!"eggshell-demand-tests-{← IO.Process.getPID}"
  try
    Eggshell.TestResources.requireFixture 32768 192
    DemandSolverTests.demandOnly
    DemandSolverTests.stoppedSuffix
    DemandSolverTests.lazyFilterStops
    DemandSolverTests.classificationEffects
    DemandSolverTests.nativeReferences directory
    DemandSolverTests.compositionalCosts
    DemandSolverTests.nativeSizes (directory / "sizes")
    DemandSolverTests.referenceSelection (directory / "selection")
    IO.FS.removeDirAll directory
    pure 0
  catch error =>
    IO.eprintln s!"FAIL {error}"
    pure 1
