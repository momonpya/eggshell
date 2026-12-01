module

public import Eggshell.DB.Pages

@[expose] public section
namespace RadixPageTests
open Eggshell Eggshell.DB Eggshell.Storage

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def rejected : Except String α → Bool
  | .error _ => true
  | .ok _ => false

def codec : IO Unit := do
  let a := (Object.data "page-value".toUTF8).reference
  let b := (Object.data "left".toUTF8).reference
  let c := (Object.data "right".toUTF8).reference
  let source := (Object.data (stemBytes (List.replicate 2056 true))).reference
  for size in [0, 1, 7, 8, 9, 63, 64, 65, 2048] do
    let key := (List.range size).map (fun n => n % 3 == 1)
    for value in [none, some a] do
      for zero in [none, some b] do
        for one in [none, some c] do
          let page : Page := ⟨Stem.embedded key, value, zero, one⟩
          check ((← IO.ofExcept (Page.decode page.encode)) == page) "packed radix page roundtrip changed a field"
          check (page.dependencies == value.toList ++ zero.toList ++ one.toList)
            "inline prefix created a phantom object dependency"
          let externalPage : Page := {page with stem := ⟨.external source, 3, 2050⟩}
          check ((← IO.ofExcept (Page.decode externalPage.encode)) == externalPage)
            "external prefix roundtrip changed a slice or dependency"
    for offset in [0, size / 2, size] do
      let stem := (Stem.embedded key).drop offset
      check stem.valid "slicing an inline prefix invalidated it"
      let actual ← readStemRange {
        blockBytes := 4096, validate := pure (),
        get := fun _ => throw (IO.userError "inline prefix unexpectedly read an object"),
        put := fun _ => throw (IO.userError "inline prefix unexpectedly wrote an object")
      } stem 0 (size - offset)
      check (actual == key.drop offset) "inline prefix split changed its suffix"
  let page : Page := ⟨Stem.embedded [true, false, true], some a, none, none⟩
  let .record metadata dependencies := page.encode | throw (IO.userError "invalid test fixture")
  for malformed in [Object.record metadata [], Object.record metadata (dependencies ++ [b]),
      Object.record (metadata ++ "00") dependencies,
      Object.record "eggshell.radix.page.v1:" dependencies,
      Object.record "eggshell.radix.page.v2:zz" dependencies,
      ({page with stem := Stem.embedded (List.replicate 2049 true)} : Page).encode,
      ({page with stem := ⟨.inline [true], 1, 1⟩} : Page).encode,
      ({page with stem := ⟨.external source, source.bytes, 1⟩} : Page).encode] do
    check (rejected (Page.decode malformed)) "malformed radix page was accepted"
  let invalidFlags := Object.record
    (String.ofList (Page.tag ++ Wire.hexChars (Page.codec.encode (page.stem.shape, [true, false]))))
    dependencies
  check (rejected (Page.decode invalidFlags)) "short radix presence bitmap was accepted"
  IO.println "PASS packed radix pages: boundary lengths, slices, all reference shapes and malformed records"

def storage (store : ObjectStore) : IO Unit := do
  let value ← store.put (.data "inline value".toUTF8)
  let writes ← IO.mkRef ([] : List Object)
  let reads ← IO.mkRef ([] : List ObjectRef)
  let tracked : ObjectStore := {store with
    put := fun object => do
      writes.modify (object :: ·)
      store.put object
    get := fun reference => do
      reads.modify (reference :: ·)
      store.get reference }
  let key := bits "table/ordinary/key".toUTF8
  let root ← persist tracked (.node key (some value) .empty .empty)
  check ((← writes.get).length == 1) "ordinary radix node was not stored as one object"
  check ((← get tracked root key) == some value) "co-located key lookup lost its value"
  check ((← reads.get).length == 1) "ordinary lookup read a separate prefix or payload object"
  let splitKey := key.take 7
  let changed ← edit tracked root splitKey (some value)
  check ((← get tracked changed key) == some value && (← get tracked changed splitKey) == some value)
    "splitting an inline prefix lost one of its values"
  check ((← get tracked root splitKey).isNone) "inline prefix split changed the old snapshot"
  let longKey := (List.range 4097).map (fun n => n % 7 == 2)
  let longRoot ← persist tracked (.node longKey (some value) .empty .empty)
  reads.set []
  let short := longKey.take 5
  let expanded ← expand tracked longRoot short
  check ((← reads.get).length ≤ 3) "long prefix split read the entire external key"
  let edited ← IO.ofExcept ((Radix.update expanded short (some value)).mapError fun _ => "unexpanded test path")
  let changed ← persist tracked (Radix.prune edited.tree)
  check ((← get tracked changed longKey) == some value && (← get tracked changed short) == some value)
    "external prefix split lost its unread suffix"
  IO.println "PASS packed radix I/O: one write/read for ordinary nodes, immutable splits and partial long-key reads"

end RadixPageTests
