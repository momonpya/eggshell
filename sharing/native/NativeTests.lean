module

public import Sharing.Native

@[expose] public section
namespace NativeTests
open Lean Eggshell Eggshell.Plugin Eggshell.Sharing.Native

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def writeChat (authority : System.FilePath) (session text : String) : IO DB.Head := do
  IndexedAuthority.withChat authority session fun db => do
    let snapshot ← db.snapshot
    let value ← DB.putBytes db.objects.store text.toUTF8
    let tx ← (DB.Transaction.begin snapshot).set "native-sharing-test-value" (some value)
    let committed ← tx.commit
    let _ ← AuthorityRoute.publish authority session db []
    let _ ← IndexedAuthority.recordHead authority session committed.head
    pure committed.head

def readRouteHead (authority : System.FilePath) (session : String) : IO DB.Head := do
  let path ← IO.ofExcept (IndexedAuthority.chatPath authority session)
  let some chat := path.fileName | throw (IO.userError "shared route chat key is missing")
  let inventory ← AuthorityRoute.capture [authority]
  let shard := AuthorityRoute.shardForChat chat
  let some reader := inventory.readers.find? (fun reader => reader.shard == shard) |
    throw (IO.userError "shared route shard is missing")
  let some routed ← reader.chatHead chat |
    throw (IO.userError "shared route chat head is missing")
  pure routed.head

def readChat (authority : System.FilePath) (session : String) : IO (DB.Head × String) := do
  let path ← IO.ofExcept (IndexedAuthority.chatPath authority session)
  DB.ReadView.withOpen path fun view => do
    let some value ← view.get "native-sharing-test-value" |
      throw (IO.userError "shared native value is missing")
    let bytes ← DB.readRange view.store value 0 value.bytes
    let some text := String.fromUTF8? bytes | throw (IO.userError "shared native value is not UTF-8")
    pure (view.head, text)

def mainTest (root : System.FilePath) : IO Unit := do
  let exchange := root / "exchange"
  let aliceAuthority := root / "alice-source.egg"
  let bobAuthority := root / "bob-source.egg"
  let aliceState := root / "alice-state"
  let bobState := root / "bob-state"
  FileSystem.durableDirectory exchange
  let aliceManifest ← IndexedAuthority.create aliceAuthority
  let _ ← IndexedAuthority.create bobAuthority
  let firstHead ← writeChat aliceAuthority "research-chat" "first shared native result"
  let exchangeId ← createExchange exchange
  let peers := ["alice", "bob"]
  let aliceSettings : Settings := {
    project := "team"
    replica := "alice"
    source := aliceAuthority.toString
    exchange := exchange.toString
    exchangeId := exchangeId }
  let bobSettings : Settings := {
    project := "team"
    replica := "bob"
    source := bobAuthority.toString
    exchange := exchange.toString
    exchangeId := exchangeId }
  initReplica aliceState aliceSettings peers
  initReplica bobState bobSettings peers
  let published ← sync aliceState
  check (published.published == 1 && published.received == 0 && published.failed == 0)
    "first native publisher sync did not publish exactly one chat"
  let received ← sync bobState
  check (received.published == 0 && received.received == 1 && received.failed == 0)
    "first native receiver sync did not import exactly one chat"
  let aliceView := viewAuthority bobState "alice"
  check (← aliceView.isDir) "received authority was materialized as a legacy file"
  check ((← IndexedAuthority.require aliceView).identity == aliceManifest.identity)
    "received authority identity changed"
  let (importedFirst, firstText) ← readChat aliceView "research-chat"
  check (importedFirst == firstHead && firstText == "first shared native result")
    "first native transfer changed its head or value"
  check ((← readRouteHead aliceView "research-chat") == firstHead)
    "first native transfer omitted its independent route database"
  let secondHead ← writeChat aliceAuthority "research-chat" "corrected shared native result"
  check (secondHead.generation > firstHead.generation) "source correction did not advance its generation"
  let advanced ← sync aliceState
  check (advanced.published == 1 && advanced.failed == 0)
    "corrected native chat was not published"
  removeMember bobState "alice"
  let denied ← sync bobState
  check (denied.received == 0 && denied.failed == 0)
    "removed member continued to synchronize"
  let (stillFirst, stillFirstText) ← readChat aliceView "research-chat"
  check (stillFirst == firstHead && stillFirstText == "first shared native result")
    "membership removal did not preserve the last authorized view"
  addMember bobState "alice"
  let updated ← sync bobState
  check (updated.received == 1 && updated.failed == 0)
    "corrected native chat was not received"
  let (importedSecond, secondText) ← readChat aliceView "research-chat"
  check (importedSecond == secondHead && secondText == "corrected shared native result")
    "incremental native transfer changed or missed the correction"
  check ((← readRouteHead aliceView "research-chat") == secondHead)
    "incremental native transfer omitted its route correction"
  let finalHeadRef ← IO.mkRef secondHead
  for index in [0:33] do
    finalHeadRef.set (← writeChat aliceAuthority "research-chat" s!"bulk correction {index}")
  let finalHead ← finalHeadRef.get
  check (finalHead.generation > secondHead.generation)
    "bulk source corrections did not advance the chat generation"
  let alicePublished := replicaAuthority aliceSettings "alice"
  let partialPublish ← sync aliceState
  check (partialPublish.published == 0 && partialPublish.failed == 0)
    "bounded publisher page copied a superseded chat generation"
  check ((← readRouteHead alicePublished "research-chat") == secondHead)
    "partial publisher page exposed a route before its final chat"
  let finalPublish ← sync aliceState
  check (finalPublish.published == 1 && finalPublish.failed == 0)
    "publisher did not resume at its durable change cursor"
  let (publishedFinal, publishedFinalText) ← readChat alicePublished "research-chat"
  check (publishedFinal == finalHead && publishedFinalText == "bulk correction 32")
    "resumed publisher did not collapse superseded corrections to the final chat"
  check ((← readRouteHead alicePublished "research-chat") == finalHead)
    "resumed publisher did not expose the final route"
  let partialReceive ← sync bobState
  check (partialReceive.received == 0 && partialReceive.failed == 0)
    "bounded receiver page copied a superseded chat generation"
  let (stillSecond, stillSecondText) ← readChat aliceView "research-chat"
  check (stillSecond == secondHead && stillSecondText == "corrected shared native result")
    "partial receiver page exposed a final chat before completing its change snapshot"
  check ((← readRouteHead aliceView "research-chat") == secondHead)
    "partial receiver page exposed a final route"
  let finalReceive ← sync bobState
  check (finalReceive.received == 1 && finalReceive.failed == 0)
    "receiver did not resume at its durable change cursor"
  let (receivedFinal, receivedFinalText) ← readChat aliceView "research-chat"
  check (receivedFinal == finalHead && receivedFinalText == "bulk correction 32")
    "resumed receiver did not collapse superseded corrections to the final chat"
  check ((← readRouteHead aliceView "research-chat") == finalHead)
    "resumed receiver did not expose the final route"
  let idleAlice ← sync aliceState
  let idleBob ← sync bobState
  check (idleAlice.published == 0 && idleAlice.received == 0 && idleAlice.failed == 0 &&
    idleBob.published == 0 && idleBob.received == 0 && idleBob.failed == 0)
    "unchanged native sync rewrote a publication"
  IO.println "PASS native sharing: bounded durable cursors, partial invisibility, superseded correction collapse, two authorities, membership removal, replay and no legacy graph file"

end NativeTests

def main (args : List String) : IO UInt32 := do
  try
    let [raw] := args | throw (IO.userError "usage: native_tests ABSOLUTE_TEST_ROOT")
    let root := System.FilePath.mk raw
    unless root.isAbsolute do throw (IO.userError "native sharing test root must be absolute")
    Eggshell.FileSystem.durableDirectory root
    NativeTests.mainTest root
    pure 0
  catch error =>
    IO.eprintln s!"native sharing tests: {error}"
    pure 1
