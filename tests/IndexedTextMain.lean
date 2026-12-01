module

public import tests.IndexedTextTests

public section

def main : IO UInt32 := do
  let directory ← IO.FS.createTempDir
  let directory ← IO.FS.realPath directory
  try
    IndexedTextTests.run directory
    pure 0
  finally
    if ← directory.pathExists then IO.FS.removeDirAll directory
