import Eggshell.Retrieval.SearchProvider

namespace Eggshell.Research.RegionSimilarity
open Lean System

structure Passage where
  first : Nat
  last : Nat
  text : String

def Passage.key (r : Passage) : String :=
  Sha256.hex (toJson (r.first,r.last,Sha256.hex r.text.toUTF8)).compress.toUTF8

private abbrev PipeEncoder := IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }

private def request (child : PipeEncoder) (input : Json) : IO Json := do
  child.stdin.putStrLn input.compress
  child.stdin.flush
  let response ← IO.ofExcept (Json.parse (← child.stdout.getLine))
  if let .ok e := response.getObjValAs? String "error" then throw (IO.userError e)
  return response

private def encode (child : PipeEncoder) (text : String) : IO (Array String) := do
  let response ← request child (Json.mkObj [("texts",toJson #[text])])
  let #[group] ← IO.ofExcept (response.getObjValAs? (Array (Array Json)) "vectors")
    | throw (IO.userError "missing encoded passage")
  let #[c] ← IO.ofExcept (response.getObjValAs? (Array SearchProvider.EncodingCoverage) "coverage")
    | throw (IO.userError "missing token coverage")
  unless c.characters == text.length && c.completeTokenOffsets && c.embeddedCharacters == c.tokenizerMappedCharacters &&
      c.segments == group.size && !group.isEmpty do throw (IO.userError "incomplete token coverage")
  group.mapM fun vector => do
    let encoded ← IO.ofExcept (SearchProvider.packVector vector)
    unless encoded.length == 384*16 && SearchProvider.packedFinite encoded do throw (IO.userError "invalid MiniLM vector")
    return encoded

/-- The numerical process sees only the verified source text and the inquiry.
Encode the sources once and reuse every segment for every question. -/
def score (installation lease : FilePath) (rows : Array Passage) (queries : Array String) : IO Json := do
  let layout := MiniLM.layout installation
  let some runtime ← MiniLM.runtimePython? layout | throw (IO.userError "missing installed MiniLM runtime")
  unless (← IO.FS.readFile layout.provider) == MiniLM.embeddingSource do
    throw (IO.userError "installed encoder differs from the study contract")
  let child : PipeEncoder ← IO.Process.spawn {
    cmd := runtime.toString
    args := #[layout.provider.toString,MiniLM.model,layout.models.toString,"1",lease.toString,"shared"]
    stdin := .piped, stdout := .piped, stderr := .inherit }
  try
    let start ← IO.monoMsNow
    let groups ← rows.mapM (fun r => encode child r.text)
    let buildMs := (← IO.monoMsNow) - start
    let candidates := toJson groups
    let mut byQuery := Json.mkObj []
    for q in queries do
      let before ← IO.monoMsNow
      let vectors ← encode child q
      let reply ← request child (Json.mkObj [("queries",toJson vectors),("candidates",candidates)])
      let scores ← IO.ofExcept (reply.getObjValAs? (Array Json) "scores")
      unless scores.size == rows.size do throw (IO.userError "score count differs from source domain")
      let values := Json.mkObj ((rows.zip scores).toList.map fun (r,v) => (r.key,v))
      byQuery := byQuery.setObjVal! (Sha256.hex q.toUTF8) (Json.mkObj [("scores",values),
        ("querySegments",toJson vectors.size),("elapsedMs",toJson ((← IO.monoMsNow)-before))])
    return Json.mkObj [("contract",toJson SearchProvider.encoderContract),("model",toJson MiniLM.model),
      ("sourceSegments",toJson (groups.map (·.size)).sum),("sourceChars",toJson (rows.map (·.text.length)).sum),
      ("prepareMs",toJson buildMs),("regions",toJson rows.size),("byQuery",byQuery)]
  finally
    let (_,closed) ← child.takeStdin
    discard closed.wait

end Eggshell.Research.RegionSimilarity
