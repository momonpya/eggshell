module
public import Eggshell.DB.NativeSubwork
public import Eggshell.DB.NativeWrite
public import Eggshell.DB.ReadView
public import Eggshell.DB.Views
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace NativeAllTests
open Lean Eggshell Eggshell.Storage Eggshell.DB

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def save (store : ObjectStore) (value : Value) (block : Nat) : IO ObjectRef := do
  GraphCodec.writeValue {store with blockBytes := block} (← IO.mkRef {}) value

def all (store : ObjectStore) (parent : Value) (children : List Ref)
    (block : Nat := 3) : IO ObjectRef := do
  let parent ← save store parent block
  let children ← children.mapM fun (authority, value) => do
    pure (authority, ← save store value (block + 2))
  NativeWrite.writeRelation store .all ((.semantic, parent) :: children)

def finish (source : ObjectStore) (scratch : Database) (header : NativeChildren.Header)
    (budgets : List Nat := [1, 3, 7]) : IO (Bool × Nat) := do
  let reads ← IO.mkRef 0
  let readOnly : ObjectStore := {source with
    get := fun reference => do reads.modify (· + 1); source.get reference
    put := fun _ => throw (IO.userError "All validation wrote to source") }
  let mut cursor := NativeAll.start "fixture" header
  let mut pages := 0
  repeat
    let encoded ← scratch.objects.store.put cursor.encode
    let restored ← IO.ofExcept (NativeAll.Cursor.decode (← scratch.objects.store.get encoded))
    check (cursor.encode.encode.size < 8192) "All cursor grew with its children/worklist"
    let denied : ObjectStore := {readOnly with
      get := fun _ => throw (IO.userError "zero budget performed IO") }
    let .pending zero ← NativeAll.advance denied denied "fixture" header restored 0 |
      throw (IO.userError "zero budget decided All validity")
    check (decide (zero.encode = cursor.encode)) "zero budget changed All continuation"
    let budget := budgets[pages % budgets.length]?.getD 1
    let before ← reads.get
    let result ← NativeAll.advanceIn readOnly scratch.session "fixture" header restored budget
    check ((← reads.get) - before ≤ 2 * budget) "All page exceeded comparison read bound"
    pages := pages + 1
    match result with
    | .complete accepted => return (accepted, pages)
    | .pending next => cursor := next

def parserCases (source scratch : Database) : IO Unit := do
  let parent := Value.text "parent task containing enough bytes to change chunk boundaries"
  let simple := Value.text "a distinct native operation"
  let compound := Value.applyList .occurrence [.semantic simple, .exact (.text "source")]
  let candidates : List (List Ref) := [[], [.semantic parent], [.exact simple],
    [.semantic simple], [.semantic simple, .semantic parent],
    [.semantic simple, .exact compound], [.semantic compound],
    [.semantic simple, .semantic simple], [.semantic compound, .semantic simple]]
  for children in candidates do
    let owner ← all source.objects.store parent children
    let header ← NativeChildren.loadHeader source.objects.store owner
    let (actual, _) ← finish source.objects.store scratch header
    let expected := (AllEdge.fromValue? (.applyList .all (.semantic parent :: children))).isSome
    check (actual == expected) "paged All validation differs from the production parser"
  let nativeParent ← save source.objects.store parent 3
  let alternate ← save source.objects.store parent 5
  check (nativeParent != alternate) "same-content fixture had identical references"
  let owner ← NativeWrite.writeRelation source.objects.store .all
    [(.semantic, nativeParent), (.semantic, alternate)]
  let (accepted, pages) ← finish source.objects.store scratch
    (← NativeChildren.loadHeader source.objects.store owner) [1]
  check (!accepted && pages > 5) "different physical encoding hid a parent-as-child"
  let nestedParent := Value.applyList .receipt [.exact parent, .semantic compound]
  let nested ← all source.objects.store nestedParent [.semantic nestedParent]
  let (accepted, _) ← finish source.objects.store scratch
    (← NativeChildren.loadHeader source.objects.store nested)
  check (!accepted) "nested Value identity was confused with physical identity"
  IO.println "PASS native All: 9 production-parser cases, alternate chunk layouts, nested Exact/Semantic identity, zero budget and per-page read bounds"

def publish (db : Database) (owner : ObjectRef) : IO Snapshot := do
  let tx ← NativeAll.prepare (Transaction.begin (← db.snapshot)) owner
  let tx ← RootCatalog.insert tx owner
  let result ← tx.commit
  NativeAll.retire db owner
  pure result

def queryCases (source : Database) : IO Unit := do
  let store := source.objects.store
  let childValue := Value.text "reusable child operation"
  let child ← save store childValue 5
  let parent ← save store (.text "different parent") 3
  let selfParent ← save store childValue 3
  check (selfParent != child) "invalid fixture requires an alternate encoding"
  let valid ← NativeWrite.writeRelation store .all [(.semantic, parent), (.semantic, child)]
  let invalid ← NativeWrite.writeRelation store .all [(.semantic, selfParent), (.semantic, child)]
  let _ ← publish source valid
  let snapshot ← publish source invalid
  check ((← NativeAll.assessWith store snapshot.get snapshot.head.identity valid).accepted == some true)
    "valid All was not established"
  check ((← NativeAll.assessWith store snapshot.get snapshot.head.identity invalid).accepted == some false)
    "invalid All was promoted through a physical child posting"
  let pageReads ← IO.mkRef ([] : List (Query.Read Dependency.Key ObjectRef))
  let before ← Segment.readManifest source.directory
  try
    ReadView.withOpen source.directory fun view => do
      let bodyFree : ObjectStore := {view.store with get := fun ref => do
        check (ref != child && ref != parent && ref != selfParent)
          "cached subwork admission reopened native Value bodies"
        view.store.get ref }
      let getKey := fun key => DB.get bodyFree view.head.root (DB.bits key.toUTF8)
      let mut cursor ← NativeSubwork.startWith view.head getKey child
      let mut found := []
      while !cursor.lookup.cursor.todo.isEmpty do
        let page ← NativeSubwork.pageWith view.head bodyFree getKey cursor 1
        check (!page.unresolved) "published All admission was unresolved"
        pageReads.modify (· ++ page.dependencies)
        found := found ++ page.supports.map (·.owner)
        cursor := page.next
      check (found == [valid]) "unaccepted All authorized a subwork"
      rejects (NativeAll.assessWith bodyFree getKey "another-source" valid) "differs"
  finally source.session.check
  let after ← Segment.readManifest source.directory
  check (before == after && (← source.head) == snapshot.head)
    "subwork search changed source objects/pins/leases/head"

  let futureChild ← save store (.text "another child") 5
  let emptyCursor ← NativeSubwork.startWith snapshot.head snapshot.get futureChild
  let emptyPage ← NativeSubwork.pageWith snapshot.head store snapshot.get emptyCursor
  check (emptyPage.supports.isEmpty && emptyPage.next.lookup.cursor.todo.isEmpty &&
    emptyPage.dependencies.any (fun entry => entry.key == .scalar (tableKey (NativeChildren.posting futureChild)) &&
      entry.value.isNone)) "empty subwork lane omitted its absent posting dependency"
  let unrelatedOwner ← all store (.text "unrelated root") [.semantic (.text "another child")]
  let unrelatedSnapshot ← publish source unrelatedOwner
  check ((← Dependency.validateWith store unrelatedSnapshot.get (← pageReads.get)))
    "unrelated catalog membership invalidated an unchanged subwork lane"
  check (!(← Dependency.validateWith store unrelatedSnapshot.get emptyPage.dependencies))
    "new first match did not invalidate an empty subwork lane"
  let snapshot := unrelatedSnapshot

  let missing ← all store (.text "not yet validated") [.semantic childValue]
  let tx ← NativeChildren.prepare (Transaction.begin snapshot) missing
  let tx ← RootCatalog.insert tx missing
  let unverified ← tx.commit
  check (!(← Dependency.validateWith store unverified.get (← pageReads.get)))
    "new matching parent did not invalidate the old posting dependency"
  let header ← NativeChildren.loadHeader store missing
  let .cons _ alias _ _ ← NativeStream.load store header.children | throw (IO.userError "no child")
  let initial ← NativeSubwork.startWith unverified.head unverified.get alias
  let mut cursor := initial
  let mut dependencies := []
  let mut unresolved := false
  while !cursor.lookup.cursor.todo.isEmpty do
    let page ← NativeSubwork.pageWith unverified.head store unverified.get cursor
    dependencies := dependencies ++ page.dependencies
    unresolved := unresolved || page.unresolved
    check (page.supports.all (·.owner != missing)) "unverified parent authorized completion"
    cursor := page.next
  check (unresolved && dependencies.any (fun entry =>
    entry.key == .scalar (NativeAll.resultKey missing) && entry.value.isNone))
    "missing admission lost its negative dependency"
  let demand ← Demand.create (NativeAll.decisionPlan missing)
  let first ← demand.evaluateDetailed unverified
  check (first.value.isNone && !first.reused) "missing admission was cached as a decision"
  let unrelated ← (Transaction.begin unverified).set "unrelated-query-key" (some parent)
  let unrelated ← unrelated.commit
  let retained ← demand.evaluateDetailed unrelated
  check (retained.value.isNone && retained.reused && retained.computations == 0)
    "unrelated update reran the admission demand"
  let validated ← publish source missing
  check ((← validated.get (NativeAll.resultKey missing)).isSome)
    "new All decision did not invalidate the missing admission dependency"
  check (!(← Dependency.validateWith store validated.get dependencies))
    "dependency validation retained the old unresolved subwork page"
  let revised ← demand.evaluateDetailed validated
  check (revised.value.isSome && !revised.reused && revised.computations == 1)
    "admission demand missed the new validation result"
  rejects (NativeSubwork.pageWith validated.head store validated.get initial) "snapshot changed"
  IO.println "PASS native subwork: validated/rejected/missing parents, unchanged read-only source under held writer, row-level dependencies survive unrelated roots, new-match/new-decision invalidation and snapshot fence"

def literalCases (db : Database) : IO Unit := do
  let store := db.objects.store
  let child := Value.text "literal child with independent physical chunk boundaries"
  let nested := Value.applyList .occurrence [.semantic child, .exact (.text "source-v1")]
  let parent := Value.text "parent investigation"
  let owner ← all store parent [.semantic child, .semantic nested] 3
  let first ← publish db owner
  let other ← all store (.text "another parent") [.semantic child] 7
  let saved ← publish db other
  let graph := WorkGraph.fromValues [
    .applyList .all [.semantic parent, .semantic child, .semantic nested],
    .applyList .all [.semantic (.text "another parent"), .semantic child]]
  let alias := Value.text "equivalent operation in this run"
  let changed := Value.applyList .occurrence [.semantic child, .exact (.text "source-v2")]
  let some separate := QuotientBuilder.certify [] | throw (IO.userError "empty quotient")
  let some united := QuotientBuilder.certify [[alias, child]] | throw (IO.userError "alias quotient")
  let union : UnionEdge := ⟨alias, child, .run parent, by intro _; rfl⟩
  let roots := graph.all.map (·.relation)
  let before ← Segment.readManifest db.directory
  ReadView.withOpen db.directory fun view => do
    for quotient in [separate, united] do
      for query in [child, parent, nested, changed, alias, .text "unseen"] do
        let actual ← NativeSubwork.scopedWith view.head view.store view.get quotient query
        check (actual == graph.isSubwork quotient.toEquality query)
          "literal/alias subwork answer differs from full graph"
    for edges in [[], [union], [union, union]] do
      let some quotient := QuotientBuilder.build? roots [] edges |
        throw (IO.userError "Work alias quotient")
      let some workView := WorkQuotient.make? {} roots [] edges |
        throw (IO.userError "Work-only native view")
      let aliases := NativeSubwork.workAliases quotient edges
      for query in [child, parent, nested, changed, alias, .text "unseen"] do
        let actual ← NativeSubwork.scopedAliasesWith view.head view.store view.get (aliases query)
        let previous ← NativeSubwork.scopedWith view.head view.store view.get quotient query
        check (actual == previous && actual == graph.isSubwork quotient.toEquality query)
          "Work-only aliases changed actual indexed IO subwork result"
      for query in [child, parent, alias, .text "unseen"] do
        let actual ← NativeSubwork.scopedAliasesWith view.head view.store view.get
          (NativeSubwork.workAliases workView.quotient edges query)
        let previous ← NativeSubwork.scopedWith view.head view.store view.get quotient query
        check (actual == previous)
          "root-independent Work quotient changed actual persisted subwork lookup"
  check ((← Segment.readManifest db.directory) == before)
    "literal subwork search mutated the source database"
  check (!(← NativeSubwork.scopedWith first.head store first.get separate alias))
    "new alias was invented by the old snapshot"
  -- A bucket collision nominates a different same-length byte stream first.
  -- Exact comparison must skip it and still reach the matching old entry.
  let bytes := "literal child with independent physical chunk boundaries".toUTF8
  let digest := StructuralHash.referenceArray bytes
  let key := StructuralIntern.bucketKey digest
  let old ← Dependency.readWith store saved.get (.row StructuralIntern.bytesTable key)
  check old.isSome "literal byte bucket missing"
  let wrong ← store.putBytes (ByteArray.mk (Array.replicate bytes.size 120))
  let collision ← store.put (StructuralIntern.Bucket.encode ⟨digest, wrong, old⟩)
  let tx ← (Transaction.begin saved).tableSet StructuralIntern.bytesTable key (some collision)
  let collided ← tx.commit
  check (← NativeSubwork.scopedWith collided.head store collided.get separate child)
    "hash collision hid a valid literal witness"
  let resolved ← StructuralLookup.bytesWith store collided.get bytes
  check (resolved.isSome && resolved != some wrong) "hash collision was mistaken for literal identity"
  -- A previously negative demand sees its newly inserted match without
  -- invalidating or rewriting any inactive demand's stored result.
  let future := Value.text "unseen"
  check (!(← NativeSubwork.scopedWith collided.head store collided.get separate future))
    "negative demand fixture was not negative"
  let root ← all store parent [.semantic future]
  let added ← publish db root
  check (← NativeSubwork.scopedWith added.head store added.get separate future)
    "new first child match was missed"
  check (!(← NativeSubwork.scopedWith collided.head store collided.get separate future))
    "immutable negative snapshot changed after insertion"
  let tx ← (Transaction.begin added).set RootCatalog.childrenCoverageKey none
  let incomplete ← tx.commit
  rejects (NativeSubwork.scopedWith incomplete.head store incomplete.get separate (.text "absent"))
    "incomplete literal child index"
  let some quotient := QuotientBuilder.build? roots [] [union] | throw (IO.userError "Work alias quotient")
  rejects (NativeSubwork.scopedAliasesWith incomplete.head store incomplete.get
    (NativeSubwork.workAliases quotient [union] alias)) "incomplete literal child index"
  IO.println "PASS exact literal subwork: alternate encodings, complete negatives, scoped aliases, Exact separation, collision verification, new matches, immutable snapshots and incomplete-index rejection"

def durableSource (directory : System.FilePath) : IO ObjectRef :=
  Database.withOpen directory fun db => do
    let text := String.ofList (List.replicate 8191 'x') ++ "y"
    let parent := Value.text text
    let child := Value.text (String.ofList (List.replicate 8191 'x') ++ "z")
    let owner ← all db.objects.store parent [.semantic child] 256
    db.checkpoint "all-test-source" owner
    pure owner

def restart (directory : System.FilePath) : IO Unit := do
  let owner ← durableSource directory
  let expected ← Database.withOpen directory fun db => do
    let captured ← IO.mkRef (none : Option Object)
    rejects (NativeAll.prepare (Transaction.begin (← db.snapshot)) owner fun cursor => do
      if cursor.state.comparing.isSome then
        captured.set (some cursor.encode)
        throw (IO.userError "interrupted comparison")) "interrupted"
    let some expected ← captured.get | throw (IO.userError "comparison completed without a page")
    check ((← NativeAll.assessWith db.objects.store (← db.snapshot).get (← db.head).identity owner).accepted.isNone)
      "partial comparison became an admission decision"
    pure expected
  Database.withOpen directory fun db => do
    let first ← IO.mkRef true
    let tx ← NativeAll.prepare (Transaction.begin (← db.snapshot)) owner fun cursor => do
      if ← first.get then
        check (decide (cursor.encode = expected)) "restart lost pending comparison state"
        first.set false
    let tx ← RootCatalog.insert tx owner
    let saved ← tx.commit
    NativeAll.retire db owner
    check ((← NativeAll.assessWith db.objects.store saved.get saved.head.identity owner).accepted == some true)
      "late differing byte was not checked after restart"
    check ((← db.progress (NativeAll.progressKey saved.head.identity owner)).isNone)
      "completed All validation retained its progress root"
    let replayed ← IO.mkRef false
    let replay ← NativeAll.prepare (Transaction.begin saved) owner (fun _ => replayed.set true)
    check (!(← replayed.get) && replay.root == saved.head.root) "replay repeated structural All validation"
    db.retireProgress "all-test-source"
  IO.println "PASS native All: durable mid-comparison close/reopen, late byte mismatch, unpublished result isolation and cached replay"

def killChild (directory marker : System.FilePath) (owner : ObjectRef) : IO Unit :=
  Database.withOpen directory fun db => do
    let _ ← NativeAll.prepare (Transaction.begin (← db.snapshot)) owner fun cursor => do
      if cursor.state.comparing.isSome then
        IO.FS.writeFile marker (toJson cursor).compress
        repeat IO.sleep 1000

def killedWriter (directory : System.FilePath) : IO Unit := do
  let owner ← durableSource directory
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-validation", directory.toString, marker.toString, (toJson owner).compress],
    stdin := .null, stdout := .null, stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "child did not checkpoint its pending comparison"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "failed to kill owned comparison child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected : NativeAll.Cursor ← IO.ofExcept (Json.parse (← IO.FS.readFile marker) >>= fromJson?)
  Database.withOpen directory fun db => do
    let snapshot ← db.snapshot
    check (!(← RootCatalog.member snapshot owner) &&
      (← NativeAll.assessWith db.objects.store snapshot.get snapshot.head.identity owner).accepted.isNone)
      "killed comparison published an unverified relation"
    -- A change unrelated to the immutable Values does not discard a verified
    -- comparison prefix. The child index separately rebases its transaction.
    let tx ← (Transaction.begin snapshot).set "unrelated-before-resume" (some owner)
    let current ← tx.commit
    let first ← IO.mkRef true
    let tx ← NativeAll.prepare (Transaction.begin current) owner fun cursor => do
      if ← first.get then
        check (decide (cursor.encode = expected.encode)) "SIGKILL restart lost comparison state"
        first.set false
    let tx ← RootCatalog.insert tx owner
    let saved ← tx.commit
    NativeAll.retire db owner
    check (!(← first.get) &&
      (← NativeAll.assessWith db.objects.store saved.get saved.head.identity owner).accepted == some true &&
      (← saved.get "unrelated-before-resume") == some owner)
      "resumed validation lost a late mismatch or concurrent update"
    db.retireProgress "all-test-source"
  IO.println "PASS native All: actual SIGKILL mid-comparison, unpublished admission, exact cursor restart across unrelated head change and retained concurrent update"

def main : IO Unit := do
  TestResources.requireFixture 32768 100
  let root := (← IO.FS.realPath "/tmp") / s!"eggshell-native-all-{← IO.Process.getPID}"
  try
    Database.withOpen (root / "source") fun source =>
      Database.withOpen (root / "scratch") fun scratch => parserCases source scratch
    Database.withOpen (root / "queries") queryCases
    Database.withOpen (root / "literals") literalCases
    restart (root / "restart")
    killedWriter (root / "killed")
  finally
    if ← root.pathExists then IO.FS.removeDirAll root

end NativeAllTests
def main (args : List String) : IO Unit := do
  match args with
  | ["kill-validation", directory, marker, owner] =>
    NativeAllTests.killChild directory marker (← IO.ofExcept (Lean.Json.parse owner >>= Lean.fromJson?))
  | [] => NativeAllTests.main
  | ["literal"] => do
    Eggshell.TestResources.requireFixture 16384 32
    let root := (← IO.FS.realPath "/tmp") / s!"eggshell-native-literal-{← IO.Process.getPID}"
    try Eggshell.DB.Database.withOpen root NativeAllTests.literalCases
    finally if ← root.pathExists then IO.FS.removeDirAll root
  | _ => throw (IO.userError "unexpected native All test arguments")
