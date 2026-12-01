module

public import Eggshell.Storage.JsonStream
public import Eggshell.DB.JsonText
public import tests.ResourceGuard
public meta import Lean

public section
namespace JsonStreamTests
open Lean Eggshell Eggshell.Storage

run_meta do
  for name in #[``ByteWriter.consume_exact, ``ByteWriter.consume_progress,
      ``JsonStream.decimalPlaces_bound, ``JsonStream.decimalPlaces_reconstruct,
      ``JsonStream.newest_position, ``JsonStream.newest_associative, ``JsonStream.newest_last] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def normalized (source target : ObjectStore) (raw : String) : IO String := do
  TestResources.requireFixture raw.utf8ByteSize 256
  let input ← DB.putBytes source raw.toUTF8
  let result ← JsonStream.normalize source target input ⟨0, input.bytes⟩
  let expected := (← IO.ofExcept (Json.parse raw)).compress
  let actual ← DB.readRange target result 0 result.bytes
  require (actual == expected.toUTF8) s!"stream/native JSON mismatch: {raw.take 120}\nexpected: {expected.take 140}\nactual: {(String.fromUTF8! actual).take 140}"
  let canonical ← DB.putBytes target expected.toUTF8
  require (result == canonical) "output fragmentation changed canonical content address"
  pure expected

def run (directory : System.FilePath) : IO Unit := do
  let source : Objects := ⟨directory / "source", 257⟩
  let target : Objects := ⟨directory / "target", 4096⟩
  let maxWrite ← IO.mkRef 0
  let bounded : ObjectStore := {target.store with put := fun object => do
    if let .data bytes := object then
      maxWrite.modify (max bytes.size)
      require (bytes.size ≤ 4096) "unbounded output block"
    target.put object }
  for raw in ["null", " true ", "false", "0", "-0", "1.00", "-100.0200", "1e3", "1e-3",
      "0e-100", "-0.00e100", "1000000e-3", "1.23e12", "1.23e-12", "1234567890e-20",
      "0.000000000001", "-9.000e-22", "1.00e+2", "1e4096", "100000000000000000000000000.5",
      "\"a\\tb\\b\\f\\r\\n\\\"\\\\/\\u0000時計\\ud83d\\ude00\\ud800x\\udc00\"",
      "[]", "{}", "[1, {\"z\":2,\"a\":1}, [false, null]]",
      "{\"z\":0,\"a\":1,\"z\":{\"b\":1,\"a\":2},\"\\u0061\":3}",
      "{\"😀\":1,\"\uE000\":2,\"時計\":3,\"a\":4,\"\":5}"] do
    let _ ← normalized source.store bounded raw
  IO.println "PASS streamed JSON: native decimals, Unicode escapes, containers, key order and duplicate overwrite"

  let long := String.ofList (List.replicate 8191 'x') ++ "時計\n\t😀"
  let key := String.ofList (List.replicate 4100 'k')
  let raw := "{\"z\":" ++ (Json.str long).compress ++ "," ++ (Json.str (key ++ "b")).compress ++
    ":1," ++ (Json.str (key ++ "a")).compress ++ ":2," ++ (Json.str (key ++ "b")).compress ++ ":3}"
  let _ ← normalized source.store bounded raw
  let members := (List.range 32).reverse.map fun n => s!"\"key{n}\":[{n},false]"
  let _ ← normalized source.store bounded ("{" ++ String.intercalate "," members ++ "}")
  let depth := 96
  let nested := String.ofList (List.replicate depth '[') ++ "123.000" ++ String.ofList (List.replicate depth ']')
  let _ ← normalized source.store bounded nested
  require ((← maxWrite.get) == 4096) "fixture did not exercise full output blocks"
  IO.println "PASS external key merge, long body/key chunks, 96 nested containers and canonical block identities"

  for raw in ["[1,]", "{\"a\":1,}", "01", "1e", "1.", "true false", "[}", "\"bad\ntext\"", ""] do
    let input ← DB.putBytes source.store raw.toUTF8
    let rejected ← try
      let _ ← JsonStream.normalize source.store bounded input ⟨0, input.bytes⟩
      pure false
    catch _ => pure true
    require rejected s!"invalid JSON accepted: {raw}"
  let containing := "{\"x\":\"\\ud800\",\"y\":\"\\udc00\"}"
  let original ← DB.putBytes source.store containing.toUTF8
  let index ← JsonFields.scan source.store original ["x"]
  let some (_, some span) := index.fields.head? | throw (IO.userError "missing selected field")
  let selected ← JsonStream.normalize source.store bounded original span
  require ((← DB.readRange bounded selected 0 selected.bytes) == (Json.str "�").compress.toUTF8)
    "range decoder consumed outside the selected JSON value"
  IO.println "PASS full syntax rejection and strict selected-range boundary"

def textResume (directory : System.FilePath) : IO Unit := do
  let source : Objects := ⟨directory / "captured-text", 257⟩
  let target := directory / "text.db"
  let raws := ["\"\"", "\"plain text\"",
    "\"a\\tb\\b\\f\\r\\n\\\"\\\\/\\u0000時計\\ud83d\\ude00\\ud800x\\udc00\"",
    (Json.str (String.ofList (List.replicate 4100 'x') ++ "時計\n😀")).compress]
  for (raw, n) in raws.zipIdx do
    TestResources.requireFixture raw.utf8ByteSize 256
    let ref ← DB.putBytes source.store raw.toUTF8
    let span : JsonFields.Span := ⟨0, ref.bytes⟩
    let expected ← IO.ofExcept (Json.parse raw >>= Json.getStr?)
    DB.Database.withOpen target fun db => do
      let result ← DB.JsonText.materialize db s!"text-{n}" (pure (source.store, ref, span)) 128
      require ((← DB.readRange db.objects.store result 0 result.bytes) == expected.toUTF8)
        "resumable text differs from the full JSON string decoder"
      require (result == (← DB.putBytes db.objects.store expected.toUTF8))
        "text checkpoints changed canonical chunk identity"
      let repeated ← DB.JsonText.materialize db s!"text-{n}"
        (throw (IO.userError "completed text reopened its capture"))
      require (repeated == result) "completed text replay changed its payload"
  IO.println "PASS native final text: empty, escaped, Unicode and paged text match full JSON decoding and canonical payloads"

  let raw := "\"" ++ String.ofList (List.replicate 4300 'x') ++
    "\\ud83d\\ude00\\n" ++ String.ofList (List.replicate 200 'y') ++ "\""
  let ref ← DB.putBytes source.store raw.toUTF8
  let span : JsonFields.Span := ⟨0, ref.bytes⟩
  let binding := "interrupted-final"
  let interrupted ← IO.mkRef false
  let position ← IO.mkRef 0
  DB.Database.withOpen target fun db => do
    try
      let _ ← DB.JsonText.materialize db binding (pure (source.store, ref, span)) 128 fun saved => do
        if let .pending cursor := saved then
          -- Skip the full block so the saved cursor also contains a partial
          -- output buffer and escaped-input/output positions are distinct.
          if cursor.buffer.bytes > 0 then
            interrupted.set true
            position.set cursor.offset
            throw (IO.userError "interrupt after durable text prefix")
      require false "text interruption did not run"
    catch error => unless ← interrupted.get do throw error
  DB.Database.withOpen target fun db => do
    let some previous ← db.progress (DB.JsonText.progressKey binding) |
      throw (IO.userError "interrupted text has no durable cursor")
    let .pending cursor ← DB.JsonText.readSaved db.objects.store binding previous |
      throw (IO.userError "interrupted text was declared complete")
    require (cursor.offset == (← position.get) && cursor.written > 4096 && cursor.buffer.bytes > 0)
      "reopen lost the partial decoded prefix"
    let rejected ← try
      let _ ← DB.JsonText.materialize db binding (pure (source.store, ref, ⟨1, ref.bytes⟩)) 128
      pure false
    catch _ => pure true
    require (rejected && (← db.progress (DB.JsonText.progressKey binding)) == some previous)
      "mismatched text range replaced its known checkpoint"
    let bindingRejected ← try
      let _ ← DB.JsonText.readSaved db.objects.store "another-final" previous
      pure false
    catch _ => pure true
    require bindingRejected "text checkpoint accepted another input binding"
    let result ← DB.JsonText.materialize db binding (pure (source.store, ref, span)) 128 fun saved => do
      if let .pending next := saved then
        require (next.offset > cursor.offset) "resumed text repeated its saved prefix"
    let expected ← IO.ofExcept (Json.parse raw >>= Json.getStr?)
    require (result == (← DB.putBytes db.objects.store expected.toUTF8))
      "resumed text lost or duplicated decoded bytes"
  IO.println "PASS native final text: durable partial buffer, reopen, range/binding rejection and exact resumed bytes"

  for (raw, n) in ["\"unterminated", "\"x\"trailing", "\"bad\\q\"", "123"].zipIdx do
    let ref ← DB.putBytes source.store raw.toUTF8
    DB.Database.withOpen target fun db => do
      let rejected ← try
        let _ ← DB.JsonText.materialize db s!"bad-{n}" (pure (source.store, ref, ⟨0, ref.bytes⟩))
        pure false
      catch _ => pure true
      require rejected "invalid final text was published as complete"
  IO.println "PASS native final text: malformed and out-of-range strings cannot complete"

end JsonStreamTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 65536 256
  let directory := (← IO.FS.realPath "/tmp") / s!"eggshell-json-stream-{← IO.Process.getPID}"
  try
    JsonStreamTests.run directory
    JsonStreamTests.textResume directory
    pure 0
  finally
    if ← directory.pathExists then IO.FS.removeDirAll directory
