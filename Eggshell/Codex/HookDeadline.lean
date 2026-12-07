module

public import Init.System.IO

@[expose] public section

namespace Eggshell.HookDeadline

/-- Arm the one watchdog for this hook process before it starts ingress.
The first budget limits starting a reply. The second limits process lifetime. -/
@[extern "eggshell_arm_hook_deadline"]
opaque arm (replyMs exitMs : UInt64) (fallback : @& ByteArray) : IO Unit

/-- Whoever claims stdout excludes the other writer for this process. -/
@[extern "eggshell_claim_hook_output"]
opaque claim : IO Bool

end Eggshell.HookDeadline
