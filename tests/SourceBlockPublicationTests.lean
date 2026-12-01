import Eggshell.CanonicalSourceBlocks

open Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def sample (file : File) (base : Nat) : Array StoredRow :=
  #["", "entry", "  a", "  b", ""].zipIdx.map fun (code, offset) =>
    ⟨⟨file,base+offset⟩,code,#[]⟩

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "source_block_publication_tests NEW-DIRECTORY")
  let directory := System.FilePath.mk path
  require (!(← directory.pathExists)) "expected a new store"
  let a : File := ⟨"source", Sha256.hex "first".toUTF8, 1000⟩
  let b : File := ⟨"source", Sha256.hex "second".toUTF8, 1000⟩
  let c : File := ⟨"other", a.fingerprint, a.bytes⟩
  let original := sample a 126 ++ sample b 40
  let root ← Blocks.publish directory "project" original none
  let openRoot := fun (r : Blocks.Root) => do
    let some reader ← Blocks.open? directory "project" r | throw (IO.userError "missing pinned root")
    return reader
  let old ← openRoot root
  require ((← old.enclosing a 128 129) == #[(127,129)]) "cross-page block"
  require ((← old.enclosing a 127 130).isEmpty) "range extends past block"
  require ((← old.enclosing b 128 129).isEmpty && (← old.enclosing c 128 129).isEmpty) "foreign file"
  let next ← Blocks.publish directory "project" (sample b 40 ++ sample c 126)
    (some (root,Std.HashSet.ofArray #[a,c]))
  let current ← openRoot next
  require ((← current.enclosing a 128 129).isEmpty && (← current.enclosing c 128 129) == #[(127,129)]) "delta"
  require ((← current.enclosing b 42 43) == #[(41,43)]) "untouched file"
  require ((← (← openRoot root).enclosing a 128 129) == #[(127,129)]) "old root after update"
  let retry ← Blocks.publish directory "project" original (some (root,{}))
  let recovered ← openRoot retry
  require ((← recovered.enclosing a 128 129) == #[(127,129)] && (← recovered.enclosing c 128 129).isEmpty)
    "stale-base rebuild"
  require ((← Blocks.open? directory "different" root).isNone) "foreign project"
  IO.println "Source block publication, exact range lookup, delta and pinned reader checks passed."
