module

public import Eggshell.IndexedObservation
public import Eggshell.DB.IndexedEvidence

@[expose] public section
namespace Eggshell.Plugin.ObservationRequest
open Lean Storage DB

/-- A native context already contains this exact captured observation, whether
or not its search index has finished publishing. This key contains only the
receipt/binding metadata; it never hashes or serializes the response body. -/
def historyKey (receipt : ToolReceipt) (session turn cwd : String) : String :=
  "r:" ++ IndexedObservation.receiptBinding receipt session turn cwd ⟨session, cwd, none⟩

structure Prepared where
  name : String
  useId : String
  work : _root_.Unit → IO String
  evidence : Option IndexedEvidence.Deferred
  /-- Content-addressed receipt identity for persistent derived-result reuse.
  A custom deferred function without this binding is never cached. -/
  evidenceBinding : Option String

/-- Reuse the same compiled evidence across candidates and saturation passes.
Failed interpretation never populates the cache as an absent result. -/
def deferred (read : IO (Option String)) : IO IndexedEvidence.Deferred := do
  let cached ← IO.mkRef (none : Option (Option Matcher.Pattern))
  pure fun _ => do
    if let some result ← cached.get then return result
    let result := (← read).map (Matcher.compile LogicalText.logicalNormalizer)
    cached.set (some result)
    pure result

/-- Only small control fields are opened here. Captured invocation/evidence
fields remain separate capabilities. The bounded legacy Pattern interpreter
is temporary; oversized requested fields remain unresolved in their durable
receipt, not truncated, forgotten or presented as empty evidence. -/
def prepare (files : SessionFiles) (receipt : ToolReceipt) : IO Prepared := do
  match ← openToolReceipt files receipt (some 65536) with
  | .inline tool =>
    let evidence ← if tool.response.trimAscii.isEmpty then pure none else
      some <$> deferred (pure (some (canonicalJson tool.response)))
    pure ⟨tool.name, tool.useId, fun _ => pure (canonicalToolWork tool),
      evidence, if evidence.isSome then some receipt.id else none⟩
  | .captured name useId objects index =>
    let work := fun _ : _root_.Unit => do
      let input := (← index.read objects.store "tool_input" (some 65536)).getD .null
      pure (name ++ "\n" ++ input.compress)
    let evidence ← deferred do
      let response := (← index.read objects.store "tool_response" (some 65536)).getD .null
      pure (some response.compress)
    pure ⟨name, useId, work, some evidence, some receipt.id⟩

end Eggshell.Plugin.ObservationRequest
