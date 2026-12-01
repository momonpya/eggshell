module
public import Eggshell.FreshnessStream
public import Eggshell.SourceBoundary
public import Eggshell.DB.Tables
public import Eggshell.DB.ReadView
@[expose] public section
namespace Eggshell.Plugin.SourceVerification
open Lean Storage FreshnessStream

def progressTable : String := "source-fingerprint-progress.v1"

def directory (files : SessionFiles) : System.FilePath := files.directory / "source-checks"

def write (store : ObjectStore) (job : Job) : IO ObjectRef := do
  unless job.valid do throw (IO.userError "invalid source fingerprint checkpoint")
  let buffer ← store.putBytes job.buffer
  store.put (.record (toJson ("eggshell.source-fingerprint.v2", {job with buffered := #[]})).compress [buffer])

def load (store : ObjectStore) (ref : ObjectRef) : IO Job := do
  let .record metadata [buffer] ← store.get ref |
    throw (IO.userError "invalid source fingerprint checkpoint record")
  let (format, job) : String × Job ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.source-fingerprint.v2" && job.buffered.isEmpty &&
      buffer.bytes < Freshness.pageBytes && !job.stamp.isEmpty && job.stamp.utf8ByteSize ≤ 256 do
    throw (IO.userError "invalid source fingerprint checkpoint")
  let bytes ← DB.readRange store buffer 0 buffer.bytes
  let job := {job with buffered := bytes.data.map UInt8.toNat}
  unless job.valid do throw (IO.userError "invalid source fingerprint progress")
  pure job

structure Verification where
  path : System.FilePath
  job : Job
  reader : String
  relative : String

def Verification.certificate (verification : Verification) : Option Freshness.Certificate :=
  verification.job.result.map fun fingerprint =>
    ⟨"eggshell.full-file.v1", verification.reader, verification.relative, fingerprint⟩

theorem partial_uncertified (verification : Verification)
    (pending : verification.job.state.complete verification.job.bytes = false) :
    verification.certificate = none := by
  simp [Verification.certificate, partial_not_result _ pending]

theorem certificate_exact (verification : Verification) (contents : ByteArray)
    (exact : verification.job.Exact contents) (certificate : Freshness.Certificate)
    (returned : verification.certificate = some certificate) :
    certificate.content = Freshness.fingerprint contents ∧
      certificate.reader = verification.reader ∧ certificate.relative = verification.relative := by
  unfold Verification.certificate at returned
  cases result : verification.job.result with
  | none => simp [result] at returned
  | some digest =>
    simp only [result, Option.map_some, Option.some.injEq] at returned
    cases returned
    exact ⟨result_exact contents verification.job exact digest result, rfl, rfl⟩

/-- Reuse requires both a completed digest and the current OS version.
The filesystem version/content relationship remains the explicit premise
of certificate_exact; a cache hit does not strengthen that assumption. -/
def Verification.atVersion (verification : Verification) (version : FileSystem.ReadVersion) :
    Option Verification :=
  if verification.job.sameVersion version && verification.certificate.isSome then
    some verification else none

theorem cached_verification_checked (before after : Verification) (version : FileSystem.ReadVersion)
    (accepted : before.atVersion version = some after) :
    after = before ∧ after.job.version = version ∧ after.certificate.isSome = true := by
  unfold Verification.atVersion at accepted
  split at accepted
  · rename_i valid
    have checked : before.job.version = version ∧ before.certificate.isSome = true := by
      simpa [Job.sameVersion] using valid
    cases accepted
    exact ⟨rfl, checked⟩
  · contradiction

theorem cached_verification_pending (verification : Verification) (version : FileSystem.ReadVersion)
    (pending : verification.certificate = none) : verification.atVersion version = none := by
  simp [Verification.atVersion, pending]

theorem cached_verification_changed (verification : Verification) (version : FileSystem.ReadVersion)
    (changed : verification.job.version ≠ version) : verification.atVersion version = none := by
  simp [Verification.atVersion, Job.sameVersion, changed]

/-- This checks the OS identity/version at delivery without hashing the same
file a second time. It only uses a completed digest from the checked scan;
unknown, changed and replaced sources cannot return a current certificate. -/
def Verification.recheck (verification : Verification) : IO (Option Freshness.Certificate) := do
  try
    unless verification.job.sameVersion
        (← FileSystem.readVersion (← FileSystem.openRead verification.path.toString)) do return none
    pure verification.certificate
  catch _ => pure none

/-- One requested file at a time, in a per-chat scratch DB independent of
graph writers. Keys are local filesystem locations for resuming local IO;
portable memory identities remain relative names plus content digests.
There is one current checkpoint per file, not one row per historical version.
No global lock, full-directory scan, or whole-file resident buffer is used. -/
def inspectFile (db : DB.Database) (path : System.FilePath) (reader relative : String)
    (deadline : Nat) (sliceReads : Nat := 32)
    (checkpoint : Job → IO Unit := fun _ => pure ()) : IO Verification := do
  unless sliceReads > 0 do throw (IO.userError "source verification needs a positive slice budget")
  let handle ← FileSystem.openRead path.toString
  let version ← FileSystem.readVersion handle
  let mut snapshot ← db.snapshot
  let stored ← snapshot.tableGet progressTable path.toString
  let previous ← stored.bindM fun ref => do
    try some <$> load db.objects.store ref
    catch error =>
      -- This table is a derived local digest cache, never source memory.
      -- A damaged entry loses certification and must be read from byte zero.
      -- The old root remains until the replacement checkpoint is durable.
      IO.eprintln s!"Eggshell source checkpoint will be recomputed: {error}"
      pure none
  let mut recorded := previous
  let mut job := resumeJob previous version
  repeat
    -- Also validate a zero-byte file and completed cached digest. No source
    -- content read is needed for that case, but replacement is still checked.
    let next ← advanceFile path handle job deadline sliceReads
    if recorded.all (fun prior => toJson prior != toJson next) then
      let ref ← write db.objects.store next
      let tx ← (DB.Transaction.begin snapshot).tableSet progressTable path.toString (some ref)
      snapshot ← tx.commit
      recorded := some next
      checkpoint next
    let progressed := next.position != job.position
    job := next
    if job.state.complete job.bytes || !progressed || (← IO.monoMsNow) ≥ deadline then break
  pure ⟨path, job, reader, relative⟩

/-- Completed fingerprint reads do not acquire the scratch writer. A held
writer or private pending update cannot hide a committed, current digest.
Missing, pending, changed and damaged rows still require the normal writer
path; none of them is promoted to a current certificate. -/
def inspectCached (directory path : System.FilePath) (reader relative : String) :
    IO (Option Verification) := do
  if !(← (DB.Segment.manifestPath directory).pathExists) then return none
  try DB.ReadView.withOpen directory fun view => do
    let some ref ← DB.tableLookupWith view.store view.get progressTable
        (DB.bits path.toString.toUTF8) | return none
    let job ← load view.store ref
    let verification : Verification := ⟨path, job, reader, relative⟩
    let current ← FileSystem.readVersion (← FileSystem.openRead path.toString)
    pure (verification.atVersion current)
  catch _ => pure none

def inspectCurrent (directory : System.FilePath) (cwd current : String)
    (budgetMs : Nat := 250) : IO (Option Verification) := do
  let some (name, input) := SourceBoundary.splitWork current | return none
  let some path := Freshness.fullReader name input | return none
  let some relative := Freshness.relativeName cwd path | return none
  unless (System.FilePath.mk cwd).isAbsolute do return none
  let deadline := (← IO.monoMsNow) + budgetMs
  try
    if let some cached ← inspectCached directory (.mk cwd / relative) name relative then
      return some cached
    DB.Database.withOpenOr directory (pure none) fun db => do
      some <$> inspectFile db (.mk cwd / relative) name relative deadline
  catch error =>
    IO.eprintln s!"Eggshell source verification remains unconfirmed: {error}"
    pure none

end Eggshell.Plugin.SourceVerification
