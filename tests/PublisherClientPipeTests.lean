import Eggshell.PluginCli

open Lean System Eggshell Eggshell.Plugin

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

/-- Capture a real client's stdout and stderr. The first keep starts the
publisher itself, so the test observes the pipe inherited at service startup. -/
def main (args : List String) : IO Unit := do
  let [binary, scratch] := args | throw (IO.userError "expected PRODUCT NEW-DIRECTORY")
  let product ← IO.FS.realPath (.mk binary)
  IO.FS.createDir (.mk scratch)
  let root ← IO.FS.realPath (.mk scratch)
  let dataDir := root / "private"
  let db := root / "work.egg"
  let session := "pipe-test"
  let sessionDir := dataDir / "sessions" / session
  IO.FS.createDirAll sessionDir
  let config := root / "config.toml"
  IO.FS.writeFile config ("default = \"work\"\n[eggs]\nproject = " ++
    (toJson db.toString).compress ++ "\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n")
  let pending : PendingTurn := {
    sessionId := session, turnId := "one", cwd := root.toString, prompt := "pipe question",
    profile := "work", semanticMatcher := none, read := [db.toString], write := some db.toString,
    handoffChars := 4096, projection := .automatic, finalMessage := some "pipe answer", closed := true}
  writeJson (sessionDir / "pending.json") pending
  let run := fun (arguments : Array String) => IO.Process.output {
    cmd := product.toString, args := arguments, cwd := some root,
    env := #[("EGGSHELL_DATA_ROOT",some dataDir.toString),("EGGSHELL_CONFIG",some config.toString),
      ("CODEX_THREAD_ID",some session)] }
  let keep ← IO.asTask (run #["egg","keep"]) .dedicated
  try
    let deadline := (← IO.monoMsNow) + 12000
    while !(← IO.hasFinished keep) do
      check ((← IO.monoMsNow) < deadline) "captured keep did not reach EOF with the publisher alive"
      IO.sleep 20
    let reply ← IO.ofExcept (← IO.wait keep)
    check (reply.exitCode == 0 && reply.stdout.startsWith "egg kept") s!"keep failed: {reply.stderr}"
    let stats ← run #["publication-control","stats"]
    check (stats.exitCode == 0 && (Json.parse stats.stdout).toOption.any (·.getObj?.isOk))
      "publisher did not serve a new client after keep returned"
    let graph ← Persistence.load db
    let expected ← IO.ofExcept (compile (.empty graph.authority) pending db.toString)
    check (!expected.transaction.stagedValues.isEmpty &&
      expected.transaction.stagedValues.all (graph.values.contains ·)) "published turn missing from the project"
  finally
    let stopped ← run #["publication-control","shutdown"]
    check (stopped.exitCode == 0) "could not shut down the test publisher"
