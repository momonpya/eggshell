module
public import Eggshell.DB.ReadView
public import Eggshell.DB.NativeEquality
public import Eggshell.DB.NativeOrientation
public import Eggshell.DB.NativeSource
public import Eggshell.DB.TextIndex
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
public meta import Lean

public section
namespace NativeEqualityTests
open Lean Eggshell Eggshell.Storage Eggshell.DB
open DB.Equality DB.NativeEquality

run_meta do
  for name in #[``DB.Equality.valueStep_exact, ``DB.Equality.refsStep_exact,
      ``DB.Equality.splitLeft_exact, ``DB.Equality.splitRight_exact, ``DB.Equality.leaf_exact,
      ``DB.Equality.shared_reference_exact, ``DB.NativeEquality.inspect_reads,
      ``DB.Equality.checked_reduction_unchanged, ``DB.Equality.reduction_potential_decreases,
      ``DB.Equality.Memo.act_exact, ``DB.Equality.Memo.remember_sound,
      ``DB.Equality.Memo.remember_preserves, ``DB.Equality.Memo.cached_no_expansion,
      ``DB.Equality.Memo.unverified_not_confirmed,
      ``DB.Equality.Memo.act_potential_decreases,
      ``DB.NativeEquality.inspect_value_exact, ``DB.NativeEquality.inspect_refs_exact,
      ``DB.NativeEquality.bytePlan_exact, ``DB.NativeOrientation.combine_exact,
      ``DB.NativeEquality.Cell.fanout, ``DB.NativeEquality.advance_zero,
      ``DB.NativeEquality.advance_exact, ``DB.NativeEquality.commitAction_exact] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def save (store : ObjectStore) (value : Value) (block : Nat) : IO ObjectRef := do
  GraphCodec.writeValue {store with blockBytes := block} (← IO.mkRef {}) value

def finish (store : ObjectStore) (scratch : Database) (request : DB.Equality.Task)
    (budgets : List Nat := [1, 3, 2]) : IO (Bool × Nat) := do
  let sourceReads ← IO.mkRef 0
  let readOnly : ObjectStore := {store with
    get := fun ref => do sourceReads.modify (· + 1); store.get ref
    put := fun _ => throw (IO.userError "comparison wrote to source authority") }
  let mut cursor ← start scratch.objects.store "fixture" request
  let mut steps := 0
  repeat
    let restored : DB.NativeEquality.Cursor ← IO.ofExcept (fromJson? (toJson cursor))
    check ((toJson restored).compress.utf8ByteSize < 4096) "cursor retained a resident graph/worklist"
    let denied : ObjectStore := {readOnly with get := fun _ => throw (IO.userError "zero budget read")}
    let zero ← advance denied denied "fixture" request restored 0
    let .pending same := zero | throw (IO.userError "zero budget decided equality")
    check ((toJson same).compress == (toJson restored).compress) "zero budget changed continuation"
    let budget := budgets[steps % budgets.length]?.getD 1
    let before ← sourceReads.get
    let result ← advanceIn readOnly scratch.session "fixture" request restored budget
    check ((← sourceReads.get) - before ≤ 2 * budget) "comparison page exceeded source read proof"
    steps := steps + 1
    match result with
    | .complete equal => return (equal, steps)
    | .pending next => cursor := next

def structuralCases (source scratch : Database) : IO Unit := do
  let store := source.objects.store
  let small := [Value.text "", Value.text "alpha", Value.text "alpHa", Value.text "時計 🥚",
    Value.applyList .occurrence [.semantic (.text "alpha"), .exact (.text "時計 🥚")],
    Value.applyList .occurrence [.exact (.text "alpha"), .semantic (.text "時計 🥚")],
    Value.applyList .outcome [.semantic (.text "alpha"), .exact (.text "時計 🥚")]]
  let mut comparisons := 0
  for a in small do
    for b in small do
      let left ← save store a 3
      let right ← save store b 5
      let (equal, _) ← finish store scratch (.value left right)
      check (equal == decide (a = b)) "structural equality changed Value/authority/operator/order"
      comparisons := comparisons + 1
  IO.println s!"PASS {comparisons} stored Value comparisons: empty, Unicode, unequal lengths, operator and Exact/Semantic order, distinct chunk layouts"

  let text := String.ofList (List.replicate 8191 'x') ++ "時計\n"
  let left ← save store (.text text) 1024
  let right ← save store (.text text) 1536
  check (left != right) "partition fixture did not change stored representation"
  let (same, pages) ← finish store scratch (.value left right) [1]
  check (same && pages > 10) "large Atom equality failed to resume across bounded metadata pages"
  let changed ← save store (.text (text ++ "!")) 1536
  let (same, _) ← finish store scratch (.value left changed)
  check (!same) "different Atom length was accepted"
  let changed ← save store (.text (String.ofList (List.replicate 8191 'x') ++ "時計!")) 1536
  let (same, _) ← finish store scratch (.value left changed)
  check (!same) "last-page byte difference was accepted"
  IO.println "PASS streamed 8 KiB Atom comparisons: different partitions, JSON restart each page, late mismatch and source-read bounds"

  let nested := (List.range 24).foldl (fun value _ =>
    Value.applyList .receipt [.exact value, .semantic (.text "tail")]) (.text "leaf")
  let left ← save store nested 2
  let right ← save store nested 3
  let (equal, pages) ← finish store scratch (.value left right) [1]
  check (equal && pages > 24) "deep graph did not use the persistent comparison worklist"
  IO.println "PASS deep native graph: pending comparisons are scratch DB cells, fixed-size in-memory cursor, source is read-only"

def rangeCases (source scratch : Database) : IO Unit := do
  let store := source.objects.store
  let a := "abc時計defgh".toUTF8
  let b := "-abc時計defgh+".toUTF8
  let left ← GraphCodec.writeBytes {store with blockBytes := 3} a
  let right ← GraphCodec.writeBytes {store with blockBytes := 5} b
  let mut count := 0
  for start in [:a.size] do
    for length in [0, 1, a.size - start] do
      let (same, _) ← finish store scratch (.bytes left right start (start + 1) length)
      check same "range alignment changed across a physical chunk boundary"
      count := count + 1
  let (same, _) ← finish store scratch (.bytes left right 0 0 a.size)
  check (!same) "shifted unequal byte ranges were accepted"
  IO.println s!"PASS {count} aligned range comparisons including UTF-8 interior offsets, empty ranges and cross-chunk boundaries"

def independentReader (source scratch : Database) : IO Unit := do
  let left ← save source.objects.store (.text "read while save is held") 3
  let right ← save source.objects.store (.text "read while save is held") 4
  ReadView.withOpen source.directory fun reader => do
    let (same, _) ← finish reader.store scratch (.value left right)
    check same "source writer blocked independent exact comparison"
  IO.println "PASS independent source reader completes while source writer holds a transaction; all comparison writes stay in scratch DB"

def failureCases (source scratch : Database) : IO Unit := do
  let store := source.objects.store
  let a ← save store (.text "alpha") 2
  let b ← save store (.text "alpha") 3
  let request := DB.Equality.Task.value a b
  let cursor ← start scratch.objects.store "fixture" request
  rejects (advance store scratch.objects.store "another" request cursor 1) "another source or request"
  rejects (advance store scratch.objects.store "fixture" (.value b a) cursor 1) "another source or request"
  let damaged : ObjectStore := {store with get := fun ref => do
    if ref == a then pure (.data ByteArray.empty) else store.get ref }
  rejects (advanceIn damaged scratch.session "fixture" request cursor 1) "metadata changed"
  let invalid ← store.put (.record "not.refs" [])
  rejects (finish store scratch (.refs invalid b)) "invalid authority-tagged reference record"
  let some bytes ← NativeFrame.loadAtom store a | throw (IO.userError "missing Atom")
  rejects (finish store scratch (.bytes bytes bytes 0 0 (bytes.bytes + 1))) "range exceeds its source"
  let (same, _) ← finish store scratch request
  check same "failed comparison damaged known source objects"
  IO.println "PASS changed source/request, corrupted object, malformed reference frame and out-of-range slices fail explicitly; good objects remain usable"

def sourceIntegration (source scratch : Database) : IO Unit := do
  let store := source.objects.store
  let workText := "Bash\n{\"command\":\"rg clocks src\"}"
  let work ← save store (.text workText) 3
  let observedWork ← save store (.text workText) 5
  let outcome ← save store (.text "clock source evidence") 3
  let sameOutcome ← save store (.text "clock source evidence") 5
  let otherOutcome ← save store (.text "clock source Evidence") 5
  let metadata ← ["session", "turn", "tool", "/recorded"].mapM (fun text => save store (.text text) 16)
  for (observedOutcome, expected) in [(sameOutcome, true), (otherOutcome, false)] do
    let observation ← NativeWrite.writeRelation store .occurrence
      ([(.semantic, observedOutcome), (.semantic, observedWork)] ++ metadata.map (.exact, ·))
    let relation ← NativeWrite.writeRelation store .outcome
      [(.semantic, work), (.semantic, outcome), (.exact, observation)]
    let some workPayload ← NativeFrame.loadAtom store work | throw (IO.userError "missing Work payload")
    let some bodyPayload ← NativeFrame.loadAtom store outcome | throw (IO.userError "missing Outcome payload")
    let document : MemoryIndex.Document := {
      source := ⟨"integration", "/recorded", some (toString expected)⟩,
      work := workPayload, body := bodyPayload, relation }
    let tx ← TextIndex.ingest (Transaction.begin (← source.snapshot)) document
    let saved ← tx.commit
    let builder ← MemoryIndex.begin (Transaction.begin saved) document
    let owner ← NativeSource.openOwner saved builder.owner
    let request : NativeSource.Request := ⟨workText, "/recorded", workText, none⟩
    let .error (.needsEquality ..) ← NativeSource.readWith store outcome work workText observation 1024 |
      throw (IO.userError "unknown equality was decided before comparing bytes")
    let jobs ← IO.mkRef ([] : List (DB.Equality.Task × DB.NativeEquality.Result DB.NativeEquality.Cursor))
    let compare := fun a b => do
      let request := DB.Equality.Task.value a b
      let job ← match (← jobs.get).find? (fun entry => decide (entry.1 = request)) with
        | some (_, job) => pure job
        | none => pure (.pending (← start scratch.objects.store "integration" request))
      let next ← match job with
        | .complete equal => pure (.complete equal)
        | .pending cursor => advanceIn store scratch.session "integration" request cursor 1
      jobs.modify (fun old => (request, next) :: old.filter (fun entry => !decide (entry.1 = request)))
      check ((← jobs.get).length ≤ 2) "one observation scheduled unrelated comparisons"
      pure <| match next with | .complete equal => some equal | .pending _ => none
    let mut pending := 0
    let mut sourceCursor := owner.start request
    repeat
      match ← NativeSource.sourcePage saved owner request 1024 1 sourceCursor compare with
      | .blocked next (.needsEquality ..) =>
        pending := pending + 1
        sourceCursor := next
      | .blocked _ (.overBudget _) => throw (IO.userError "fixture source metadata exceeded its budget")
      | .pending next => sourceCursor := next
      | .complete assessment =>
        check (assessment.accepts == expected && !assessment.certifies)
          "native source policy accepted different Values, certified unchecked data or lost equal ones"
        break
    check (pending > 0) "source equality fixture did not exercise a suspended comparison"
  IO.println "PASS native source integration: bounded equality jobs resolve different layouts, reject different bytes and keep pending evidence unresolved"

def checkpointCases (directory : System.FilePath) : IO Unit := do
  let sourcePath := directory / "restart-source"
  let scratchPath := directory / "restart-scratch"
  let request ← Database.withOpen sourcePath fun source => do
    Database.withOpen scratchPath fun scratch => do
      let a ← save source.objects.store (.text "durable partitioned equality") 3
      let b ← save source.objects.store (.text "durable partitioned equality") 5
      let request := DB.Equality.Task.value a b
      source.checkpoint "test-roots" (← source.objects.store.put (.record "test roots" [a, b]))
      let cursor ← start scratch.objects.store "restart" request
      let .pending next ← advanceIn source.objects.store scratch.session "restart" request cursor 1 |
        throw (IO.userError "restart fixture completed too early")
      scratch.checkpoint "comparison" (← scratch.objects.store.put next.encode)
      pure request
  Database.withOpen sourcePath fun source => do
    let some _ ← source.progress "test-roots" | throw (IO.userError "source roots were reclaimed")
    Database.withOpen scratchPath fun scratch => do
      let some ref ← scratch.progress "comparison" | throw (IO.userError "comparison checkpoint lost")
      let mut cursor ← IO.ofExcept (DB.NativeEquality.Cursor.decode (← scratch.objects.store.get ref))
      repeat
        match ← advanceIn source.objects.store scratch.session "restart" request cursor 1 with
        | .complete equal => check equal "reopened equality changed its result"; break
        | .pending next =>
          scratch.checkpoint "comparison" (← scratch.objects.store.put next.encode)
          cursor := next
      scratch.retireProgress "comparison"
    source.retireProgress "test-roots"
  IO.println "PASS close/reopen continuation: source roots reacquired, scratch cursor restored, completed pages checkpointed before acknowledgement"

/-- Construct the DAG directly: expanding these repeated references as a
Value tree would visit over sixteen million leaf occurrences. Only 24 small
layers are stored, and the test itself has a fixed page/read guard. -/
def sharedCases (directory : System.FilePath) : IO Unit := do
  let sourcePath := directory / "shared-source"
  let scratchPath := directory / "shared-scratch"
  let request ← Database.withOpen sourcePath fun source => do
    Database.withOpen scratchPath fun scratch => do
      let mut a ← save source.objects.store (.text "shared Unicode 時計 leaf") 3
      let mut b ← save source.objects.store (.text "shared Unicode 時計 leaf") 5
      for _ in [:24] do
        a ← NativeWrite.writeRelation source.objects.store .receipt [(.exact, a), (.exact, a)]
        b ← NativeWrite.writeRelation source.objects.store .receipt [(.exact, b), (.exact, b)]
      let request := DB.Equality.Task.value a b
      source.checkpoint "roots" (← source.objects.store.put (.record "shared test roots" [a, b]))
      let reads ← IO.mkRef 0
      let readonly : ObjectStore := {source.objects.store with
        get := fun ref => do reads.modify (· + 1); source.objects.store.get ref
        put := fun _ => throw (IO.userError "shared comparison wrote source") }
      let mut cursor ← start scratch.objects.store "shared" request
      let mut ready := false
      let mut pages := 0
      for _ in [:512] do
        let .pending next ← advanceIn readonly scratch.session "shared" request cursor 1 |
          throw (IO.userError "shared comparison stopped before publishing the root proof")
        cursor := next
        pages := pages + 1
        if cursor.state.todo.isNone then ready := true; break
      check ready "shared DAG exceeded its unique-node page bound"
      check ((← reads.get) ≤ 24 * 10 + 80) "shared DAG reread expanded occurrences"
      check (← memoGet scratch.objects.store cursor.state.memo request)
        "completed parent missing from verified index"
      -- Recheck the same completed root, then restart. No source read may be
      -- needed; the verified memo must be reachable from the checkpoint.
      let replay := { cursor with state := { cursor.state with
        todo := ← prepend scratch.objects.store [.check request] none } }
      scratch.checkpoint "comparison" (← scratch.objects.store.put replay.encode)
      IO.println s!"PASS shared DAG: 24 doubling layers, {pages} bounded steps and {← reads.get} source reads; completed comparisons indexed once"
      pure request
  Database.withOpen sourcePath fun source => do
    let some _ ← source.progress "roots" | throw (IO.userError "shared source roots missing")
    Database.withOpen scratchPath fun scratch => do
      let some ref ← scratch.progress "comparison" | throw (IO.userError "shared memo checkpoint missing")
      let cursor ← IO.ofExcept (DB.NativeEquality.Cursor.decode (← scratch.objects.store.get ref))
      let denied : ObjectStore := {source.objects.store with
        get := fun _ => throw (IO.userError "completed DAG comparison reread source") }
      let .complete true ← advanceIn denied scratch.session "shared" request cursor 2 |
        throw (IO.userError "reopened memo did not decide cached equality")
      scratch.retireProgress "comparison"
    source.retireProgress "roots"
  IO.println "PASS verified DAG memo survives close/reopen and answers a completed comparison with zero source reads"

def memoFailureCases (source scratch : Database) : IO Unit := do
  let a ← save source.objects.store (.text "left") 2
  let b ← save source.objects.store (.text "right") 3
  let request := DB.Equality.Task.value a b
  let child := DB.Equality.Task.value a a
  let todo ← prepend scratch.objects.store [.confirm request [child]] none
  let pending : DB.NativeEquality.Cursor := ⟨"memo", request, ⟨todo, none⟩⟩
  rejects (advanceIn source.objects.store scratch.session "memo" request pending 1)
    "unverified children"
  -- A key collision or substituted value cannot authorize the requested pair.
  let wrong ← scratch.objects.store.put (verifiedEntry child)
  let root ← DB.edit scratch.objects.store none (memoKey request) (some wrong)
  rejects (memoGet scratch.objects.store root request) "another comparison"
  let invalid ← scratch.objects.store.put (.record (toJson ("wrong-format", request)).compress [])
  let root ← DB.edit scratch.objects.store none (memoKey request) (some invalid)
  rejects (memoGet scratch.objects.store root request) "another comparison"
  let (same, _) ← finish source.objects.store scratch request
  check (!same) "failed/incomplete memo promoted unequal data"
  IO.println "PASS unverified children and substituted/corrupt memo entries fail explicitly; unequal source stays unequal"

end NativeEqualityTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    Eggshell.DB.Database.withOpen (directory / "source") fun source =>
      Eggshell.DB.Database.withOpen (directory / "scratch") fun scratch => do
        NativeEqualityTests.structuralCases source scratch
        NativeEqualityTests.rangeCases source scratch
        NativeEqualityTests.independentReader source scratch
        NativeEqualityTests.failureCases source scratch
        NativeEqualityTests.sourceIntegration source scratch
        NativeEqualityTests.memoFailureCases source scratch
    NativeEqualityTests.checkpointCases directory
    NativeEqualityTests.sharedCases directory
    pure 0
  finally IO.FS.removeDirAll directory
