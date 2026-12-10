import benchmarks.Runner.RequiredDelivery

open Lean Eggshell.Research.RequiredDelivery
private def readJson (p : String) : IO Json := do IO.ofExcept <| Json.parse (← IO.FS.readFile p)

inductive Delivery | both | gained | lost | neither
  deriving DecidableEq, Repr, ToJson

def classify (full control : Bool) : Delivery :=
  match full,control with
  | true,true => .both | true,false => .gained | false,true => .lost | false,false => .neither

#guard classify true true == .both
#guard classify true false == .gained
#guard classify false true == .lost
#guard classify false false == .neither

def main (args : List String) : IO Unit := do
  let [freeze, topic, full, control] := args | throw (IO.userError "Pair.lean FREEZE TOPIC FULL_SCORE CONTROL_SCORE")
  let topics ← IO.ofExcept <| (← readJson freeze).getObjValD "storedOriginals" |>.getObjValAs? (Array Json) "topics"
  let #[t] := topics.filter (fun j => (j.getObjValAs? Nat "topic").toOption == topic.toNat?)
    | throw (IO.userError "topic not unique in freeze")
  let f ← IO.ofExcept <| t.getObjValAs? Frozen "items"
  let keys := f.units.map (·.names)
  let scores ← [full,control].mapM fun path => do
    let r ← IO.ofExcept <| fromJson? (α := Result) (← readJson path)
    unless r.eligible == keys.size && r.missing.size+r.delivered == keys.size &&
      r.missing.toList.eraseDups.length == r.missing.size && r.missing.all keys.contains &&
      r.initiallyUnavailable == f.initiallyUnavailable do throw (IO.userError "score differs from frozen units")
    pure r
  let [a,b] := scores | throw (IO.userError "expected two scores")
  let group := fun (d : Delivery) => keys.filter fun k =>
    classify (!a.missing.contains k) (!b.missing.contains k) == d
  IO.println (Json.mkObj [("both",toJson (group .both)),("gained",toJson (group .gained)),
    ("lost",toJson (group .lost)),("neither",toJson (group .neither)),
    ("absent",toJson f.initiallyUnavailable)]).compress
