module
public import Init.System.IO

@[expose] public section
namespace Eggshell.OwnedProcess

@[extern "eggshell_interrupt_child"] private opaque interruptPid (pid : UInt32) (group : Bool) : IO Unit

/-- Interrupt blocked pipes even when the exclusively owned child is stopped.
    The owner keeps the kernel's PID reservation until it reaps the child. -/
opaque interrupt {cfg : IO.Process.StdioConfig} (child : IO.Process.Child cfg) : IO Unit :=
  interruptPid child.pid false

/-- Only the supervisor that spawned the child with setsid may interrupt its group. -/
opaque interruptGroup {cfg : IO.Process.StdioConfig} (child : IO.Process.Child cfg) : IO Unit :=
  interruptPid child.pid true

end Eggshell.OwnedProcess
