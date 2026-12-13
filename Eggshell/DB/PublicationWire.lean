module

public import Eggshell.DB.NativePublication
public import Eggshell.Codex.DaemonWire
public import Eggshell.Util.Sha256

@[expose] public section

namespace Eggshell.Plugin.Publication
open Lean DB Synapses

inductive Timing where
  | interval (value : NativePublication.Interval)
  | awaiting
  | unavailable
  deriving ToJson, FromJson

/-- Only original graph inputs and their query-free intervals cross the wire.
`work` is the historical Work being stored, not a retrieval query/cache entry.
No private Journal.Entry, Knowledge, delivery claims or encoder state is sent. -/
structure Capsule where
  session : String
  turn : String
  cwd : String
  work : String
  tools : Array ToolEvent
  finalMessage : Option String
  checkpoint : Bool
  timing : Array Timing
  deriving ToJson, FromJson

def Capsule.ofPrepared (request : NativePublication.Prepared) : Capsule := {
  session := request.pending.sessionId,turn := request.pending.turnId,cwd := request.pending.cwd
  work := request.pending.prompt,tools := request.pending.tools.toArray
  finalMessage := request.pending.finalMessage,checkpoint := request.checkpoint
  timing := request.items.map fun item => match item.evidence with
    | .timed first last _ => .interval ⟨first.clock.domain,first.clock.nanos,last.clock.nanos,last.receivedUnixMs⟩
    | .stored origin _ => .interval ⟨origin.domain,origin.started,origin.finished,origin.receivedUnixMs⟩
    | .observed interval _ => .interval interval
    | .awaiting => .awaiting
    | .unavailable => .unavailable }

def Capsule.pending (capsule : Capsule) (target : System.FilePath) : PendingTurn := {
  sessionId := capsule.session,turnId := capsule.turn,cwd := capsule.cwd,prompt := capsule.work
  profile := "publisher",semanticMatcher := none,read := [],write := some target.toString
  handoffChars := 0,projection := .none,tools := capsule.tools.toList,finalMessage := capsule.finalMessage }

theorem pending_preserves_originals (request : NativePublication.Prepared) (target : System.FilePath) :
    observedRoots ((Capsule.ofPrepared request).pending target) = observedRoots request.pending := by
  simp [Capsule.ofPrepared, Capsule.pending, observedRoots]

def Capsule.prepare (capsule : Capsule) (target : System.FilePath) (identity : String) : Except String NativePublication.Prepared := do
  unless !capsule.session.isEmpty && !capsule.turn.isEmpty && capsule.tools.size == capsule.timing.size do
    throw "invalid native publication capsule"
  unless (capsule.tools.map (·.useId)).toList.Pairwise (· != ·) do
    throw "duplicate native occurrence in publication capsule"
  let pending := capsule.pending target
  let items ← (capsule.tools.zip capsule.timing).mapM fun (tool,timing) => do
    let occurrence : Occurrence := ⟨capsule.session,capsule.turn,tool.useId⟩
    unless occurrence.valid && !tool.name.isEmpty do throw "invalid native tool identity"
    let evidence ← match timing with
      | .interval value =>
          if valid : value.valid = true then pure (.observed value valid)
          else throw "invalid observed native interval"
      | .awaiting => pure .awaiting
      | .unavailable => pure .unavailable
    return ({tool,occurrence,evidence} : NativePublication.Item)
  if matching : NativePublication.matchesPending pending items = true then
    return ⟨pending,target.normalize,some identity,capsule.checkpoint,items,matching,.direct⟩
  else throw "native capsule changed its original observations"

def Capsule.range (c : Capsule) (first last : Nat) : Capsule :=
  { c with tools := c.tools.extract first last, timing := c.timing.extract first last, finalMessage := none, checkpoint := true }

/-- Substituting digests affects neither Work nor the source footprint. These
digests are only used to check references and never become observations. -/
def Capsule.references (c : Capsule) : Capsule :=
  {c with tools := c.tools.map fun t => {t with response := Blake3.hex (Blake3.digest "eggshell.original".toUTF8 [t.response.toUTF8])}}

def Capsule.stamp (c : Capsule) : ByteArray :=
  Blake3.digest "eggshell.fragment.references".toUTF8 [(toJson c).compress.toUTF8]

inductive Transfer where
  | direct
  | fragment
  | completion (acknowledged : Array (String × Nat))
  deriving ToJson, FromJson

def Transfer.kind : Transfer → String
  | .direct => "publish"
  | .fragment => "publish-originals"
  | .completion _ => "publish-completion"

def Transfer.payload (transfer : Transfer) (database : String) (capsule : Capsule) : Json :=
  Json.mkObj [("database",toJson database), ("transfer",toJson transfer), ("capsule",toJson capsule)]

def Transfer.key (transfer : Transfer) (database : String) (capsule : Capsule) : String :=
  let bytes := (toJson capsule).compress.toUTF8
  let body := match transfer with
    | .direct => [database.toUTF8, bytes]
    | _ => [database.toUTF8, (toJson transfer).compress.toUTF8, bytes]
  Blake3.hex (Blake3.digest "project-publication".toUTF8 body)

/-- Check every fragment against a single project snapshot. No body expansion
or reconstruction from an untrusted client-side path occurs at completion. -/
def Transfer.check (transfer : Transfer) (capsule : Capsule) (snapshot : PageMap.Snapshot) :
    IO NativePublication.Transfer := do
  match transfer with
  | .direct => return .direct
  | .fragment =>
    unless capsule.checkpoint && capsule.finalMessage.isNone && !capsule.tools.isEmpty do
      throw (IO.userError "invalid original fragment")
    return .fragment capsule.references.stamp
  | .completion acks =>
    unless !acks.isEmpty && !capsule.checkpoint do throw (IO.userError "empty completion")
    let mut first := 0
    for (key, count) in acks do
      unless Synapses.digest key && count > 0 && first+count ≤ capsule.tools.size do
        throw (IO.userError "invalid fragment reference")
      let part := capsule.range first (first+count)
      unless (← snapshot.get (NativePublication.acknowledgementKey key)) == some part.stamp do
        throw (IO.userError "missing or mismatched original publication")
      first := first+count
    unless first == capsule.tools.size do throw (IO.userError "incomplete original publication")
    return .completion

structure Project where
  database : String
  capability : String
  deriving ToJson, FromJson

def Project.valid (project : Project) : Bool :=
  digest project.database && digest project.capability

/-- Stored in the caller's private data root. The port refers to loopback
    on this client, including when reached through an authenticated tunnel. -/
structure Route where
  port : Nat
  project : Project
  deriving ToJson, FromJson

def Route.matches (route : Route) (database : String) : Bool :=
  route.project.valid && route.project.database == database && (0 < route.port && route.port ≤ 65535)

theorem route_matches_database {route : Route} {database : String}
    (checked : route.matches database = true) : route.project.database = database := by
  simp [Route.matches, Bool.and_eq_true, beq_iff_eq] at checked
  exact checked.1.2

structure HostedProject where
  directory : String
  workspace : String
  grant : Project
  deriving ToJson, FromJson

structure Host where
  port : Nat
  projects : Array HostedProject
  deriving ToJson, FromJson

structure Challenge where
  nonce : String
  proof : String
  deriving ToJson, FromJson

/-- The two nonces bind each proof to one connection. Distinct labels bind
    the proof to the challenge, request, or durable reply. -/
def projectProof (project : Project) (label first second body : String) : String :=
  Blake3.hex (Sha256.hmac project.capability.toUTF8
    (toJson (label, project.database, first, second, body)).compress.toUTF8)

def checkProof (expected supplied : String) : Bool := Id.run do
  let expected := expected.toUTF8
  let supplied := supplied.toUTF8
  if expected.size != supplied.size then return false
  let mut difference : UInt8 := 0
  for index in [:expected.size] do
    difference := difference ||| (expected[index]! ^^^ supplied[index]!)
  return difference == 0

def directory : IO System.FilePath := do
  let root := (← Paths.dataRoot) / "publisher"
  FileSystem.rejectSymlinkAncestors root
  FileSystem.privateDirectory root
  return root

/-- The server holds this inode exclusively while it owns the service. A
client may remove stale connection metadata only with a shared lease held. -/
def serviceLease (root : System.FilePath) : IO FileSystem.ReadHandle := do
  let path := root / "service.guard"
  FileSystem.openEmptyLock path

def endpointAt? (root : System.FilePath) : IO (Option Daemon.Endpoint) :=
  readJson? (root / "endpoint.json") []

def generation : IO String := do Daemon.executableGeneration (← IO.appPath)

def maxClients : Nat := 128
def maxResidentBytes : Nat := 64*1024*1024
def maxBudgetMs : Nat := 28000

end Eggshell.Plugin.Publication
