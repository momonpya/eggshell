import Lean
open System

private def orders := #[
  #["fresh","full","without-pre-deny","without-transport"],
  #["full","without-transport","fresh","without-pre-deny"],
  #["without-transport","without-pre-deny","full","fresh"],
  #["without-pre-deny","fresh","without-transport","full"]]

/- Within each four blocks each treatment occupies each position once and
each ordered pair of different treatments occurs as neighbours once. -/
#guard ([0,1,2,3] : List Nat).all fun i => ((orders.map (·[i]!)).toList.eraseDups.length == 4)
#guard (orders.toList.flatMap fun x => x.toList.zip x.toList.tail!).eraseDups.length == 12

def main (args : List String) : IO Unit := do
  let [out] := args | throw (IO.userError "Schedule.lean NEW_OUTPUT.tsv")
  let f ← IO.FS.Handle.mk (.mk out) .writeNew
  f.putStrLn "project\tseed\thistory\twording\trepetition\tperiod\ttreatment"
  let mut block := 0
  for project in ["go","python","zlib"] do
    for seed in [1,2] do
      for phase in ["initial","accumulated"] do
        for wording in ["original","paraphrase"] do
          for repeatNo in [1,2,3] do
            for (arm, i) in orders[block % 4]!.zipIdx do
              f.putStrLn s!"{project}\t{seed}\t{phase}\t{wording}\t{repeatNo}\t{i+1}\t{arm}"
            block := block + 1
  f.flush
