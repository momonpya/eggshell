import Eggshell.CanonicalSourceBlocks

open Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def sample (file : File) (base : Nat) : Array StoredRow :=
  #["", "entry", "  a", "  b", ""].zipIdx.map fun (code, offset) =>
    ⟨⟨file,base+offset⟩,code,#[]⟩

private def alternatives (file : File) : Array StoredRow :=
  #["previous","first:","second:","  value","  result","following:"].zipIdx.map fun (code,i) =>
    ⟨⟨file,254+i⟩,code,#[⟨⟨"chat","turn","read"⟩,⟨"project","owner","work",20*i,20*i+10⟩⟩]⟩

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "source_block_publication_tests NEW-DIRECTORY")
  let directory := System.FilePath.mk path
  require (!(← directory.pathExists)) "expected a new store"
  let a : File := ⟨"source", Sha256.hex "first".toUTF8, 1000⟩
  let b : File := ⟨"source", Sha256.hex "second".toUTF8, 1000⟩
  let c : File := ⟨"other", a.fingerprint, a.bytes⟩
  let labels := alternatives a
  let original := sample a 126 ++ sample b 40 ++ labels
  let root ← Blocks.publish directory "project" original none
  let openRoot := fun (r : Blocks.Root) => do
    let some reader ← Blocks.open? directory "project" r | throw (IO.userError "missing pinned root")
    return reader
  let old ← openRoot root
  let g : AlternativeEntries.Group := ⟨255,256,258⟩
  require ((← old.alternatives a #[255]) == #[g] && (← old.alternatives a #[256,255]) == #[g])
    "both entry pages, unique group"
  require ((← old.alternatives a #[257,258]).isEmpty && (← old.alternatives b #[255]).isEmpty)
    "an interior row or foreign fingerprint cannot activate an alternative"
  let registry ← IO.ofExcept (load "project" labels)
  let #[offer] ← old.alternativeOffers registry (labels.extract 1 2) | throw (IO.userError "missing original group")
  require (offer.additions == labels.extract 2 5) "whole original body and second label"
  let #[inverse] ← old.alternativeOffers registry (labels.extract 2 5) | throw (IO.userError "missing first label")
  require (inverse.additions == labels.extract 1 2) "only omitted first label"
  let split := labels.map fun r => if r.key.line != 257 then r else
    {r with origins := r.origins.map fun o => {o with occurrence := {o.occurrence with useId := "other"}}}
  require ((← old.alternativeOffers (← IO.ofExcept (load "project" split)) (labels.extract 1 2)).isEmpty)
    "a different tool occurrence cannot complete a read"
  require ((AlternativeEntries.groups (labels.filter (fun r => r.key.line != 257))).isEmpty &&
    (AlternativeEntries.groups (labels.extract 0 5)).isEmpty) "missing original row or end boundary"
  require ((← old.enclosing a 128 129) == #[(127,129)]) "cross-page block"
  require ((← old.enclosing a 127 130).isEmpty) "range extends past block"
  require ((← old.enclosing b 128 129).isEmpty && (← old.enclosing c 128 129).isEmpty) "foreign file"
  let next ← Blocks.publish directory "project" (sample b 40 ++ sample c 126)
    (some (root,Std.HashSet.ofArray #[a,c]))
  let current ← openRoot next
  require ((← current.alternatives a #[255]).isEmpty && (← old.alternatives a #[255]) == #[g])
    "deleting alternatives preserves the old reader"
  require ((← current.enclosing a 128 129).isEmpty && (← current.enclosing c 128 129) == #[(127,129)]) "delta"
  require ((← current.enclosing b 42 43) == #[(41,43)]) "untouched file"
  require ((← (← openRoot root).enclosing a 128 129) == #[(127,129)]) "old root after update"
  let retry ← Blocks.publish directory "project" original (some (root,{}))
  let recovered ← openRoot retry
  require ((← recovered.enclosing a 128 129) == #[(127,129)] && (← recovered.enclosing c 128 129).isEmpty)
    "stale-base rebuild"
  require ((← Blocks.open? directory "different" root).isNone) "foreign project"
  IO.println "Source block publication, exact range lookup, delta and pinned reader checks passed."
