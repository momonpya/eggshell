module

public import Eggshell.DB.Archive

@[expose] public section
open Eggshell Eggshell.Storage

def existingDB (path : String) : IO System.FilePath := do
  let path := System.FilePath.mk path
  unless path.isAbsolute && (← FileSystem.regularMetadata? (DB.Segment.manifestPath path)).isSome do
    throw (IO.userError "use an existing indexed database's absolute directory")
  pure path

def main (args : List String) : IO UInt32 := do
  try
    match args with
    | ["backup", source, destination] =>
      DB.Database.withOpen (← existingDB source) fun db => do
        DB.Archive.backup (← db.snapshot) (.mk destination)
        IO.println "Committed generation backed up; unpublished jobs remain in the source database."
    | ["maintain", source] =>
      DB.Database.withOpen (← existingDB source) fun db => do
        let report ← db.maintain 8 256
        IO.println s!"maintenance_steps={report.examined} segments_deleted={report.segments} objects_collected={report.collected} reader_deferred={report.deferred}"
    | ["check", source] =>
      DB.Database.withOpen (← existingDB source) fun db => do
        let manifest ← db.session.writer.manifest.get
        let mut audit := DB.Segment.Audit.start manifest
        while !audit.todo.isEmpty do
          audit ← db.session.writer.reader.audit manifest audit 64
        unless audit.roots == manifest.roots do throw (IO.userError "physical root count differs")
        let snapshot ← db.snapshot
        IO.println s!"container=ok dependencies=ok generation={snapshot.head.generation} objects={audit.objects} physical_pages={audit.pages}"
    | _ => throw (IO.userError "usage: eggshell_db backup SOURCE DEST | maintain SOURCE | check SOURCE")
    pure 0
  catch error => IO.eprintln s!"eggshell_db: {error}"; pure 1
