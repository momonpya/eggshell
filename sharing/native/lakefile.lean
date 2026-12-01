import Lake
open Lake DSL
open System

package eggshellSharing where
  leanOptions := #[⟨`warningAsError, true⟩]

require eggshell from "../.."

lean_lib Sharing

@[default_target]
lean_exe eggshell_share where
  root := `Main

lean_exe native_tests where
  root := `NativeTests
