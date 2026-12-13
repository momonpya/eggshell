module

public import Eggshell.Codex.Paths
public import Eggshell.DB.Persistence
public import Eggshell.Util.Sha256

@[expose] public section

namespace Eggshell.MiniLM
open Lean

def model : String :=
  "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2"

def modelRepository : String := "qdrant/paraphrase-multilingual-MiniLM-L12-v2-onnx-Q"
def modelRevision : String := "faf4aa4225822f3bc6376869cb1164e8e3feedd0"

def modelFiles : Array (String × String) := #[
  ("config.json", "c8ec081fdad2df991bf5abbf18418fec7a5cdaa421f60ffb060a30040b8c376f"),
  ("model_optimized.onnx", "634d0f66c29dc934c8fa72b8a4fe91dd4d420a22f1d82a241058d4316e659a99"),
  ("special_tokens_map.json", "8c785abebea9ae3257b61681b4e6fd8365ceafde980c21970d001e834cf10835"),
  ("tokenizer.json", "fa685fc160bbdbab64058d4fc91b60e62d207e8dc60b9af5c002c5ab946ded00"),
  ("tokenizer_config.json", "0666eebf692422757e1dddf3c9fb1ded73ba3dc726c5828671fc89e45bf3609f")]

def requirements : String := include_str "../../../runtime/requirements.lock"
def requirementsSha256 : String := Sha256.hex requirements.toUTF8
def runtimeVersion : String := "venv-" ++ requirementsSha256

/-- Model loading is lazy; cached-vector scoring does not initialize MiniLM. -/
def embeddingSource : String :=
  s!"MODEL_NAME = {(toJson model).compress}\n" ++
  s!"MODEL_REVISION = {(toJson modelRevision).compress}\n" ++
  s!"MODEL_FILES = {(toJson modelFiles).compress}\n" ++
  s!"REQUIREMENTS_SHA256 = {(toJson requirementsSha256).compress}\n" ++
  include_str "../../../runtime/embedding.py"

/-- Process policy does not change the embedding or invalidate existing rows. -/
def offlineEnvironment : Array (String × Option String) :=
  #[("HF_HUB_DISABLE_TELEMETRY", some "1"), ("DO_NOT_TRACK", some "1"),
    ("HF_HUB_OFFLINE", some "1"), ("ORT_DISABLE_TELEMETRY", some "1")]

def localEncoder : String :=
  "import onnxruntime as _ort\n_ort.disable_telemetry_events()\n" ++ embeddingSource

def installationContract : String := Sha256.hex embeddingSource.toUTF8

structure Layout where
  support : System.FilePath
  runtime : System.FilePath
  provider : System.FilePath
  models : System.FilePath

def supportRoot (root : System.FilePath) : System.FilePath :=
  root / "share" / "eggshell" / "minilm"

def layout (root : System.FilePath) : Layout :=
  let support := supportRoot root
  {
    support
    runtime := support / runtimeVersion
    provider := support / "embedding.py"
    models := support / "models" / modelRevision
  }

def unixPython (layout : Layout) : System.FilePath :=
  layout.runtime / "bin" / "python"

def readyPath (layout : Layout) : System.FilePath := layout.runtime / "installed.json"

def installationRecord (report : Json) : Json :=
  Json.mkObj [("contract", toJson installationContract), ("runtime", report)]

def runtimePython? (layout : Layout) : IO (Option System.FilePath) := do
  let python := unixPython layout
  unless (← python.pathExists) && (← (readyPath layout).pathExists) do return none
  let record ← try pure (Json.parse (← IO.FS.readFile (readyPath layout))).toOption
    catch _ => pure none
  let contract := record.bind fun record => (record.getObjValAs? String "contract").toOption
  return if contract == some installationContract then some python else none

def checkedOutput (command : String) (arguments : Array String) : IO String := do
  let output ← IO.Process.output { cmd := command, args := arguments, env := offlineEnvironment }
  if output.exitCode != 0 then
    throw (IO.userError (if output.stderr.trimAscii.isEmpty then output.stdout
      else output.stderr))
  pure output.stdout

def supportedPython (command : String) : IO Bool := do
  try
    let script := "import platform,sys; sys.exit(not ((3,12) <= sys.version_info[:2] <= (3,14) and not (sys.platform == 'darwin' and platform.machine() == 'x86_64' and sys.version_info[:2] == (3,14))))"
    let output ← IO.Process.output { cmd := command, args := #["-I", "-c", script] }
    pure (output.exitCode == 0)
  catch _ => pure false

def systemPython : IO String := do
  for command in ["python3", "python3.14", "python3.13", "python3.12", "python"] do
    if ← supportedPython command then return command
  throw (IO.userError "CPU MiniLM requires Python 3.12–3.14 (3.12–3.13 on Intel macOS)")

def modelDigest (path : System.FilePath) : IO String := do
  let output ← if System.Platform.isOSX then checkedOutput "shasum" #["-a", "256", path.toString]
    else checkedOutput "sha256sum" #[path.toString]
  return (output.splitOn " ").headD ""

def prepareModel (paths : Layout) : IO Unit := do
  Persistence.rejectSymlinkAncestors paths.models
  Persistence.privateDirectory paths.models
  for (name, expected) in modelFiles do
    let target := paths.models / name
    Persistence.rejectSymlinkAncestors target
    if ← target.pathExists then
      if (← modelDigest target) == expected then continue
    let staging := paths.models / (name ++ ".part")
    let url := s!"https://huggingface.co/{modelRepository}/resolve/{modelRevision}/{name}"
    Persistence.rejectSymlinkAncestors staging
    if ← staging.pathExists then IO.FS.removeFile staging
    try
      let _ ← checkedOutput "curl" #["--proto", "=https", "--proto-redir", "=https",
        "--fail", "--silent", "--show-error", "--location", "--connect-timeout", "15",
        "--max-time", "180", "--max-filesize", "268435456", "--retry", "2",
        "--output", staging.toString, url]
      unless (← modelDigest staging) == expected do
        throw (IO.userError s!"downloaded MiniLM payload has the wrong SHA-256: {name}")
      IO.FS.rename staging target
    finally
      if ← staging.pathExists then IO.FS.removeFile staging

def install (root : System.FilePath) : IO Unit := do
  let paths := layout root
  Persistence.rejectSymlinkAncestors paths.support
  Persistence.privateDirectory paths.support
  Persistence.withLockWithin (paths.support / "install") 600000 do
    FileSystem.atomicExistingBytes paths.provider localEncoder.toUTF8
    if (← runtimePython? paths).isSome then return
    prepareModel paths
    let host ← systemPython
    Persistence.rejectSymlinkAncestors paths.runtime
    if ← paths.runtime.pathExists then IO.FS.removeDirAll paths.runtime
    let _ ← checkedOutput host #["-I", "-m", "venv", paths.runtime.toString]
    let lock := paths.runtime / "requirements.lock"
    FileSystem.atomicExistingBytes lock requirements.toUTF8
    let python := unixPython paths
    let _ ← checkedOutput python.toString #["-I", "-m", "pip", "--isolated", "install",
      "--index-url", "https://pypi.org/simple", "--no-cache-dir", "--disable-pip-version-check",
      "--require-hashes", "--only-binary=:all:", "-r", lock.toString]
    let lease := paths.support / "model-install.guard"
    let loaded ← checkedOutput python.toString #["-I", "-c", localEncoder, model,
      paths.models.toString, "4", lease.toString, "index", "--preload"]
    let report ← IO.ofExcept (Json.parse loaded)
    FileSystem.atomicExistingBytes (readyPath paths) (installationRecord report).compress.toUTF8

def command (root : System.FilePath) : IO (Option (List String)) := do
  let paths := layout root
  let some _ ← runtimePython? paths | pure none
  pure (some [(← IO.appPath).toString, "search-provider",
    "--model-cache", paths.models.toString,
    "--model", model,
    "--top-k", "8",
    "--threshold", "0.38",
    "--trace", ((← Paths.dataRoot) / "semantic" / "matcher-trace.jsonl").toString])

end Eggshell.MiniLM
