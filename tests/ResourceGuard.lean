module

public import Std

@[expose] public section
namespace Eggshell.TestResources

def directFixture (bytes rows : Nat) : Bool := bytes ≤ 65536 && rows ≤ 256

def isolated (limit swap : Nat) (members : List Nat) (pid : Nat) : Bool :=
  0 < limit && limit ≤ 1073741824 && swap == 0 && members == [pid]

theorem isolation_has_memory_limit {limit swap pid : Nat} {members : List Nat}
    (accepted : isolated limit swap members pid = true) :
    0 < limit ∧ limit ≤ 1073741824 ∧ swap = 0 ∧ members = [pid] := by
  simpa [isolated, and_assoc] using accepted

/-- Large fixtures require a dedicated Linux cgroup with a kernel memory cap
and no swap. This is a test-launch guard, not a product data/client limit.
The OS enforces the cap for descendants too; RSS polling is not used as a cap.
On macOS run large fixtures inside a resource-limited Linux VM/container. -/
def requireFixture (bytes : Nat) (rows : Nat := 0) : IO Unit := do
  if directFixture bytes rows then return
  let refusal := "Large fixtures require a dedicated cgroup v2 with memory.max <= 1 GiB and memory.swap.max = 0; no fixture was allocated."
  unless ← (System.FilePath.mk "/proc/self/cgroup").pathExists do throw (IO.userError refusal)
  let membership ← IO.FS.readFile "/proc/self/cgroup"
  let some entry := (membership.splitOn "\n").find? (·.startsWith "0::/") |
    throw (IO.userError refusal)
  let relative := (entry.drop 4).copy
  unless !(relative.splitOn "/").contains ".." do throw (IO.userError refusal)
  let directory := System.FilePath.mk "/sys/fs/cgroup" / relative
  let some limit := (← IO.FS.readFile (directory / "memory.max")).trimAscii.toString.toNat? |
    throw (IO.userError refusal)
  let some swap := (← IO.FS.readFile (directory / "memory.swap.max")).trimAscii.toString.toNat? |
    throw (IO.userError refusal)
  let processes := (← IO.FS.readFile (directory / "cgroup.procs")).splitOn "\n"
    |>.filter (!·.isEmpty)
  let members ← IO.ofExcept (processes.mapM fun text =>
    match text.toNat? with
    | some pid => Except.ok pid
    | none => Except.error "invalid cgroup process membership")
  unless isolated limit swap members (← IO.Process.getPID).toNat do throw (IO.userError refusal)

end Eggshell.TestResources
