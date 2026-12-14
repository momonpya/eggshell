module
public import Eggshell.Retrieval.Synapses.SynapseTransport
public import Eggshell.Retrieval.QueryLiterals
@[expose] public section

namespace Eggshell.Synapses.ObservedBlocks
open CanonicalSource

structure Fragment where
  owner : String
  first : Nat
  limit : Nat
  text : String

structure Owner where
  work : String
  files : Array File
  provenance : List SourceEvidence.Record

abbrev Owners := Std.HashMap (String × String) Owner

def admittedOwners (originals : Array Transport.Owner) (excluded : List Value)
    (includeWithoutFiles : Bool := false) : Owners := Id.run do
  let mut owners := {}
  for original in originals do
    if excluded.contains original.original.relation then continue
    let .ok files := Extraction.fileMap (original.provenance.toArray.map Lean.toJson) | continue
    if files.isEmpty && !includeWithoutFiles then continue
    let owner := Persistence.selectionKey original.original.relation
    owners := owners.insert (original.database,owner)
      ⟨Persistence.selectionKey original.original.work,files,original.provenance⟩
  return owners

/-- Match a recorded resource as a whole path. Two admitted fingerprints for
the same spelling make a path-only request ambiguous. -/
def requestedFiles (owners : Owners) (question : String) : Std.HashSet File := Id.run do
  let files := owners.fold (fun files _ o => o.files.foldl (fun set f => set.insert f) files)
    ({} : Std.HashSet File)
  let mut names : Std.HashMap String Nat := {}
  for file in files do names := names.insert file.relative (names.getD file.relative 0 + 1)
  let tokens := (question.toList.splitOnP (fun c => !(QueryLiterals.nameChar c ||
    c == '/' || c == '.' || c == '-'))).map fun chars => String.ofList chars
  let quoted := (Quotes.extract question).map (·.text)
  return files.fold (fun found file =>
    if names[file.relative]? == some 1 && (quoted.contains file.relative ||
        tokens.any (fun t => t == file.relative || t == file.relative ++ ".")) then found.insert file else found) {}

structure DirectEvidence where
  rows : Array StoredRow
  symbols : Std.HashSet (String × File × String)

/-- Read the nominations' direct support postings independently of recursive
recommendation. Keep a single original witness for each immutable coordinate.
A failed or partial lookup cannot supply a complete direct evidence frame. -/
def directSupport (sources : Array Recommend.Prepared) (owners : Owners) (requested : Std.HashSet File)
    (answers : List String) (delivered : List String) (deadline : Nat) :
    IO (Option DirectEvidence) := do
  let limits : Recommend.Limits := {}
  let prior := Std.HashSet.ofList delivered
  let mut rows : Std.HashMap Key StoredRow := {}
  let mut requests := 0
  let mut facts := 0
  let mut bytes := 0
  let mut symbols := {}
  for source in sources do
    let some cache := source.canonical | continue
    let some index := source.shared | continue
    let db := source.source.head.identity
    for answer in answers do
      if (← IO.monoMsNow) ≥ deadline || requests ≥ limits.requests ||
          facts ≥ limits.facts || bytes ≥ limits.bytes then return none
      let result ← index.lookup (.answer db answer) (limits.facts-facts) deadline (some (limits.bytes-bytes))
      unless result.complete do return none
      let claims := Std.HashMap.ofList (← Names.savedClaims cache.blocks.snapshot
        (cache.blocks.space ++ ":names") answer).toList
      requests := requests+1
      facts := facts+result.checked.size
      bytes := bytes+result.payloadBytes
      for checked in result.checked do
        let .supports s := checked.fact | continue
        let some file := s.source.file? | continue
        unless requested.contains file do continue
        let some owner := owners[(db,s.binding.owner)]? | continue
        unless s.claim.database == db && s.claim.answer == answer && owner.work == s.binding.work &&
            owner.files.contains file && s.binding.database == db do continue
        if (← IO.monoMsNow) ≥ deadline then return none
        let some block ← cache.resolve? s.source | continue
        for tag in claims.getD (s.claim.first,s.claim.limit) #[] do
          symbols := symbols.insert (db,file,tag)
        for row in block.rows do
          if rows.contains row.key || prior.contains (Delivery.rowKey row.key) then continue
          let some origin := row.origins.find? (fun o => o.occurrence == s.read.occurrence &&
            o.binding.database == db && o.binding.owner == s.binding.owner && o.binding.work == owner.work) | continue
          rows := rows.insert row.key {row with origins := #[origin]}
  return some ⟨← IO.ofExcept (Delivery.merge (rows.toArray.map Prod.snd)),symbols⟩

structure TermEvidence where
  rows : Array StoredRow := #[]
  symbolRows : Nat := 0
  optionRows : Nat := 0
  queries : Nat := 0
  activatedFiles : Nat := 0
  oversized : Nat := 0
  complete : Bool := true

/-- Join requested option spellings and cited identifiers with original rows
in the named resource. Only options at a recorded block entry expand to its
body. A quoted name supplies the witnessed line containing that name. -/
inductive TermRoute where
  | queryOption
  | queryName
  | claimName
  deriving BEq

def termEvidence (sources : Array Recommend.Prepared) (owners : Owners) (requested : Std.HashSet File)
    (direct : DirectEvidence) (question : String) (delivered : List String) (deadline : Nat) : IO TermEvidence := do
  let options := (QueryLiterals.query question).map fun word => Index.contentKey (Names.SourceTerm.option word)
  let names := (Names.claimTerms question).flatMap Prod.snd
  let prior := Std.HashSet.ofList delivered
  let known := Std.HashSet.ofArray (direct.rows.map (·.key))
  let limits : Recommend.Limits := {}
  let mut result : TermEvidence := {}
  let mut added : Std.HashMap Key StoredRow := {}
  let mut hits := 0
  for source in sources do
    let some cache := source.canonical | continue
    let db := source.source.head.identity
    let symbols := direct.symbols.toArray.filterMap fun (database,file,tag) =>
      if database == db then some (file,tag,TermRoute.claimName) else none
    let byResource := fun (a b : File × String × TermRoute) =>
      a.1.relative < b.1.relative || (a.1.relative == b.1.relative && a.2.1 < b.2.1)
    let requestedTerms := requested.toArray.flatMap fun file =>
      options.toArray.map (fun tag => (file,tag,TermRoute.queryOption)) ++
      names.map (fun tag => (file,tag,TermRoute.queryName))
    let mut active : Std.HashSet File := {}
    for (file,tag,route) in requestedTerms.qsort byResource ++ symbols.qsort byResource do
      -- The prior answer's terms may expand a file only after an independent
      -- term in this inquiry reaches admitted original bytes in that version.
      if route == .claimName && !active.contains file then continue
      if (← IO.monoMsNow) ≥ deadline || result.queries ≥ limits.requests then return {result with complete := false}
      result := {result with queries := result.queries+1}
      let some lines ← Names.matchingLines cache.blocks.snapshot (cache.blocks.space ++ ":names") file tag
          (limits.facts-hits) deadline | do
        result := {result with oversized := result.oversized+1}
        continue
      hits := hits+lines.size
      for line in lines do
        if (← IO.monoMsNow) ≥ deadline then return {result with complete := false}
        let coordinate : Key := ⟨file,line⟩
        let some atom ← cache.atom? coordinate | throw (IO.userError "term has no original row")
        unless (Names.sourceTerms atom.code).any (fun term => Index.contentKey term == tag) do
          throw (IO.userError "term differs from original spelling")
        let allowed := fun (o : Origin) => o.binding.database == db &&
          owners[(db,o.binding.owner)]?.any (fun work => work.work == o.binding.work && work.files.contains file)
        unless atom.origins.any allowed do continue
        if route != .claimName then active := active.insert file
        let mut last := line
        if route == .queryOption then
          let blocks ← cache.blocks.enclosing file line line
          let starts := blocks.filter (fun p => p.1 == line)
          if starts.isEmpty then continue
          last := starts.foldl (fun n p => max n p.2) line
        let some block ← cache.resolve? ⟨.file file,line,last⟩ | continue
        let backed : Array StoredRow := block.rows.filterMap fun row => do
          let origin ← row.origins.find? allowed
          return {row with origins := #[origin]}
        if backed.size != block.rows.size then continue
        for row in backed do
          if known.contains row.key || added.contains row.key || prior.contains (Delivery.rowKey row.key) then continue
          added := added.insert row.key row
          if route == .queryOption then result := {result with optionRows := result.optionRows+1}
          else result := {result with symbolRows := result.symbolRows+1}
    result := {result with activatedFiles := result.activatedFiles+active.size}
  return {result with rows := ← IO.ofExcept (Delivery.merge (added.toArray.map Prod.snd))}

structure EntryScope where
  source : Range
  cue : Nat × Nat × Nat

/-- A single observed read must carry every line of the block in order.
The returned scalar interval is a ranking hint for that same read. -/
def observedExtent? (rows : Array StoredRow) (origin : Origin) : Option (Nat × Nat) := do
  let first ← rows[0]?
  guard (first.origins.contains origin)
  let mut stop := origin.binding.limit
  for row in rows.extract 1 rows.size do
    let #[next] := row.origins.filter (fun other => other.occurrence == origin.occurrence &&
      other.binding.database == origin.binding.database && other.binding.owner == origin.binding.owner &&
      other.binding.work == origin.binding.work) | none
    guard (stop ≤ next.binding.first)
    stop := next.binding.limit
  return (origin.binding.first,stop)

/-- A one-line citation can identify the entry of an observed source block.
Look up its shortest complete nontrivial block at the pinned publication.
Only owners already admitted from this DB can receive the additional cue. -/
def citedEntries (sources : Array Recommend.Prepared) (plan : Transport.Plan)
    (allowed : Std.HashSet (String × String)) :
    IO (Std.HashMap (String × String) (List EntryScope)) := do
  let mut found := {}
  for (source,result) in sources.zip plan.results do
    let some cache := source.canonical | continue
    let db := source.source.head.identity
    let mut requests : Std.HashMap Key Nat := {}
    for offer in result.admitted do
      let .supports support := offer.fact | continue
      let some file := support.cited.file? | continue
      unless support.claim.database == db && support.cited.first == support.cited.last do continue
      let key : Key := ⟨file,support.cited.first⟩
      requests := requests.insert key (min offer.priority (requests.getD key offer.priority))
    for (key,priority) in requests.toArray do
      let blocks ← cache.blocks.enclosing key.file key.line key.line
      let some (_,last) := blocks.find? (fun (lo,hi) => lo == key.line && lo < hi) | continue
      let some original ← cache.resolve? ⟨.file key.file,key.line,last⟩ | continue
      let some first := original.rows[0]? | continue
      for origin in first.origins do
        let owner := (db,origin.binding.owner)
        unless origin.binding.database == db && allowed.contains owner do continue
        if let some (start,stop) := observedExtent? original.rows origin then
          let entry := {source := ⟨.file key.file,key.line,last⟩, cue := (priority,start,stop) : EntryScope}
          found := found.insert owner (entry :: found.getD owner [])
  return found

/-- Complete direct-answer postings used during this single pinned request. -/
abbrev AnswerPostings := Recommend.AnswerPostings

structure Offers where
  literals : Array (Array StoredRow) := #[]
  citations : Array (Array StoredRow) := #[]
  visible : Nat := 0
  linkedAnswers : Nat := 0
  incompleteAnswers : Nat := 0

structure NamedRows where
  rows : Array StoredRow := #[]
  entryRows : Std.HashSet Key := {}
  terms : Nat := 0
  entries : Nat := 0
  complete : Bool := true

/-- An additional source read can explain a name in the already selected file.
Restrict additions to that exact version and charge each new coordinate once. -/
def selectedFileAdditions (shown linked : Array StoredRow) (acknowledged : List String) :
    Array (Array StoredRow) := Id.run do
  let mut counts : Std.HashMap File Nat := {}
  let mut seen : Std.HashSet Key := {}
  for row in shown do
    unless seen.contains row.key do
      counts := counts.insert row.key.file (counts.getD row.key.file 0 + 1)
      seen := seen.insert row.key
  let accepted := Std.HashSet.ofList acknowledged
  let mut byFile : Std.HashMap File (Array StoredRow) := {}
  for row in linked do
    if counts.contains row.key.file && !seen.contains row.key &&
        !accepted.contains (Delivery.rowKey row.key) then
      byFile := byFile.insert row.key.file ((byFile.getD row.key.file #[]).push row)
      seen := seen.insert row.key
  let ordered := byFile.toArray.qsort fun (a,_) (b,_) =>
    let x := counts.getD a 0
    let y := counts.getD b 0
    x > y || (x == y && (Lean.toJson a).compress < (Lean.toJson b).compress)
  return ordered.map Prod.snd

/-- Join admitted Work outputs to unique saved identifier coordinates using
only the name postings in this project publication. A different Work must
supply the spelling. Every body line still needs a live, admitted origin. -/
def namedRows (sources : Array Recommend.Prepared) (originals : Array Transport.Owner)
    (excluded : List Value) (entryWorks : Std.HashSet String) (deadline : Nat) : IO NamedRows := do
  let mut result : NamedRows := {}
  for source in sources do
    let some cache := source.canonical | continue
    let db := source.source.head.identity
    let nameSpace := cache.blocks.space ++ ":names"
    let index := cache.blocks.snapshot
    let mut owners : Std.HashMap String String := {}
    let mut witnesses : Std.HashMap String (Std.HashSet String) := {}
    for original in originals do
      if (← IO.monoMsNow) ≥ deadline then return {complete := false}
      unless original.database == db && !excluded.contains original.original.relation do continue
      let owner := Persistence.selectionKey original.original.relation
      let work := Persistence.selectionKey original.original.work
      owners := owners.insert owner work
      for tag in ← Names.forOwner index nameSpace owner do
        witnesses := witnesses.insert tag ((witnesses.getD tag {}).insert work)
    result := {result with terms := result.terms+witnesses.size}
    let admitted := fun (o : Origin) => o.binding.database == db && owners[o.binding.owner]? == some o.binding.work
    let mut starts : Std.HashMap Key Bool := {}
    for (tag,works) in witnesses.toArray do
      if (← IO.monoMsNow) ≥ deadline then return {complete := false}
      let some entry ← Names.resolve? index nameSpace tag | continue
      let some atom ← cache.atom? entry | continue
      unless atom.origins.any (fun o => admitted o && works.any (· != o.binding.work)) &&
          (Names.suffixes atom.code).contains tag do continue
      let fromEntry := atom.origins.any fun o => admitted o &&
        works.any (fun work => work != o.binding.work && entryWorks.contains work)
      starts := starts.insert entry (fromEntry || starts.getD entry false)
    for (entry,fromEntry) in starts.toArray do
      if (← IO.monoMsNow) ≥ deadline then return {complete := false}
      let blocks ← cache.blocks.enclosing entry.file entry.line entry.line
      let last := blocks.foldl (fun n (lo,hi) => if lo == entry.line then max n hi else n) entry.line
      let some block ← cache.resolve? ⟨.file entry.file,entry.line,last⟩ | continue
      let rows := block.rows.map fun row => {row with origins := row.origins.filter admitted}
      if rows.all (fun row => !row.origins.isEmpty) then
        let primary := if fromEntry then rows.foldl (fun keys row => keys.insert row.key) result.entryRows
          else result.entryRows
        result := {result with entries := result.entries+1,rows := result.rows ++ rows,entryRows := primary}
  return {result with rows := ← IO.ofExcept (Delivery.merge result.rows)}

/-- Only a row with the same bytes and a binding inside the actual transported
fragment can open another source block. Printed paths and locators supply no
such witness. All positions are offsets in the original stored scalar. -/
def shownRows (registry : Registry) (database : String) (owners : Owners)
    (fragments : Array Fragment) (shared : Array StoredRow) : Std.HashSet Key := Id.run do
  let mut seen : Std.HashSet Key := {}
  for row in shared do
    if row.origins.any (fun o => o.binding.database == database) then seen := seen.insert row.key
  for part in fragments do
    let some owner := owners[(database,part.owner)]? | continue
    for line in part.text.splitOn "\n" do
      let some (number,code) := Extraction.numbered line | continue
      for file in owner.files do
        let key : Key := ⟨file,number⟩
        let some atom := registry.atoms[key]? | continue
        if atom.code == code && atom.origins.any (fun o => o.binding.database == database &&
            o.binding.owner == part.owner && o.binding.work == owner.work &&
            part.first ≤ o.binding.first && o.binding.limit ≤ part.limit) then
          seen := seen.insert key
  return seen

def shownRowsAt (cache : Cache.Pinned) (database : String) (owners : Owners)
    (fragments : Array Fragment) (shared : Array StoredRow) : IO (Std.HashSet Key) := do
  let requested := fragments.foldl (fun found fragment =>
    if owners.contains (database,fragment.owner) then found.insert fragment.owner else found)
    ({} : Std.HashSet String)
  let registry ← cache.registryForOwners requested
  return shownRows registry database owners fragments shared

structure UsedBlock where
  rows : Array StoredRow
  consumers : Nat
  queryMatch : Bool
  chars : Nat
  order : String

structure ProducerBlocks where
  blocks : Array UsedBlock := #[]
  queries : Nat := 0
  facts : Nat := 0
  bytes : Nat := 0
  complete : Bool := true

/-- The memo belongs to one producer traversal of one pinned source.
Entries are the exact successes and misses of the canonical range reader. -/
structure ProducerRangeMemo where
  rows : Std.HashMap Range (Option (Array StoredRow)) := {}
  estimatedBytes : {bytes : Nat // bytes ≤ 4 * 1024 * 1024} := ⟨0, by decide⟩

def ProducerRangeMemo.read (memo : IO.Ref ProducerRangeMemo) (cache : Cache.Pinned)
    (range : Range) : IO (Option (Array StoredRow)) := do
  let saved ← memo.get
  if let some found := saved.rows[range]? then return found
  let found := (← cache.resolve? range).map (·.rows)
  let bytes := (found.getD #[]).foldl (fun bytes row =>
    bytes + row.code.utf8ByteSize + 96 +
      row.origins.foldl (fun size origin =>
        size + origin.binding.owner.utf8ByteSize + origin.binding.database.utf8ByteSize +
          origin.binding.work.utf8ByteSize + 128) 0) 128
  if fits : saved.estimatedBytes.val + bytes ≤ 4 * 1024 * 1024 then
    if saved.rows.size < 1024 then
      memo.set ⟨saved.rows.insert range found, ⟨saved.estimatedBytes.val + bytes, fits⟩⟩
  return found

/-- Follow only the published outgoing use postings of actually displayed Work.
Each returned block is an original read containing the observed producer span.
The elapsed-time, byte and fact limits apply to the whole request. -/
def producerBlocks (sources : Array Recommend.Prepared) (originals : Array Transport.Owner)
    (owners : Owners) (fragments : Array Fragment) (shared : Array StoredRow)
    (visible : Std.HashSet String) (delivered : List String) (question : String)
    (deadline : Nat) : IO ProducerBlocks := do
  let limits : Recommend.Limits := {}
  let accepted := Std.HashSet.ofList delivered
  let literals := QueryLiterals.query question
  let mut result : ProducerBlocks := {}
  for source in sources do
    let some cache := source.canonical | continue
    let some index := source.shared | continue
    let db := source.source.head.identity
    -- Do not fan out from producers whose own original rows are already
    -- present. A locator or an unrelated observation is not a witness.
    let mut grounded : Std.HashSet (String × Occurrence) := {}
    for row in shared do
      for origin in row.origins do
        if origin.binding.database == db then
          grounded := grounded.insert (origin.binding.owner,origin.occurrence)
    let mut seen : Option (Std.HashSet Key) := none
    let rangeMemo ← IO.mkRef ({} : ProducerRangeMemo)
    let geometry ← cache.blocks.enclosingMemo
    let mut visited : Std.HashSet Occurrence := {}
    for original in originals do
      let name := Persistence.selectionKey original.original.relation
      unless original.database == db && visible.contains name do continue
      let some owner := owners[(db,name)]? | continue
      for producer in Provenance.identities original.original do
        if grounded.contains (name,producer) then continue
        if visited.contains producer then continue
        visited := visited.insert producer
        if (← IO.monoMsNow) ≥ deadline || result.queries ≥ limits.requests ||
            result.facts ≥ limits.facts || result.bytes ≥ limits.bytes then return {result with complete := false}
        -- Only file references can enter refs below. The producer projection
        -- preserves each such edge (Index.file_producer_preserves).
        let lookup ← index.lookup (.fileProducer producer) (limits.facts-result.facts) deadline (some (limits.bytes-result.bytes))
        result := {result with
          queries := result.queries+1
          facts := result.facts+lookup.checked.size
          bytes := result.bytes+lookup.payloadBytes}
        unless lookup.complete do return {result with complete := false}
        let mut refs : Std.HashMap Range (Std.HashSet Occurrence) := {}
        for witness in lookup.checked do
          let .consumed edge := witness.fact | continue
          for ref in edge.rows do
            if ref.file?.any owner.files.contains then
              refs := refs.insert ref ((refs.getD ref {}).insert edge.consumer)
        let mut extents : Std.HashMap Range (Std.HashSet Occurrence) := {}
        let fromProducer := fun (o : Origin) =>
          o.occurrence == producer && o.binding.database == db && o.binding.owner == name && o.binding.work == owner.work
        for (ref,uses) in refs.toArray do
          if (← IO.monoMsNow) ≥ deadline then return {result with complete := false}
          let some file := ref.file? | continue
          let some anchor ← ProducerRangeMemo.read rangeMemo cache ref | continue
          unless anchor.all (fun row => row.origins.any fromProducer) do continue
          let blocks ← geometry.enclosing file ref.first ref.last
          let shortest := blocks.qsort fun (a,b) (c,d) => b-a < d-c || (b-a == d-c && a < c)
          let first := shortest[0]?.map Prod.fst |>.getD ref.first
          let last := blocks.foldl (fun n (a,b) => if a == first then max n b else n) ref.last
          let span : Range := ⟨.file file,first,last⟩
          extents := extents.insert span (uses.fold (fun set u => set.insert u) (extents.getD span {}))
        for (span,uses) in extents.toArray do
          if (← IO.monoMsNow) ≥ deadline then return {result with complete := false}
          let some block ← ProducerRangeMemo.read rangeMemo cache span | continue
          let all := block.map fun row => {row with origins := row.origins.filter fromProducer}
          unless all.all (fun row => !row.origins.isEmpty) do continue
          let printed ← match seen with
            | some keys => pure keys
            | none => do
              let keys ← shownRowsAt cache db owners fragments shared
              seen := some keys
              pure keys
          let rows := all.filter fun row => !printed.contains row.key && !accepted.contains (Delivery.rowKey row.key)
          if rows.isEmpty then continue
          let queryMatch := !literals.isEmpty && all.any fun row =>
            (QueryLiterals.identifiers row.code).any fun id => literals.any (fun lit => QueryLiterals.suffix lit id)
          let chars := rows.foldl (fun n row => n+(Packet.rowText row).length) 0
          let order := (Lean.toJson (span,db,name,producer)).compress
          result := {result with blocks := result.blocks.push ⟨rows,uses.size,queryMatch,chars,order⟩}
  return {result with blocks := result.blocks.qsort fun a b =>
    if a.queryMatch != b.queryMatch then a.queryMatch else
    let left := a.consumers*b.chars
    let right := b.consumers*a.chars
    left > right || (left == right && a.order < b.order)}

/-- Price each new file, read and line exactly once, using the renderer's
cost functions. Commit the additions only if the entire block fits. -/
def fitProducerBlocks (blocks : Array UsedBlock) (chars bytes : Nat) : Array (Array StoredRow) := Id.run do
  let frame := Packet.wrapper ++ Packet.footer
  let mut spent := (frame.length,frame.utf8ByteSize)
  let mut files : Std.HashSet File := {}
  let mut reads : Std.HashSet (File × Packet.ReadOrigin) := {}
  let mut seen : Std.HashSet Key := {}
  let mut accepted := #[]
  for block in blocks do
    let rows := block.rows.filter fun row => !seen.contains row.key
    if rows.isEmpty then continue
    let mut next := spent
    let mut newFiles := files
    let mut newReads := reads
    for row in rows do
      let text := Packet.rowText row
      next := (next.1+text.length,next.2+text.utf8ByteSize)
      let file := row.key.file
      unless newFiles.contains file do
        let cost := Packet.fileBaseCost file
        next := (next.1+cost.1,next.2+cost.2)
        newFiles := newFiles.insert file
      for origin in row.origins do
        let read := Packet.readOrigin origin
        unless newReads.contains (file,read) do
          let cost := Packet.readCost read
          next := (next.1+cost.1,next.2+cost.2)
          newReads := newReads.insert (file,read)
    if next.1 ≤ chars && next.2 ≤ bytes then
      spent := next
      files := newFiles
      reads := newReads
      seen := rows.foldl (fun keys row => keys.insert row.key) seen
      accepted := accepted.push rows
  return accepted

/-- All emitted rows must resolve on this pinned publication and have an
origin among the eligible Work owners in the same DB and file lineage. -/
def expand (cache : Cache.Pinned) (owners : Owners) (seen : Std.HashSet Key)
    (hints : Array Range) (deadline : Nat) : IO (Array (Array StoredRow)) := do
  let mut found : Std.HashSet Range := {}
  let mut groups := #[]
  for hint in hints do
    if (← IO.monoMsNow) ≥ deadline then break
    let some file := hint.file? | continue
    for (lo,hi) in ← cache.blocks.enclosing file hint.first hint.last do
      let range := Range.mk (.file file) lo hi
      if found.contains range then continue
      found := found.insert range
      let some witness ← cache.resolve? range | continue
      let mut additions := #[]
      let mut complete := true
      for row in witness.rows do
        if seen.contains row.key then continue
        let origins := row.origins.filter fun o =>
          o.binding.database == cache.metadata.source.identity &&
          owners[(o.binding.database,o.binding.owner)]?.any (fun owner =>
            owner.work == o.binding.work && owner.files.contains file)
        if origins.isEmpty then
          complete := false
          break
        additions := additions.push {row with origins}
      if complete && !additions.isEmpty then groups := groups.push additions
  return groups

def gather (sources : Array Recommend.Prepared) (owners : Owners) (answers : List String)
    (fragments : Array Fragment) (shared : Array StoredRow) (question : String) (deadline : Nat)
    (checked : AnswerPostings := {}) :
    IO Offers := do
  let literals := QueryLiterals.query question
  let mut offers : Offers := {}
  for source in sources do
    if (← IO.monoMsNow) ≥ deadline then break
    let some cache := source.canonical | continue
    let db := source.source.head.identity
    let seen ← shownRowsAt cache db owners fragments shared
    if seen.isEmpty then continue
    offers := {offers with visible := offers.visible+seen.size}
    let visible := seen.toArray.map fun key => Range.mk (.file key.file) key.line key.line
    let literalHints : Array Range ← if literals.isEmpty then pure #[] else do
      let registry ← cache.registryFor visible
      pure (seen.toArray.filterMap fun key => do
        let row ← registry.atoms[key]?
        guard ((QueryLiterals.identifiers row.code).any (fun name =>
          literals.any (fun q => QueryLiterals.suffix q name)))
        return Range.mk (.file key.file) key.line key.line)
    let direct ← expand cache owners seen literalHints deadline
    offers := {offers with literals := offers.literals ++ direct}
    let some index := source.shared | continue
    let mut hints : Std.HashSet Range := {}
    for answer in answers do
      if (← IO.monoMsNow) ≥ deadline then break
      let key := (db,index.index.head.root.map (·.checksum),answer)
      let supports ← if let some cached := checked[key]? then pure cached else do
        let result ← index.lookup (.answer db answer) 8192 deadline (some (8*1024*1024))
        if !result.complete then
          offers := {offers with incompleteAnswers := offers.incompleteAnswers+1}
          continue
        pure (result.facts.filterMap fun | .supports s => some s | _ => none)
      unless supports.any (fun s => visible.any (fun row => (s.source.intersection? row).isSome)) do continue
      offers := {offers with linkedAnswers := offers.linkedAnswers+1}
      for s in supports do
        if s.cited.file?.isSome && !visible.any (fun row => (s.cited.intersection? row).isSome) then
          hints := hints.insert s.cited
    let cited ← expand cache owners seen hints.toArray deadline
    offers := {offers with citations := offers.citations ++ cited}
  return offers

end Eggshell.Synapses.ObservedBlocks
