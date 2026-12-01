module
public import Eggshell.Freshness
@[expose] public section
namespace Eggshell.FreshnessStream
open Lean Freshness

/-- Canonical pages, shared by the reference digest and the resumable reader.
No page beyond the last file byte is added to the digest. -/
def pageCount (bytes : Nat) : Nat := (bytes + pageBytes - 1) / pageBytes

def prefixDigest (bytes : ByteArray) (pages : Nat) : Fingerprint :=
  (List.range pages).foldl (fun state page => advance state
    (bytes.extract (page * pageBytes) ((page + 1) * pageBytes))) initial

theorem prefix_succ (bytes : ByteArray) (pages : Nat) :
    prefixDigest bytes (pages + 1) = advance (prefixDigest bytes pages)
      (bytes.extract (pages * pageBytes) ((pages + 1) * pageBytes)) := by
  simp [prefixDigest, List.range_succ, List.foldl_append]

theorem prefix_bytes (bytes : ByteArray) (pages : Nat) :
    (prefixDigest bytes pages).bytes = min (pages * pageBytes) bytes.size := by
  induction pages with
  | zero => simp [prefixDigest, initial]
  | succ pages ih =>
    rw [prefix_succ, advance_bytes, ih, ByteArray.size_extract]
    simp only [Nat.add_mul, Nat.one_mul]
    omega

theorem prefix_complete (bytes : ByteArray) :
    prefixDigest bytes (pageCount bytes.size) = fingerprint bytes := rfl

structure State where
  pages : Nat := 0
  digest : Fingerprint := initial
  deriving ToJson, FromJson, BEq, DecidableEq

def State.valid (state : State) (bytes : Nat) : Bool :=
  state.pages ≤ pageCount bytes && state.digest.bytes == min (state.pages * pageBytes) bytes &&
  state.digest.digest.length == 64 && state.digest.digest.toList.all (fun c =>
    ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

def State.complete (state : State) (bytes : Nat) : Bool := state.pages == pageCount bytes

def State.consume (state : State) (page : ByteArray) : State :=
  ⟨state.pages + 1, advance state.digest page⟩

def State.Exact (bytes : ByteArray) (state : State) : Prop :=
  state.pages ≤ pageCount bytes.size ∧ state.digest = prefixDigest bytes state.pages

theorem initial_exact (bytes : ByteArray) : State.Exact bytes {} := by
  simp [State.Exact, prefixDigest]

/-- This is the transition used by the IO scanner. Its sole data premise is
that the returned bytes are the requested canonical page of a stable file. -/
theorem consume_exact (bytes : ByteArray) (state : State) (exact : state.Exact bytes)
    (pending : state.pages < pageCount bytes.size) :
    (state.consume (bytes.extract (state.pages * pageBytes)
      ((state.pages + 1) * pageBytes))).Exact bytes := by
  constructor
  · simpa [State.consume] using Nat.succ_le_of_lt pending
  · simp [State.consume, exact.2, prefix_succ]

theorem complete_exact (bytes : ByteArray) (state : State) (exact : state.Exact bytes)
    (complete : state.complete bytes.size = true) : state.digest = fingerprint bytes := by
  have same : state.pages = pageCount bytes.size := by simpa [State.complete] using complete
  rw [exact.2, same, prefix_complete]

theorem pending_position (bytes : ByteArray) (state : State) (exact : state.Exact bytes)
    (pending : state.complete bytes.size = false) :
    state.pages * pageBytes < bytes.size ∧ state.digest.bytes = state.pages * pageBytes := by
  have bound := exact.1
  have notDone : state.pages ≠ pageCount bytes.size := by simpa [State.complete] using pending
  have earlier : state.pages * pageBytes < bytes.size := by
    simp only [pageCount, pageBytes] at bound notDone ⊢
    omega
  refine ⟨earlier, ?_⟩
  rw [exact.2, prefix_bytes, Nat.min_eq_left (Nat.le_of_lt earlier)]

theorem canonical_request (bytes : ByteArray) (offset : Nat) :
    bytes.extract offset (offset + min pageBytes (bytes.size - offset)) =
      bytes.extract offset (offset + pageBytes) := by
  apply ByteArray.ext
  simp only [ByteArray.data_extract, Array.extract_eq_extract_right]
  simp [Nat.min_assoc]

structure Slice (budget : Nat) where
  state : State
  pages : Nat
  bound : pages ≤ budget

/-- `none` suspends without consuming a partial page. An unexpectedly short
file is an error in the IO adapter. There is never a partial-success digest. -/
def scanM [Monad m] (read : Nat → Nat → m (Option ByteArray)) (bytes : Nat) :
    (budget : Nat) → State → m (Slice budget)
  | 0, state => pure ⟨state, 0, by omega⟩
  | budget + 1, state => do
    if state.complete bytes then return ⟨state, 0, by omega⟩
    let count := min pageBytes (bytes - state.digest.bytes)
    let some page ← read state.digest.bytes count | return ⟨state, 0, by omega⟩
    let result ← scanM read bytes budget (state.consume page)
    pure ⟨result.state, result.pages + 1, by have := result.bound; omega⟩

theorem scan_zero [Monad m] (read : Nat → Nat → m (Option ByteArray))
    (bytes : Nat) (state : State) : scanM read bytes 0 state = pure ⟨state, 0, by omega⟩ := rfl

theorem scan_complete [Monad m] (read : Nat → Nat → m (Option ByteArray))
    (bytes budget : Nat) (state : State) (done : state.complete bytes = true) :
    scanM read bytes budget state = pure ⟨state, 0, by omega⟩ := by
  cases budget <;> simp [scanM, done]

theorem scan_suspended (read : Nat → Nat → Option ByteArray) (bytes budget : Nat)
    (state : State) (pending : state.complete bytes = false)
    (missing : read state.digest.bytes (min pageBytes (bytes - state.digest.bytes)) = none) :
    (scanM (m := Id) (fun offset count => pure (read offset count)) bytes
      (budget + 1) state).run = ⟨state, 0, by omega⟩ := by
  simp [scanM, pending, missing]

theorem scan_count (slice : Slice budget) : slice.pages ≤ budget := slice.bound

/-- Repeated slices execute the same canonical fold as a complete read. The
read interpretation covers both normal IO and arbitrarily short/suspended IO;
an absent page cannot advance the saved prefix. -/
theorem scan_exact (bytes : ByteArray) (read : Nat → Nat → Option ByteArray)
    (correct : ∀ offset count page, read offset count = some page →
      page = bytes.extract offset (offset + count)) (budget : Nat)
    (state : State) (exact : state.Exact bytes) :
    ((scanM (m := Id) (fun offset count => pure (read offset count)) bytes.size budget state).run.state).Exact bytes := by
  induction budget generalizing state with
  | zero => exact exact
  | succ budget ih =>
    cases done : state.complete bytes.size with
    | true => simpa [scanM, done] using exact
    | false =>
      cases found : read state.digest.bytes (min pageBytes (bytes.size - state.digest.bytes)) with
      | none => simpa [scanM, done, found] using exact
      | some page =>
        have position := pending_position bytes state exact done
        have shape := correct _ _ _ found
        rw [canonical_request, position.2] at shape
        have next := consume_exact bytes state exact (by
          have bound := exact.1
          have diff : state.pages ≠ pageCount bytes.size := by simpa [State.complete] using done
          omega)
        simp only [Nat.add_mul, Nat.one_mul] at next
        rw [← shape] at next
        simpa [scanM, done, found] using ih (state.consume page) next

/-- A local OS-version witness is not a portable source identity. Portable
certificates still contain the relative file name and complete content hash. -/
structure Job where
  stamp : String
  bytes : Nat
  state : State := {}
  /-- Short reads survive a time slice. Stored separately from JSON metadata. -/
  buffered : Array Nat := #[]
  deriving ToJson, FromJson

def Job.version (job : Job) : FileSystem.ReadVersion := ⟨job.stamp, job.bytes⟩
def Job.start (version : FileSystem.ReadVersion) : Job := ⟨version.stamp, version.bytes, {}, #[]⟩

def Job.buffer (job : Job) : ByteArray := ⟨job.buffered.map UInt8.ofNat⟩
def Job.position (job : Job) : Nat := job.state.digest.bytes + job.buffered.size
def Job.target (job : Job) : Nat := min pageBytes (job.bytes - job.state.digest.bytes)

def Job.valid (job : Job) : Bool :=
  job.state.valid job.bytes && job.buffered.all (· < 256) &&
    (if job.state.complete job.bytes then job.buffered.isEmpty else job.buffered.size < job.target)

def Job.consume (job : Job) (part : ByteArray) : Except String Job :=
  if 0 < part.size ∧ job.buffered.size + part.size ≤ job.target then
    let page := job.buffer ++ part
    if page.size = job.target then
      .ok {job with state := job.state.consume page, buffered := #[]}
    else .ok {job with buffered := page.data.map UInt8.toNat}
  else .error "invalid source fingerprint read length"

theorem buffer_size (job : Job) : job.buffer.size = job.buffered.size := by
  change (job.buffered.map UInt8.ofNat).size = _
  simp

/-- Every accepted read advances the durable offset, including short reads. -/
theorem consume_progress (job next : Job) (part : ByteArray)
    (accepted : job.consume part = .ok next) : next.position = job.position + part.size := by
  unfold Job.consume at accepted
  split at accepted
  · dsimp only at accepted
    split at accepted
    · cases Except.ok.inj accepted
      simp [Job.position, State.consume, advance, buffer_size, Nat.add_assoc]
    · cases Except.ok.inj accepted
      simp [Job.position, buffer_size, Nat.add_assoc]
  · contradiction

theorem consume_nonempty (job next : Job) (part : ByteArray)
    (accepted : job.consume part = .ok next) : job.position < next.position := by
  have increase := consume_progress job next part accepted
  unfold Job.consume at accepted
  split at accepted
  · rename_i fits
    have positive := fits.1
    omega
  · contradiction

def Job.Exact (contents : ByteArray) (job : Job) : Prop :=
  job.bytes = contents.size ∧ job.state.Exact contents ∧
    job.buffer = contents.extract job.state.digest.bytes job.position

theorem job_start_exact (contents : ByteArray) (version : FileSystem.ReadVersion)
    (size : version.bytes = contents.size) : (Job.start version).Exact contents := by
  refine ⟨size, initial_exact contents, ?_⟩
  simp [Job.start, Job.buffer, Job.position, initial]
  rfl

/-- The mutable suffix never grows with file size or with the number of
resumptions. Complete canonical pages are folded and discarded immediately. -/
theorem consume_buffer_bounded (job next : Job) (part : ByteArray)
    (accepted : job.consume part = .ok next) : next.buffered.size < pageBytes := by
  unfold Job.consume at accepted
  split at accepted
  · rename_i fits
    dsimp only at accepted
    split at accepted
    · cases Except.ok.inj accepted
      simp [pageBytes]
    · rename_i incomplete
      cases Except.ok.inj accepted
      have size : (job.buffer ++ part).size = job.buffered.size + part.size := by
        simp [buffer_size]
      have bounded : job.target ≤ pageBytes := Nat.min_le_left _ _
      simp only [ByteArray.size_append, buffer_size] at incomplete
      change ((job.buffer ++ part).data.map UInt8.toNat).size < pageBytes
      simp only [Array.size_map]
      change (job.buffer ++ part).size < pageBytes
      omega
  · contradiction

theorem consume_bytes_exact (contents : ByteArray) (job next : Job) (part : ByteArray)
    (exact : job.Exact contents)
    (read : part = contents.extract job.position (job.position + part.size))
    (accepted : job.consume part = .ok next) : next.Exact contents := by
  have progress := consume_progress job next part accepted
  have joined : job.buffer ++ part = contents.extract job.state.digest.bytes (job.position + part.size) := by
    calc
      job.buffer ++ part = contents.extract job.state.digest.bytes job.position ++
          contents.extract job.position (job.position + part.size) := by
        rw [exact.2.2]
        exact congrArg (contents.extract job.state.digest.bytes job.position ++ ·) read
      _ = _ := by
        rw [ByteArray.extract_append_extract, Nat.min_eq_left (by simp [Job.position]),
          Nat.max_eq_right (by omega)]
  unfold Job.consume at accepted
  split at accepted
  · rename_i fits
    dsimp only at accepted
    split at accepted
    · rename_i full
      have endAt : job.position + part.size = job.state.digest.bytes + job.target := by
        simp only [ByteArray.size_append, buffer_size] at full
        dsimp only [Job.position]
        omega
      have short : job.state.digest.bytes < contents.size := by
        have bound := fits.2
        simp only [Job.target, exact.1] at bound
        omega
      have pending : job.state.pages < pageCount contents.size := by
        have limited := exact.2.1.1
        have size := prefix_bytes contents job.state.pages
        rw [← exact.2.1.2] at size
        simp only [pageCount, pageBytes] at limited size ⊢
        omega
      have position : job.state.digest.bytes = job.state.pages * pageBytes := by
        rw [exact.2.1.2, prefix_bytes, Nat.min_eq_left (by
          simp only [pageCount, pageBytes] at pending ⊢; omega)]
      rw [endAt] at joined
      simp only [Job.target, exact.1] at joined
      rw [canonical_request, position] at joined
      have page : job.buffer ++ part = contents.extract (job.state.pages * pageBytes)
          ((job.state.pages + 1) * pageBytes) := by
        simpa only [Nat.add_mul, Nat.one_mul] using joined
      cases Except.ok.inj accepted
      refine ⟨exact.1, ?_, ?_⟩
      · simp only [page]
        exact consume_exact contents job.state exact.2.1 pending
      · simp [Job.buffer, Job.position]
        rfl
    · cases Except.ok.inj accepted
      refine ⟨exact.1, exact.2.1, ?_⟩
      rw [progress]
      rw [← joined]
      apply ByteArray.ext
      change ((job.buffer ++ part).data.map UInt8.toNat |>.map UInt8.ofNat) = (job.buffer ++ part).data
      simp only [Array.map_map, Function.comp_def, UInt8.ofNat_toNat, Array.map_id']
  · contradiction

theorem job_complete_exact (contents : ByteArray) (job : Job) (exact : job.Exact contents)
    (done : job.state.complete job.bytes = true) : job.state.digest = fingerprint contents := by
  rw [exact.1] at done
  exact complete_exact contents job.state exact.2.1 done

def Job.sameVersion (job : Job) (version : FileSystem.ReadVersion) : Bool :=
  decide (job.version = version)

theorem different_version_rejected (job : Job) (version : FileSystem.ReadVersion)
    (changed : job.version ≠ version) : job.sameVersion version = false := by
  simp [Job.sameVersion, changed]

def resumeJob (previous : Option Job) (version : FileSystem.ReadVersion) : Job :=
  match previous with
  | some previous => if previous.sameVersion version then previous else Job.start version
  | none => Job.start version

theorem resume_changed (previous : Job) (version : FileSystem.ReadVersion)
    (changed : previous.version ≠ version) : resumeJob (some previous) version = Job.start version := by
  simp [resumeJob, different_version_rejected _ _ changed]

/-- The OS adapter's version/content relationship is an explicit premise.
A matching version alone is not a theorem about filesystem contents. -/
theorem resume_exact (contents : ByteArray) (previous : Option Job)
    (version : FileSystem.ReadVersion) (size : version.bytes = contents.size)
    (cached : ∀ job, previous = some job → job.sameVersion version = true → job.Exact contents) :
    (resumeJob previous version).Exact contents := by
  cases previous with
  | none => exact job_start_exact contents version size
  | some job =>
    change (if job.sameVersion version then job else Job.start version).Exact contents
    split
    · rename_i unchanged
      exact cached job rfl unchanged
    · exact job_start_exact contents version size

def Job.result (job : Job) : Option Fingerprint :=
  if job.state.complete job.bytes && job.buffered.isEmpty then some job.state.digest else none

theorem partial_not_result (job : Job) (pending : job.state.complete job.bytes = false) :
    job.result = none := by simp [Job.result, pending]

theorem result_exact (contents : ByteArray) (job : Job) (exact : job.Exact contents)
    (result : Fingerprint) (returned : job.result = some result) :
    result = fingerprint contents := by
  unfold Job.result at returned
  split at returned
  · rename_i ready
    simp only [Bool.and_eq_true] at ready
    have complete := ready.1
    have same := Option.some.inj returned
    rw [← same]
    exact job_complete_exact contents job exact complete
  · contradiction

structure ReadSlice (budget : Nat) where
  job : Job
  attempts : Nat
  bound : attempts ≤ budget

/-- The actual short-read controller. A suspended read retains every prior
piece, including the fraction of a canonical page that is not hashed yet. -/
def piecesM [Monad m] (read : Job → m (Option ByteArray)) :
    (budget : Nat) → Job → m (Except String (ReadSlice budget))
  | 0, job => pure (.ok ⟨job, 0, by omega⟩)
  | budget + 1, job => do
    if job.result.isSome then return .ok ⟨job, 0, by omega⟩
    let some part ← read job | return .ok ⟨job, 1, by omega⟩
    match job.consume part with
    | .error message => return .error message
    | .ok next =>
      match ← piecesM read budget next with
      | .error message => pure (.error message)
      | .ok result => pure (.ok ⟨result.job, result.attempts + 1, by have := result.bound; omega⟩)

theorem pieces_bound (result : ReadSlice budget) : result.attempts ≤ budget := result.bound

theorem pieces_exact (contents : ByteArray) (read : Job → Option ByteArray)
    (correct : ∀ job part, job.Exact contents → read job = some part →
      part = contents.extract job.position (job.position + part.size))
    (budget : Nat) (job : Job) (exact : job.Exact contents) (result : ReadSlice budget)
    (completed : (piecesM (m := Id) (fun current => pure (read current)) budget job).run = .ok result) :
    result.job.Exact contents := by
  induction budget generalizing job with
  | zero => simp only [piecesM, Id.run_pure, Except.ok.injEq] at completed; cases completed; exact exact
  | succ budget ih =>
    cases done : job.result.isSome with
    | true => simp [piecesM, done] at completed; cases completed; exact exact
    | false =>
      cases found : read job with
      | none => simp [piecesM, done, found] at completed; cases completed; exact exact
      | some part =>
        cases consumed : job.consume part with
        | error message => simp [piecesM, done, found, consumed] at completed
        | ok next =>
          have nextExact := consume_bytes_exact contents job next part exact (correct job part exact found) consumed
          cases followed : (piecesM (m := Id) (fun current => pure (read current)) budget next).run with
          | error message => simp [piecesM, done, found, consumed, followed] at completed
          | ok page =>
            have valid := ih next nextExact page followed
            simp [piecesM, done, found, consumed, followed] at completed
            cases completed
            exact valid

/-- Reopen the path at the end of every slice to detect replacement as well
as in-place mutation. A rejected slice never replaces the last checkpoint. -/
def advanceFile (path : System.FilePath) (handle : FileSystem.ReadHandle)
    (job : Job) (deadline budget : Nat)
    (read : FileSystem.ReadHandle → UInt64 → USize → IO ByteArray := FileSystem.readPage) : IO Job := do
  unless job.valid && job.sameVersion (← FileSystem.readVersion handle) do
    throw (IO.userError "source fingerprint cursor version changed")
  let result ← IO.ofExcept (← piecesM (fun next => do
    if (← IO.monoMsNow) ≥ deadline then return none
    let count := next.target - next.buffered.size
    unless 0 < count && count ≤ pageBytes && next.position + count < 2 ^ 63 do
      throw (IO.userError "invalid source fingerprint read request")
    let part ← read handle next.position.toUInt64 count.toUSize
    pure (some part)) budget job)
  let after ← FileSystem.readVersion handle
  let current ← FileSystem.readVersion (← FileSystem.openRead path.toString)
  unless job.sameVersion after && job.sameVersion current do
    throw (IO.userError "source changed during fingerprint slice")
  pure result.job

end Eggshell.FreshnessStream
