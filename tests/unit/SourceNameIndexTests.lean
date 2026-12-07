import Eggshell.Retrieval.ObservedBlockOffers
import Lean.Data.Json

open Lean Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def main (args : List String) : IO Unit := do
  let [root] := args | throw (IO.userError "expected a new fixture path")
  let base ← PageMap.create root "name-index-test"
  let a : File := ⟨"src/a.c",Sha256.hex "source A".toUTF8,23⟩
  let b : File := ⟨"src/b.c",Sha256.hex "source B".toUTF8,23⟩
  let term := Index.contentKey ["dry","run"]
  let option := "try --dry-run or --dry-run"
  let line := some "if (Flag_dry_run) {"
  let edit := fun (reader : PageMap.Snapshot) (change : PageMap.Writer → IO Unit) => do
    let _ ← PageMap.withWriter reader change
    PageMap.pin reader.directory
  let first ← edit base fun writer => do
    Names.setOwner writer "group-a" "work" (some option)
    Names.updateRows writer "group-a" a #[(7,line),(7,line)]
  check ((← Names.forOwner first "group-a" "work") == #[term]) "did not deduplicate the observed spelling"
  check ((← Names.resolve? first "group-a" term) == some ⟨a,7⟩) "two writes of the same row made it ambiguous"
  check ((← Names.resolve? base "group-a" term).isNone) "a new spelling leaked into the earlier snapshot"
  let spell := Index.contentKey (Names.SourceTerm.symbol "Flag_dry_run")
  let dryRun := Index.contentKey (Names.SourceTerm.option ["dry","run"])
  let untilMs := (← IO.monoMsNow)+30000
  let lines := fun snap file tag limit => Names.matchingLines snap "group-a" file tag limit untilMs
  check ((← lines first a dryRun 2) == some #[7] && (← lines first b spell 2) == some #[])
    "source term did not stay within its file"
  let both ← edit first fun writer => do
    Names.updateRows writer "group-a" b #[(7,line)]
    Names.updateRows writer "group-b" b #[(3,line)]
  check ((← Names.resolve? both "group-a" term).isNone) "two files resolved as a unique coordinate"
  check ((← Names.resolve? both "group-b" term) == some ⟨b,3⟩) "project-specific lookup used the wrong coordinate"
  let changed ← edit both fun writer => do
    Names.updateRows writer "group-a" a #[(7,some "return 0;")]
    Names.setOwner writer "group-a" "work" (some "--verbose")
  check ((← Names.resolve? changed "group-a" term) == some ⟨b,7⟩) "editing a row did not restore unique lookup"
  check ((← Names.forOwner changed "group-a" "work") == #[Index.contentKey ["verbose"]]) "stale Work spellings survived replacement"
  check ((← Names.resolve? first "group-a" term) == some ⟨a,7⟩) "a pinned reader changed after publication"
  let cleared ← edit changed fun writer => do
    Names.updateRows writer "group-a" b #[(7,none)]
    Names.setOwner writer "group-a" "work" none
  check ((← Names.resolve? cleared "group-a" term).isNone) "deleted coordinate still resolves"
  check ((← Names.forOwner cleared "group-a" "work").isEmpty) "deleted Work still has spellings"
  let repeated ← edit cleared fun writer => do
    Names.updateRows writer "group-a" a #[(135,line),(7,none),(7,line),(256,line)]
    Names.setClaims writer "group-a" "answer" (some "Intro.\n\nRead `pkg::Flag_dry_run`.")
  check ((← lines repeated a spell 3) == some #[7,135,256] && (← lines repeated a dryRun 2).isNone &&
      (← lines first a spell 5) == some #[7]) "incorrect page merge, overflow, or snapshot isolation"
  let claims ← Names.savedClaims repeated "group-a" "answer"
  check (claims == #[((8,33),#[spell])]) "quoted identifier did not belong to its original paragraph"
  let replaced ← edit repeated fun writer => do
    Names.updateRows writer "group-a" a #[(7,none),(135,some "Flag_verbose")]
    Names.setClaims writer "group-a" "answer" none
  check ((← lines replaced a dryRun 1) == some #[256] && (← Names.savedClaims replaced "group-a" "answer").isEmpty)
    "deleted membership or claim survived replacement"
  let wideOptions := String.intercalate "\n" ((List.range 195).map fun n => s!"--fixture-choice-{n}")
  let wideClaims := String.intercalate "\n\n" ((List.range 195).map fun n => s!"Read `wide_symbol_{n}`.")
  let wideRow := String.intercalate " " ((List.range 195).map fun n => s!"row_identifier_{n}")
  let expectedOptions := Names.observed wideOptions
  let expectedClaims := Names.claimTerms wideClaims
  for bytes in [(toJson expectedOptions).compress.utf8ByteSize, (toJson expectedClaims).compress.utf8ByteSize] do
    check (bytes > 8192) "wide fixture must exceed a B-tree leaf"
  let wide ← edit replaced fun writer => do
    Names.setOwner writer "group-a" "wide-work" (some wideOptions)
    Names.setClaims writer "group-a" "wide-answer" (some wideClaims)
    Names.updateRows writer "group-a" a #[(51,some wideRow)]
  let lateSymbol := Index.contentKey (Names.SourceTerm.symbol "row_identifier_194")
  check ((← Names.forOwner wide "group-a" "wide-work") == expectedOptions &&
    (← Names.savedClaims wide "group-a" "wide-answer") == expectedClaims &&
    (← lines wide a lateSymbol 1) == some #[51]) "a wide posting lost original term membership"
  let narrowed ← edit wide fun writer => do
    Names.setOwner writer "group-a" "wide-work" (some "--verbose")
    Names.setClaims writer "group-a" "wide-answer" none
    Names.updateRows writer "group-a" a #[(51,some "return 0;")]
  check ((← Names.forOwner narrowed "group-a" "wide-work") == #[Index.contentKey ["verbose"]] &&
    (← Names.savedClaims narrowed "group-a" "wide-answer").isEmpty &&
    (← lines narrowed a lateSymbol 1) == some #[] &&
    (← Names.forOwner wide "group-a" "wide-work") == expectedOptions &&
    (← Names.savedClaims wide "group-a" "wide-answer") == expectedClaims &&
    (← lines wide a lateSymbol 1) == some #[51]) "replacing a wide posting damaged another publication"
  let row := fun (file : File) (n : Nat) =>
    (⟨⟨file,n⟩,"code",#[⟨⟨"session","turn","use"⟩,⟨"db","owner","work",0,4⟩⟩]⟩ : StoredRow)
  let old := {a with fingerprint := Sha256.hex "earlier source A".toUTF8}
  let owners : ObservedBlocks.Owners := ({} : ObservedBlocks.Owners).insert ("db","read") ⟨"work",#[a,b],[]⟩
  check ((ObservedBlocks.requestedFiles owners "See src/a.c, then src/b.c.").size == 2 &&
    (ObservedBlocks.requestedFiles owners "other/src/a.c or src/b.c.tmp").isEmpty)
    "resource path boundaries differed from the exact request"
  check ((ObservedBlocks.requestedFiles (owners.insert ("db","old") ⟨"prior",#[old],[]⟩) "src/a.c").isEmpty)
    "a spelling alone picked one of two source fingerprints"
  let shown := #[row a 1,row b 1,row a 2]
  let links := #[row b 2,row a 3,row a 3,row a 1,row old 3,row a 4]
  let result := ObservedBlocks.selectedFileAdditions shown links [Delivery.rowKey ⟨a,4⟩]
  check (result.map (·.map (·.key)) == #[#[⟨a,3⟩],#[⟨b,2⟩]])
    "supplement included a different version or repeated an already delivered row"
  let unicode := {row b 8 with code := "観測"}
  let offers : Array ObservedBlocks.UsedBlock := #[⟨#[row a 2,row a 3],1,false,8,"a"⟩,
    ⟨#[row a 3,unicode],1,false,9,"b"⟩]
  let part : Delivery.Part := {rows := #[row a 2,row a 3,unicode]}
  let text := part.render
  let fit := ObservedBlocks.fitProducerBlocks offers
  check ((fit text.length text.utf8ByteSize).flatten == part.rows)
    "the exact byte and character limit did not admit both complete original blocks"
  check ((fit (text.length-1) text.utf8ByteSize).size == 1 &&
      (fit text.length (text.utf8ByteSize-1)).size == 1)
    "a partial source block was admitted at the byte or character boundary"
  IO.println "Source name postings passed duplicate, ambiguity, replacement, deletion and snapshot checks."
