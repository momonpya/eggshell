import Eggshell.Worker

open Lean Eggshell Eggshell.Plugin Eggshell.Plugin.Worker

private def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def checkFrames (frames : List SearchFrame) (policy : SearchPolicy)
    (cutoff : Nat) (success : Bool) : IO Nat := IO.FS.withTempFile fun output path => do
  for frame in frames do output.putStrLn (toJson frame).compress
  output.flush
  let window ← Std.Mutex.new cutoff
  let ok ← IO.FS.withFile path .read fun input => do
    try return (← readSearchReply input policy window) == Json.null
    catch _ => return false
  require (ok == success) s!"unexpected acceptance: {toJson frames}"
  window.atomically get

/-- A blocked reader must leave the manager free to enforce the shorter window. -/
private def stuck (policy : SearchPolicy) : IO Unit := do
  let child ← IO.Process.spawn {cmd := "/bin/cat", stdin := .piped, stdout := .piped}
  try
    let window ← Std.Mutex.new policy.identity.deadline
    let cutoff := (← IO.monoMsNow) + 120
    child.stdin.putStrLn (toJson (SearchFrame.focus policy.identity cutoff)).compress
    child.stdin.flush
    let reader ← IO.asTask (readSearchReply child.stdout policy window) .dedicated
    let result ← awaitSearch reader window
    let now ← IO.monoMsNow
    require (result.isNone && (← window.atomically get) == cutoff &&
      cutoff ≤ now && now < policy.identity.deadline) "stuck focus escaped its cutoff"
    child.kill
    require (← IO.wait reader).isOk.not "killed reader accepted incomplete frames"
  finally
    try child.kill catch _ => pure ()
    discard <| child.wait

def main : IO Unit := do
  let now ← IO.monoMsNow
  let id : SearchIdentity := ⟨"turn", 4, now+10000, some "test"⟩
  let policy : SearchPolicy := {identity := id, finishReady := true}
  let initial := now+5000
  let budget := now+2500
  let ready := SearchFrame.ready id
  let beginFocus := SearchFrame.focus id budget
  let endFocus := SearchFrame.focused id
  let reply := SearchFrame.reply id none
  require ((← checkFrames [ready,beginFocus,endFocus,reply] policy initial true) == id.deadline)
    "focus changed the approved delivery deadline"
  require ((← checkFrames [beginFocus,endFocus,reply] policy initial true) == initial)
    "focus extended a request without ready"
  discard <| checkFrames [ready,beginFocus,endFocus,beginFocus,endFocus,reply] policy initial true
  for bad in [[ready,ready,reply], [beginFocus,beginFocus,reply], [beginFocus,reply],
      [endFocus,reply], [beginFocus,ready,reply], [.focus {id with epoch := 5} budget,reply],
      [beginFocus,.focused {id with turn := "other"},reply], [.focus id now,reply]] do
    discard <| checkFrames bad policy initial false
  stuck policy
  IO.println "Valid deadlines restored, malformed frames rejected, blocked worker timed out."
