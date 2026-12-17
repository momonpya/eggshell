module

public import Eggshell.Hosts.Protocol
public import Eggshell.Codex.Install

@[expose] public section

namespace Eggshell.Hosts.Install
open Lean Eggshell.Plugin Eggshell.Hosts

def owner : String := "momonpya/eggshell-adapters-v1\n"
def openCodeSource : String := include_str "../../hosts/opencode/eggshell.mjs"
def piSource : String := include_str "../../hosts/pi/eggshell.ts"

def shellQuote (text : String) : String := "'" ++ text.replace "'" "'\\''" ++ "'"

def configPath : Host → String
  | .claude => ".claude/settings.json"
  | .gemini => ".gemini/settings.json"
  | .cursor => ".cursor/hooks.json"
  | .opencode => ".opencode/plugins/eggshell.js"
  | .pi => ".pi/extensions/eggshell.ts"
  | .agy => ".agents/hooks.json"

def isModuleHost (host : Host) : Bool :=
  host == .opencode || host == .pi

def readDocument (path : System.FilePath) : IO Json := do
  if !(← path.pathExists) then return Json.mkObj []
  let json ← IO.ofExcept (Json.parse (← IO.FS.readFile path))
  let _ ← IO.ofExcept json.getObj?
  pure json

def fields (document : Json) (key : String) : Except String Json := do
  match document.getObjVal? key with
  | .error _ => pure (Json.mkObj [])
  | .ok json => let _ ← json.getObj?; pure json

def arrayField (document : Json) (key : String) : Except String (Array Json) :=
  match document.getObjVal? key with
  | .error _ => .ok #[]
  | .ok json => json.getArr?

def eraseField (document : Json) (key : String) : Except String Json := do
  pure (Json.mkObj ((← document.getObj?).toList.filter (·.1 != key)))

def removeEntries (document entries : Json) : Except String Json := do
  let mut hooks ← fields document "hooks"
  for (event, entry) in (← entries.getObj?).toList do
    let current ← arrayField hooks event
    let kept := removeOwned [entry.compress] (current.toList.map Json.compress)
    if kept.isEmpty then hooks ← eraseField hooks event
    else hooks := hooks.setObjVal! event (.arr ((← kept.mapM Json.parse).toArray))
  if (← hooks.getObj?).isEmpty then eraseField document "hooks"
  else pure (document.setObjVal! "hooks" hooks)

def agyEntry (command : String) : Json :=
  let handler := Json.mkObj [("type", .str "command"), ("command", .str command), ("timeout", toJson (35 : Nat))]
  let grouped := Json.mkObj [("matcher", .str "*"), ("hooks", .arr #[handler])]
  Json.mkObj [
    ("SessionStart", .arr #[handler]),
    ("PreInvocation", .arr #[handler]),
    ("PreToolUse", .arr #[grouped]),
    ("PostToolUse", .arr #[grouped]),
    ("Stop", .arr #[handler])
  ]

def entries (host : Host) (command : String) : Json :=
  if host == .agy then agyEntry command
  else Json.mkObj ((events host).map fun (event, _) =>
    let handler := Json.mkObj ([("type", .str "command"), ("command", .str command),
      ("timeout", toJson (if host == .gemini then 35000 else 35 : Nat))] ++
      if host == .gemini then [("name", .str ("eggshell-" ++ event))] else [])
    (event, if host == .cursor then handler else Json.mkObj [("hooks", .arr #[handler])]))

def addEntries (document selected : Json) : Except String Json := do
  let mut hooks ← fields document "hooks"
  for (event, entry) in (← selected.getObj?).toList do
    let current ← arrayField hooks event
    hooks := hooks.setObjVal! event (.arr (current.push entry))
  pure (document.setObjVal! "hooks" hooks)

/-- A write-ahead receipt retains both versions until the project config is
    replaced. A crash between files cannot orphan the previous owned hooks. -/
def receiptHistory (receipt : Json) (fuel : Nat := 1024) : Except String (List Json) := do
  match fuel with
  | 0 => throw "adapter receipt nesting is excessive"
  | n + 1 =>
    match receipt.getObjVal? "previous" with
    | .error _ => pure [receipt]
    | .ok previous => pure (receipt :: (← receiptHistory previous n))

def atomicBytes (path : System.FilePath) (bytes : ByteArray) (executable := false) : IO Unit := do
  Persistence.rejectSymlinkAncestors path
  if let some parent := path.parent then IO.FS.createDirAll parent
  let temporary := System.FilePath.mk (path.toString ++ ".tmp-" ++ Blake3.hex (← IO.getRandomBytes 16))
  try
    IO.FS.writeBinFile temporary bytes
    IO.setAccessRights temporary { user := { read := true, write := true, execution := executable } }
    IO.FS.rename temporary path
  finally removeIfExists temporary

def writeDocument (path : System.FilePath) (value : Json) : IO Unit :=
  atomicBytes path (value.pretty ++ "\n").toUTF8

def fileUrl (path : System.FilePath) : String :=
  "file://" ++ String.ofList (path.toString.toUTF8.data.toList.flatMap fun byte =>
    if byte.toNat == 47 || byte.toNat == 45 || byte.toNat == 46 || byte.toNat == 95 ||
        (byte.toNat ≥ 48 && byte.toNat ≤ 57) || (byte.toNat ≥ 65 && byte.toNat ≤ 90) ||
        (byte.toNat ≥ 97 && byte.toNat ≤ 122) then [Char.ofNat byte.toNat]
    else ('%' :: (Blake3.hex (ByteArray.mk #[byte])).toList))

/-- Check that an existing managed binary actually supports unified `hook <host>`
    before pointing host configs at it, preventing silent hook failures against
    pre-unification runtimes while still avoiding silent downgrades. -/
def helpAdvertisesHost (stdout : String) (host : Host) : Bool :=
  (stdout.splitOn "\n").any fun line =>
    match line.splitOn "eggshell hook <" with
    | [_, rest] =>
        match rest.splitOn ">" with
        | list :: _ => (list.splitOn "|").contains host.name
        | _ => false
    | _ => false

def supportsHost (executable : System.FilePath) (host : Host) : IO Bool := do
  try
    let child ← IO.Process.spawn {
      cmd := executable.toString
      args := #["--help"]
      stdin := .null
      stdout := .piped
      stderr := .null }
    let deadline := (← IO.monoMsNow) + 3000
    let outTask ← IO.asTask child.stdout.readToEnd .dedicated
    let mut exitCode : Option UInt32 := none
    while (← IO.monoMsNow) < deadline do
      match ← child.tryWait with
      | some code => exitCode := some code; break
      | none => IO.sleep 10
    let some code := exitCode | do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      return false
    let stdout := (← IO.wait outTask).toOption.getD ""
    pure (code == 0 && helpAdvertisesHost stdout host)
  catch _ => pure false

/-- Locate the managed runtime executable without downgrading an already
    installed owned binary. Fails loudly if an older runtime lacks `hook <host>`,
    directing the user to run `eggshell install runtime`. -/
def ensureBinary (runtimeRoot : System.FilePath) (host : Host) : IO System.FilePath := do
  let layout := Eggshell.Install.Layout.at runtimeRoot
  Persistence.rejectSymlinkAncestors layout.executable
  let executable ← IO.appPath
  if ← layout.executable.pathExists then
    let marked ← if ← layout.payloadMarker.pathExists then
      pure ((← IO.FS.readFile layout.payloadMarker) == Eggshell.Install.ownerMarkerContents)
      else if ← layout.bootstrapMarker.pathExists then
        pure ((← IO.FS.readFile layout.bootstrapMarker) == Eggshell.Install.ownerMarkerContents)
      else pure false
    let same ← Eggshell.Install.sameFileContents layout.executable executable
    if !marked && !same then
      throw (IO.userError s!"refusing to replace unowned executable {layout.executable}")
    if !(← supportsHost layout.executable host) then
      throw (IO.userError s!"existing Eggshell runtime at {layout.executable} does not support host '{host.name}'; upgrade it first with `eggshell install runtime`")
    return layout.executable
  atomicBytes layout.executable (← IO.FS.readBinFile executable) true
  atomicBytes layout.bootstrapMarker Eggshell.Install.ownerMarkerContents.toUTF8
  atomicBytes layout.payloadMarker Eggshell.Install.ownerMarkerContents.toUTF8
  pure layout.executable

def run (host : Host) (project runtimeRoot : System.FilePath) (uninstall : Bool) : IO Json := do
  if !(← project.isDir) then throw (IO.userError "project directory does not exist")
  let project ← IO.FS.realPath project
  let support := runtimeRoot / "share" / "eggshell-adapters"
  let marker := support / ".owner"
  Persistence.rejectSymlinkAncestors support
  if ← support.pathExists then
    if !(← marker.pathExists) || (← IO.FS.readFile marker) != owner then
      throw (IO.userError "refusing to replace an unowned adapter directory")
  let config := project / configPath host
  Persistence.rejectSymlinkAncestors config
  let key := Sha256.hex (host.name ++ "\n" ++ config.toString).toUTF8
  let receiptPath := support / "receipts" / (key ++ ".json")
  let previous ← readDocument receiptPath
  let history ← IO.ofExcept (receiptHistory previous)
  let old ← if ← config.pathExists then some <$> IO.FS.readFile config else pure none
  let document ← if isModuleHost host then
      if old.isSome && !(history.any (fun receipt => old == optionalString receipt "contents")) then
        throw (IO.userError s!"refusing to replace an unowned {host.name} plugin")
      pure (Json.mkObj [])
    else if host == .agy then
      let document ← readDocument config
      match document.getObjVal? "eggshell" with
      | .error _ => pure document
      | .ok existing =>
          let owned := history.any fun receipt =>
            match receipt.getObjVal? "entry" with
            | .ok expected => expected.compress == existing.compress
            | .error _ => false
          if !owned then
            throw (IO.userError "refusing to replace an unowned Antigravity hook named eggshell")
          IO.ofExcept (eraseField document "eggshell")
    else
      let document ← readDocument config
      if host == .cursor && (document.getObjVal? "version").isOk && document.getObjValD "version" != toJson (1 : Nat) then
        throw (IO.userError "unsupported Cursor hooks schema version")
      history.foldlM (fun current receipt => do
        IO.ofExcept (removeEntries current (← IO.ofExcept (fields receipt "entries")))) document
  if uninstall then
    if !(← receiptPath.pathExists) then return Json.mkObj [("status", .str "not-installed")]
    if isModuleHost host then removeIfExists config
    else if host == .agy && (match document.getObj? with | .ok m => m.isEmpty | .error _ => false) then
      removeIfExists config
    else writeDocument config document
    removeIfExists receiptPath
    return Json.mkObj [("status", .str "removed"), ("memory", .str "preserved"), ("runtime", .str "preserved")]
  let installed ← ensureBinary runtimeRoot host
  let command := String.intercalate " " (["env", "EGGSHELL_PREFIX=" ++ runtimeRoot.toString,
    installed.toString, "hook", host.name].map shellQuote)
  Persistence.privateDirectory support
  atomicBytes marker owner.toUTF8
  atomicBytes (support / "opencode.mjs") openCodeSource.toUTF8
  atomicBytes (support / "pi.ts") piSource.toUTF8
  if host == .opencode then
    let contents := "// Eggshell project host.\nexport { Eggshell } from " ++
      (Json.str (fileUrl (support / "opencode.mjs"))).compress ++ ";\n"
    let receipt := Json.mkObj [("contents", .str contents)]
    writeDocument receiptPath (receipt.setObjVal! "previous" previous)
    atomicBytes config contents.toUTF8
    writeDocument receiptPath receipt
  else if host == .pi then
    let contents := "// Eggshell project host.\nexport { default } from " ++
      (Json.str (fileUrl (support / "pi.ts"))).compress ++ ";\n"
    let receipt := Json.mkObj [("contents", .str contents)]
    writeDocument receiptPath (receipt.setObjVal! "previous" previous)
    atomicBytes config contents.toUTF8
    writeDocument receiptPath receipt
  else if host == .agy then
    let selected := agyEntry command
    let final := document.setObjVal! "eggshell" selected
    let receipt := Json.mkObj [("entry", selected)]
    writeDocument receiptPath (receipt.setObjVal! "previous" previous)
    writeDocument config final
    writeDocument receiptPath receipt
  else
    let selected := entries host command
    let final ← IO.ofExcept (addEntries document selected)
    let final := if host == .cursor then final.setObjVal! "version" (toJson (1 : Nat)) else final
    let receipt := Json.mkObj [("entries", selected)]
    writeDocument receiptPath (receipt.setObjVal! "previous" previous)
    writeDocument config final
    writeDocument receiptPath receipt
  return Json.mkObj [("status", .str "configured"), ("client", .str host.name), ("config", .str config.toString)]

def resolvePath (base path : System.FilePath) : IO System.FilePath := do
  let combined := if path.isAbsolute then path else base / path
  if ← combined.pathExists then IO.FS.realPath combined
  else pure combined.normalize

def command (host : Host) (args : List String) (defaultRemove : Bool := false) : IO UInt32 := do
  let rec options (project runtimeRoot : System.FilePath) (remove : Bool) : List String → Except String _
    | [] => .ok (project, runtimeRoot, remove)
    | "--project" :: path :: rest => options (.mk path) runtimeRoot remove rest
    | "--prefix" :: path :: rest => options project (.mk path) remove rest
    | "--uninstall" :: rest => options project runtimeRoot true rest
    | _ => .error "expected --project PATH, --prefix PATH, or --uninstall"
  let cwd ← IO.currentDir
  let (rawProject, rawRuntimeRoot, remove) ← IO.ofExcept (options cwd (← Paths.installRoot) defaultRemove args)
  let project ← resolvePath cwd rawProject
  let runtimeRoot ← resolvePath cwd rawRuntimeRoot
  if !project.isAbsolute || !runtimeRoot.isAbsolute then
    throw (IO.userError "project and runtimeRoot must resolve to absolute paths")
  -- Create runtimeRoot/share without tightening permissions on shared directories like ~/.local;
  -- keep the lock file private without pre-creating the owned support directory.
  let shareDir := runtimeRoot / "share"
  IO.FS.createDirAll shareDir
  let lockPath := shareDir / ".eggshell-adapter-install.lock"
  let lock ← IO.FS.Handle.mk lockPath .append
  Persistence.privateFile lockPath
  lock.lock
  try
    IO.println (← run host project runtimeRoot remove).pretty
    pure 0
  finally lock.unlock

end Eggshell.Hosts.Install
