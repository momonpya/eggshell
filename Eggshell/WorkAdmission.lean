module

public import Eggshell.FileSystem
public import Eggshell.Paths

@[expose] public section
namespace Eggshell.Plugin.WorkAdmission

/-- Execution lanes, not client/session quotas. Saving remains independently
admissible while all foreground search lanes are occupied. -/
inductive Role where
  | search | save
  deriving DecidableEq, BEq, Repr

def Role.parse : String → Except String Role
  | "search" => .ok .search
  | "save" => .ok .save
  | _ => .error "unknown worker role"

structure Ticket where
  role : Role
  slot : Fin 2
  deriving DecidableEq, BEq, Repr

def Ticket.number (ticket : Ticket) : Nat :=
  (match ticket.role with | .search => 0 | .save => 2) + ticket.slot.val

theorem ticket_bounded (ticket : Ticket) : ticket.number < 4 := by
  have bound := ticket.slot.isLt
  cases role : ticket.role <;> simp only [Ticket.number, role] <;> omega

theorem ticket_injective (left right : Ticket) (same : left.number = right.number) : left = right := by
  rcases left with ⟨leftRole, left, leftBound⟩
  rcases right with ⟨rightRole, right, rightBound⟩
  cases leftRole <;> cases rightRole <;> simp only [Ticket.number] at same <;>
    (try omega) <;> congr <;> omega

/-- The OS supplies distinct exclusive holders. This finite-slot theorem
bounds active heavy jobs across every session in that admission domain. It
does not claim a bound on bootstrap/manager processes or per-job heap usage. -/
theorem active_jobs_bounded (tickets : List Ticket)
    (exclusive : (tickets.map Ticket.number).Nodup) : tickets.length ≤ 4 := by
  have subset : tickets.map Ticket.number ⊆ List.range 4 := by
    intro number member
    obtain ⟨ticket, _, rfl⟩ := List.mem_map.mp member
    exact List.mem_range.mpr (ticket_bounded ticket)
  simpa using exclusive.length_le_of_subset subset

def root : IO System.FilePath := do
  match ← Paths.absoluteEnvironment "EGGSHELL_RESOURCE_ROOT" with
  | some path => pure path
  | none => pure ((← Paths.home) / ".cache" / "eggshell" / "resources")

def path (root : System.FilePath) (ticket : Ticket) (launch : Bool) : System.FilePath :=
  root / s!"worker-{ticket.number}.{if launch then "launch" else "active"}.lock"

/-- Guards are never removed/replaced. A non-waiting OS lock is released by
descriptor lifetime on process death; no PID, stale lease timeout or queue. -/
def withGuard (path : System.FilePath) (action : IO α) : IO (Option α) := do
  if (← FileSystem.symlinkMetadata? path).isNone then FileSystem.immutableBytes path ByteArray.empty
  let handle ← FileSystem.openRead path.toString
  unless ← FileSystem.tryReadLock handle true do return none
  try pure (some (← action))
  finally FileSystem.unlockRead handle

def choices (role : Role) : List Ticket := [⟨role, 0⟩, ⟨role, 1⟩]

/-- Reserve before spawning. The child independently owns the active guard,
so a dying supervisor cannot release a still-running child's execution slot.
A child from an interrupted launch must also win that same active guard. -/
def withLaunch (root : System.FilePath) (role : Role) (action : Ticket → IO α) : IO (Option α) := do
  for ticket in choices role do
    let result ← withGuard (path root ticket true) do
      let free ← withGuard (path root ticket false) (pure ())
      if free.isNone then return none
      some <$> action ticket
    if let some (some result) := result then return some result
  pure none

def withActive (root : System.FilePath) (ticket : Ticket) (action : IO α) : IO (Option α) :=
  withGuard (path root ticket false) action

/-- Standalone worker invocations use the same execution domain. The supplied
slot is only a nomination, never authority to bypass the exclusive guard. -/
def withWorker (role : Role) (slot : Option (Fin 2)) (action : IO α) : IO (Option α) := do
  let root ← root
  for ticket in slot.map (fun slot => [⟨role, slot⟩]) |>.getD (choices role) do
    if let some result ← withActive root ticket action then return some result
  pure none

end Eggshell.Plugin.WorkAdmission
