module
public import Eggshell.SourceVerification
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace SourceVerificationTests
open Lean Eggshell Eggshell.Storage Eggshell.Plugin FreshnessStream

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let result ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (result.any (·.contains reason)) s!"expected {reason}, got {result}"

def data (count : Nat) : ByteArray :=
  ⟨(Array.range count).map (fun n => (n % 251).toUInt8)⟩

def kernel : IO Unit := do
  for count in [0, 1, 4095, 4096, 4097, 16385] do
    let bytes := data count
    let reads ← IO.mkRef ([] : List (Nat × Nat))
    let read := fun offset size => do
      check (size ≤ Freshness.pageBytes && offset + size ≤ count) "source page exceeded its bounds"
      reads.modify ((offset, size) :: ·)
      pure (some (bytes.extract offset (offset + size)))
    let mut state : State := {}
    while !state.complete count do
      let page ← scanM read count 1 state
      check (page.pages == 1 && page.state.pages == state.pages + 1) "page did not make exact progress"
      state ← IO.ofExcept (fromJson? (toJson page.state))
      check (state.digest == prefixDigest bytes state.pages) "checkpoint altered canonical digest"
    let denied := fun (_ _ : Nat) => throw (IO.userError "completed scan reread file")
    let done ← scanM (m := IO) denied count 4 state
    check (done.pages == 0 && done.state.digest == Freshness.fingerprint bytes)
      "resumed fingerprint differs from the complete reference"
    check ((← reads.get).reverse.map Prod.fst == (List.range (pageCount count)).map (· * Freshness.pageBytes))
      "resumption reread an earlier prefix"
    -- Exercise the actual short-read controller at all the same boundaries.
    -- Reads deliberately end inside a canonical page; each slice is saved.
    let mut job := Job.start ⟨"test-version", count⟩
    while job.result.isNone do
      let next ← IO.ofExcept (← piecesM (m := IO) (fun current => do
        let endAt := current.position + min 1023 (current.target - current.buffered.size)
        pure (some (bytes.extract current.position endAt))) 3 job)
      check (next.job.position > job.position && next.attempts ≤ 3 && next.job.valid)
        "actual source controller lost progress, budget or validity"
      job ← IO.ofExcept (fromJson? (toJson next.job))
    check (job.result == some (Freshness.fingerprint bytes)) "actual short-read controller differs"
    let completed ← IO.ofExcept (← piecesM (m := IO)
      (fun _ => throw (IO.userError "completed controller read source")) 3 job)
    check (completed.attempts == 0 && completed.job.result == job.result)
      "completed controller changed the fingerprint"
  let initial : State := {}
  let stopped ← scanM (m := IO) (fun _ _ => pure none) 8192 8 initial
  check (stopped.state == initial && stopped.pages == 0) "suspension consumed a partial page"
  IO.println "PASS source fingerprint kernel: six page-boundary/binary cases in reference and actual short-read controllers, canonical hash equality, exact restart offsets, bounded reads and no reads after completion"

def readJob (db : DB.Database) (path : System.FilePath) : IO Job := do
  let some ref ← (← db.snapshot).tableGet SourceVerification.progressTable path.toString |
    throw (IO.userError "missing source checkpoint")
  SourceVerification.load db.objects.store ref

def checkpoint (root : System.FilePath) : IO Unit := do
  let source := root / "source"
  let bytes := data 16385
  IO.FS.writeBinFile source bytes
  DB.Database.withOpen (root / "cache") fun db => do
    rejects (SourceVerification.inspectFile db source "read_file" "source"
      ((← IO.monoMsNow) + 10000) 1 (fun _ => throw (IO.userError "stop after checkpoint")))
      "stop after checkpoint"
    let unfinished ← readJob db source
    check (unfinished.state.pages == 1 && unfinished.state.digest.bytes == 4096 && unfinished.result.isNone)
      "partial source checkpoint was lost or certified"
    let pending ← SourceVerification.inspectCurrent (root / "cache") root.toString
      "read_file\n{\"path\":\"source\"}"
    check pending.isNone "held-writer partial checkpoint became a current certificate"
  DB.Database.withOpen (root / "cache") fun db => do
    let seen ← IO.mkRef ([] : List Nat)
    let verified ← SourceVerification.inspectFile db source "read_file" "source"
      ((← IO.monoMsNow) + 10000) 1 (fun job => seen.modify (job.state.pages :: ·))
    check ((← seen.get).reverse == [2, 3, 4, 5]) "reopen restarted an already hashed prefix"
    check (verified.certificate.map (·.content) == some (Freshness.fingerprint bytes)) "completed certificate differs"
    check ((← verified.recheck) == verified.certificate) "unchanged source failed final recheck"
    let oldHead ← db.head
    let repeatRead ← SourceVerification.inspectFile db source "read_file" "source" 0 1
      (fun _ => throw (IO.userError "completed cache was rewritten"))
    check (repeatRead.certificate == verified.certificate && (← db.head) == oldHead)
      "warm lookup rewrote the checkpoint or lost its certificate"
    let manifestBefore ← IO.FS.readBinFile (DB.Segment.manifestPath (root / "cache"))
    let readOnly ← SourceVerification.inspectCurrent (root / "cache") root.toString
      "read_file\n{\"path\":\"source\"}"
    check (readOnly.bind (·.certificate) == verified.certificate)
      "completed fingerprint needed the held scratch writer"
    check ((← IO.FS.readBinFile (DB.Segment.manifestPath (root / "cache"))) == manifestBefore)
      "read-only fingerprint lookup wrote a source pin or checkpoint"
    let handle ← FileSystem.openRead source.toString
    let job := verified.job
    let replacement := root / "replacement"
    IO.FS.writeBinFile replacement (data 16384 ++ ⟨#[42]⟩)
    let preserved ← IO.Process.output {cmd := "touch", args := #["-r", source.toString, replacement.toString]}
    check (preserved.exitCode == 0) "could not preserve source mtime"
    IO.FS.rename replacement source
    check ((← verified.recheck).isNone) "same-size/same-mtime replacement reused old completion"
    let replaced ← SourceVerification.inspectCurrent (root / "cache") root.toString
      "read_file\n{\"path\":\"source\"}"
    check replaced.isNone "held-writer lookup certified a replaced source"
    rejects (advanceFile source handle job ((← IO.monoMsNow) + 1000) 1) "changed"
    rejects (SourceVerification.inspectFile db source "read_file" "source"
      ((← IO.monoMsNow) + 10000) 1 (fun _ => throw (IO.userError "new version checkpoint")))
      "new version checkpoint"
    let fresh ← readJob db source
    check (fresh.state.pages == 1 && fresh.stamp != job.stamp && fresh.result.isNone)
      "changed version reused the previous prefix"
    -- Corruption of this derived cache must not certify an old digest or
    -- permanently prevent recomputation. The source memory is untouched.
    let bad ← db.objects.store.put (.record "bad checkpoint" [])
    let tx ← (DB.Transaction.begin (← db.snapshot)).tableSet SourceVerification.progressTable source.toString (some bad)
    let _ ← tx.commit
    let damaged ← SourceVerification.inspectCurrent (root / "cache") root.toString
      "read_file\n{\"path\":\"source\"}"
    check damaged.isNone "held-writer damaged checkpoint was certified"
    let unverified ← SourceVerification.inspectFile db source "read_file" "source" 0
    check unverified.certificate.isNone "corrupt checkpoint was certified before recomputation"
    let repaired ← SourceVerification.inspectFile db source "read_file" "source" ((← IO.monoMsNow) + 10000)
    check (repaired.certificate.map (·.content) == some (Freshness.fingerprint (data 16384 ++ ⟨#[42]⟩)))
      "corrupt derived checkpoint could not be recomputed"
    IO.FS.removeFile source
    check ((← repaired.recheck).isNone) "deleted source remained certified"
  IO.println "PASS source checkpoint: durable prefix/reopen, read-only warm reuse under held writer without writes/pins, pending/changed/damaged cache rejection, final recheck, same-size/mtime replacement, changed-version reset, damaged-cache recomputation and deletion"

def shortReads (root : System.FilePath) : IO Unit := do
  let source := root / "source"
  let bytes := data 4097
  IO.FS.writeBinFile source bytes
  let handle ← FileSystem.openRead source.toString
  let initial := Job.start (← FileSystem.readVersion handle)
  let calls ← IO.mkRef ([] : List Nat)
  let read := fun handle offset count => do
    calls.modify (offset.toNat :: ·)
    FileSystem.readPage handle offset (min count.toNat 17).toUSize
  DB.Database.withOpen (root / "cache") fun db => do
    let mut job := initial
    -- Persist a fraction of a page, close/reopen the codec on every slice,
    -- and verify that each next OS read starts after the saved byte prefix.
    while job.result.isNone do
      let before := job.position
      let next ← advanceFile source handle job ((← IO.monoMsNow) + 10000) 3 read
      check (next.position > before && next.position ≤ before + 51) "short-read slice lost progress"
      let ref ← SourceVerification.write db.objects.store next
      db.checkpoint "short" ref
      job ← SourceVerification.load db.objects.store ref
      check (job.buffered.size < 4096 && job.position == next.position) "partial page checkpoint changed"
    check (job.result == some (Freshness.fingerprint bytes)) "short-read digest differs from canonical pages"
    let offsets := (← calls.get).reverse
    check (offsets.eraseDups.length == offsets.length && offsets.head? == some 0)
      "a short-read prefix was processed twice"
    let unchanged ← advanceFile source handle job 0 3
      (fun _ _ _ => throw (IO.userError "completed short-read job reread content"))
    check (unchanged.result == job.result) "completed short-read cache changed"
    db.retireProgress "short"
  IO.println "PASS short reads: 17-byte OS reads, partial-page durable checkpoints, strictly advancing offsets, bounded buffers and canonical digest"

def killChild (source cache marker : System.FilePath) : IO Unit :=
  DB.Database.withOpen cache fun db => do
    let _ ← SourceVerification.inspectFile db source "read_file" "source"
      ((← IO.monoMsNow) + 30000) 1 fun job => do
        if job.state.pages == 2 then
          let staging := marker.withExtension "pending"
          IO.FS.writeFile staging (toJson job).compress
          IO.FS.rename staging marker
          repeat IO.sleep 1000
    throw (IO.userError "source verification finished before the kill checkpoint")

def killed (root : System.FilePath) : IO Unit := do
  let source := root / "source"
  let cache := root / "cache"
  let marker := root / "ready"
  let bytes := data 16385
  IO.FS.writeBinFile source bytes
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["kill-source", source.toString, cache.toString, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "owned source worker did not reach a durable checkpoint"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not kill owned source worker"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  let expected ← IO.ofExcept (Json.parse (← IO.FS.readFile marker))
  DB.Database.withOpen cache fun db => do
    let previous ← readJob db source
    check (toJson previous == expected && previous.state.pages == 2 && previous.result.isNone)
      "SIGKILL lost or certified a partial source prefix"
    let positions ← IO.mkRef ([] : List Nat)
    let result ← SourceVerification.inspectFile db source "read_file" "source"
      ((← IO.monoMsNow) + 10000) 1 (fun job => positions.modify (job.state.pages :: ·))
    check ((← positions.get).reverse == [3, 4, 5]) "killed source prefix was hashed again"
    check (result.certificate.map (·.content) == some (Freshness.fingerprint bytes))
      "killed/resumed source digest differs from full computation"
  IO.println "PASS source recovery: actual SIGKILL after durable page two, exact checkpoint, no repeated prefix and complete-reference digest"

def run : IO Unit := do
  TestResources.requireFixture 49152 192
  let root := (← IO.FS.realPath "/tmp") / s!"eggshell-source-verification-{← IO.Process.getPID}"
  IO.FS.createDirAll (root / "checkpoint")
  IO.FS.createDirAll (root / "killed")
  IO.FS.createDirAll (root / "short")
  try
    kernel
    checkpoint (root / "checkpoint")
    shortReads (root / "short")
    killed (root / "killed")
  finally
    if ← root.pathExists then IO.FS.removeDirAll root
end SourceVerificationTests

def main (args : List String) : IO Unit := do
  match args with
  | [] => SourceVerificationTests.run
  | ["kill-source", source, cache, marker] => SourceVerificationTests.killChild source cache marker
  | _ => throw (IO.userError "unexpected source verification test arguments")
