module

public import Eggshell.DB.Tables

@[expose] public section
namespace IndexMeaning
open Lean Eggshell Eggshell.Storage

/-- Exhaustive oracle for the small test fixtures only. Reconstruct keys,
not just row counts or a sample of successful lookups. Production queries
must not use this full enumeration. -/
def entries (store : ObjectStore) (root : Option ObjectRef) :
    IO (List (DB.Radix.Key × ObjectRef)) := do
  let mut todo := root.toList.map fun ref => (ref, ([] : DB.Radix.Key))
  let mut result := []
  for _ in [:8192] do
    let (ref, route) :: rest := todo | return result.reverse
    let page ← DB.loadPage store ref (fun _ => pure ())
    unless route.length + page.stem.count ≤ 8192 do
      throw (IO.userError "index oracle fixture exceeded its key allowance")
    let key := route ++ (← DB.readStem store page.stem page.stem.count)
    if let some value := page.value then
      result := (key, value) :: result
    todo := page.zero.toList.map (fun ref => (ref, key ++ [false])) ++
      page.one.toList.map (fun ref => (ref, key ++ [true])) ++ rest
  throw (IO.userError "index oracle fixture exceeded its node allowance")

def keyString (key : DB.Radix.Key) : IO String := do
  unless key.length % 8 == 0 do throw (IO.userError "catalog contains a partial byte key")
  let mut bytes := ByteArray.empty
  let mut rest := key
  for _ in [:key.length / 8] do
    bytes := bytes.push (UInt8.ofNat ((rest.take 8).foldl (fun n bit => 2 * n + if bit then 1 else 0) 0))
    rest := rest.drop 8
  let some text := String.fromUTF8? bytes | throw (IO.userError "catalog key is not UTF-8")
  pure text

/-- Radix stems may be immutable slices or newly persisted bytes. Their
physical references need not match. Every catalog key, scalar value and
every key/value of every table must match, including absence and row order. -/
def compare (store : ObjectStore) (left right : Option ObjectRef) : IO Nat := do
  let before ← entries store left
  let after ← entries store right
  unless before.map Prod.fst == after.map Prod.fst do
    throw (IO.userError "index catalog keys differ")
  let mut representations := 0
  for ((key, a), (_, b)) in before.zip after do
    if a != b then
      let name ← keyString key
      let tagged : Except String (String × String) := Json.parse name >>= fromJson?
      let .ok ("table", _) := tagged |
        throw (IO.userError s!"scalar index value changed: {name}")
      unless (← entries store (some a)) == (← entries store (some b)) do
        throw (IO.userError s!"table keys or values changed: {name}")
      representations := representations + 1
  pure representations

end IndexMeaning
