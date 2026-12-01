module

public import Eggshell.SourceComparison
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard

public section
namespace PairedEqualityTests
open Lean Eggshell Eggshell.Storage Eggshell.DB Eggshell.Plugin

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def save (db : Database) (value : Value) (block : Nat) (key : String) : IO ObjectRef := do
  let ref ← GraphCodec.writeValue {db.objects.store with blockBytes := block} (← IO.mkRef {}) value
  let tx ← (Transaction.begin (← db.snapshot)).set key (some ref)
  let _ ← tx.commit
  pure ref

def finish (config : SourceComparison.Config) (a b : ReadView.View)
    (left right : ObjectRef) : IO (Bool × Nat) := do
  let mut pages := 0
  while pages < 1024 do
    let reads ← IO.mkRef 0
    let count := fun (store : ObjectStore) => {store with
      get := fun ref => do reads.modify (· + 1); store.get ref
      put := fun _ => throw (IO.userError "comparison wrote to source")}
    let answer ← SourceComparison.compareBetween config a.head.identity b.head.identity
      (count a.store) (count b.store) left right
    check ((← reads.get) ≤ 2 * config.steps) "paired page exceeded the proved source-read bound"
    pages := pages + 1
    if let some equal := answer then return (equal, pages)
  throw (IO.userError "small paired fixture did not finish within its test budget")

def structural (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "left") fun left =>
  Database.withOpen (directory / "right") fun right => do
    let text := String.ofList (List.replicate 257 'q') ++ "時計"
    let cases := [
      (Value.text "", Value.text ""),
      (.text "時計 🥚", .text "時計 🥚"),
      (.text "alpha", .text "alpHa"),
      (.text "alpha", .text "alpha!"),
      (.text text, .text text),
      (.text text, .text (String.ofList (List.replicate 257 'q') ++ "時雨")),
      (Value.applyList .receipt [.semantic (.text "a"), .exact (.text "b")],
        Value.applyList .receipt [.semantic (.text "a"), .exact (.text "b")]),
      (Value.applyList .receipt [.semantic (.text "a"), .exact (.text "b")],
        Value.applyList .receipt [.exact (.text "a"), .semantic (.text "b")]),
      (Value.applyList .receipt [.semantic (.text "a"), .exact (.text "b")],
        Value.applyList .outcome [.semantic (.text "a"), .exact (.text "b")]),
      (Value.applyList .receipt [.semantic (.text "a"), .exact (.text "b")],
        Value.applyList .receipt [.exact (.text "b"), .semantic (.text "a")])]
    for ((a, b), index) in cases.zipIdx do
      let l ← save left a 64 s!"case-{index}"
      let r ← save right b 96 s!"case-{index}"
      ReadView.withOpen left.directory fun lv =>
        ReadView.withOpen right.directory fun rv => do
          let (equal, _) ← finish ⟨directory / "structural-scratch", 3⟩ lv rv l r
          check (equal == decide (a = b)) "paired comparison changed Value semantics"
    IO.println "PASS independent stores: empty/Unicode/late-byte mismatch, different chunk layouts, operator/authority/order and per-page read bounds"

def identicalRefs (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "same-left") fun left =>
  Database.withOpen (directory / "same-right") fun right => do
    let a ← save left (.text "same ref in separate authorities") 64 "value"
    let b ← save right (.text "same ref in separate authorities") 64 "value"
    check (a == b) "same-ref fixture has different physical refs"
    ReadView.withOpen left.directory fun lv =>
      ReadView.withOpen right.directory fun rv => do
        let leftReads ← IO.mkRef 0
        let rightReads ← IO.mkRef 0
        let countedLeft := {lv.store with get := fun ref => do
          leftReads.modify (· + 1); lv.store.get ref}
        let countedRight := {rv.store with get := fun ref => do
          rightReads.modify (· + 1); rv.store.get ref}
        let config : SourceComparison.Config := ⟨directory / "same-scratch", 1⟩
        check ((← SourceComparison.compareBetween config lv.head.identity rv.head.identity
          countedLeft countedRight a b).isNone) "equal raw refs bypassed inspection"
        check ((← leftReads.get) == 1 && (← rightReads.get) == 1)
          "equal raw refs did not inspect both stores"
        let denied := {rv.store with get := fun _ => throw (IO.userError "right source missing")}
        rejects (SourceComparison.compareBetween config lv.head.identity "other-right" lv.store denied a b)
          "right source missing"
        let damaged := {rv.store with get := fun _ => pure (.data ByteArray.empty)}
        rejects (SourceComparison.compareBetween config lv.head.identity "damaged-right" lv.store damaged a b)
          "metadata changed"
        check (← finish config lv rv a b).1 "independent identical stores did not compare equal"
    IO.println "PASS identical raw refs: both stores inspected; missing/corrupt right authority cannot certify equality"

def restartAndIsolation (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "restart-left") fun left =>
  Database.withOpen (directory / "restart-right") fun right => do
    let text := String.ofList (List.replicate 257 'r') ++ "時計"
    let a ← save left (.text text) 64 "value"
    let b ← save right (.text text) 96 "equal"
    let c ← save right (.text (String.ofList (List.replicate 257 'r') ++ "時雨")) 96 "unequal"
    let leftHead ← Segment.readManifest left.directory
    let rightHead ← Segment.readManifest right.directory
    ReadView.withOpen left.directory fun lv =>
      ReadView.withOpen right.directory fun rv => do
        let config : SourceComparison.Config := ⟨directory / "restart-scratch", 1⟩
        let scope ← SourceComparison.PairScope.create lv.head.identity rv.head.identity
        let binding : SourceComparison.Binding := ⟨scope.key, .value a b⟩
        let read := Database.withOpen config.directory fun db =>
          SourceComparison.read db binding SourceComparison.pairedTable
        check ((← SourceComparison.compareBetween config lv.head.identity rv.head.identity lv.store rv.store a b).isNone)
          "incomplete paired comparison became an answer"
        let some (.pending before) ← read | throw (IO.userError "missing paired checkpoint")
        let encoded := (toJson before).compress
        check (encoded.utf8ByteSize < 4096) "paired checkpoint retained a resident graph"
        let denied := fun (store : ObjectStore) => {store with
          get := fun _ => throw (IO.userError "injected source failure")}
        rejects (SourceComparison.compareBetween config lv.head.identity rv.head.identity
          (denied lv.store) (denied rv.store) a b) "injected source failure"
        let some (.pending after) ← read | throw (IO.userError "failed page lost paired progress")
        check ((toJson after).compress == encoded) "failed page replaced durable paired progress"
        let (equal, pages) ← finish config lv rv a b
        check (equal && pages > 1) "paired checkpoint did not resume after failure/reopen"
        check (!(← finish config lv rv a c).1) "late-byte mismatch compared equal"
        Database.withOpen config.directory fun held => do
          let before ← held.head
          check ((← SourceComparison.compareBetween config lv.head.identity rv.head.identity
            (denied lv.store) (denied rv.store) a b) == some true) "warm paired positive needed source/writer"
          check ((← SourceComparison.compareBetween config lv.head.identity rv.head.identity
            (denied lv.store) (denied rv.store) a c) == some false) "warm paired negative needed source/writer"
          rejects (SourceComparison.compareBetween config rv.head.identity lv.head.identity rv.store lv.store b a)
            "checkpoint busy"
          check ((← held.head) == before) "warm paired answers rewrote scratch"
        rejects (SourceComparison.compareBetween config "changed-left" rv.head.identity
          (denied lv.store) (denied rv.store) a b) "injected source failure"
        rejects (SourceComparison.compareBetween config rv.head.identity lv.head.identity
          (denied rv.store) (denied lv.store) b a) "injected source failure"
        rejects (SourceComparison.compare config scope.key (denied lv.store) a b) "injected source failure"
        Database.withOpen config.directory fun db => do
          let wrong ← db.objects.store.put (.record "invalid paired result" [])
          let tx ← (Transaction.begin (← db.snapshot)).tableSet SourceComparison.pairedTable binding.key (some wrong)
          let _ ← tx.commit
          pure ()
        check ((← SourceComparison.compareBetween config lv.head.identity rv.head.identity lv.store rv.store a b).isNone)
          "damaged paired cache became complete"
        check (← finish config lv rv a b).1 "damaged paired cache could not be recomputed"
    check ((← Segment.readManifest left.directory) == leftHead &&
      (← Segment.readManifest right.directory) == rightHead) "paired comparison mutated source databases"
    IO.println "PASS paired checkpoints: reopen/resume, failed-page rollback, positive/negative warm reads under writer, ordered source/namespace isolation, cache recovery and unchanged source heads"

end PairedEqualityTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    PairedEqualityTests.structural directory
    PairedEqualityTests.identicalRefs directory
    PairedEqualityTests.restartAndIsolation directory
    pure 0
  finally IO.FS.removeDirAll directory
