import Eggshell.JsonScalars

open Lean Eggshell.JsonScalars

private def description (s : Scalar) : Json :=
  Json.arr #[toJson s.first, toJson s.limit, toJson s.literal, toJson s.text,
    toJson s.offsets, pathJson s.pathRev.reverse, toJson s.contextFirst]

def main (args : List String) : IO Unit := do
  let [destination] := args | throw (IO.userError "expected output file for complete scalar descriptors")
  let stream ← IO.FS.Handle.mk destination .write
  for size in [4096,8192,16384,32768,65536] do
    let mut nanos := #[]
    for repetition in [:3] do
      let unit := "src/日本\\\"\n"
      let payload := String.join (List.replicate (size / unit.length) unit)
      let root := Json.mkObj [("items", Json.arr #[toJson repetition, Json.bool true,
        Json.null, Json.mkObj [("log",toJson payload)]])]
      let raw := root.compress
      let began ← IO.monoNanosNow
      let scalars ← IO.ofExcept (scan root raw)
      nanos := nanos.push ((← IO.monoNanosNow) - began)
      unless scalars.size == 4 && (scan root (" " ++ raw)).isOk == false do
        throw (IO.userError "canonical scalar acceptance or rejection changed")
      stream.putStrLn (Json.arr (scalars.map description)).compress
    IO.println (Json.mkObj [("size",toJson size),("nanos",toJson nanos)]).compress
