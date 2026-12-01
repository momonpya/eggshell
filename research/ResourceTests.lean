module

public import Eggshell.Handoff

@[expose] public section
open Eggshell Lean

def require (valid : Bool) (message : String) : IO Unit :=
  unless valid do throw (IO.userError message)

/-- Metadata-only failure fixtures: do not allocate a large body, and do not
expand a compact shared DAG merely to find that its expansion is too large. -/
def main : IO Unit := do
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    let database := directory / "projection.egg"
    let first ← DB.PageMap.create database "projection-resource-test"
    let _ ← DB.PageMap.withWriter first fun writer => do
      let some atom := Persistence.Store.NodeFrame.check 0 .atom |
        throw (IO.userError "invalid atom fixture")
      Persistence.Store.putFrame writer 0 atom
      Persistence.Store.putChunks writer "body" 0 "x".toUTF8
      let some huge := Persistence.Store.NodeFrame.check 1 .atom |
        throw (IO.userError "invalid huge fixture")
      Persistence.Store.putFrame writer 1 huge
      -- Deliberately absent body chunks: an attempted hydration would fail.
      Persistence.Store.putNat writer "body:1" (1024 * 1024 * 1024)
      for index in [2:50] do
        let previous := if index == 2 then 0 else index - 1
        let some checked := Persistence.Store.NodeFrame.check index
            (.apply .all [(.semantic, previous), (.semantic, previous)]) |
          throw (IO.userError "invalid backward-only DAG fixture")
        Persistence.Store.putFrame writer index checked
    let snapshot ← DB.PageMap.pin database
    require (← Plugin.semanticProjectionFits snapshot 0) "small original Work was rejected"
    require (!(← Plugin.semanticProjectionFits snapshot 1)) "huge declared body was admitted"
    let started ← IO.monoMsNow
    require (!(← Plugin.semanticProjectionFits snapshot 49)) "exponential DAG expansion was admitted"
    require ((← IO.monoMsNow) - started < 1000) "metadata DAG check expanded its repeated references"
    IO.println "PASS: small Work, 1 GiB metadata without body hydration, compact exponential DAG without expansion"
  finally
    IO.FS.removeDirAll directory
