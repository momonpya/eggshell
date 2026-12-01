module

public import Eggshell.PluginModel
public import Eggshell.Sha256

@[expose] public section

namespace Eggshell.Plugin.HookReceipt
open Lean

/-- Diagnostic correlation only. This value grants no delivery authority. -/
structure Trace where
  session : String
  request : String
  started : Nat
  deriving ToJson, FromJson

def fromInput? (input : Json) : Option Trace := do
  let session ← (input.getObjValAs? String "session_id").toOption
  let request ← (input.getObjValAs? String "_eggshell_receipt").toOption
  let started ← (input.getObjValAs? Nat "_eggshell_started").toOption
  pure ⟨session, request, started⟩

def Trace.directory (trace : Trace) : IO System.FilePath := do
  let files ← sessionFiles trace.session
  let request ← IO.ofExcept (safeSession trace.request)
  pure (files.directory / "receipts" / request)

/-- One atomically published file per stage, so a killed process leaves an
unambiguous last stage. Separate processes never append to the same stream.
Failure is visible on stderr and cannot change native delivery decisions. -/
def record (trace : Option Trace) (stage : String)
    (fields : List (String × Json) := []) : IO Unit := do
  let some trace := trace | return
  try
    let stage ← IO.ofExcept (safeSession stage)
    let now ← IO.monoMsNow
    let record := Json.mkObj ([("request", toJson trace.request),
      ("session", toJson trace.session), ("stage", toJson stage),
      ("pid", toJson (← IO.Process.getPID).toNat),
      ("monotonic_ms", toJson now), ("elapsed_ms", toJson (now - trace.started))] ++ fields)
    writeJson ((← trace.directory) / (stage ++ ".json")) record
  catch error => IO.eprintln s!"Eggshell hook receipt unavailable at {stage}: {error}"

def measured (trace : Option Trace) (stage : String) (action : IO α) : IO α := do
  let started ← IO.monoMsNow
  record trace (stage ++ "-started")
  try
    let result ← action
    record trace (stage ++ "-finished") [("duration_ms", toJson ((← IO.monoMsNow) - started))]
    pure result
  catch error =>
    record trace (stage ++ "-failed") [("duration_ms", toJson ((← IO.monoMsNow) - started)),
      ("error", toJson error.toString)]
    throw error

/-- A transport diagnosis, distinct from semantic-search state or a completed
Work certificate. A valid `{}` is an intentionally quiet successful hook. -/
def replyStatus (wire : Option String) : String :=
  match wire with
  | none => "rpc-deadline"
  | some wire => match Json.parse wire with
    | .error _ => "rpc-invalid-json"
    | .ok reply => match (reply.getObjValAs? String "output").toOption with
      | none => if (reply.getObjVal? "error").isOk then "rpc-error" else "output-missing"
      | some text => match Json.parse text with
        | .ok (.obj _) => if text.trimAscii.toString == "{}" then "quiet" else "output"
        | _ => "output-invalid-json"

end Eggshell.Plugin.HookReceipt
